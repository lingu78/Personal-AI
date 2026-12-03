import Foundation

/// Text formats that model families use to emit tool calls.
///
/// The MLX engine relies on `mlx-swift-lm`'s own token-level parsers. These text parsers exist for
/// backends that only return text (a future llama.cpp engine, the mock engine), for recovering
/// tool calls that a backend left in the text, and for regression tests on recorded outputs.
public enum ToolCallFormat: String, Sendable, Codable, CaseIterable {
    /// `<tool_call>{"name": "f", "arguments": {...}}</tool_call>` (Hermes, Qwen 2.5/3).
    case hermesJSON = "hermes_json"
    /// `<tool_call><function=f><parameter=k>v</parameter></function></tool_call>` (Qwen3-Coder, 3.5, 3.6, 3.8).
    case qwenXML = "qwen_xml"
    /// `<|tool_call>call:f{k:<|"|>v<|"|>}<tool_call|>` (Gemma 4).
    case gemma4
    /// `[TOOL_CALLS]f[ARGS]{...}` or `[TOOL_CALLS][{"name":..,"arguments":..}]` (Mistral).
    case mistral
    /// `<|python_tag|>{"name": "f", "parameters": {...}}` (Llama 3.x).
    case llama3
    /// `<|channel|>commentary to=functions.f<|message|>{...}<|call|>` (gpt-oss Harmony).
    case harmony

    /// Best guess from a Hugging Face `model_type` value.
    public static func forModelType(_ modelType: String) -> ToolCallFormat {
        let type = modelType.lowercased()
        if type.hasPrefix("gemma4") || type.hasPrefix("gemma_4") { return .gemma4 }
        if type.hasPrefix("gpt_oss") { return .harmony }
        if type.hasPrefix("mistral") || type.hasPrefix("ministral") { return .mistral }
        if type == "llama" { return .llama3 }
        if type.hasPrefix("qwen3_5") || type.hasPrefix("qwen3_6") || type.hasPrefix("qwen3_8")
            || type.hasPrefix("qwen3_next") || type.hasPrefix("qwen4")
        {
            return .qwenXML
        }
        return .hermesJSON
    }

    /// Markers that open and (optionally) close a tool call in this format.
    var markers: (start: String, end: String?) {
        switch self {
        case .hermesJSON, .qwenXML: return ("<tool_call>", "</tool_call>")
        case .gemma4: return ("<|tool_call>", "<tool_call|>")
        case .mistral: return ("[TOOL_CALLS]", nil)
        case .llama3: return ("<|python_tag|>", nil)
        case .harmony: return ("<|channel|>", nil)
        }
    }
}

/// Result of parsing a complete model output.
public struct ParsedModelOutput: Sendable, Hashable {
    public var text: String
    public var reasoning: String
    public var toolCalls: [AgentToolCall]
    /// Tool-call payloads that matched a format's markers but could not be parsed.
    public var malformed: [String]

    public init(text: String = "", reasoning: String = "", toolCalls: [AgentToolCall] = [], malformed: [String] = []) {
        self.text = text
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.malformed = malformed
    }
}

public enum ToolCallParser {
    /// Parses a complete output in the given format. Tool schemas (optional) are used to coerce
    /// argument types for formats that transmit everything as text (Qwen XML).
    public static func parse(
        _ output: String, format: ToolCallFormat, tools: [ToolDefinition] = []
    ) -> ParsedModelOutput {
        let (withoutThinking, reasoning) = extractThinking(output)
        var result: ParsedModelOutput
        switch format {
        case .hermesJSON, .qwenXML:
            result = parseTagged(withoutThinking, start: "<tool_call>", end: "</tool_call>") { payload in
                parseHermesOrXMLPayload(payload, tools: tools)
            }
        case .gemma4:
            result = parseTagged(withoutThinking, start: "<|tool_call>", end: "<tool_call|>") { payload in
                parseGemma4Payload(payload).map { [$0] }
            }
        case .mistral:
            result = parseMistral(withoutThinking)
        case .llama3:
            result = parseLlama3(withoutThinking)
        case .harmony:
            result = parseHarmony(output)
            return result
        }
        result.reasoning = reasoning + result.reasoning
        return result
    }

