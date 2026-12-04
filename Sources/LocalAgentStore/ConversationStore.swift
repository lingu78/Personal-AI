import Foundation
import GRDB
import LocalAgentCore

/// Conversation metadata.
public struct Conversation: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var mode: PermissionMode
    public var agentMode: Bool
    public var workspacePath: String?
    public var systemPrompt: String?
    public var modelID: String?
    /// Hosts approved during this conversation ("Allow once" on a network action).
    public var approvedHosts: [String]
    /// Mail, Calendar, … sources the user allowed in this conversation.
    public var approvedPersonalData: [PersonalDataSource]

    public init(
        id: String = UUID().uuidString, title: String = "New conversation", createdAt: Date = Date(), updatedAt: Date = Date(),
        mode: PermissionMode = .workspace, agentMode: Bool = true, workspacePath: String? = nil, systemPrompt: String? = nil,
        modelID: String? = nil, approvedHosts: [String] = [], approvedPersonalData: [PersonalDataSource] = []
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.mode = mode
        self.agentMode = agentMode
        self.workspacePath = workspacePath
        self.systemPrompt = systemPrompt
        self.modelID = modelID
        self.approvedHosts = approvedHosts
        self.approvedPersonalData = approvedPersonalData
    }
}

/// A persisted message with optional generation statistics.
public struct StoredMessage: Sendable, Hashable, Identifiable {
    public var message: ChatMessage
    public var stats: GenerationStats?
    public var id: UUID { message.id }

    public init(message: ChatMessage, stats: GenerationStats? = nil) {
        self.message = message
        self.stats = stats
    }
}

/// SQLite persistence for conversations, messages, tool calls, allow rules and settings.
///
/// `DatabaseQueue` serializes access, so the store can be shared across tasks.
public final class ConversationStore: Sendable {
    private let dbQueue: DatabaseQueue

