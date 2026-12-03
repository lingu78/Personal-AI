import Foundation

/// Where a handler writes its response. `send` throws once the client has disconnected.
public protocol HTTPResponseSink: Sendable {
    func send(_ data: Data) async throws
}

public struct ServerConfiguration: Sendable, Hashable {
    public var port: Int
    /// Optional bearer token. When set, every /v1 request must send `Authorization: Bearer <key>`.
    public var apiKey: String?
    /// Origins allowed to call the server from a browser. Empty: any request with an Origin header is rejected.
    public var allowedOrigins: Set<String>

    public init(port: Int = 8765, apiKey: String? = nil, allowedOrigins: Set<String> = []) {
        self.port = port
        self.apiKey = apiKey?.isEmpty == true ? nil : apiKey
        self.allowedOrigins = allowedOrigins
    }
}

/// Handles OpenAI-compatible requests: `GET /v1/models` and `POST /v1/chat/completions`
/// (streaming and non-streaming, with tool calls). The server only runs the model; tools are
/// executed by the client, never by this app.
///
/// Security: only loopback Host headers are accepted (DNS-rebinding protection), any request
/// with a non-allowed Origin header is rejected (blocks web pages), and no CORS headers are sent.
public struct OpenAIRequestHandler: Sendable {
    public let engine: any InferenceEngine
    public let configuration: ServerConfiguration
    public let defaultOptions: GenerationOptions

    public init(engine: any InferenceEngine, configuration: ServerConfiguration, defaultOptions: GenerationOptions = GenerationOptions()) {
        self.engine = engine
        self.configuration = configuration
        self.defaultOptions = defaultOptions
    }

    // MARK: - Security checks

    /// Returns an error response if the request must be rejected before routing.
    public func securityCheck(_ request: ParsedHTTPRequest) -> Data? {
        guard let host = request.headers["host"], Self.isLoopbackHost(host, port: configuration.port) else {
            return HTTPResponseBuilder.error(status: 403, message: "Host header must be localhost or 127.0.0.1", type: "forbidden")
        }
        if let origin = request.headers["origin"], !configuration.allowedOrigins.contains(origin) {
            return HTTPResponseBuilder.error(status: 403, message: "Cross-origin requests are not allowed", type: "forbidden")
        }
        if request.method == "OPTIONS" {
            return HTTPResponseBuilder.error(status: 403, message: "CORS preflight is not supported", type: "forbidden")
        }
        if request.path.hasPrefix("/v1/"), let key = configuration.apiKey {
            let header = request.headers["authorization"] ?? ""
            let provided = header.hasPrefix("Bearer ") ? String(header.dropFirst(7)) : ""
            if !Self.constantTimeEquals(provided, key) {
                return HTTPResponseBuilder.error(status: 401, message: "Missing or invalid API key", type: "authentication_error")
            }
        }
        return nil
    }

