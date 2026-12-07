import Foundation
import LocalAgentCore

#if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(Tokenizers)
    import MLX
    import MLXLLM
    import MLXLMCommon
    import Tokenizers

    /// Inference with MLX Swift (`mlx-swift-lm`). One generation at a time; others wait their turn.
    ///
    /// Reasoning (`<think>`, Gemma 4 channels, Harmony) and tool calls are parsed by
    /// `mlx-swift-lm` itself and arrive as `.reasoning` and `.toolCall` events.
    public actor MLXEngine: InferenceEngine {
        public private(set) var loadedModel: LoadedModel?
        private var container: ModelContainer?
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        /// - Parameter cacheLimitMB: MLX buffer-cache limit. Lower values free memory sooner after a generation.
        public init(cacheLimitMB: Int? = 1024) {
            if let cacheLimitMB { MLX.Memory.cacheLimit = cacheLimitMB * 1024 * 1024 }
        }

        /// Whether this version of `mlx-swift-lm` can build a model with this `model_type`
        /// (checked before a download, so an unknown architecture isn't downloaded for nothing).
        public static func supports(architecture: String) async -> Bool {
            await LLMTypeRegistry.shared.contains(architecture)
        }

        public func load(
            modelDirectory: URL, id: String, displayName: String,
            progress: @escaping @Sendable (LocalAgentCore.LoadProgress) -> Void
        ) async throws {
            await unload()
            guard ModelDirectoryInfo.looksComplete(modelDirectory) else { throw InferenceError.modelNotFound(modelDirectory.path) }
            let handlers = LoadProgressHandlers(weights: { value in
                progress(LocalAgentCore.LoadProgress(fractionCompleted: value.fractionCompleted))
            })
            let container = try await LLMModelFactory.shared.loadContainer(
                from: modelDirectory, using: TransformersTokenizerLoader(), progress: handlers)
            self.container = container
            loadedModel = LoadedModel(
                id: id, displayName: displayName, directory: modelDirectory,
                contextLength: ModelDirectoryInfo.contextLength(in: modelDirectory))
            progress(LocalAgentCore.LoadProgress(fractionCompleted: 1))
        }

        public func unload() async {
            await acquire()
            container = nil
            loadedModel = nil
            MLX.Memory.clearCache()
            release()
        }

        public func memory() -> EngineMemory {
            EngineMemory(active: MLX.Memory.activeMemory, peak: MLX.Memory.peakMemory, cache: MLX.Memory.cacheMemory)
        }

        public func resetPeakMemory() {
            // The setter ignores the value and resets MLX's peak counter.
            MLX.Memory.peakMemory = 0
        }

        public func countTokens(_ text: String) async throws -> Int {
            guard let container else { throw InferenceError.noModelLoaded }
            return await container.encode(text).count
        }

        // MARK: Serialization

        private func acquire() async {
            if !busy {
                busy = true
                return
            }
            await withCheckedContinuation { continuation in waiters.append(continuation) }
        }

        private func release() {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()  // ownership passes directly to the next waiter
            }
        }

        private func currentContainer() -> ModelContainer? { container }

        // MARK: Generation

        public func generate(
            messages: [ChatMessage], tools: [ToolDefinition], options: GenerationOptions
        ) -> AsyncThrowingStream<GenerationEvent, Error> {
            let chat = messages.map(MLXConversion.message)
            let toolSpecs: [MLXLMCommon.ToolSpec]? = tools.isEmpty ? nil : tools.map { MLXConversion.toolSpec($0) }
            return AsyncThrowingStream { continuation in
                let task = Task {
                    await self.acquire()
                    do {
                        guard let container = await self.currentContainer() else { throw InferenceError.noModelLoaded }
                        var parameters = container.defaultGenerateParameters
                        parameters.maxTokens = options.maxTokens
                        parameters.temperature = Float(options.temperature)
                        parameters.topP = Float(options.topP)
                        parameters.kvBits = options.kvCacheBits
                        parameters.seed = options.seed
                        let input = MLXLMCommon.UserInput(
                            chat: chat, tools: toolSpecs,
                            additionalContext: ["enable_thinking": options.enableThinking])
                        let prepared = try await container.prepare(input: input)
                        try Task.checkCancellation()
                        let stream = try await container.generate(input: prepared, parameters: parameters, tools: toolSpecs)
                        for await generation in stream {
                            if Task.isCancelled { break }
                            switch generation {
                            case .chunk(let text):
                                continuation.yield(.text(text))
                            case .reasoning(let text):
                                continuation.yield(.reasoning(text))
                            case .toolCall(let call):
                                continuation.yield(.toolCall(MLXConversion.toolCall(call)))
                            case .rejectedToolCall(let rejected):
                                let detail = rejected.detail.map { " — \($0)" } ?? ""
                                continuation.yield(
                                    .malformedToolCall("[\(rejected.reason.rawValue)\(detail)] \(rejected.rawTextPreview)"))
                            case .info(let info):
                                continuation.yield(
                                    .stats(
                                        GenerationStats(
                                            promptTokens: info.promptTokenCount, completionTokens: info.generationTokenCount,
                                            promptSeconds: info.promptTime, generationSeconds: info.generateTime,
                                            stopReason: String(describing: info.stopReason))))
                            case .steering:
                                break
                            }
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                    await self.release()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    /// Converts between LocalAgent's types and `mlx-swift-lm`'s.
    enum MLXConversion {
        static func message(_ message: ChatMessage) -> MLXLMCommon.Chat.Message {
            switch message.role {
            case .system:
                return .system(message.content)
            case .user:
                return .user(message.content)
            case .assistant:
                let calls = message.toolCalls.map { call in
                    MLXLMCommon.ToolCall(
                        function: MLXLMCommon.ToolCall.Function(name: call.name, arguments: call.arguments.mapValues(jsonValue)),
                        id: call.id)
                }
                return .assistant(message.content, toolCalls: calls.isEmpty ? nil : calls)
            case .tool:
                return .tool(message.content, id: message.toolCallID, name: message.toolName)
            }
        }

        static func toolSpec(_ tool: ToolDefinition) -> MLXLMCommon.ToolSpec {
            (sendable(tool.functionSpec) as? [String: any Sendable]) ?? [:]
        }

        static func toolCall(_ call: MLXLMCommon.ToolCall) -> AgentToolCall {
            AgentToolCall(
                id: call.id ?? AgentToolCall.makeID(), name: call.function.name,
                arguments: call.function.arguments.mapValues(json))
        }

        static func jsonValue(_ value: JSON) -> MLXLMCommon.JSONValue {
            switch value {
            case .null: return .null
            case .bool(let bool): return .bool(bool)
            case .int(let int): return .int(int)
            case .double(let double): return .double(double)
            case .string(let string): return .string(string)
            case .array(let array): return .array(array.map(jsonValue))
            case .object(let object): return .object(object.mapValues(jsonValue))
            }
        }

        static func json(_ value: MLXLMCommon.JSONValue) -> JSON {
            switch value {
            case .null: return .null
            case .bool(let bool): return .bool(bool)
            case .int(let int): return .int(int)
            case .double(let double): return .double(double)
            case .string(let string): return .string(string)
            case .array(let array): return .array(array.map(json))
            case .object(let object): return .object(object.mapValues(json))
            }
        }

        /// JSON → plain Swift values for Jinja chat templates. Nulls are dropped from objects.
        static func sendable(_ value: JSON) -> any Sendable {
            switch value {
            case .null: return ""
            case .bool(let bool): return bool
            case .int(let int): return int
            case .double(let double): return double
            case .string(let string): return string
            case .array(let array): return array.map(sendable)
            case .object(let object):
                var result: [String: any Sendable] = [:]
                for (key, item) in object where !item.isNull { result[key] = sendable(item) }
                return result
            }
        }
    }

    /// Loads tokenizers with swift-transformers (same bridge as `mlx-swift-lm`'s
    /// `#huggingFaceTokenizerLoader` macro, written out to avoid the macro dependency).
    struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
        func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
            let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
            return TokenizerBridge(upstream)
        }
    }

    struct TokenizerBridge: MLXLMCommon.Tokenizer {
        private let upstream: any Tokenizers.Tokenizer

        init(_ upstream: any Tokenizers.Tokenizer) {
            self.upstream = upstream
        }

        func encode(text: String, addSpecialTokens: Bool) -> [Int] {
            upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
        }

        // swift-transformers uses `decode(tokens:)` instead of `decode(tokenIds:)`.
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
            upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
        }

        func convertTokenToId(_ token: String) -> Int? {
            upstream.convertTokenToId(token)
        }

        func convertIdToToken(_ id: Int) -> String? {
            upstream.convertIdToToken(id)
        }

        var bosToken: String? { upstream.bosToken }
        var eosToken: String? { upstream.eosToken }
        var unknownToken: String? { upstream.unknownToken }

        func applyChatTemplate(
            messages: [[String: any Sendable]],
            tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] {
            do {
                return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
            } catch Tokenizers.TokenizerError.missingChatTemplate {
                throw MLXLMCommon.TokenizerError.missingChatTemplate
            }
        }
    }
#else
    /// Placeholder on platforms without MLX (Linux CI): every call fails.
    public actor MLXEngine: InferenceEngine {
        public private(set) var loadedModel: LoadedModel?

        public init(cacheLimitMB: Int? = 1024) {}

        public static func supports(architecture: String) async -> Bool { false }

        public func load(
            modelDirectory: URL, id: String, displayName: String, progress: @escaping @Sendable (LoadProgress) -> Void
        ) async throws {
            throw InferenceError.unsupportedPlatform
        }

        public func unload() async {}

        public func generate(
            messages: [ChatMessage], tools: [ToolDefinition], options: GenerationOptions
        ) -> AsyncThrowingStream<GenerationEvent, Error> {
            AsyncThrowingStream { $0.finish(throwing: InferenceError.unsupportedPlatform) }
        }

        public func countTokens(_ text: String) async throws -> Int { throw InferenceError.unsupportedPlatform }

        public func memory() -> EngineMemory { .zero }
    }
#endif
