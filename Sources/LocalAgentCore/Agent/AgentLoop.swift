import Foundation

/// Events emitted while the agent works on one user turn.
public enum AgentEvent: Sendable {
    /// A new model generation started (1-based iteration).
    case generationStarted(iteration: Int)
    case textDelta(String)
    case reasoningDelta(String)
    /// A finished assistant message (text and/or tool calls). Persist it.
    case assistantMessage(ChatMessage)
    /// Live status of a tool call (planning, awaiting approval, running, output, done).
    case toolCallUpdated(ToolCallRecord)
    /// A finished tool result message and the full call record. Persist both.
    case toolMessage(ChatMessage, ToolCallRecord)
    /// Approvals changed the conversation's permission state (new rules or approved hosts). Persist it.
    case permissionChange(PermissionStateChange)
    /// The model produced tool-call-shaped output that could not be parsed.
    case malformedToolCall(String)
    case stats(GenerationStats)
    /// Older messages were shortened or dropped to fit the context window.
    case contextTrimmed
    case finished(AgentFinishReason)
}

public enum AgentFinishReason: Sendable, Hashable {
    case completed
    case cancelled
    case iterationLimit(Int)
}

/// Everything needed to run one user turn.
public struct AgentRequest: Sendable {
    public var conversationID: String
    /// Conversation so far, ending with the new user message. System messages are ignored.
    public var history: [ChatMessage]
    /// The conversation's own system prompt, if any.
    public var userSystemPrompt: String?
    /// Agent mode exposes tools; chat mode does not.
    public var agentMode: Bool
    public var options: GenerationOptions
    public var maxIterations: Int
    /// Model context length in tokens.
    public var contextLength: Int
    public var toolContext: ToolContext
    public var permissionContext: PermissionContext

    public init(
        conversationID: String, history: [ChatMessage], userSystemPrompt: String?, agentMode: Bool,
        options: GenerationOptions, maxIterations: Int = 25, contextLength: Int, toolContext: ToolContext,
        permissionContext: PermissionContext
    ) {
        self.conversationID = conversationID
        self.history = history
        self.userSystemPrompt = userSystemPrompt
        self.agentMode = agentMode
        self.options = options
        self.maxIterations = maxIterations
        self.contextLength = contextLength
        self.toolContext = toolContext
        self.permissionContext = permissionContext
    }
}

/// The agent loop: generate → run tool calls through `ToolExecutor` → feed results back → repeat,
/// until the model answers without tool calls, the iteration limit is hit, or the user stops it.
public struct AgentLoop: Sendable {
    public let engine: any InferenceEngine
    public let registry: ToolRegistry
    public let executor: ToolExecutor
    public let approver: any ApprovalProvider

    public init(engine: any InferenceEngine, registry: ToolRegistry, executor: ToolExecutor, approver: any ApprovalProvider) {
        self.engine = engine
        self.registry = registry
        self.executor = executor
        self.approver = approver
    }

