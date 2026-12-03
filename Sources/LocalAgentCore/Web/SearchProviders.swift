import Foundation
import SwiftSoup

public struct SearchResult: Sendable, Hashable, Codable {
    public var title: String
    public var url: String
    public var snippet: String

    public init(title: String, url: String, snippet: String) {
        self.title = title
        self.url = url
        self.snippet = snippet
    }
}

/// A web search backend. Replaceable: the app picks one in Settings.
public protocol SearchProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    /// Hosts this provider contacts. Choosing the provider in Settings approves these hosts.
    var hosts: Set<String> { get }
    func search(_ query: String, count: Int, http: any HTTPClient) async throws -> [SearchResult]
}

public enum SearchError: Error, LocalizedError, Sendable {
    case blocked(String)
    case notConfigured(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .blocked(let message), .notConfigured(let message), .badResponse(let message): return message
        }
    }
}

// MARK: - DuckDuckGo (no key)

/// Scrapes DuckDuckGo's HTML endpoint. No API key, but unofficial: it can rate-limit or change
/// its markup at any time. When that happens the tool says so and suggests Brave or SearXNG.
public struct DuckDuckGoSearchProvider: SearchProvider {
    public let id = "duckduckgo"
    public let displayName = "DuckDuckGo (no key, unofficial)"
    public let hosts: Set<String> = ["html.duckduckgo.com"]
    public var region: String

    public init(region: String = "wt-wt") {
        self.region = region
    }

    public func search(_ query: String, count: Int, http: any HTTPClient) async throws -> [SearchResult] {
        guard let url = URL(string: "https://html.duckduckgo.com/html/") else { throw SearchError.badResponse("bad URL") }
        let form = "q=\(Self.formEncode(query))&kl=\(Self.formEncode(region))&b="
        let response = try await http.send(
            HTTPRequest(
                url: url, method: "POST",
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded",
                    "Accept": "text/html",
                    "Accept-Language": "en-US,en;q=0.8",
                    "Referer": "https://html.duckduckgo.com/",
                ],
                body: Data(form.utf8), maxBytes: 2_000_000, timeout: 20))
        if response.statusCode == 202 || response.statusCode == 403 || response.statusCode == 429 {
            throw SearchError.blocked(
                "DuckDuckGo refused the request (HTTP \(response.statusCode), probably rate limiting). Try again later or switch to Brave Search or SearXNG in Settings.")
        }
        guard response.statusCode == 200 else {
            throw SearchError.badResponse("DuckDuckGo returned HTTP \(response.statusCode).")
        }
        let html = response.text
        let results = try Self.parse(html: html)
        if results.isEmpty && (html.contains("anomaly") || html.contains("challenge")) {
            throw SearchError.blocked(
                "DuckDuckGo showed a bot challenge instead of results. Try again later or switch to Brave Search or SearXNG in Settings.")
        }
        return Array(results.prefix(count))
    }

    static func parse(html: String) throws -> [SearchResult] {
        let document = try SwiftSoup.parse(html, "https://html.duckduckgo.com/")
        var results: [SearchResult] = []
        for result in try document.select("div.result, div.web-result").array() {
            let classes = (try? result.className()) ?? ""
            if classes.contains("result--ad") { continue }
            guard let link = try result.select("a.result__a").first() else { continue }
            let title = try link.text().trimmingCharacters(in: .whitespacesAndNewlines)
            let href = try link.attr("href")
            guard let url = resolveRedirect(href), !title.isEmpty else { continue }
            let snippet = (try? result.select(".result__snippet").first()?.text()) ?? ""
            if results.contains(where: { $0.url == url }) { continue }
            results.append(SearchResult(title: title, url: url, snippet: snippet))
        }
        return results
    }

    /// DuckDuckGo wraps result links as `//duckduckgo.com/l/?uddg=<encoded url>&rut=…`.
    static func resolveRedirect(_ href: String) -> String? {
        var candidate = href
        if candidate.hasPrefix("//") { candidate = "https:" + candidate }
        if let components = URLComponents(string: candidate),
            components.host?.hasSuffix("duckduckgo.com") == true,
            let target = components.queryItems?.first(where: { $0.name == "uddg" })?.value
        {
            candidate = target
        }
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            url.host?.hasSuffix("duckduckgo.com") != true
        else { return nil }
        return url.absoluteString
    }

    static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._*")
        return (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "").replacingOccurrences(of: "%20", with: "+")
    }
}

