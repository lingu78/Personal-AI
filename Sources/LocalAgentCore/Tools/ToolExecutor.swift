import Foundation

/// What the user is asked to approve.
public struct ApprovalRequest: Sendable, Identifiable, Hashable {
    public var id: UUID
    public var conversationID: String
    public var toolCallID: String
    public var toolName: String
    public var arguments: [String: JSON]
    public var summary: String
    public var actions: [PlannedAction]
    public var preview: ApprovalPreview
    public var reason: String
    public var dangers: [DangerFlag]
    /// Offered as "Allow always for this pattern"; nil when the action carries a danger flag.
    public var suggestedRule: AllowRule?

    public init(
        id: UUID = UUID(), conversationID: String, toolCallID: String, toolName: String, arguments: [String: JSON],
        summary: String, actions: [PlannedAction], preview: ApprovalPreview, reason: String, dangers: [DangerFlag],
        suggestedRule: AllowRule?
    ) {
        self.id = id
        self.conversationID = conversationID
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.arguments = arguments
        self.summary = summary
        self.actions = actions
        self.preview = preview
        self.reason = reason
        self.dangers = dangers
        self.suggestedRule = suggestedRule
    }
}

public enum ApprovalResponse: Sendable, Hashable {
    case allowOnce
    case allowAlways(AllowRule)
    case deny(reason: String?)
}

/// Shows approval requests to a human (UI) or a policy (evaluation harness).
///
/// Implementations must return `.deny` when the calling task is cancelled.
public protocol ApprovalProvider: Sendable {
    func requestApproval(_ request: ApprovalRequest) async -> ApprovalResponse
}

/// Status of a tool call as shown in the UI.
public enum ToolCallStatus: String, Sendable, Codable, Hashable {
    case planning, awaitingApproval, running, succeeded, failed, denied, cancelled
}

/// A complete record of one tool call, for the UI card, persistence and evaluation.
public struct ToolCallRecord: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var toolName: String
    public var arguments: [String: JSON]
    public var status: ToolCallStatus
    public var summary: String
    public var decision: String
    public var result: ToolResult?
    public var output: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var approvalRequested: Bool

    public init(call: AgentToolCall) {
        id = call.id
        toolName = call.name
        arguments = call.arguments
        status = .planning
        summary = call.name
        decision = ""
        result = nil
        output = ""
        startedAt = Date()
        finishedAt = nil
        approvalRequested = false
    }

    public var duration: TimeInterval? {
        finishedAt.map { $0.timeIntervalSince(startedAt) }
    }
}

/// Side effects on the conversation's permission state caused by approvals.
public struct PermissionStateChange: Sendable, Hashable {
    public var approvedHosts: Set<String> = []
    public var newRules: [AllowRule] = []
    public var taintsTurn = false
    /// Sources the user allowed for the rest of the conversation.
    public var approvedPersonalData: Set<PersonalDataSource> = []
    /// Personal data was read: actions that could send it elsewhere ask for the rest of the turn.
    public var readPersonalData = false

    public init() {}

    public var isEmpty: Bool {
        approvedHosts.isEmpty && newRules.isEmpty && !taintsTurn && approvedPersonalData.isEmpty && !readPersonalData
    }
}

/// The only code path that executes tools. Every call is validated, planned, checked by the
/// `PermissionEngine`, approved if needed, executed and written to the audit log.
public struct ToolExecutor: Sendable {
    public let registry: ToolRegistry
    public let permissions: PermissionEngine
    public let audit: any AuditLogging

    public init(registry: ToolRegistry, permissions: PermissionEngine = PermissionEngine(), audit: any AuditLogging) {
        self.registry = registry
        self.permissions = permissions
        self.audit = audit
    }

