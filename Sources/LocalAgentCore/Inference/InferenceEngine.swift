import Foundation

/// Information about the model currently loaded in an engine.
public struct LoadedModel: Sendable, Hashable, Codable {
    public var id: String
    public var displayName: String
    public var directory: URL
    public var contextLength: Int

    public init(id: String, displayName: String, directory: URL, contextLength: Int) {
        self.id = id
        self.displayName = displayName
        self.directory = directory
        self.contextLength = contextLength
    }
}

/// Progress while loading weights into memory.
public struct LoadProgress: Sendable, Hashable {
    public var fractionCompleted: Double
    public init(fractionCompleted: Double) { self.fractionCompleted = fractionCompleted }
}

public enum InferenceError: Error, LocalizedError, Sendable, Equatable {
    case noModelLoaded
    case loadFailed(String)
    case generationFailed(String)
    case contextOverflow(promptTokens: Int, contextLength: Int)
    case modelNotFound(String)
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .noModelLoaded: return "No model is loaded."
        case .loadFailed(let message): return "Could not load the model: \(message)"
        case .generationFailed(let message): return "Generation failed: \(message)"
        case .contextOverflow(let prompt, let context):
            return "The conversation (\(prompt) tokens) exceeds the model's context (\(context) tokens)."
        case .modelNotFound(let path): return "No complete MLX model was found at \(path)."
        case .unsupportedPlatform: return "MLX inference needs a Mac with Apple Silicon."
        }
    }
}

/// The boundary between the app/agent and an inference backend (MLX today, llama.cpp later).
///
/// Implementations must:
/// - serialize generations (one at a time) and never block the main thread,
/// - stop generating promptly when the consumer of `generate` cancels or stops iterating,
/// - release model memory in `unload()`.
public protocol InferenceEngine: Actor {
    var loadedModel: LoadedModel? { get }

    func load(
        modelDirectory: URL, id: String, displayName: String,
        progress: @escaping @Sendable (LoadProgress) -> Void
    ) async throws

    func unload() async

    /// Streams the model's answer to `messages`. Tool calls arrive as parsed `.toolCall` events.
    func generate(
        messages: [ChatMessage], tools: [ToolDefinition], options: GenerationOptions
    ) -> AsyncThrowingStream<GenerationEvent, Error>

    /// Number of tokens in `text` according to the loaded model's tokenizer.
    func countTokens(_ text: String) async throws -> Int

    func memory() -> EngineMemory

    /// Starts a new peak-memory measurement (used by the evaluation harness).
    func resetPeakMemory()
}

extension InferenceEngine {
    public func resetPeakMemory() {}
}

extension InferenceEngine {
    /// Runs a generation to completion and collects the result (used by the server and tests).
    public func complete(
        messages: [ChatMessage], tools: [ToolDefinition], options: GenerationOptions
    ) async throws -> (text: String, reasoning: String, toolCalls: [AgentToolCall], stats: GenerationStats?) {
        var text = ""
        var reasoning = ""
        var calls: [AgentToolCall] = []
        var stats: GenerationStats?
        for try await event in generate(messages: messages, tools: tools, options: options) {
            switch event {
            case .text(let chunk): text += chunk
            case .reasoning(let chunk): reasoning += chunk
            case .toolCall(let call): calls.append(call)
            case .malformedToolCall(let raw): text += raw
            case .stats(let value): stats = value
            }
        }
        return (text, reasoning, calls, stats)
    }
}

/// Reads `max_position_embeddings` (or equivalent) from a model directory's `config.json`.
public enum ModelDirectoryInfo {
    public static func contextLength(in directory: URL, fallback: Int = 32_768) -> Int {
        let url = directory.appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: url), let json = JSON.parse(data: data) else {
            return fallback
        }
        let keys = ["max_position_embeddings", "max_sequence_length", "seq_length", "n_ctx"]
        for container in [json, json["text_config"] ?? .null, json["llm_config"] ?? .null] {
            for key in keys {
                if let value = container[key]?.intValue, value > 0 { return value }
            }
        }
        return fallback
    }

    /// The `model_type` in a `config.json`: the architecture the engine needs to know.
    public static func architecture(fromConfig data: Data) -> String? {
        guard let json = JSON.parse(data: data), let type = json["model_type"]?.stringValue, !type.isEmpty else {
            return nil
        }
        return type
    }

    public static func architecture(in directory: URL) -> String? {
        (try? Data(contentsOf: directory.appendingPathComponent("config.json"))).flatMap(architecture(fromConfig:))
    }

    /// True when the directory contains a config and at least one weights file.
    public static func looksComplete(_ directory: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.appendingPathComponent("config.json").path) else {
            return false
        }
        let files = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.contains { $0.hasSuffix(".safetensors") }
            && !files.contains { $0.hasSuffix(".partial") }
    }
}
