import Foundation

/// A parsed HTTP/1.1 request.
public struct ParsedHTTPRequest: Sendable, Hashable {
    public var method: String
    /// Path without the query string.
    public var path: String
    public var query: [String: String]
    /// Header names lowercased. Repeated headers are joined with ", ".
    public var headers: [String: String]
    public var body: Data

    public init(method: String, path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

/// Incremental HTTP/1.1 request parser with strict limits. Supports Content-Length bodies only.
public struct HTTPRequestParser: Sendable {
    public enum Result: Sendable, Hashable {
        case needMore
        case request(ParsedHTTPRequest)
        case error(status: Int, message: String)
    }

    public var maxHeaderBytes: Int
    public var maxBodyBytes: Int
    private var buffer = Data()

    public init(maxHeaderBytes: Int = 32 * 1024, maxBodyBytes: Int = 16 * 1024 * 1024) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxBodyBytes = maxBodyBytes
    }

    public mutating func feed(_ data: Data) -> Result {
        buffer.append(data)
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else {
            return buffer.count > maxHeaderBytes ? .error(status: 431, message: "Request header too large") : .needMore
        }
        guard headerEnd.lowerBound <= maxHeaderBytes else { return .error(status: 431, message: "Request header too large") }
        guard let head = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            return .error(status: 400, message: "Header is not UTF-8")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            return .error(status: 400, message: "Malformed request line")
        }
        let method = String(requestLine[0]).uppercased()
        let target = String(requestLine[1])
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .error(status: 400, message: "Malformed header") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else { return .error(status: 400, message: "Malformed header name") }
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        if let encoding = headers["transfer-encoding"], !encoding.isEmpty {
            return .error(status: 501, message: "Transfer-Encoding is not supported; send Content-Length")
        }
        var length = 0
        if let value = headers["content-length"] {
            guard let parsed = Int(value), parsed >= 0 else { return .error(status: 400, message: "Bad Content-Length") }
            length = parsed
        }
        guard length <= maxBodyBytes else { return .error(status: 413, message: "Request body too large") }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - (bodyStart - buffer.startIndex) >= length else { return .needMore }
        let body = buffer[bodyStart..<(bodyStart + length)]

        var path = target
        var query: [String: String] = [:]
        if let questionMark = target.firstIndex(of: "?") {
            path = String(target[..<questionMark])
            let components = URLComponents(string: "http://localhost" + target)
            for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        }
        return .request(ParsedHTTPRequest(method: method, path: path, query: query, headers: headers, body: Data(body)))
    }
}

/// Builds raw HTTP/1.1 responses.
public enum HTTPResponseBuilder {
    public static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    public static func response(status: Int, headers: [String: String] = [:], body: Data = Data()) -> Data {
        var head = "HTTP/1.1 \(status) \(reason(status))\r\n"
        var all = headers
        all["Content-Length"] = String(body.count)
        all["Connection"] = "close"
        all["X-Content-Type-Options"] = "nosniff"
        all["Cache-Control"] = all["Cache-Control"] ?? "no-store"
        for (name, value) in all.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }

    public static func json(status: Int = 200, _ value: JSON) -> Data {
        response(status: status, headers: ["Content-Type": "application/json"], body: Data(value.compactString.utf8))
    }

    /// OpenAI-style error body.
    public static func error(status: Int, message: String, type: String = "invalid_request_error") -> Data {
        json(status: status, ["error": ["message": .string(message), "type": .string(type), "code": .int(status)]])
    }

    /// Headers that start a Server-Sent Events stream (no Content-Length; the connection closes at the end).
    public static func eventStreamHead() -> Data {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n"
        return Data(head.utf8)
    }

    public static func event(_ value: JSON) -> Data {
        Data("data: \(value.compactString)\n\n".utf8)
    }

    public static let doneEvent = Data("data: [DONE]\n\n".utf8)
}