// MARK: - Brave Search API (key)

public struct BraveSearchProvider: SearchProvider {
    public let id = "brave"
    public let displayName = "Brave Search API (key required)"
    public let hosts: Set<String> = ["api.search.brave.com"]
    let apiKey: String

    public init(apiKey: String) {
        self.apiKey = apiKey
    }

    public func search(_ query: String, count: Int, http: any HTTPClient) async throws -> [SearchResult] {
        guard !apiKey.isEmpty else { throw SearchError.notConfigured("Brave Search needs an API key (Settings → Search).") }
        var components = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query), URLQueryItem(name: "count", value: String(min(max(count, 1), 20))),
        ]
        guard let url = components?.url else { throw SearchError.badResponse("bad URL") }
        let response = try await http.send(
            HTTPRequest(url: url, headers: ["Accept": "application/json", "X-Subscription-Token": apiKey], maxBytes: 2_000_000, timeout: 20))
        guard response.statusCode == 200 else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw SearchError.notConfigured("Brave Search rejected the API key (HTTP \(response.statusCode)).")
            }
            throw SearchError.badResponse("Brave Search returned HTTP \(response.statusCode).")
        }
        return try Self.parse(json: response.body)
    }

    static func parse(json data: Data) throws -> [SearchResult] {
        guard let json = JSON.parse(data: data) else { throw SearchError.badResponse("Brave Search returned invalid JSON.") }
        let results = json["web"]?["results"]?.arrayValue ?? []
        return results.compactMap { item in
            guard let url = item["url"]?.stringValue, let title = item["title"]?.stringValue else { return nil }
            return SearchResult(
                title: HTMLToMarkdown.stripTags(title), url: url,
                snippet: HTMLToMarkdown.stripTags(item["description"]?.stringValue ?? ""))
        }
    }
}

// MARK: - SearXNG (self-hosted)

public struct SearXNGSearchProvider: SearchProvider {
    public let id = "searxng"
    public let displayName = "SearXNG (your instance)"
    let baseURL: URL

    public init(baseURL: URL) {
        self.baseURL = baseURL
    }

    public var hosts: Set<String> { baseURL.host.map { [$0.lowercased()] } ?? [] }

    public func search(_ query: String, count: Int, http: any HTTPClient) async throws -> [SearchResult] {
        var components = URLComponents(url: baseURL.appendingPathComponent("search"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "format", value: "json")]
        guard let url = components?.url else { throw SearchError.badResponse("bad SearXNG URL") }
        let response = try await http.send(HTTPRequest(url: url, headers: ["Accept": "application/json"], maxBytes: 2_000_000, timeout: 20))
        guard response.statusCode == 200 else {
            if response.statusCode == 403 {
                throw SearchError.notConfigured("SearXNG refused JSON output (HTTP 403). Enable `json` under `search.formats` in settings.yml.")
            }
            throw SearchError.badResponse("SearXNG returned HTTP \(response.statusCode).")
        }
        return Array(try Self.parse(json: response.body).prefix(count))
    }

    static func parse(json data: Data) throws -> [SearchResult] {
        guard let json = JSON.parse(data: data) else { throw SearchError.badResponse("SearXNG returned invalid JSON.") }
        return (json["results"]?.arrayValue ?? []).compactMap { item in
            guard let url = item["url"]?.stringValue, let title = item["title"]?.stringValue else { return nil }
            return SearchResult(title: title, url: url, snippet: item["content"]?.stringValue ?? "")
        }
    }
}