    static func isLoopbackHost(_ header: String, port: Int) -> Bool {
        let value = header.trimmingCharacters(in: .whitespaces).lowercased()
        let allowed = ["localhost", "127.0.0.1", "[::1]"]
        for host in allowed where value == host || value == "\(host):\(port)" {
            return true
        }
        return false
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8)
        let right = Array(b.utf8)
        var difference = UInt8(left.count == right.count ? 0 : 1)
        for index in 0..<max(left.count, right.count) {
            let x = index < left.count ? left[index] : 0
            let y = index < right.count ? right[index] : 0
            difference |= x ^ y
        }
        return difference == 0
    }

    // MARK: - Routing

    public func handle(_ request: ParsedHTTPRequest, sink: any HTTPResponseSink) async {
        if let rejection = securityCheck(request) {
            try? await sink.send(rejection)
            return
        }
        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/health"):
            try? await sink.send(HTTPResponseBuilder.json(["status": "ok"]))
        case ("GET", "/v1/models"):
            try? await sink.send(HTTPResponseBuilder.json(await modelsList()))
        case ("POST", "/v1/chat/completions"):
            await chatCompletions(request, sink: sink)
        case (_, "/v1/models"), (_, "/v1/chat/completions"):
            try? await sink.send(HTTPResponseBuilder.error(status: 405, message: "Method not allowed"))
        default:
            try? await sink.send(HTTPResponseBuilder.error(status: 404, message: "Unknown endpoint \(request.path)"))
        }
    }

    func modelsList() async -> JSON {
        guard let model = await engine.loadedModel else { return ["object": "list", "data": []] }
        return [
            "object": "list",
            "data": [["id": .string(model.id), "object": "model", "created": 0, "owned_by": "local"]],
        ]
    }

    // MARK: - Chat completions

    struct CompletionRequest {
        var messages: [ChatMessage]
        var tools: [ToolDefinition]
        var stream: Bool
        var includeUsage: Bool
        var options: GenerationOptions
    }

    func parseCompletionRequest(_ body: Data) throws -> CompletionRequest {
        guard let json = JSON.parse(data: body), json.objectValue != nil else {
            throw ToolError.invalidArguments("body must be a JSON object")
        }
        guard let rawMessages = json["messages"]?.arrayValue, !rawMessages.isEmpty else {
            throw ToolError.invalidArguments("`messages` must be a non-empty array")
        }
        var messages: [ChatMessage] = []
        for raw in rawMessages {
            guard let roleName = raw["role"]?.stringValue else { throw ToolError.invalidArguments("every message needs a role") }
            let role: ChatMessage.Role
            switch roleName {
            case "system", "developer": role = .system
            case "user": role = .user
            case "assistant": role = .assistant
            case "tool": role = .tool
            default: throw ToolError.invalidArguments("unknown role `\(roleName)`")
            }
            var message = ChatMessage(role: role, content: Self.textContent(raw["content"]))
            if role == .assistant {
                message.toolCalls = (raw["tool_calls"]?.arrayValue ?? []).compactMap { call in
                    guard let name = call["function"]?["name"]?.stringValue else { return nil }
                    let argumentsText = call["function"]?["arguments"]?.stringValue ?? "{}"
                    let arguments = JSON.parse(argumentsText)?.objectValue ?? call["function"]?["arguments"]?.objectValue ?? [:]
                    return AgentToolCall(id: call["id"]?.stringValue ?? AgentToolCall.makeID(), name: name, arguments: arguments)
                }
                if let reasoning = raw["reasoning_content"]?.stringValue { message.reasoning = reasoning }
            }
            if role == .tool {
                message.toolCallID = raw["tool_call_id"]?.stringValue
                message.toolName = raw["name"]?.stringValue
            }
            messages.append(message)
        }
        var tools: [ToolDefinition] = []
        let toolChoice = json["tool_choice"]?.stringValue
        if toolChoice != "none" {
            for raw in json["tools"]?.arrayValue ?? [] {
                guard raw["type"]?.stringValue ?? "function" == "function", let function = raw["function"],
                    let name = function["name"]?.stringValue
                else { continue }
                tools.append(
                    ToolDefinition(
                        name: name, description: function["description"]?.stringValue ?? "",
                        parameters: function["parameters"] ?? Schema.object([:])))
            }
        }
        var options = defaultOptions
        if let maxTokens = json["max_completion_tokens"]?.intValue ?? json["max_tokens"]?.intValue {
            options.maxTokens = max(1, min(maxTokens, 32_768))
        }
        if let temperature = json["temperature"]?.doubleValue { options.temperature = max(0, min(temperature, 2)) }
        if let topP = json["top_p"]?.doubleValue { options.topP = max(0.01, min(topP, 1)) }
        if let seed = json["seed"]?.intValue { options.seed = UInt64(truncatingIfNeeded: seed) }
        if let effort = json["reasoning_effort"]?.stringValue { options.enableThinking = effort != "none" && effort != "minimal" }
        return CompletionRequest(
            messages: messages, tools: tools, stream: json["stream"]?.boolValue ?? false,
            includeUsage: json["stream_options"]?["include_usage"]?.boolValue ?? false, options: options)
    }

    /// Accepts a string or an array of `{type: "text", text: …}` parts.
    static func textContent(_ value: JSON?) -> String {
        guard let value else { return "" }
        if let text = value.stringValue { return text }
        if let parts = value.arrayValue {
            return parts.compactMap { part in
                part["type"]?.stringValue == "text" ? part["text"]?.stringValue : nil
            }.joined(separator: "\n")
        }
        return ""
    }

    func chatCompletions(_ request: ParsedHTTPRequest, sink: any HTTPResponseSink) async {
        let parsed: CompletionRequest
        do {
            parsed = try parseCompletionRequest(request.body)
        } catch {
            try? await sink.send(HTTPResponseBuilder.error(status: 400, message: error.localizedDescription))
            return
        }
        guard let model = await engine.loadedModel else {
            try? await sink.send(HTTPResponseBuilder.error(status: 503, message: "No model is loaded in LocalAgent", type: "server_error"))
            return
        }
        let id = "chatcmpl-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased()
        let created = Int(Date().timeIntervalSince1970)
        if parsed.stream {
            await streamCompletion(parsed, id: id, created: created, model: model.id, sink: sink)
        } else {
            await fullCompletion(parsed, id: id, created: created, model: model.id, sink: sink)
        }
    }

    static func finishReason(stats: GenerationStats?, toolCalls: Bool) -> String {
        if toolCalls { return "tool_calls" }
        if let reason = stats?.stopReason.lowercased(), reason.contains("length") || reason.contains("max") { return "length" }
        return "stop"
    }

    static func toolCallJSON(_ call: AgentToolCall, index: Int?) -> JSON {
        var object: [String: JSON] = [
            "id": .string(call.id), "type": "function",
            "function": ["name": .string(call.name), "arguments": .string(call.argumentsJSON)],
        ]
        if let index { object["index"] = .int(index) }
        return .object(object)
    }

    static func usage(_ stats: GenerationStats?) -> JSON {
        let prompt = stats?.promptTokens ?? 0
        let completion = stats?.completionTokens ?? 0
        return ["prompt_tokens": .int(prompt), "completion_tokens": .int(completion), "total_tokens": .int(prompt + completion)]
    }

    func fullCompletion(_ request: CompletionRequest, id: String, created: Int, model: String, sink: any HTTPResponseSink) async {
        do {
            let result = try await engine.complete(messages: request.messages, tools: request.tools, options: request.options)
            var message: [String: JSON] = [
                "role": "assistant",
                "content": result.text.isEmpty && !result.toolCalls.isEmpty ? .null : .string(result.text),
            ]
            if !result.reasoning.isEmpty { message["reasoning_content"] = .string(result.reasoning) }
            if !result.toolCalls.isEmpty { message["tool_calls"] = .array(result.toolCalls.map { Self.toolCallJSON($0, index: nil) }) }
            let finish = Self.finishReason(stats: result.stats, toolCalls: !result.toolCalls.isEmpty)
            let choice: JSON = .object(["index": .int(0), "message": .object(message), "finish_reason": .string(finish)])
            let fields: [String: JSON] = [
                "id": .string(id), "object": .string("chat.completion"), "created": .int(created), "model": .string(model),
                "choices": .array([choice]), "usage": Self.usage(result.stats),
            ]
            let body = JSON.object(fields)
            try? await sink.send(HTTPResponseBuilder.json(body))
        } catch {
            try? await sink.send(HTTPResponseBuilder.error(status: 500, message: error.localizedDescription, type: "server_error"))
        }
    }

    func streamCompletion(_ request: CompletionRequest, id: String, created: Int, model: String, sink: any HTTPResponseSink) async {
        func chunk(_ delta: JSON, finish: String? = nil) -> Data {
            let finishValue: JSON = finish.map { JSON.string($0) } ?? JSON.null
            let choice: JSON = .object(["index": .int(0), "delta": delta, "finish_reason": finishValue])
            let body: [String: JSON] = [
                "id": .string(id), "object": .string("chat.completion.chunk"), "created": .int(created),
                "model": .string(model), "choices": .array([choice]),
            ]
            return HTTPResponseBuilder.event(.object(body))
        }
        do {
            try await sink.send(HTTPResponseBuilder.eventStreamHead())
            try await sink.send(chunk(["role": "assistant", "content": ""]))
            var toolIndex = 0
            var stats: GenerationStats?
            let stream = await engine.generate(messages: request.messages, tools: request.tools, options: request.options)
            for try await event in stream {
                switch event {
                case .text(let text):
                    try await sink.send(chunk(["content": .string(text)]))
                case .reasoning(let text):
                    try await sink.send(chunk(["reasoning_content": .string(text)]))
                case .toolCall(let call):
                    try await sink.send(chunk(["tool_calls": [Self.toolCallJSON(call, index: toolIndex)]]))
                    toolIndex += 1
                case .malformedToolCall(let raw):
                    try await sink.send(chunk(["content": .string(raw)]))
                case .stats(let value):
                    stats = value
                }
            }
            try await sink.send(chunk([:], finish: Self.finishReason(stats: stats, toolCalls: toolIndex > 0)))
            if request.includeUsage {
                let usage: [String: JSON] = [
                    "id": .string(id), "object": .string("chat.completion.chunk"), "created": .int(created),
                    "model": .string(model), "choices": .array([]), "usage": Self.usage(stats),
                ]
                try await sink.send(HTTPResponseBuilder.event(.object(usage)))
            }
            try await sink.send(HTTPResponseBuilder.doneEvent)
        } catch {
            // Client disconnected (send threw) or generation failed: leaving the loop drops the
            // engine stream, which cancels generation.
            try? await sink.send(HTTPResponseBuilder.event(["error": ["message": .string(error.localizedDescription)]]))
        }
    }
}
