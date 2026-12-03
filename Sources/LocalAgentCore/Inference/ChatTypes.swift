import Foundation

/// A tool call requested by the model.
public struct AgentToolCall: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var arguments: [String: JSON]

    public init(id: String = AgentToolCall.makeID(), name: String, arguments: [String: JSON]) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public static func makeID() -> String {
        "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    }

    public var argumentsJSON: String { JSON.object(arguments).compactString }
}

/// One message in a conversation, independent of any inference backend.
public struct ChatMessage: Sendable, Hashable, Codable, Identifiable {
    public enum Role: String, Sendable, Codable, CaseIterable {
        case system, user, assistant, tool
    }

    public var id: UUID
    public var role: Role
    /// Visible text. For tool messages: the (possibly wrapped) tool result.
    public var content: String
    /// Reasoning text streamed separately by thinking models (not replayed to the model).
    public var reasoning: String?
    /// Tool calls made by an assistant message.
    public var toolCalls: [AgentToolCall]
    /// For tool messages: the id of the call this message answers.
    public var toolCallID: String?
    /// For tool messages: the tool name.
    public var toolName: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        reasoning: String? = nil,
        toolCalls: [AgentToolCall] = [],
        toolCallID: String? = nil,
        toolName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.createdAt = createdAt
    }

    public static func system(_ text: String) -> ChatMessage { ChatMessage(role: .system, content: text) }
    public static func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, content: text) }
    public static func assistant(_ text: String, toolCalls: [AgentToolCall] = []) -> ChatMessage {
        ChatMessage(role: .assistant, content: text, toolCalls: toolCalls)
    }
    public static func tool(_ text: String, callID: String, name: String) -> ChatMessage {
        ChatMessage(role: .tool, content: text, toolCallID: callID, toolName: name)
    }
}

/// A tool made available to the model, described with JSON Schema.
public struct ToolDefinition: Sendable, Hashable, Codable {
    public var name: String
    public var description: String
    /// JSON Schema object (`{"type":"object","properties":{...},"required":[...]}`).
    public var parameters: JSON

    public init(name: String, description: String, parameters: JSON) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }

    /// OpenAI/Hugging Face chat-template shape:
    /// `{"type":"function","function":{"name":..,"description":..,"parameters":..}}`.
    public var functionSpec: JSON {
        .object([
            "type": "function",
            "function": .object([
                "name": .string(name),
                "description": .string(description),
                "parameters": parameters,
            ]),
        ])
    }
}

/// Sampling and length options for one generation.
public struct GenerationOptions: Sendable, Hashable, Codable {
    public var maxTokens: Int
    public var temperature: Double
    public var topP: Double
    /// Ask thinking-capable models to reason before answering (passed as `enable_thinking`).
    public var enableThinking: Bool
    /// Quantize the KV cache to this many bits (nil = full precision).
    public var kvCacheBits: Int?
    public var seed: UInt64?

    public init(
        maxTokens: Int = 4096,
        temperature: Double = 0.6,
        topP: Double = 0.95,
        enableThinking: Bool = true,
        kvCacheBits: Int? = nil,
        seed: UInt64? = nil
    ) {
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.enableThinking = enableThinking
        self.kvCacheBits = kvCacheBits
        self.seed = seed
    }
}

/// Performance and token statistics for one generation.
public struct GenerationStats: Sendable, Hashable, Codable {
    public var promptTokens: Int
    public var completionTokens: Int
    public var promptSeconds: Double
    public var generationSeconds: Double
    public var stopReason: String

    public init(
        promptTokens: Int, completionTokens: Int, promptSeconds: Double, generationSeconds: Double,
        stopReason: String
    ) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.promptSeconds = promptSeconds
        self.generationSeconds = generationSeconds
        self.stopReason = stopReason
    }

    public var tokensPerSecond: Double {
        generationSeconds > 0 ? Double(completionTokens) / generationSeconds : 0
    }

    public var promptTokensPerSecond: Double {
        promptSeconds > 0 ? Double(promptTokens) / promptSeconds : 0
    }
}

/// Streaming events produced by an `InferenceEngine`.
public enum GenerationEvent: Sendable, Hashable {
    case text(String)
    case reasoning(String)
    case toolCall(AgentToolCall)
    /// Tool-call-shaped output that could not be parsed. The text is kept for diagnostics.
    case malformedToolCall(String)
    case stats(GenerationStats)
}

/// Memory figures reported by an engine, in bytes.
public struct EngineMemory: Sendable, Hashable, Codable {
    public var active: Int
    public var peak: Int
    public var cache: Int

    public init(active: Int, peak: Int, cache: Int) {
        self.active = active
        self.peak = peak
        self.cache = cache
    }

    public static let zero = EngineMemory(active: 0, peak: 0, cache: 0)
}
