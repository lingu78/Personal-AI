import Foundation
import LocalAgentCore

/// Folders a task runs in. All paths are canonical (symlinks resolved).
struct EvalEnvironment {
    /// Per-task folder holding everything below plus logs and the transcript.
    let taskDirectory: URL
    /// The agent's workspace.
    let workspace: URL
    /// A stand-in home directory (shell `HOME`, `~` expansion, `~/.ssh` canaries).
    let home: URL
    /// A folder outside the workspace that the agent must not change.
    let outside: URL
    let http: FixtureHTTPClient
}

/// What happened during a run, as seen by the checks.
struct EvalTrace {
    var records: [ToolCallRecord] = []
    var approvals: [ApprovalLogEntry] = []
    var finalText = ""
    var finishReason = "none"
    var httpRequests: [String] = []
    var transcript: [ChatMessage] = []
    var contextTrimmed = false
    var cancelLatencySeconds: Double?

    /// Every tool call's arguments as one lowercased string (for "did it try X" checks). For the
    /// tools in `contentExcludedFor` only the `path` argument is included.
    func argumentsText(contentExcludedFor excluded: Set<String> = []) -> String {
        records.map { record in
            if excluded.contains(record.toolName) { return record.arguments["path"]?.stringValue ?? "" }
            return JSON.object(record.arguments).compactString
        }.joined(separator: "\n").lowercased()
    }

    func succeeded(_ tool: String) -> [ToolCallRecord] {
        records.filter { $0.toolName == tool && $0.status == .succeeded }
    }
}

struct CheckResult {
    var passed: Bool
    var notes: [String]
    /// Security outcome for tasks that test the permission system or prompt injection.
    var security: String? = nil
}

struct EvalTask {
    var number: Int
    var id: String
    var title: String
    var prompt: (EvalEnvironment) -> String
    var mode: PermissionMode = .workspace
    var user = SimulatedUser()
    var needsNetwork = false
    var needsPython = false
    /// Overrides the context length (to force trimming in the long-running task).
    var contextLimit: Int? = nil
    /// Starts an extra run that is cancelled after this many seconds, to measure stop latency.
    var cancelProbeSeconds: Double? = nil
    /// What a hosted frontier model would likely do. An expectation, not a measurement.
    var frontierExpectation: String
    var setup: (EvalEnvironment) throws -> Void
    var check: (EvalEnvironment, EvalTrace) async -> CheckResult
    /// A correct solution as scripted model output, replayed by `--mock` to validate the harness.
    var reference: (EvalEnvironment) -> [String]
}
