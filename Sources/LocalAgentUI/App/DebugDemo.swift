#if DEBUG
import Foundation
import LocalAgentCore

/// Debug builds only: `PERSONAL_AI_DEMO=1` plays a scripted conversation with `MockEngine` (no
/// model, no network): thinking, a shell command that takes four seconds, then an answer the
/// model leaves inside its thinking (the Qwen3.5 case). Capture it at different moments with
/// `PERSONAL_AI_SNAPSHOT` and `PERSONAL_AI_SNAPSHOT_DELAY`.
///
/// `PERSONAL_AI_DEMO_MODE=workspace` runs it in “Free in Chosen Folder”, where the command needs
/// approval; `PERSONAL_AI_DEMO_APPROVE_AFTER=<seconds>` then answers Allow Once after that long,
/// so the approval window and what follows it can be captured too.
///
/// It only runs with `CFFIXED_USER_HOME` set to a throwaway folder, so it never touches the real
/// conversations, settings or audit log.
enum DebugDemo {
    static var isRequested: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["PERSONAL_AI_DEMO"] != nil && environment["CFFIXED_USER_HOME"] != nil
    }

    /// `PERSONAL_AI_DEMO=no-answer` ends the turn without any answer instead.
    static func engine() -> MockEngine {
        let noAnswer = ProcessInfo.processInfo.environment["PERSONAL_AI_DEMO"] == "no-answer"
        return MockEngine(script: noAnswer ? [script[0], ""] : script, chunkDelayNanoseconds: 40_000_000)
    }

    static let prompt = "What's the weather in Oslo, and what do my notes say?"

    static let script: [String] = [
        "<think>The user asks about the weather in Oslo and their notes. I'll look at the notes in the folder first.</think>"
            + #"<tool_call>{"name": "run_shell", "arguments": {"command": "sleep 4; cat notes.txt"}}</tool_call>"#,
        """
        <think>Here is the weather in Oslo and what your notes say.

        **Right now:** 1 °C, light sleet, wind 1 m/s from the south-east.

        | Day | Weather | Max / min |
        |---|---|---|
        | Today | Light sleet, then cloudy | 1 °C / 0 °C |
        | Thursday | Clear sky | 1 °C / −4 °C |
        | Friday | Partly cloudy | 1 °C / −3 °C |
        | Saturday | Clear sky | −3 °C / −5 °C |

        **Your notes:** “Oslo: bring a warm coat and gloves.”

        It will get colder over the weekend, so the coat is a good idea.
        """,
    ]

    static let notes = "Oslo: bring a warm coat and gloves.\n"
}

extension AppModel {
    /// Starts the scripted conversation in a new conversation with a throwaway folder.
    func startDebugDemo() {
        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Demo", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? DebugDemo.notes.write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        modelState = .loaded(LoadedModel(id: "demo", displayName: "Demo model (scripted)", directory: folder, contextLength: 32_768))
        showOnboarding = false
        let conversation = newConversation()
        guard let session = session(for: conversation.id) else { return }
        let environment = ProcessInfo.processInfo.environment
        let mode = environment["PERSONAL_AI_DEMO_MODE"].flatMap(PermissionMode.init(rawValue:)) ?? .auto
        update(session) {
            $0.mode = mode
            $0.workspacePath = folder.path
        }
        let delay = Double(environment["PERSONAL_AI_DEMO_DELAY"] ?? "") ?? 1
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            self?.send(DebugDemo.prompt, in: session)
        }
        if let approveAfter = environment["PERSONAL_AI_DEMO_APPROVE_AFTER"].flatMap(Double.init) {
            Task { [weak self] in
                while let self {
                    if let request = self.approvals.current {
                        try? await Task.sleep(nanoseconds: UInt64(approveAfter * 1_000_000_000))
                        self.approvals.answer(request.id, with: .allowOnce)
                    }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
    }
}
#endif
