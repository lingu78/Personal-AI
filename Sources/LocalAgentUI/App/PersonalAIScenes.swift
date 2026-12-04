import AppKit
import SwiftUI

/// The app's windows and menus. The `@main` app in App/PersonalAI.xcodeproj only hosts this,
/// so the whole UI stays in the package (testable with `xcodebuild` on the package scheme).
public struct PersonalAIScenes: Scene {
    @State private var model = AppModel()

    static let mainWindowID = "main"

    public init() {}

    public var body: some Scene {
        WindowGroup("Personal AI", id: Self.mainWindowID) {
            Group {
                #if DEBUG
                if let screen = ProcessInfo.processInfo.environment["PERSONAL_AI_PREVIEW"] {
                    DebugPreviewView(screen: screen)
                } else {
                    ContentView()
                }
                #else
                ContentView()
                #endif
            }
            .environment(model)
            .frame(minWidth: 760, minHeight: 540)
        }
        .defaultSize(width: 1080, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Conversation") { model.newConversation() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Conversation") {
                Button("Stop") {
                    if let session = selectedSession { model.stop(session) }
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(selectedSession?.isRunning != true)
                Button("Try Again") {
                    if let session = selectedSession { model.regenerate(session) }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(selectedSession?.canRegenerate != true)
                Divider()
                Button("Choose Folder…") {
                    if let session = selectedSession { model.chooseWorkspace(for: session) }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(selectedSession == nil || selectedSession?.isRunning == true)
                Divider()
                Button("AI Models…") { model.showModelLibrary = true }
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }

        // Shown while there are active scheduled tasks, so Personal AI can keep running (and be
        // quit) with its window closed.
        MenuBarExtra(
            "Personal AI", systemImage: "sparkles",
            isInserted: Binding(get: { model.hasEnabledTasks }, set: { _ in })
        ) {
            MenuBarContent()
                .environment(model)
        }
    }

    @MainActor private var selectedSession: ChatSession? {
        model.selection.flatMap { model.session(for: $0) }
    }
}

/// The menu bar menu: open the app, what runs next, quit.
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open Personal AI") { show() }
        Button("Scheduled Tasks…") {
            model.selection = AppModel.scheduledTasksSelection
            show()
        }
        Divider()
        if let id = model.runningScheduledTaskID, let task = model.scheduledTasks.first(where: { $0.id == id }) {
            Text("Running “\(task.title)”…")
        }
        if let next = model.nextScheduledRun {
            Text("Next: \(next.task.title), \(Formatting.scheduledDate(next.date))")
        }
        Divider()
        Button("Quit Personal AI") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func show() {
        model.openMainWindow = { openWindow(id: PersonalAIScenes.mainWindowID) }
        model.showMainWindow()
    }
}