    public func run(
        _ call: AgentToolCall,
        context: ToolContext,
        permissionContext: PermissionContext,
        approver: any ApprovalProvider,
        update: @escaping @Sendable (ToolCallRecord) -> Void
    ) async -> (record: ToolCallRecord, change: PermissionStateChange) {
        var record = ToolCallRecord(call: call)
        var change = PermissionStateChange()
        update(record)

        func finish(_ result: ToolResult, status: ToolCallStatus) -> (ToolCallRecord, PermissionStateChange) {
            record.result = result
            record.status = status
            record.finishedAt = Date()
            update(record)
            return (record, change)
        }

        func auditEntry(_ plan: ToolPlan?, decision: String, outcome: AuditEntry.Outcome, dangers: [DangerFlag] = [], detail: String? = nil) async {
            await audit.record(
                AuditEntry(
                    conversationID: context.conversationID, toolCallID: call.id, toolName: call.name,
                    arguments: .object(call.arguments), actions: plan?.actions ?? [], mode: permissionContext.mode,
                    decision: decision, outcome: outcome, dangers: dangers, detail: detail))
        }

        guard let tool = await registry.tool(named: call.name) else {
            let names = await registry.names.joined(separator: ", ")
            await auditEntry(nil, decision: "unknown tool", outcome: .failed)
            return finish(.error("Unknown tool `\(call.name)`. Available tools: \(names)."), status: .failed)
        }

        // 1. Validate arguments against the schema.
        let arguments: [String: JSON]
        do {
            arguments = try ArgumentValidator.validate(call.arguments, schema: tool.definition.parameters)
        } catch {
            await auditEntry(nil, decision: "invalid arguments", outcome: .failed, detail: error.localizedDescription)
            return finish(.error(error.localizedDescription + ". Fix the arguments and try again."), status: .failed)
        }

        // 2. Plan (no side effects).
        let plan: ToolPlan
        do {
            plan = try await tool.plan(arguments: arguments, context: context)
        } catch {
            await auditEntry(nil, decision: "planning failed", outcome: .failed, detail: error.localizedDescription)
            return finish(.error(error.localizedDescription), status: .failed)
        }
        record.summary = plan.summary
        update(record)

        // 3. Permission check.
        let decision = permissions.evaluate(plan.actions, context: permissionContext)
        var approvalOutcome: AuditEntry.Outcome = .allowedByPolicy
        switch decision {
        case .deny(let reason):
            record.decision = "Denied: \(reason)"
            await auditEntry(plan, decision: record.decision, outcome: .deniedByPolicy)
            return finish(.error("This action is not permitted: \(reason)"), status: .denied)
        case .allow(let reason):
            record.decision = "Allowed: \(reason)"
        case .ask(let reason, let dangers, _) where permissionContext.unattended:
            // A scheduled task runs without the user: nobody can answer, so it is denied by policy.
            record.decision = "Denied: needs approval (\(reason)), but scheduled tasks run unattended"
            await auditEntry(plan, decision: record.decision, outcome: .deniedByPolicy, dangers: dangers)
            return finish(
                .error(
                    "This needs the user's approval, but this scheduled task runs while the user is away, so it is not allowed. "
                        + "Do not try it again; finish with what you have and mention what you could not do."),
                status: .denied)
        case .ask(let reason, let dangers, let suggestedRule):
            record.status = .awaitingApproval
            record.approvalRequested = true
            update(record)
            let request = ApprovalRequest(
                conversationID: context.conversationID, toolCallID: call.id, toolName: call.name,
                arguments: arguments, summary: plan.summary, actions: plan.actions, preview: plan.preview,
                reason: reason, dangers: dangers, suggestedRule: suggestedRule)
            let response = await approver.requestApproval(request)
            if Task.isCancelled {
                record.decision = "Cancelled while waiting for approval"
                await auditEntry(plan, decision: record.decision, outcome: .cancelled, dangers: dangers)
                return finish(.error("Cancelled."), status: .cancelled)
            }
            switch response {
            case .deny(let why):
                record.decision = "Denied by user"
                await auditEntry(plan, decision: record.decision, outcome: .denied, dangers: dangers, detail: why)
                let note = why.map { " Reason: \($0)" } ?? ""
                return finish(
                    .error("The user denied this action.\(note) Do not retry it; ask the user or choose another approach."),
                    status: .denied)
            case .allowOnce:
                record.decision = "Approved once"
                approvalOutcome = .approvedOnce
            case .allowAlways(let rule):
                record.decision = "Approved always (\(rule.displayText))"
                approvalOutcome = .approvedAlways
                change.newRules.append(rule)
            }
            for action in plan.actions {
                if case .network(let url) = action, let host = URL(string: url)?.host?.lowercased() {
                    change.approvedHosts.insert(host)
                }
            }
            if case .shell(let command, _) = plan.actions.first {
                for host in ShellAnalyzer.analyze(command).networkTargets where host != "?" {
                    change.approvedHosts.insert(host)
                }
            }
            for action in plan.actions {
                if case .personalData(let source, _) = action { change.approvedPersonalData.insert(source) }
            }
            await auditEntry(plan, decision: record.decision, outcome: approvalOutcome, dangers: dangers)
        }

        // 4. Execute.
        record.status = .running
        update(record)
        if plan.actions.contains(where: { if case .personalData = $0 { return true } else { return false } }) {
            change.readPersonalData = true
        }
        let outputBuffer = OutputAccumulator()
        let runningRecord = record
        do {
            let result = try await tool.execute(plan, context: context) { chunk in
                let snapshot = outputBuffer.append(chunk)
                var live = runningRecord
                live.output = snapshot
                update(live)
            }
            record.output = outputBuffer.text
            if result.taintsTurn { change.taintsTurn = true }
            let limited = Self.limit(result, maxCharacters: context.settings.maxResultCharacters)
            await auditEntry(plan, decision: record.decision, outcome: result.isError ? .failed : .succeeded)
            return finish(limited, status: result.isError ? .failed : .succeeded)
        } catch is CancellationError {
            await auditEntry(plan, decision: record.decision, outcome: .cancelled)
            return finish(.error("Cancelled."), status: .cancelled)
        } catch {
            await auditEntry(plan, decision: record.decision, outcome: .failed, detail: error.localizedDescription)
            return finish(.error(error.localizedDescription), status: .failed)
        }
    }

    /// Truncates very long results, keeping the head and the tail.
    static func limit(_ result: ToolResult, maxCharacters: Int) -> ToolResult {
        guard result.content.count > maxCharacters, maxCharacters > 200 else { return result }
        var limited = result
        let head = result.content.prefix(maxCharacters * 3 / 4)
        let tail = result.content.suffix(maxCharacters / 4)
        let omitted = result.content.count - head.count - tail.count
        limited.content = "\(head)\n\n[… \(omitted) characters omitted …]\n\n\(tail)"
        return limited
    }
}

/// Thread-safe accumulator for streamed tool output.
final class OutputAccumulator: @unchecked Sendable {
    // Guarded by `lock`.
    private var buffer = ""
    private let lock = NSLock()
    private let maxCharacters = 200_000

    func append(_ chunk: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        buffer += chunk
        if buffer.count > maxCharacters { buffer = String(buffer.suffix(maxCharacters)) }
        return buffer
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }
}
