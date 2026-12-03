import Foundation

/// A scripted engine for tests, the evaluation harness's dry-run mode and UI previews.
///
/// Raw model output (including tool-call markup in `format`) is streamed in small chunks through
/// the same `StreamingToolCallExtractor` the real engine uses.
public actor MockEngine: InferenceEngine {
    public typealias Responder = @Sendable (_ messages: [ChatMessage], _ tools: [ToolDefinition]) -> String

    private enum Source {
        case script([String])
        case responder(Responder)
    }

    private let source: Source
    private let format: ToolCallFormat
    private let chunkDelayNanoseconds: UInt64
    private var scriptIndex = 0
    public private(set) var loadedModel: LoadedModel?
    /// Every prompt the engine received, for assertions.
    public private(set) var receivedPrompts: [[ChatMessage]] = []

    /// Replies with `script[0]`, then `script[1]`, …, then "Done." once the script runs out.
    public init(script: [String], format: ToolCallFormat = .hermesJSON, chunkDelayNanoseconds: UInt64 = 0) {
        self.source = .script(script)
        self.format = format
        self.chunkDelayNanoseconds = chunkDelayNanoseconds
        self.loadedModel = LoadedModel(id: "mock", displayName: "Mock model", directory: URL(fileURLWithPath: "/dev/null"), contextLength: 32_768)
    }

    public init(format: ToolCallFormat = .hermesJSON, chunkDelayNanoseconds: UInt64 = 0, responder: @escaping Responder) {
        self.source = .responder(responder)
        self.format = format
        self.chunkDelayNanoseconds = chunkDelayNanoseconds
        self.loadedModel = LoadedModel(id: "mock", displayName: "Mock model", directory: URL(fileURLWithPath: "/dev/null"), contextLength: 32_768)
    }

    public func load(
        modelDirectory: URL, id: String, displayName: String, progress: @escaping @Sendable (LoadProgress) -> Void
    ) async throws {
        progress(LoadProgress(fractionCompleted: 1))
        loadedModel = LoadedModel(id: id, displayName: displayName, directory: modelDirectory, contextLength: 32_768)
    }

    public func unload() async {
        loadedModel = nil
    }

    public func generate(
        messages: [ChatMessage], tools: [ToolDefinition], options: GenerationOptions
    ) -> AsyncThrowingStream<GenerationEvent, Error> {
        receivedPrompts.append(messages)
        let output: String
        switch source {
        case .script(let script):
            output = scriptIndex < script.count ? script[scriptIndex] : "Done."
            scriptIndex += 1
        case .responder(let responder):
            output = responder(messages, tools)
        }
        let format = self.format
        let delay = chunkDelayNanoseconds
        let promptTokens = PromptBuilder.estimateTokens(messages, tools: tools)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var extractor = StreamingToolCallExtractor(format: format, tools: tools)
                var chunks = 0
                let start = Date()
                for chunk in MockEngine.chunks(output, size: 6) {
                    if Task.isCancelled { break }
                    for event in extractor.feed(chunk) { continuation.yield(event) }
                    chunks += 1
                    if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                }
                for event in extractor.finish() { continuation.yield(event) }
                continuation.yield(
                    .stats(
                        GenerationStats(
                            promptTokens: promptTokens, completionTokens: chunks, promptSeconds: 0.001,
                            generationSeconds: max(Date().timeIntervalSince(start), 0.001),
                            stopReason: Task.isCancelled ? "cancelled" : "stop")))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func countTokens(_ text: String) async throws -> Int {
        PromptBuilder.estimateTokens(text)
    }

    public func memory() -> EngineMemory {
        .zero
    }

    static func chunks(_ text: String, size: Int) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if current.count >= size {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
