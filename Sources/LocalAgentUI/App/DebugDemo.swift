#if DEBUG
import AppKit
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
/// `PERSONAL_AI_DEMO=long` streams an answer much taller than the window instead, so the transcript
/// has to scroll while it is written. `PERSONAL_AI_DEMO_CONVERSATIONS=<n>` adds n older
/// conversations to the sidebar first. `PERSONAL_AI_DEMO_TYPE_AFTER=<seconds>` types a message
/// into the message field, one character at a time, from that long after launch (as if the user
/// starts on the next question while the answer is written). `PERSONAL_AI_DEMO_TAINT_AFTER=<seconds>`
/// marks the turn as having read web content at that time, which shows the notice above the
/// message field (as a real `fetch_url` does, without any network access).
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
        switch ProcessInfo.processInfo.environment["PERSONAL_AI_DEMO"] {
        case "no-answer": return MockEngine(script: [script[0], ""], chunkDelayNanoseconds: 40_000_000)
        case "long": return MockEngine(script: [script[0], longAnswer], chunkDelayNanoseconds: 30_000_000)
        default: return MockEngine(script: script, chunkDelayNanoseconds: 40_000_000)
        }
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

    /// A normal (closed) think, then an answer two weeks long, taller than the window.
    static var longAnswer: String {
        let days = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        var answer = "<think>The notes say to bring a coat. Now the week in Oslo.</think>Here is the week in Oslo.\n\n"
        for (index, day) in (days + days.map { "Next \($0)" }).enumerated() {
            answer += "**\(day):** \(index % 2 == 0 ? "Light sleet in the morning, then cloudy" : "Clear sky and calm"), "
            answer += "\(1 - index) °C during the day and \(-3 - index) °C at night. "
            answer += "The wind comes from the north-west at \(2 + index) m/s.\n\n"
        }
        answer += "**Your notes:** “Oslo: bring a warm coat and gloves.”\n\n"
        answer += "It gets colder every day, so the coat is a good idea. Gloves too: from Thursday the nights are well below zero, "
        answer += "and the wind makes it feel colder than the thermometer says."
        return answer
    }

    static let typedText = "And in Bergen?"

    static let notes = "Oslo: bring a warm coat and gloves.\n"

    /// Types `typedText` into the focused text field of the main window, one character at a time,
    /// the way key presses reach it.
    @MainActor
    static func typeIntoFocusedField() async {
        for character in typedText {
            let window = NSApplication.shared.windows.first { $0.isVisible && $0.firstResponder is NSTextView }
            (window?.firstResponder as? NSTextView)?.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }
}

extension AppModel {
    /// Starts the scripted conversation in a new conversation with a throwaway folder.
    func startDebugDemo() {
        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Demo", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? DebugDemo.notes.write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        modelState = .loaded(LoadedModel(id: "demo", displayName: "Demo model (scripted)", directory: folder, contextLength: 32_768))
        showOnboarding = false
        let environment = ProcessInfo.processInfo.environment
        let older = Int(environment["PERSONAL_AI_DEMO_CONVERSATIONS"] ?? "") ?? 0
        for index in 0..<older {
            let conversation = newConversation()
            rename(conversation.id, to: ["What's on my calendar today and tomorrow?", "Summarize the emails I received", "Calendar"][index % 3])
        }
        let conversation = newConversation()
        guard let session = session(for: conversation.id) else { return }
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
        if let taintAfter = environment["PERSONAL_AI_DEMO_TAINT_AFTER"].flatMap(Double.init) {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(taintAfter * 1_000_000_000))
                session.turnTainted = true
            }
        }
        if let typeAfter = environment["PERSONAL_AI_DEMO_TYPE_AFTER"].flatMap(Double.init) {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(typeAfter * 1_000_000_000))
                await DebugDemo.typeIntoFocusedField()
            }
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