    /// Runs one user turn. Cancel by cancelling the consuming task or dropping the stream.
    public func run(_ request: AgentRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.loop(request, continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.yield(.finished(.cancelled))
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.yield(.finished(.cancelled))
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func systemPrompt(for request: AgentRequest, toolNames: [String]) -> String {
        let custom = request.userSystemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard request.agentMode else {
            return custom.isEmpty ? PromptBuilder.chatSystemPrompt : custom
        }
        let environment = PromptBuilder.Environment(
            workspace: request.toolContext.workspace?.path, mode: request.permissionContext.mode, toolNames: toolNames)
        var prompt = PromptBuilder.agentSystemPrompt(environment)
        if request.permissionContext.unattended { prompt += "\n\n" + PromptBuilder.unattendedInstructions }
        if !custom.isEmpty { prompt += "\n\nAdditional instructions from the user:\n" + custom }
        return prompt
    }

    /// Whether a finished generation put its whole answer in the reasoning: no text, no tool call,
    /// and it stopped on its own. A generation cut off by the token limit is still thinking, so its
    /// reasoning stays reasoning.
    static func answerIsInReasoning(
        text: String, reasoning: String, calls: [AgentToolCall], malformed: [String], stopReason: String
    ) -> Bool {
        let stop = stopReason.lowercased()
        return calls.isEmpty && malformed.isEmpty
            && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !stop.contains("length") && !stop.contains("max") && !stop.contains("cancel")
    }

    private func loop(_ request: AgentRequest, _ out: AsyncThrowingStream<AgentEvent, Error>.Continuation) async throws {
        var history = request.history.filter { $0.role != .system }
        var permissionContext = request.permissionContext
        let tools = request.agentMode ? await registry.definitions() : []
        let system = systemPrompt(for: request, toolNames: tools.map(\.name))
        let budget = max(request.contextLength - request.options.maxTokens - 256, 2_048)
        var malformedRetries = 0

        for iteration in 1...max(request.maxIterations, 1) {
            try Task.checkCancellation()
            let (messages, trimmed) = PromptBuilder.trim(
                PromptBuilder.messages(system: system, history: history), tools: tools, budget: budget)
            if trimmed { out.yield(.contextTrimmed) }
            out.yield(.generationStarted(iteration: iteration))

            var text = ""
            var reasoning = ""
            var calls: [AgentToolCall] = []
            var malformed: [String] = []
            var stopReason = ""
            let stream = await engine.generate(messages: messages, tools: tools, options: request.options)
            for try await event in stream {
                switch event {
                case .text(let chunk):
                    text += chunk
                    out.yield(.textDelta(chunk))
                case .reasoning(let chunk):
                    reasoning += chunk
                    out.yield(.reasoningDelta(chunk))
                case .toolCall(let call):
                    calls.append(call)
                case .malformedToolCall(let raw):
                    malformed.append(raw)
                    out.yield(.malformedToolCall(raw))
                case .stats(let stats):
                    stopReason = stats.stopReason
                    out.yield(.stats(stats))
                }
            }

            if !request.agentMode { calls = [] }
            if Self.answerIsInReasoning(text: text, reasoning: reasoning, calls: calls, malformed: malformed, stopReason: stopReason) {
                // The model finished without closing its thinking (seen with Qwen3.5 after tool results),
                // so the whole answer arrived as reasoning. Show it as the answer.
                text = reasoning
                reasoning = ""
            }
            var assistant = ChatMessage.assistant(text.trimmingCharacters(in: .whitespacesAndNewlines), toolCalls: calls)
            assistant.reasoning = reasoning.isEmpty ? nil : reasoning
            history.append(assistant)
            out.yield(.assistantMessage(assistant))
            try Task.checkCancellation()

            if calls.isEmpty {
                // Give the model two chances to fix an unparseable tool call.
                if request.agentMode && !malformed.isEmpty && malformedRetries < 2 {
                    malformedRetries += 1
                    let sample = String(malformed[0].prefix(300))
                    history.append(
                        .user(
                            "(Automatic message) Your last tool call could not be parsed: \(sample)\nCall the tool again with a valid JSON object for the arguments, or answer without using a tool."
                        ))
                    continue
                }
                out.yield(.finished(.completed))
                return
            }
            malformedRetries = 0

            for (index, call) in calls.enumerated() {
                if Task.isCancelled {
                    // Answer every remaining call so the history stays well-formed for the next turn.
                    for remaining in calls[index...] {
                        let message = ChatMessage.tool("Cancelled by the user.", callID: remaining.id, name: remaining.name)
                        var record = ToolCallRecord(call: remaining)
                        record.status = .cancelled
                        record.result = .error("Cancelled by the user.")
                        record.finishedAt = Date()
                        history.append(message)
                        out.yield(.toolMessage(message, record))
                    }
                    throw CancellationError()
                }
                let (record, change) = await executor.run(
                    call, context: request.toolContext, permissionContext: permissionContext, approver: approver
                ) { update in
                    out.yield(.toolCallUpdated(update))
                }
                if !change.isEmpty {
                    permissionContext.approvedHosts.formUnion(change.approvedHosts)
                    permissionContext.allowRules += change.newRules
                    permissionContext.approvedPersonalData.formUnion(change.approvedPersonalData)
                    if change.taintsTurn { permissionContext.untrustedContentInTurn = true }
                    if change.readPersonalData { permissionContext.personalDataInTurn = true }
                    out.yield(.permissionChange(change))
                }
                let result = record.result ?? .error("The tool returned no result.")
                let content = PromptBuilder.toolMessageContent(for: result, toolName: call.name)
                let message = ChatMessage.tool(content, callID: call.id, name: call.name)
                history.append(message)
                out.yield(.toolMessage(message, record))
            }
        }
        out.yield(.finished(.iterationLimit(request.maxIterations)))
    }
}
