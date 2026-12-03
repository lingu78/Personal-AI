import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public struct HTTPRequest: Sendable, Hashable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    /// Download at most this many bytes; the rest is dropped and `truncated` is set.
    public var maxBytes: Int
    public var timeout: TimeInterval

    public init(
        url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil,
        maxBytes: Int = 5_000_000, timeout: TimeInterval = 30
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.maxBytes = maxBytes
        self.timeout = timeout
    }
}

public struct HTTPResponse: Sendable, Hashable {
    public var statusCode: Int
    /// Header names are lowercased.
    public var headers: [String: String]
    public var body: Data
    public var url: URL
    public var truncated: Bool

    public init(statusCode: Int, headers: [String: String], body: Data, url: URL, truncated: Bool = false) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.url = url
        self.truncated = truncated
    }

    public var contentType: String { headers["content-type"]?.lowercased() ?? "" }

    /// For a blocked cross-host redirect: where the server wanted to send us.
    public var redirectLocation: URL? {
        guard (300..<400).contains(statusCode), let location = headers["location"] else { return nil }
        return URL(string: location, relativeTo: url)?.absoluteURL
    }

    /// Decodes the body using the charset from Content-Type (UTF-8 by default, lossy).
    public var text: String {
        let charset = contentType.components(separatedBy: "charset=").dropFirst().first?
            .split(separator: ";").first.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) } ?? "utf-8"
        let encoding: String.Encoding?
        switch charset {
        case "utf-8", "utf8": encoding = .utf8
        case "iso-8859-1", "latin1", "iso8859-1": encoding = .isoLatin1
        case "windows-1252", "cp1252": encoding = .windowsCP1252
        case "us-ascii", "ascii": encoding = .ascii
        case "utf-16": encoding = .utf16
        default: encoding = nil
        }
        if let encoding, encoding != .utf8, let decoded = String(data: body, encoding: encoding) { return decoded }
        return String(decoding: body, as: UTF8.self)
    }
}

/// The app's only way to make HTTP requests for tools. Abstracted so tests use a fake.
public protocol HTTPClient: Sendable {
    /// Sends a request. Redirects to a different host are NOT followed: the 3xx response is
    /// returned instead, so the caller can run a new permission check for the new host.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public enum HTTPClientError: Error, LocalizedError, Sendable {
    case unsupportedPlatform
    case invalidResponse
    case badStatus(Int, String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform: return "Network access is only implemented on macOS."
        case .invalidResponse: return "The server sent an invalid response."
        case .badStatus(let code, let body): return "HTTP \(code)\(body.isEmpty ? "" : ": \(body.prefix(300))")"
        }
    }
}

/// Browser-like User-Agent. No identifying information about the user or the app instance is sent.
public let defaultUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

/// URLSession-based client: ephemeral session (no cookies, no cache), byte cap, same-host redirects only.
public struct URLSessionHTTPClient: HTTPClient {
    public init() {}

    #if canImport(Darwin)
        public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
            urlRequest.httpMethod = request.method
            urlRequest.httpBody = request.body
            urlRequest.httpShouldHandleCookies = false
            urlRequest.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
            for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }

            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = request.timeout
            configuration.timeoutIntervalForResource = max(request.timeout * 4, 60)
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }

            let guardDelegate = SameHostRedirectGuard(originalURL: request.url)
            let (bytes, response) = try await session.bytes(for: urlRequest, delegate: guardDelegate)
            guard let http = response as? HTTPURLResponse else { throw HTTPClientError.invalidResponse }

            var body = Data()
            body.reserveCapacity(min(request.maxBytes, 1_048_576))
            var truncated = false
            var chunk = [UInt8]()
            chunk.reserveCapacity(65_536)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count == 65_536 {
                    body.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    try Task.checkCancellation()
                    if body.count >= request.maxBytes { truncated = true; break }
                }
            }
            body.append(contentsOf: chunk)
            if body.count > request.maxBytes {
                body = body.prefix(request.maxBytes)
                truncated = true
            }
            if truncated { bytes.task.cancel() }

            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String { headers[key.lowercased()] = "\(value)" }
            }
            return HTTPResponse(
                statusCode: http.statusCode, headers: headers, body: body, url: http.url ?? request.url, truncated: truncated)
        }
    #else
        public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            throw HTTPClientError.unsupportedPlatform
        }
    #endif
}

#if canImport(Darwin)
    /// Follows redirects only to the same host (an http → https upgrade is allowed).
    final class SameHostRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let originalURL: URL

        init(originalURL: URL) {
            self.originalURL = originalURL
        }

        static func allows(from original: URL, to target: URL) -> Bool {
            guard let fromHost = original.host?.lowercased(), let toHost = target.host?.lowercased() else { return false }
            let toScheme = target.scheme?.lowercased() ?? ""
            let fromScheme = original.scheme?.lowercased() ?? ""
            guard toScheme == "https" || (toScheme == "http" && fromScheme == "http") else { return false }
            return fromHost == toHost && original.port == target.port
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            guard let target = request.url, Self.allows(from: originalURL, to: target) else { return nil }
            return request
        }
    }
#endif
