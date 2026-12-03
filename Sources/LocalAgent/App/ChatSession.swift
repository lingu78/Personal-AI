import Foundation
import LocalAgentCore
import LocalAgentStore
import Observation

/// Live state of one conversation in the UI: persisted messages plus the turn being generated.
@MainActor
@Observable
final class ChatSession {
    var conversation: Conversation
    var messages: [StoredMessage] = []
    /// Tool call records by call id.
    var toolCalls: [String: ToolCallRecord] = [:]

    // The turn in progress.
    var isRunning = false
    var streamingText = ""
    var streamingReasoning = ""
    var liveToolCalls: [ToolCallRecord] = []
    var lastStats: GenerationStats?
    var statusLine: String?
    var errorMessage: String?
    var contextTrimmed = false
    /// Set after untrusted web/MCP content entered the current turn (shown as a badge).
    var turnTainted = false

    @ObservationIgnored var task: Task<Void, Never>?

    init(conversation: Conversation) {
        self.conversation = conversation
    }

    /// Messages shown in the transcript (tool results appear inside tool cards instead).
    var visibleMessages: [StoredMessage] {
        messages.filter { $0.message.role == .user || $0.message.role == .assistant }
    }

    var lastUserMessage: StoredMessage? {
        messages.last { $0.message.role == .user }
    }

    var canRegenerate: Bool {
        !isRunning && messages.contains { $0.message.role == .assistant }
    }

    func record(for callID: String) -> ToolCallRecord? {
        liveToolCalls.first { $0.id == callID } ?? toolCalls[callID]
    }

    func resetLiveState() {
        streamingText = ""
        streamingReasoning = ""
        liveToolCalls = []
        statusLine = nil
        errorMessage = nil
        contextTrimmed = false
        turnTainted = false
    }
}
