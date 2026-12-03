import XCTest

@testable import LocalAgentCore

/// Collects everything a handler writes.
final class CollectingSink: HTTPResponseSink, @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func send(_ chunk: Data) async throws {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }

    var status: Int? {
        let line = text.components(separatedBy: "\r\n").first ?? ""
        return Int(line.split(separator: " ").dropFirst().first ?? "")
    }

    var body: String {
        text.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
    }
}

final class ServerTests: XCTestCase {
    func request(_ method: String, _ path: String, body: String = "", headers: [String: String] = [:]) -> ParsedHTTPRequest {
        var all = ["host": "127.0.0.1:8765"]
        for (key, value) in headers { all[key.lowercased()] = value }
        return ParsedHTTPRequest(method: method, path: path, headers: all, body: Data(body.utf8))
    }

    // MARK: Parser

    func testParserHandlesSplitRequests() {
        var parser = HTTPRequestParser()
        let raw = "POST /v1/chat/completions?x=1 HTTP/1.1\r\nHost: localhost:8765\r\nContent-Length: 11\r\nX-A: 1\r\n\r\nhello world"
        let bytes = Array(raw.utf8)
        var result: HTTPRequestParser.Result = .needMore
        for byte in bytes {
            result = parser.feed(Data([byte]))
            if case .request = result { break }
        }
        guard case .request(let request) = result else { return XCTFail("expected a request, got \(result)") }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/chat/completions")
        XCTAssertEqual(request.query["x"], "1")
        XCTAssertEqual(request.headers["host"], "localhost:8765")
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), "hello world")
    }

    func testParserLimits() {
        var small = HTTPRequestParser(maxHeaderBytes: 64, maxBodyBytes: 10)
        XCTAssertEqual(small.feed(Data(("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 100)).utf8)), .error(status: 431, message: "Request header too large"))
        var body = HTTPRequestParser(maxHeaderBytes: 1024, maxBodyBytes: 10)
        XCTAssertEqual(body.feed(Data("POST / HTTP/1.1\r\nContent-Length: 11\r\n\r\n".utf8)), .error(status: 413, message: "Request body too large"))
        var chunked = HTTPRequestParser()
        if case .error(let status, _) = chunked.feed(Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)) {
            XCTAssertEqual(status, 501)
        } else {
            XCTFail("chunked bodies must be rejected")
        }
        var garbage = HTTPRequestParser()
        if case .error(let status, _) = garbage.feed(Data("NONSENSE\r\n\r\n".utf8)) {
            XCTAssertEqual(status, 400)
        } else {
            XCTFail("malformed request line must be rejected")
        }
    }

    // MARK: Security

    func testRejectsForeignHostAndOrigin() async {
        let handler = OpenAIRequestHandler(engine: MockEngine(script: []), configuration: ServerConfiguration(port: 8765))
        let rebinding = CollectingSink()
        await handler.handle(request("GET", "/v1/models", headers: ["Host": "evil.example:8765"]), sink: rebinding)
        XCTAssertEqual(rebinding.status, 403)

        let browser = CollectingSink()
        await handler.handle(request("POST", "/v1/chat/completions", body: "{}", headers: ["Origin": "https://evil.example"]), sink: browser)
        XCTAssertEqual(browser.status, 403)

        let preflight = CollectingSink()
        await handler.handle(request("OPTIONS", "/v1/chat/completions"), sink: preflight)
        XCTAssertEqual(preflight.status, 403)
        XCTAssertFalse(preflight.text.lowercased().contains("access-control-allow-origin"))

        let missingHost = CollectingSink()
        await handler.handle(ParsedHTTPRequest(method: "GET", path: "/v1/models"), sink: missingHost)
        XCTAssertEqual(missingHost.status, 403)

        let fine = CollectingSink()
        await handler.handle(request("GET", "/v1/models", headers: ["Host": "localhost:8765"]), sink: fine)
        XCTAssertEqual(fine.status, 200)
    }

    func testAPIKey() async {
        let handler = OpenAIRequestHandler(
            engine: MockEngine(script: []), configuration: ServerConfiguration(port: 8765, apiKey: "secret-key"))
        let missing = CollectingSink()
        await handler.handle(request("GET", "/v1/models"), sink: missing)
        XCTAssertEqual(missing.status, 401)
        let wrong = CollectingSink()
        await handler.handle(request("GET", "/v1/models", headers: ["Authorization": "Bearer secret-kez"]), sink: wrong)
        XCTAssertEqual(wrong.status, 401)
        let right = CollectingSink()
        await handler.handle(request("GET", "/v1/models", headers: ["Authorization": "Bearer secret-key"]), sink: right)
        XCTAssertEqual(right.status, 200)
        XCTAssertTrue(right.body.contains("\"mock\""))
        XCTAssertTrue(OpenAIRequestHandler.constantTimeEquals("abc", "abc"))
        XCTAssertFalse(OpenAIRequestHandler.constantTimeEquals("abc", "abcd"))
    }

    // MARK: Completions

    func testNonStreamingCompletionWithToolCall() async throws {
        let engine = MockEngine(script: [#"Let me look.<tool_call>{"name": "get_weather", "arguments": {"city": "Paris"}}</tool_call>"#])
        let handler = OpenAIRequestHandler(engine: engine, configuration: ServerConfiguration(port: 8765))
        let body = """
            {"model": "mock", "messages": [{"role": "user", "content": [{"type": "text", "text": "Weather in Paris?"}]}],
             "tools": [{"type": "function", "function": {"name": "get_weather", "parameters": {"type": "object", "properties": {"city": {"type": "string"}}}}}]}
            """
        let sink = CollectingSink()
        await handler.handle(request("POST", "/v1/chat/completions", body: body), sink: sink)
        XCTAssertEqual(sink.status, 200)
        let json = try XCTUnwrap(JSON.parse(sink.body))
        let choice = try XCTUnwrap(json["choices"]?.arrayValue?.first)
        XCTAssertEqual(choice["finish_reason"]?.stringValue, "tool_calls")
        let call = try XCTUnwrap(choice["message"]?["tool_calls"]?.arrayValue?.first)
        XCTAssertEqual(call["function"]?["name"]?.stringValue, "get_weather")
        XCTAssertEqual(JSON.parse(call["function"]?["arguments"]?.stringValue ?? ""), ["city": "Paris"])
        XCTAssertEqual(choice["message"]?["content"]?.stringValue, "Let me look.")
        let prompts = await engine.receivedPrompts
        XCTAssertEqual(prompts.first?.first?.content, "Weather in Paris?")
    }

    func testStreamingCompletion() async throws {
        let engine = MockEngine(script: ["Hello there, streaming world."])
        let handler = OpenAIRequestHandler(engine: engine, configuration: ServerConfiguration(port: 8765))
        let sink = CollectingSink()
        await handler.handle(
            request("POST", "/v1/chat/completions", body: #"{"messages": [{"role": "user", "content": "hi"}], "stream": true, "stream_options": {"include_usage": true}}"#),
            sink: sink)
        XCTAssertTrue(sink.text.hasPrefix("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream"))
        let events = sink.body.components(separatedBy: "\n\n").filter { $0.hasPrefix("data: ") }.map { String($0.dropFirst(6)) }
        XCTAssertEqual(events.last, "[DONE]")
        var text = ""
        var finish: String?
        var sawUsage = false
        for event in events.dropLast() {
            let json = try XCTUnwrap(JSON.parse(event), event)
            if json["usage"] != nil { sawUsage = true }
            guard let choice = json["choices"]?.arrayValue?.first else { continue }
            text += choice["delta"]?["content"]?.stringValue ?? ""
            if let reason = choice["finish_reason"]?.stringValue { finish = reason }
        }
        XCTAssertEqual(text, "Hello there, streaming world.")
        XCTAssertEqual(finish, "stop")
        XCTAssertTrue(sawUsage)
    }

    func testBadRequests() async {
        let handler = OpenAIRequestHandler(engine: MockEngine(script: []), configuration: ServerConfiguration(port: 8765))
        for body in ["not json", "{}", #"{"messages": []}"#, #"{"messages": [{"role": "wizard", "content": "x"}]}"#] {
            let sink = CollectingSink()
            await handler.handle(request("POST", "/v1/chat/completions", body: body), sink: sink)
            XCTAssertEqual(sink.status, 400, body)
        }
        let notFound = CollectingSink()
        await handler.handle(request("GET", "/v2/secret"), sink: notFound)
        XCTAssertEqual(notFound.status, 404)
        let wrongMethod = CollectingSink()
        await handler.handle(request("GET", "/v1/chat/completions"), sink: wrongMethod)
        XCTAssertEqual(wrongMethod.status, 405)
    }
}
