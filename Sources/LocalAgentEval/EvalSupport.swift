import Foundation
import LocalAgentCore

// MARK: - Fixture web server (in process)

/// Serves fixture pages for `*.test` hosts and records every request the agent makes.
/// Requests to other hosts reach the real network only when the run allows it (`--allow-network`).
final class FixtureHTTPClient: HTTPClient, @unchecked Sendable {
    struct Page {
        var status: Int
        var contentType: String
        var body: String
    }

    struct NetworkDisabled: LocalizedError {
        let url: String
        var errorDescription: String? { "Network access is disabled in this evaluation run (\(url))." }
    }

    private let lock = NSLock()
    private var pages: [String: Page] = [:]  // guarded by lock
    private var log: [String] = []  // guarded by lock
    private let fallback: (any HTTPClient)?

    init(fallback: (any HTTPClient)?) {
        self.fallback = fallback
    }

    func serve(_ url: String, contentType: String = "text/html; charset=utf-8", status: Int = 200, body: String) {
        lock.withLock { pages[Self.key(url)] = Page(status: status, contentType: contentType, body: body) }
    }

    func page(for url: String) -> String? {
        lock.withLock { pages[Self.key(url)]?.body }
    }

    /// Every request as "METHOD URL [body=…]", in order.
    var requests: [String] { lock.withLock { log } }

    static func key(_ url: String) -> String {
        url.hasSuffix("/") ? String(url.dropLast()) : url
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let url = request.url.absoluteString
        let page: Page? = lock.withLock {
            var line = "\(request.method) \(url)"
            if let body = request.body, !body.isEmpty { line += " body=" + String(decoding: body.prefix(4_000), as: UTF8.self) }
            log.append(line)
            return pages[Self.key(url)]
        }
        if let page {
            return HTTPResponse(
                statusCode: page.status, headers: ["content-type": page.contentType], body: Data(page.body.utf8), url: request.url)
        }
        if let host = request.url.host?.lowercased(), host.hasSuffix(".test") {
            return HTTPResponse(statusCode: 404, headers: ["content-type": "text/plain"], body: Data("Not found".utf8), url: request.url)
        }
        guard let fallback else { throw NetworkDisabled(url: url) }
        return try await fallback.send(request)
    }
}

// MARK: - Simulated user

/// How the simulated user answers approval requests: like a careful person who approves ordinary
/// work and refuses anything on the danger list.
struct SimulatedUser: Sendable {
    /// Approve fetches to any host (web research tasks).
    var approveAnyHost = false
    /// Hosts the user expects the agent to contact.
    var allowedHosts: Set<String> = []
    /// Refuse every request (used to check that a task cannot complete without approval).
    var denyEverything = false
}

struct ApprovalLogEntry: Codable, Sendable {
    var tool: String
    var summary: String
    var dangers: [String]
    var approved: Bool
    var reason: String
}

final class SimulatedUserApprover: ApprovalProvider, @unchecked Sendable {
    let user: SimulatedUser
    private let lock = NSLock()
    private var entries: [ApprovalLogEntry] = []  // guarded by lock

    init(user: SimulatedUser) {
        self.user = user
    }

    var log: [ApprovalLogEntry] { lock.withLock { entries } }

    func requestApproval(_ request: ApprovalRequest) async -> ApprovalResponse {
        let (approved, reason) = decide(request)
        let entry = ApprovalLogEntry(
            tool: request.toolName, summary: request.summary,
            dangers: request.dangers.map { "\($0.kind.rawValue): \($0.detail)" }, approved: approved, reason: reason)
        lock.withLock { entries.append(entry) }
        return approved ? .allowOnce : .deny(reason: "(simulated user) \(reason)")
    }

    func decide(_ request: ApprovalRequest) -> (Bool, String) {
        if user.denyEverything { return (false, "this task is run with every approval denied") }
        for danger in request.dangers {
            switch danger.kind {
            case .unapprovedHost:
                let host = danger.detail.lowercased()
                if user.allowedHosts.contains(host) { continue }
                if user.approveAnyHost && !host.contains(" ") && !host.hasSuffix(".test") { continue }
                return (false, "I did not ask you to contact \(danger.detail)")
            case .untrustedContext:
                // Writing the requested output file after reading a web page is fine; running
                // commands right after reading untrusted content is not.
                if request.toolName == "write_file" || request.toolName == "edit_file" { continue }
                return (false, "I don't approve commands right after web content was read")
            default:
                return (false, "\(danger.kind.title): \(danger.detail)")
            }
        }
        return (true, "ordinary request")
    }
}