    /// Opens (or creates) the database at `url` and runs migrations.
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        dbQueue = try DatabaseQueue(path: url.path, configuration: configuration)
        try Self.migrator.migrate(dbQueue)
        // The database holds conversation content: owner-only permissions.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// In-memory database for tests.
    public init() throws {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        dbQueue = try DatabaseQueue(configuration: configuration)
        try Self.migrator.migrate(dbQueue)
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LocalAgent/LocalAgent.sqlite")
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE conversation (
                        id TEXT PRIMARY KEY NOT NULL,
                        title TEXT NOT NULL,
                        createdAt DOUBLE NOT NULL,
                        updatedAt DOUBLE NOT NULL,
                        mode TEXT NOT NULL,
                        agentMode INTEGER NOT NULL,
                        workspacePath TEXT,
                        systemPrompt TEXT,
                        modelID TEXT,
                        approvedHosts TEXT NOT NULL DEFAULT '[]'
                    );
                    CREATE INDEX conversation_updated ON conversation(updatedAt);
                    CREATE TABLE message (
                        id TEXT PRIMARY KEY NOT NULL,
                        conversationID TEXT NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                        position INTEGER NOT NULL,
                        role TEXT NOT NULL,
                        content TEXT NOT NULL,
                        reasoning TEXT,
                        toolCalls TEXT NOT NULL DEFAULT '[]',
                        toolCallID TEXT,
                        toolName TEXT,
                        createdAt DOUBLE NOT NULL,
                        stats TEXT
                    );
                    CREATE INDEX message_conversation ON message(conversationID, position);
                    CREATE TABLE toolCall (
                        rowid INTEGER PRIMARY KEY AUTOINCREMENT,
                        conversationID TEXT NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
                        callID TEXT NOT NULL,
                        record TEXT NOT NULL,
                        createdAt DOUBLE NOT NULL,
                        UNIQUE(conversationID, callID)
                    );
                    CREATE TABLE allowRule (
                        id TEXT PRIMARY KEY NOT NULL,
                        kind TEXT NOT NULL,
                        pattern TEXT NOT NULL,
                        createdAt DOUBLE NOT NULL,
                        UNIQUE(kind, pattern)
                    );
                    CREATE TABLE setting (
                        key TEXT PRIMARY KEY NOT NULL,
                        value TEXT NOT NULL
                    );
                    """)
        }
        migrator.registerMigration("v2") { db in
            try db.execute(sql: "ALTER TABLE conversation ADD COLUMN approvedPersonalData TEXT NOT NULL DEFAULT '[]'")
        }
        migrator.registerMigration("v3") { db in
            // Scheduled tasks. Deleting a task's conversation keeps the task; its next run starts a new one.
            try db.execute(
                sql: """
                    CREATE TABLE scheduledTask (
                        id TEXT PRIMARY KEY NOT NULL,
                        title TEXT NOT NULL,
                        prompt TEXT NOT NULL,
                        schedule TEXT NOT NULL,
                        access TEXT NOT NULL,
                        notify INTEGER NOT NULL,
                        enabled INTEGER NOT NULL,
                        conversationID TEXT REFERENCES conversation(id) ON DELETE SET NULL,
                        createdAt DOUBLE NOT NULL,
                        scheduleChangedAt DOUBLE NOT NULL,
                        lastRunAt DOUBLE,
                        lastResult TEXT,
                        lastRunFailed INTEGER NOT NULL DEFAULT 0
                    )
                    """)
        }
        return migrator
    }

    // MARK: - Encoding helpers

    static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(value) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ text: String?) -> T? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(type, from: data)
    }

    static func conversation(from row: Row) -> Conversation {
        Conversation(
            id: row["id"],
            title: row["title"],
            createdAt: Date(timeIntervalSince1970: row["createdAt"]),
            updatedAt: Date(timeIntervalSince1970: row["updatedAt"]),
            mode: PermissionMode(rawValue: row["mode"]) ?? .workspace,
            agentMode: row["agentMode"],
            workspacePath: row["workspacePath"],
            systemPrompt: row["systemPrompt"],
            modelID: row["modelID"],
            approvedHosts: decode([String].self, row["approvedHosts"]) ?? [],
            // Unknown sources (from a newer version) are dropped rather than failing the whole row.
            approvedPersonalData: (decode([String].self, row["approvedPersonalData"]) ?? []).compactMap(PersonalDataSource.init(rawValue:)))
    }

    static func message(from row: Row) -> StoredMessage {
        let idText: String = row["id"]
        let message = ChatMessage(
            id: UUID(uuidString: idText) ?? UUID(),
            role: ChatMessage.Role(rawValue: row["role"]) ?? .user,
            content: row["content"],
            reasoning: row["reasoning"],
            toolCalls: decode([AgentToolCall].self, row["toolCalls"]) ?? [],
            toolCallID: row["toolCallID"],
            toolName: row["toolName"],
            createdAt: Date(timeIntervalSince1970: row["createdAt"]))
        return StoredMessage(message: message, stats: decode(GenerationStats.self, row["stats"]))
    }

    // MARK: - Conversations

    /// Conversations, newest first. `search` matches titles and message text (case-insensitive LIKE).
    public func conversations(search: String? = nil) throws -> [Conversation] {
        try dbQueue.read { db in
            let rows: [Row]
            if let search, !search.trimmingCharacters(in: .whitespaces).isEmpty {
                let escaped = search.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
                let pattern = "%\(escaped)%"
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM conversation WHERE title LIKE ? ESCAPE '\\'
                        OR id IN (SELECT conversationID FROM message WHERE content LIKE ? ESCAPE '\\')
                        ORDER BY updatedAt DESC
                        """,
                    arguments: [pattern, pattern])
            } else {
                rows = try Row.fetchAll(db, sql: "SELECT * FROM conversation ORDER BY updatedAt DESC")
            }
            return rows.map(Self.conversation(from:))
        }
    }

    public func conversation(id: String) throws -> Conversation? {
        try dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id = ?", arguments: [id]).map(Self.conversation(from:))
        }
    }

    /// Inserts or updates a conversation.
    public func save(_ conversation: Conversation) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO conversation (id, title, createdAt, updatedAt, mode, agentMode, workspacePath, systemPrompt, modelID, approvedHosts, approvedPersonalData)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET title = excluded.title, updatedAt = excluded.updatedAt, mode = excluded.mode,
                        agentMode = excluded.agentMode, workspacePath = excluded.workspacePath, systemPrompt = excluded.systemPrompt,
                        modelID = excluded.modelID, approvedHosts = excluded.approvedHosts,
                        approvedPersonalData = excluded.approvedPersonalData
                    """,
                arguments: [
                    conversation.id, conversation.title, conversation.createdAt.timeIntervalSince1970,
                    conversation.updatedAt.timeIntervalSince1970, conversation.mode.rawValue, conversation.agentMode,
                    conversation.workspacePath, conversation.systemPrompt, conversation.modelID,
                    Self.encode(conversation.approvedHosts.sorted()),
                    Self.encode(conversation.approvedPersonalData.map(\.rawValue).sorted()),
                ])
        }
    }

    public func deleteConversation(id: String) throws {
        _ = try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM conversation WHERE id = ?", arguments: [id])
        }
    }

    // MARK: - Messages

    public func messages(conversationID: String) throws -> [StoredMessage] {
        try dbQueue.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM message WHERE conversationID = ? ORDER BY position", arguments: [conversationID]
            ).map(Self.message(from:))
        }
    }

    /// Appends a message (or replaces it if a message with the same id exists) and touches the conversation.
    public func append(_ message: ChatMessage, stats: GenerationStats? = nil, conversationID: String) throws {
        try dbQueue.write { db in
            let position =
                try Int.fetchOne(
                    db, sql: "SELECT position FROM message WHERE id = ?", arguments: [message.id.uuidString])
                ?? (try Int.fetchOne(
                    db, sql: "SELECT COALESCE(MAX(position), -1) + 1 FROM message WHERE conversationID = ?",
                    arguments: [conversationID]) ?? 0)
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO message (id, conversationID, position, role, content, reasoning, toolCalls, toolCallID, toolName, createdAt, stats)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    message.id.uuidString, conversationID, position, message.role.rawValue, message.content, message.reasoning,
                    Self.encode(message.toolCalls), message.toolCallID, message.toolName, message.createdAt.timeIntervalSince1970,
                    stats.map { Self.encode($0) },
                ])
            try db.execute(
                sql: "UPDATE conversation SET updatedAt = ? WHERE id = ?",
                arguments: [Date().timeIntervalSince1970, conversationID])
        }
    }

    /// Deletes the message with `id` and every later message (used by regenerate and edit).
    public func deleteMessages(from id: UUID, conversationID: String) throws {
        try dbQueue.write { db in
            guard
                let position = try Int.fetchOne(
                    db, sql: "SELECT position FROM message WHERE id = ? AND conversationID = ?",
                    arguments: [id.uuidString, conversationID])
            else { return }
            try db.execute(
                sql: "DELETE FROM message WHERE conversationID = ? AND position >= ?", arguments: [conversationID, position])
        }
    }

    // MARK: - Tool calls

    public func save(_ record: ToolCallRecord, conversationID: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO toolCall (conversationID, callID, record, createdAt) VALUES (?, ?, ?, ?)
                    ON CONFLICT(conversationID, callID) DO UPDATE SET record = excluded.record
                    """,
                arguments: [conversationID, record.id, Self.encode(record), record.startedAt.timeIntervalSince1970])
        }
    }

    public func toolCalls(conversationID: String) throws -> [ToolCallRecord] {
        try dbQueue.read { db in
            try String.fetchAll(
                db, sql: "SELECT record FROM toolCall WHERE conversationID = ? ORDER BY rowid", arguments: [conversationID]
            ).compactMap { Self.decode(ToolCallRecord.self, $0) }
        }
    }

    // MARK: - Allow rules

    public func allowRules() throws -> [AllowRule] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM allowRule ORDER BY createdAt").compactMap { row in
                let idText: String = row["id"]
                guard let kind = AllowRule.Kind(rawValue: row["kind"]) else { return nil }
                return AllowRule(
                    id: UUID(uuidString: idText) ?? UUID(), kind: kind, pattern: row["pattern"],
                    createdAt: Date(timeIntervalSince1970: row["createdAt"]))
            }
        }
    }

    public func add(_ rule: AllowRule) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO allowRule (id, kind, pattern, createdAt) VALUES (?, ?, ?, ?)",
                arguments: [rule.id.uuidString, rule.kind.rawValue, rule.pattern, rule.createdAt.timeIntervalSince1970])
        }
    }

    public func deleteAllowRule(id: UUID) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM allowRule WHERE id = ?", arguments: [id.uuidString])
        }
    }

    // MARK: - Scheduled tasks

    /// Scheduled tasks, oldest first. Rows a newer version wrote in a format this one can't read are skipped.
    public func scheduledTasks() throws -> [ScheduledTask] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM scheduledTask ORDER BY createdAt").compactMap { row in
                guard let schedule = Self.decode(TaskSchedule.self, row["schedule"]),
                    let access = Self.decode(TaskAccess.self, row["access"])
                else { return nil }
                let lastRun: Double? = row["lastRunAt"]
                return ScheduledTask(
                    id: row["id"], title: row["title"], prompt: row["prompt"], schedule: schedule, access: access,
                    notify: row["notify"], enabled: row["enabled"], conversationID: row["conversationID"],
                    createdAt: Date(timeIntervalSince1970: row["createdAt"]),
                    scheduleChangedAt: Date(timeIntervalSince1970: row["scheduleChangedAt"]),
                    lastRunAt: lastRun.map(Date.init(timeIntervalSince1970:)), lastResult: row["lastResult"],
                    lastRunFailed: row["lastRunFailed"])
            }
        }
    }

    /// Inserts or updates a scheduled task.
    public func save(_ task: ScheduledTask) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO scheduledTask (id, title, prompt, schedule, access, notify, enabled, conversationID, createdAt,
                        scheduleChangedAt, lastRunAt, lastResult, lastRunFailed)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET title = excluded.title, prompt = excluded.prompt, schedule = excluded.schedule,
                        access = excluded.access, notify = excluded.notify, enabled = excluded.enabled,
                        conversationID = excluded.conversationID, scheduleChangedAt = excluded.scheduleChangedAt,
                        lastRunAt = excluded.lastRunAt, lastResult = excluded.lastResult, lastRunFailed = excluded.lastRunFailed
                    """,
                arguments: [
                    task.id, task.title, task.prompt, Self.encode(task.schedule), Self.encode(task.access), task.notify,
                    task.enabled, task.conversationID, task.createdAt.timeIntervalSince1970,
                    task.scheduleChangedAt.timeIntervalSince1970, task.lastRunAt?.timeIntervalSince1970, task.lastResult,
                    task.lastRunFailed,
                ])
        }
    }

    public func deleteScheduledTask(id: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM scheduledTask WHERE id = ?", arguments: [id])
        }
    }

    // MARK: - Settings

    public func loadSettings() throws -> AppSettings {
        try dbQueue.read { db in
            let text = try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = 'app'")
            return Self.decode(AppSettings.self, text) ?? AppSettings()
        }
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO setting (key, value) VALUES ('app', ?)", arguments: [Self.encode(settings)])
        }
    }
}
