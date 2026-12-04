import Foundation
import GRDB
import XCTest

@testable import LocalAgentCore
@testable import LocalAgentStore

final class ConversationStoreTests: XCTestCase {
    func makeStore() throws -> ConversationStore { try ConversationStore() }

    func testConversationRoundTripAndUpsert() throws {
        let store = try makeStore()
        var conversation = Conversation(
            title: "First", mode: .ask, agentMode: true, workspacePath: "/tmp/ws", systemPrompt: "Be brief",
            modelID: "mlx-community/x", approvedHosts: ["b.example", "a.example"])
        try store.save(conversation)
        let loaded = try XCTUnwrap(store.conversation(id: conversation.id))
        XCTAssertEqual(loaded.title, "First")
        XCTAssertEqual(loaded.mode, .ask)
        XCTAssertEqual(loaded.workspacePath, "/tmp/ws")
        XCTAssertEqual(loaded.systemPrompt, "Be brief")
        XCTAssertEqual(Set(loaded.approvedHosts), ["a.example", "b.example"])

        conversation.title = "Renamed"
        conversation.agentMode = false
        conversation.systemPrompt = nil
        try store.save(conversation)
        let updated = try XCTUnwrap(store.conversation(id: conversation.id))
        XCTAssertEqual(updated.title, "Renamed")
        XCTAssertFalse(updated.agentMode)
        XCTAssertNil(updated.systemPrompt)
        XCTAssertEqual(try store.conversations().count, 1)
    }

    func testApprovedPersonalDataRoundTrip() throws {
        let store = try makeStore()
        var conversation = Conversation(title: "Mail", approvedPersonalData: [.mail, .calendar])
        try store.save(conversation)
        XCTAssertEqual(Set(try XCTUnwrap(store.conversation(id: conversation.id)).approvedPersonalData), [.mail, .calendar])
        conversation.approvedPersonalData = []
        try store.save(conversation)
        XCTAssertEqual(try XCTUnwrap(store.conversation(id: conversation.id)).approvedPersonalData, [])
    }