    /// Tries every format and returns the first that yields tool calls; otherwise plain text.
    public static func parseAnyFormat(_ output: String, tools: [ToolDefinition] = []) -> ParsedModelOutput {
        for format in ToolCallFormat.allCases {
            let parsed = parse(output, format: format, tools: tools)
            if !parsed.toolCalls.isEmpty { return parsed }
        }
        let (text, reasoning) = extractThinking(output)
        return ParsedModelOutput(text: text, reasoning: reasoning)
    }

    // MARK: - Thinking

    /// Splits `<think>...</think>` blocks from the visible text.
    static func extractThinking(_ text: String) -> (text: String, reasoning: String) {
        var visible = ""
        var reasoning = ""
        var rest = Substring(text)
        // Some templates prefill "<think>" so the output starts inside the block.
        if !rest.contains("<think>"), let close = rest.range(of: "</think>") {
            reasoning += rest[rest.startIndex..<close.lowerBound]
            rest = rest[close.upperBound...]
        }
        while let open = rest.range(of: "<think>") {
            visible += rest[rest.startIndex..<open.lowerBound]
            let after = rest[open.upperBound...]
            if let close = after.range(of: "</think>") {
                reasoning += after[after.startIndex..<close.lowerBound]
                rest = after[close.upperBound...]
            } else {
                reasoning += after
                rest = ""
            }
        }
        visible += rest
        return (
            visible.trimmingCharacters(in: .whitespacesAndNewlines),
            reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    // MARK: - Tagged formats

    private static func parseTagged(
        _ text: String, start: String, end: String, payload parsePayload: (String) -> [AgentToolCall]?
    ) -> ParsedModelOutput {
        var result = ParsedModelOutput()
        var visible = ""
        var rest = Substring(text)
        while let open = rest.range(of: start) {
            visible += rest[rest.startIndex..<open.lowerBound]
            let after = rest[open.upperBound...]
            let payload: Substring
            if let close = after.range(of: end) {
                payload = after[after.startIndex..<close.lowerBound]
                rest = after[close.upperBound...]
            } else {
                payload = after  // unterminated at end of output: still try to parse
                rest = ""
            }
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if let calls = parsePayload(trimmed), !calls.isEmpty {
                result.toolCalls.append(contentsOf: calls)
            } else {
                result.malformed.append(trimmed)
            }
        }
        visible += rest
        result.text = visible.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    /// Hermes JSON payload, or Qwen XML `<function=...>` payload (Qwen 3.5+ may emit either).
    static func parseHermesOrXMLPayload(_ payload: String, tools: [ToolDefinition]) -> [AgentToolCall]? {
        if payload.hasPrefix("<function=") {
            return parseQwenXMLFunctions(payload, tools: tools)
        }
        // One or more JSON objects (some models put several calls in one block, one per line).
        var calls: [AgentToolCall] = []
        for object in JSONObjectScanner.objects(in: payload) {
            guard let call = callFromNameArgumentsObject(object) else { return nil }
            calls.append(call)
        }
        return calls.isEmpty ? nil : calls
    }

    /// `{"name": "...", "arguments": {...}}`; accepts `parameters` and string-encoded arguments.
    static func callFromNameArgumentsObject(_ json: JSON) -> AgentToolCall? {
        guard let name = json["name"]?.stringValue ?? json["function"]?["name"]?.stringValue,
            !name.isEmpty
        else { return nil }
        let rawArgs = json["arguments"] ?? json["parameters"] ?? json["function"]?["arguments"] ?? .object([:])
        let args: [String: JSON]
        switch rawArgs {
        case .object(let object): args = object
        case .string(let string):
            guard let decoded = JSON.parse(string)?.objectValue else { return nil }
            args = decoded
        case .null: args = [:]
        default: return nil
        }
        let id = json["id"]?.stringValue ?? AgentToolCall.makeID()
        return AgentToolCall(id: id, name: name, arguments: args)
    }

    static func parseQwenXMLFunctions(_ payload: String, tools: [ToolDefinition]) -> [AgentToolCall]? {
        var calls: [AgentToolCall] = []
        var rest = Substring(payload)
        while let open = rest.range(of: "<function=") {
            let afterOpen = rest[open.upperBound...]
            guard let nameEnd = afterOpen.firstIndex(of: ">") else { return nil }
            let name = afterOpen[afterOpen.startIndex..<nameEnd].trimmingCharacters(in: .whitespaces)
            var body = afterOpen[afterOpen.index(after: nameEnd)...]
            if let close = body.range(of: "</function>") {
                rest = body[close.upperBound...]
                body = body[body.startIndex..<close.lowerBound]
            } else {
                rest = ""
            }
            let schema = tools.first { $0.name == name }?.parameters
            var args: [String: JSON] = [:]
            var params = body
            while let pOpen = params.range(of: "<parameter=") {
                let afterP = params[pOpen.upperBound...]
                guard let keyEnd = afterP.firstIndex(of: ">") else { break }
                let key = afterP[afterP.startIndex..<keyEnd].trimmingCharacters(in: .whitespaces)
                let valueStart = afterP.index(after: keyEnd)
                let valueRegion = afterP[valueStart...]
                let value: Substring
                if let pClose = valueRegion.range(of: "</parameter>") {
                    value = valueRegion[valueRegion.startIndex..<pClose.lowerBound]
                    params = valueRegion[pClose.upperBound...]
                } else {
                    value = valueRegion
                    params = ""
                }
                args[key] = coerceXMLValue(String(value), key: key, schema: schema)
            }
            guard !name.isEmpty else { return nil }
            calls.append(AgentToolCall(name: name, arguments: args))
        }
        return calls.isEmpty ? nil : calls
    }

    /// Qwen XML values are raw text; use the schema type when known.
    static func coerceXMLValue(_ raw: String, key: String, schema: JSON?) -> JSON {
        // Qwen templates wrap values in newlines: "<parameter=k>\nvalue\n</parameter>".
        var value = raw
        if value.hasPrefix("\n") { value.removeFirst() }
        if value.hasSuffix("\n") { value.removeLast() }
        let type = schema?["properties"]?[key]?["type"]?.stringValue
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "integer":
            if let int = Int(trimmed) { return .int(int) }
        case "number":
            if let double = Double(trimmed) { return .double(double) }
        case "boolean":
            if let bool = JSON.string(trimmed).boolValue { return .bool(bool) }
        case "object", "array":
            if let json = JSON.parse(trimmed) { return json }
        case "string":
            return .string(value)
        default:
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("["), let json = JSON.parse(trimmed) {
                return json
            }
        }
        return .string(value)
    }

    // MARK: - Gemma 4

    /// `call:name{key:<|"|>value<|"|>,n:1,o:{a:true},l:[1,2]}`
    static func parseGemma4Payload(_ payload: String) -> AgentToolCall? {
        var text = Substring(payload.trimmingCharacters(in: .whitespacesAndNewlines))
        guard text.hasPrefix("call:") else { return nil }
        text = text.dropFirst("call:".count)
        guard let brace = text.firstIndex(of: "{") else { return nil }
        let name = text[text.startIndex..<brace].trimmingCharacters(in: .whitespaces)
        var parser = Gemma4ValueParser(Array(text[brace...]))
        guard !name.isEmpty, let value = parser.parseValue(), case .object(let args) = value else {
            return nil
        }
        return AgentToolCall(name: name, arguments: args)
    }

    // MARK: - Mistral

    static func parseMistral(_ text: String) -> ParsedModelOutput {
        var result = ParsedModelOutput()
        guard let first = text.range(of: "[TOOL_CALLS]") else {
            result.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return result
        }
        result.text = String(text[text.startIndex..<first.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = text[first.upperBound...].components(separatedBy: "[TOOL_CALLS]")
        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
                // Legacy: a JSON array (or object) of {"name", "arguments"}.
                var parsedAny = false
                for object in JSONObjectScanner.objects(in: trimmed) {
                    if case .array(let items) = object {
                        for item in items {
                            if let call = callFromNameArgumentsObject(item) { result.toolCalls.append(call); parsedAny = true }
                        }
                    } else if let call = callFromNameArgumentsObject(object) {
                        result.toolCalls.append(call)
                        parsedAny = true
                    }
                }
                if !parsedAny { result.malformed.append(trimmed) }
                continue
            }
            // v11+: name[ARGS]{json}, also tolerate name{json}.
            let name: String
            let argsText: Substring
            if let argsMarker = trimmed.range(of: "[ARGS]") {
                name = trimmed[trimmed.startIndex..<argsMarker.lowerBound].trimmingCharacters(in: .whitespaces)
                argsText = trimmed[argsMarker.upperBound...]
            } else if let brace = trimmed.firstIndex(of: "{") {
                name = trimmed[trimmed.startIndex..<brace].trimmingCharacters(in: .whitespaces)
                argsText = trimmed[brace...]
            } else {
                result.malformed.append(trimmed)
                continue
            }
            if !name.isEmpty, let args = JSONObjectScanner.objects(in: String(argsText)).first?.objectValue {
                result.toolCalls.append(AgentToolCall(name: name, arguments: args))
            } else {
                result.malformed.append(trimmed)
            }
        }
        return result
    }

    // MARK: - Llama 3

    static func parseLlama3(_ text: String) -> ParsedModelOutput {
        var result = ParsedModelOutput()
        var body = text
        if let tag = text.range(of: "<|python_tag|>") {
            result.text = String(text[text.startIndex..<tag.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            body = String(text[tag.upperBound...])
        } else {
            // Bare JSON tool calls are only recognized when the whole output is JSON.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") else {
                result.text = trimmed
                return result
            }
            body = trimmed
        }
        for object in JSONObjectScanner.objects(in: body) {
            if let call = callFromNameArgumentsObject(object) {
                result.toolCalls.append(call)
            } else {
                result.malformed.append(object.compactString)
            }
        }
        if result.toolCalls.isEmpty && result.text.isEmpty {
            result.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    // MARK: - Harmony (gpt-oss)

    static func parseHarmony(_ text: String) -> ParsedModelOutput {
        var result = ParsedModelOutput()
        let frames = text.components(separatedBy: "<|channel|>").dropFirst()
        if frames.isEmpty {
            result.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return result
        }
        for frame in frames {
            guard let messageMarker = frame.range(of: "<|message|>") else { continue }
            let header = frame[frame.startIndex..<messageMarker.lowerBound]
            var body = frame[messageMarker.upperBound...]
            for terminator in ["<|end|>", "<|call|>", "<|return|>", "<|start|>"] {
                if let range = body.range(of: terminator) { body = body[body.startIndex..<range.lowerBound] }
            }
            let bodyText = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if let recipient = header.range(of: "to=functions.") {
                let nameRegion = header[recipient.upperBound...]
                let name = nameRegion.prefix { !$0.isWhitespace && $0 != "<" }
                if let args = JSON.parse(bodyText)?.objectValue {
                    result.toolCalls.append(AgentToolCall(name: String(name), arguments: args))
                } else {
                    result.malformed.append(bodyText)
                }
            } else if header.hasPrefix("analysis") {
                result.reasoning += (result.reasoning.isEmpty ? "" : "\n") + bodyText
            } else {
                result.text += (result.text.isEmpty ? "" : "\n") + bodyText
            }
        }
        return result
    }
}

// MARK: - Helpers

/// Finds top-level JSON values (objects or arrays) embedded in text, respecting strings.
enum JSONObjectScanner {
    static func objects(in text: String) -> [JSON] {
        var results: [JSON] = []
        let chars = Array(text.unicodeScalars)
        var index = 0
        while index < chars.count {
            let c = chars[index]
            if c == "{" || c == "[" {
                if let end = matchingEnd(chars, from: index) {
                    var scalars = String.UnicodeScalarView()
                    scalars.append(contentsOf: chars[index...end])
                    if let json = JSON.parse(String(scalars)) {
                        results.append(json)
                        index = end + 1
                        continue
                    }
                }
            }
            index += 1
        }
        return results
    }

    private static func matchingEnd(_ chars: [Unicode.Scalar], from start: Int) -> Int? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < chars.count {
            let c = chars[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else {
                switch c {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 { return i }
                default: break
                }
            }
            i += 1
        }
        return nil
    }
}

/// Parser for Gemma 4's bare-key argument syntax with `<|"|>` string delimiters.
struct Gemma4ValueParser {
    private let chars: [Character]
    private var index = 0
    private static let quote: [Character] = Array("<|\"|>")

    init(_ chars: [Character]) { self.chars = chars }

    mutating func parseValue() -> JSON? {
        skipWhitespace()
        guard index < chars.count else { return nil }
        if matches(Self.quote) {
            index += Self.quote.count
            var value = ""
            while index < chars.count, !matches(Self.quote) {
                value.append(chars[index])
                index += 1
            }
            guard index < chars.count else { return nil }
            index += Self.quote.count
            return .string(value)
        }
        switch chars[index] {
        case "{":
            index += 1
            var object: [String: JSON] = [:]
            skipWhitespace()
            if peek() == "}" { index += 1; return .object(object) }
            while index < chars.count {
                skipWhitespace()
                var key = ""
                while index < chars.count, chars[index] != ":" {
                    key.append(chars[index])
                    index += 1
                }
                guard index < chars.count else { return nil }
                index += 1  // ':'
                guard let value = parseValue() else { return nil }
                object[key.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))] = value
                skipWhitespace()
                if peek() == "," { index += 1; continue }
                if peek() == "}" { index += 1; return .object(object) }
                return nil
            }
            return nil
        case "[":
            index += 1
            var array: [JSON] = []
            skipWhitespace()
            if peek() == "]" { index += 1; return .array(array) }
            while index < chars.count {
                guard let value = parseValue() else { return nil }
                array.append(value)
                skipWhitespace()
                if peek() == "," { index += 1; continue }
                if peek() == "]" { index += 1; return .array(array) }
                return nil
            }
            return nil
        case "\"":
            // Tolerate ordinary JSON strings.
            index += 1
            var value = ""
            var escaped = false
            while index < chars.count {
                let c = chars[index]
                index += 1
                if escaped { value.append(c); escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { return .string(value) }
                value.append(c)
            }
            return nil
        default:
            var literal = ""
            let stops: Set<Character> = [",", "}", "]"]
            while index < chars.count, !stops.contains(chars[index]) {
                literal.append(chars[index])
                index += 1
            }
            let trimmed = literal.trimmingCharacters(in: .whitespaces)
            switch trimmed {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null", "none", "None": return .null
            default:
                if let int = Int(trimmed) { return .int(int) }
                if let double = Double(trimmed) { return .double(double) }
                return .string(trimmed)
            }
        }
    }

    private func peek() -> Character? { index < chars.count ? chars[index] : nil }

    private func matches(_ pattern: [Character]) -> Bool {
        guard index + pattern.count <= chars.count else { return false }
        return Array(chars[index..<(index + pattern.count)]) == pattern
    }

    private mutating func skipWhitespace() {
        while index < chars.count, chars[index].isWhitespace { index += 1 }
    }
}

/// Incrementally separates streamed text from tool-call markup so the UI never shows raw markers.
///
/// Feed chunks as they arrive; text that cannot be the start of a marker is released immediately.
/// Tool-call payloads are buffered and parsed when the closing marker (or end of output) arrives.
public struct StreamingToolCallExtractor: Sendable {
    public let format: ToolCallFormat
    private let tools: [ToolDefinition]
    private var pending = ""
    private var inCall = false
    private var callBuffer = ""
    private var inThinking = false

    public init(format: ToolCallFormat, tools: [ToolDefinition] = []) {
        self.format = format
        self.tools = tools
    }

    public mutating func feed(_ chunk: String) -> [GenerationEvent] {
        if format == .harmony {
            // Harmony is framed; parse it whole at the end.
            callBuffer += chunk
            return []
        }
        pending += chunk
        return drain(final: false)
    }

    public mutating func finish() -> [GenerationEvent] {
        if format == .harmony {
            let parsed = ToolCallParser.parse(callBuffer, format: .harmony, tools: tools)
            callBuffer = ""
            return events(from: parsed)
        }
        var out = drain(final: true)
        if inCall {
            out += events(from: ToolCallParser.parse(format.markers.start + callBuffer, format: format, tools: tools))
            callBuffer = ""
            inCall = false
        }
        return out
    }

    private func events(from parsed: ParsedModelOutput) -> [GenerationEvent] {
        var out: [GenerationEvent] = []
        if !parsed.reasoning.isEmpty { out.append(.reasoning(parsed.reasoning)) }
        if !parsed.text.isEmpty { out.append(.text(parsed.text)) }
        out += parsed.toolCalls.map { .toolCall($0) }
        out += parsed.malformed.map { .malformedToolCall($0) }
        return out
    }

    private mutating func drain(final: Bool) -> [GenerationEvent] {
        var out: [GenerationEvent] = []
        let (start, end) = format.markers
        while !pending.isEmpty {
            if inThinking {
                if let close = pending.range(of: "</think>") {
                    let text = String(pending[pending.startIndex..<close.lowerBound])
                    if !text.isEmpty { out.append(.reasoning(text)) }
                    pending = String(pending[close.upperBound...])
                    inThinking = false
                    continue
                }
                let keep = final ? 0 : Self.partialSuffixLength(of: pending, matching: "</think>")
                let emit = String(pending.dropLast(keep))
                if !emit.isEmpty { out.append(.reasoning(emit)) }
                pending = String(pending.suffix(keep))
                break
            }
            if inCall {
                if let end, let close = pending.range(of: end) {
                    callBuffer += pending[pending.startIndex..<close.lowerBound]
                    pending = String(pending[close.upperBound...])
                    let parsed = ToolCallParser.parse(start + callBuffer + end, format: format, tools: tools)
                    out += parsed.toolCalls.map { .toolCall($0) }
                    out += parsed.malformed.map { .malformedToolCall($0) }
                    callBuffer = ""
                    inCall = false
                    continue
                }
                callBuffer += pending
                pending = ""
                break
            }
            // Plain text: look for the earliest of the tool-call start or <think>.
            let callRange = pending.range(of: start)
            let thinkRange = pending.range(of: "<think>")
            let next: (Range<String.Index>, Bool)? = {
                switch (callRange, thinkRange) {
                case (nil, nil): return nil
                case (let c?, nil): return (c, false)
                case (nil, let t?): return (t, true)
                case (let c?, let t?): return c.lowerBound <= t.lowerBound ? (c, false) : (t, true)
                }
            }()
            if let found = next {
                let (range, isThink) = found
                let text = String(pending[pending.startIndex..<range.lowerBound])
                if !text.isEmpty { out.append(.text(text)) }
                pending = String(pending[range.upperBound...])
                if isThink { inThinking = true } else { inCall = true }
                continue
            }
            let keep = final
                ? 0 : max(Self.partialSuffixLength(of: pending, matching: start),
                          Self.partialSuffixLength(of: pending, matching: "<think>"))
            let emit = String(pending.dropLast(keep))
            if !emit.isEmpty { out.append(.text(emit)) }
            pending = String(pending.suffix(keep))
            break
        }
        return out
    }

    /// Length of the longest suffix of `text` that is a proper prefix of `marker`.
    static func partialSuffixLength(of text: String, matching marker: String) -> Int {
        let maxLength = min(text.count, marker.count - 1)
        guard maxLength > 0 else { return 0 }
        for length in stride(from: maxLength, through: 1, by: -1) {
            if marker.hasPrefix(String(text.suffix(length))) { return length }
        }
        return 0
    }
}
