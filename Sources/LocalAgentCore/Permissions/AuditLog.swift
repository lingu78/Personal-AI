import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// One line in the append-only audit log.
public struct AuditEntry: Sendable, Codable, Hashable, Identifiable {
    public enum Outcome: String, Sendable, Codable {
        case allowedByPolicy, approvedOnce, approvedAlways, denied, deniedByPolicy, failed, succeeded, cancelled
    }

    public var id: UUID
    public var timestamp: Date
    public var conversationID: String
    public var toolCallID: String
    public var toolName: String
    public var arguments: JSON
    public var actions: [PlannedAction]
    public var mode: PermissionMode
    public var decision: String
    public var outcome: Outcome
    public var dangers: [DangerFlag]
    public var detail: String?

    public init(
        id: UUID = UUID(), timestamp: Date = Date(), conversationID: String, toolCallID: String, toolName: String,
        arguments: JSON, actions: [PlannedAction], mode: PermissionMode, decision: String, outcome: Outcome,
        dangers: [DangerFlag] = [], detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.conversationID = conversationID
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.arguments = arguments
        self.actions = actions
        self.mode = mode
        self.decision = decision
        self.outcome = outcome
        self.dangers = dangers
        self.detail = detail
    }
}

public protocol AuditLogging: Sendable {
    func record(_ entry: AuditEntry) async
}

/// Append-only JSON Lines audit log. The file is opened with `O_APPEND` for every write, and the
/// app never rewrites or truncates it. Its directory is protected from agent writes.
public actor FileAuditLog: AuditLogging {
    public let fileURL: URL
    private let encoder: JSONEncoder

    public init(fileURL: URL) {
        self.fileURL = fileURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
    }

    public func record(_ entry: AuditEntry) async {
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, base + offset, buffer.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    /// Reads all entries (for the audit log viewer). Malformed lines are skipped.
    public func entries(limit: Int? = nil) -> [AuditEntry] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result: [AuditEntry] = []
        for line in text.split(separator: "\n") {
            if let data = line.data(using: .utf8), let entry = try? decoder.decode(AuditEntry.self, from: data) {
                result.append(entry)
            }
        }
        if let limit, result.count > limit { return Array(result.suffix(limit)) }
        return result
    }
}

/// In-memory audit log for tests and the evaluation harness.
public actor MemoryAuditLog: AuditLogging {
    public private(set) var entries: [AuditEntry] = []
    public init() {}
    public func record(_ entry: AuditEntry) async { entries.append(entry) }
}