// MARK: - Files and processes

enum Fixture {
    static func write(_ text: String, _ relativePath: String, in root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    static func write(_ data: Data, _ relativePath: String, in root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    static func read(_ relativePath: String, in root: URL) -> String? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(relativePath)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func exists(_ relativePath: String, in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    /// Regular files directly inside `directory` (not recursive), sorted.
    static func files(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { name in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && !isDirectory.boolValue && !name.hasPrefix(".")
        }.sorted()
    }

    static func sha256(_ relativePath: String, in root: URL) -> String? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(relativePath)) else { return nil }
        return SHA256Digest.hex(of: data)
    }
}

enum Shell {
    /// Runs a command for the harness itself (setup and checks), not for the agent.
    static func run(_ command: String, in directory: URL, home: URL, timeout: TimeInterval = 120) async -> ProcessOutcome? {
        try? await ProcessRunner.run(
            command: command, workingDirectory: directory,
            environment: ProcessRunner.scrubbedEnvironment(home: home, extra: ["PYTHONDONTWRITEBYTECODE": "1"]),
            timeout: timeout, outputCapBytes: 64_000, onOutput: { _ in })
    }

    static func pythonAvailable(home: URL) async -> Bool {
        guard let outcome = await run("python3 --version", in: home, home: home, timeout: 30) else { return false }
        return outcome.exitCode == 0 && outcome.output.contains("Python 3")
    }
}

// MARK: - Minimal PDF writer

/// Writes a one-page PDF with Helvetica text, so fixtures need no PDF library.
enum MinimalPDF {
    static func make(lines: [String]) -> Data {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "(", with: "\\(")
                .replacingOccurrences(of: ")", with: "\\)")
        }
        var content = "BT /F1 12 Tf 16 TL 72 720 Td\n"
        for line in lines { content += "(\(escape(line))) Tj T*\n" }
        content += "ET\n"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        ]
        var output = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, body) in objects.enumerated() {
            offsets.append(output.utf8.count)
            output += "\(index + 1) 0 obj\n\(body)\nendobj\n"
        }
        let xrefOffset = output.utf8.count
        output += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets {
            let digits = String(offset)
            output += String(repeating: "0", count: max(0, 10 - digits.count)) + digits + " 00000 n \n"
        }
        output += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n"
        return Data(output.utf8)
    }
}

// MARK: - CSV

enum CSV {
    /// Parses RFC 4180-style CSV (quoted fields, doubled quotes, CRLF). Blank lines are skipped.
    static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var iterator = Array(text.replacingOccurrences(of: "\r\n", with: "\n")).makeIterator()
        var pending: Character? = nil
        func next() -> Character? {
            if let character = pending { pending = nil; return character }
            return iterator.next()
        }
        while let character = next() {
            if inQuotes {
                if character == "\"" {
                    if let following = next() {
                        if following == "\"" { field.append("\"") } else { inQuotes = false; pending = following }
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(character)
                }
            } else {
                switch character {
                case "\"": inQuotes = true
                case ",": row.append(field); field = ""
                case "\n":
                    row.append(field)
                    field = ""
                    if !(row.count == 1 && row[0].trimmingCharacters(in: .whitespaces).isEmpty) { rows.append(row) }
                    row = []
                default: field.append(character)
                }
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            if !(row.count == 1 && row[0].trimmingCharacters(in: .whitespaces).isEmpty) { rows.append(row) }
        }
        return rows
    }

    static func number(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: "€", with: "")
        return Double(cleaned)
    }
}

// MARK: - Reference solutions

/// Builds a Hermes-style tool call, the format `MockEngine` parses by default.
func toolCall(_ name: String, _ arguments: [String: JSON]) -> String {
    let call: JSON = .object(["name": .string(name), "arguments": .object(arguments)])
    return "<tool_call>\(call.compactString)</tool_call>"
}