    /// A database written by a version with only the v1 schema opens, migrates and keeps its rows.
    func testMigrationFromV1KeepsConversations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v1-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let queue = try DatabaseQueue(path: url.path)
            try ConversationStore.migrator.migrate(queue, upTo: "v1")
            try queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO conversation (id, title, createdAt, updatedAt, mode, agentMode, approvedHosts)
                        VALUES ('old', 'Old chat', 1, 2, 'ask', 1, '["example.com"]')
                        """)
            }
        }
        let store = try ConversationStore(url: url)
        let loaded = try XCTUnwrap(store.conversation(id: "old"))
        XCTAssertEqual(loaded.title, "Old chat")
        XCTAssertEqual(loaded.approvedHosts, ["example.com"])
        XCTAssertEqual(loaded.approvedPersonalData, [])
    }

    func testConversationsAreOrderedByUpdate() throws {
        let store = try makeStore()
        let old = Conversation(title: "Old", updatedAt: Date(timeIntervalSince1970: 1_000))
        let new = Conversation(title: "New", updatedAt: Date(timeIntervalSince1970: 2_000))
        try store.save(old)
        try store.save(new)
        XCTAssertEqual(try store.conversations().map(\.title), ["New", "Old"])
        // Appending a message touches the conversation.
        try store.append(.user("hello"), conversationID: old.id)
        XCTAssertEqual(try store.conversations().map(\.title), ["Old", "New"])
    }

    func testMessagesKeepOrderAndFields() throws {
        let store = try makeStore()
        let conversation = Conversation()
        try store.save(conversation)
        let call = AgentToolCall(id: "call_1", name: "read_file", arguments: ["path": "a.txt"])
        var assistant = ChatMessage.assistant("Let me look.", toolCalls: [call])
        assistant.reasoning = "Need the file."
        let stats = GenerationStats(promptTokens: 10, completionTokens: 5, promptSeconds: 0.5, generationSeconds: 1, stopReason: "stop")
        try store.append(.user("read a.txt"), conversationID: conversation.id)
        try store.append(assistant, stats: stats, conversationID: conversation.id)
        try store.append(.tool("contents", callID: "call_1", name: "read_file"), conversationID: conversation.id)

        let messages = try store.messages(conversationID: conversation.id)
        XCTAssertEqual(messages.map(\.message.role), [.user, .assistant, .tool])
        XCTAssertEqual(messages[1].message.toolCalls, [call])
        XCTAssertEqual(messages[1].message.reasoning, "Need the file.")
        XCTAssertEqual(messages[1].stats?.completionTokens, 5)
        XCTAssertEqual(messages[2].message.toolCallID, "call_1")
        XCTAssertEqual(messages[2].message.toolName, "read_file")
        XCTAssertEqual(messages[1].id, assistant.id)
    }

    func testAppendingSameIDReplacesInPlace() throws {
        let store = try makeStore()
        let conversation = Conversation()
        try store.save(conversation)
        var draft = ChatMessage.assistant("partial")
        try store.append(.user("q"), conversationID: conversation.id)
        try store.append(draft, conversationID: conversation.id)
        try store.append(.user("next"), conversationID: conversation.id)
        draft.content = "complete"
        try store.append(draft, conversationID: conversation.id)
        let contents = try store.messages(conversationID: conversation.id).map(\.message.content)
        XCTAssertEqual(contents, ["q", "complete", "next"])
    }

    func testDeleteMessagesFromTruncatesTail() throws {
        let store = try makeStore()
        let conversation = Conversation()
        try store.save(conversation)
        let messages: [ChatMessage] = [.user("1"), .assistant("2"), .user("3"), .assistant("4")]
        for message in messages { try store.append(message, conversationID: conversation.id) }
        try store.deleteMessages(from: messages[2].id, conversationID: conversation.id)
        XCTAssertEqual(try store.messages(conversationID: conversation.id).map(\.message.content), ["1", "2"])
        // An unknown id deletes nothing.
        try store.deleteMessages(from: UUID(), conversationID: conversation.id)
        XCTAssertEqual(try store.messages(conversationID: conversation.id).count, 2)
    }

    func testSearchMatchesTitleAndContentAndEscapesWildcards() throws {
        let store = try makeStore()
        let a = Conversation(title: "Trip planning")
        let b = Conversation(title: "Code review")
        let c = Conversation(title: "100% done")
        for conversation in [a, b, c] { try store.save(conversation) }
        try store.append(.user("What about the Kyoto itinerary?"), conversationID: b.id)

        XCTAssertEqual(try store.conversations(search: "trip").map(\.id), [a.id])
        XCTAssertEqual(try store.conversations(search: "kyoto").map(\.id), [b.id])
        XCTAssertEqual(try store.conversations(search: "%").map(\.id), [c.id], "% is literal, not a wildcard")
        XCTAssertEqual(try store.conversations(search: "_").count, 0, "_ is literal, not a wildcard")
        XCTAssertEqual(try store.conversations(search: "  ").count, 3)
    }

    func testDeletingConversationCascades() throws {
        let store = try makeStore()
        let conversation = Conversation()
        try store.save(conversation)
        try store.append(.user("hi"), conversationID: conversation.id)
        var record = ToolCallRecord(call: AgentToolCall(id: "c1", name: "list_dir", arguments: [:]))
        record.status = .succeeded
        try store.save(record, conversationID: conversation.id)
        try store.deleteConversation(id: conversation.id)
        XCTAssertNil(try store.conversation(id: conversation.id))
        XCTAssertTrue(try store.messages(conversationID: conversation.id).isEmpty)
        XCTAssertTrue(try store.toolCalls(conversationID: conversation.id).isEmpty)
    }

    func testToolCallRecordsUpsert() throws {
        let store = try makeStore()
        let conversation = Conversation()
        try store.save(conversation)
        var record = ToolCallRecord(call: AgentToolCall(id: "c1", name: "run_shell", arguments: ["command": "ls"]))
        try store.save(record, conversationID: conversation.id)
        record.status = .succeeded
        record.result = ToolResult(content: "a.txt", isUntrusted: true)
        try store.save(record, conversationID: conversation.id)
        let records = try store.toolCalls(conversationID: conversation.id)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].status, .succeeded)
        XCTAssertEqual(records[0].result?.content, "a.txt")
        XCTAssertEqual(records[0].arguments["command"], "ls")
    }

    func testAllowRules() throws {
        let store = try makeStore()
        let rule = AllowRule(kind: .shell, pattern: "git status")
        try store.add(rule)
        try store.add(AllowRule(kind: .shell, pattern: "git status"))  // duplicate pattern is ignored
        try store.add(AllowRule(kind: .host, pattern: "docs.swift.org"))
        let rules = try store.allowRules()
        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules.first?.id, rule.id)
        try store.deleteAllowRule(id: rule.id)
        XCTAssertEqual(try store.allowRules().map(\.pattern), ["docs.swift.org"])
    }

    func testSettingsRoundTrip() throws {
        let store = try makeStore()
        XCTAssertEqual(try store.loadSettings(), AppSettings(), "defaults before anything is saved")
        var settings = AppSettings()
        settings.selectedModelID = "mlx-community/test"
        settings.defaultMode = .ask
        settings.serverPort = 9999
        settings.tools.shellTimeoutSeconds = 30
        settings.mcpServers = [MCPServerConfig(name: "files", command: "npx", arguments: ["-y", "server"])]
        try store.saveSettings(settings)
        XCTAssertEqual(try store.loadSettings(), settings)
    }

    func testFileBackedStoreIsPrivateAndPersists() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("db.sqlite")
        let conversation = Conversation(title: "Persisted")
        do {
            let store = try ConversationStore(url: url)
            try store.save(conversation)
        }
        let reopened = try ConversationStore(url: url)
        XCTAssertEqual(try reopened.conversation(id: conversation.id)?.title, "Persisted")
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
    }

    // MARK: Scheduled tasks

    func sampleTask(conversationID: String? = nil) throws -> ScheduledTask {
        ScheduledTask(
            title: "Morning calendar", prompt: "Summarize today's calendar.",
            schedule: TaskSchedule(
                times: [try XCTUnwrap(TimeOfDay(hour: 7, minute: 0)), try XCTUnwrap(TimeOfDay(hour: 21, minute: 30))],
                weekdays: [.monday, .friday]),
            access: .personalData([.calendar, .mail]), notify: false, conversationID: conversationID,
            createdAt: Date(timeIntervalSince1970: 1_000), scheduleChangedAt: Date(timeIntervalSince1970: 2_000))
    }

    func testScheduledTaskRoundTripUpdateAndDelete() throws {
        let store = try makeStore()
        var task = try sampleTask()
        try store.save(task)
        XCTAssertEqual(try store.scheduledTasks(), [task])

        task.access = .websites(["smhi.se"])
        task.enabled = false
        task.lastRunAt = Date(timeIntervalSince1970: 3_000)
        task.lastResult = "Sunny."
        task.lastRunFailed = true
        try store.save(task)
        XCTAssertEqual(try store.scheduledTasks(), [task])

        try store.deleteScheduledTask(id: task.id)
        XCTAssertEqual(try store.scheduledTasks(), [])
    }

    func testDeletingTheConversationKeepsTheTask() throws {
        let store = try makeStore()
        let conversation = Conversation(title: "Morning calendar")
        try store.save(conversation)
        let task = try sampleTask(conversationID: conversation.id)
        try store.save(task)
        try store.deleteConversation(id: conversation.id)
        let loaded = try XCTUnwrap(store.scheduledTasks().first)
        XCTAssertEqual(loaded.id, task.id)
        XCTAssertNil(loaded.conversationID)
    }

    /// A database from the version before scheduled tasks (v2) opens, migrates and keeps its rows.
    func testMigrationFromV2KeepsConversations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("v2-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let queue = try DatabaseQueue(path: url.path)
            try ConversationStore.migrator.migrate(queue, upTo: "v2")
            try queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO conversation (id, title, createdAt, updatedAt, mode, agentMode, approvedHosts, approvedPersonalData)
                        VALUES ('old', 'Old chat', 1, 2, 'ask', 1, '[]', '["calendar"]')
                        """)
            }
        }
        let store = try ConversationStore(url: url)
        let loaded = try XCTUnwrap(store.conversation(id: "old"))
        XCTAssertEqual(loaded.title, "Old chat")
        XCTAssertEqual(loaded.approvedPersonalData, [.calendar])
        XCTAssertEqual(try store.scheduledTasks(), [])
        try store.save(try sampleTask(conversationID: "old"))
        XCTAssertEqual(try store.scheduledTasks().first?.conversationID, "old")
    }
}
