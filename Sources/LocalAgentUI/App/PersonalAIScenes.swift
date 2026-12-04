import SwiftUI

/// The app's windows and menus. The `@main` app in App/PersonalAI.xcodeproj only hosts this,
/// so the whole UI stays in the package (testable with `xcodebuild` on the package scheme).
public struct PersonalAIScenes: Scene {
    @State private var model = AppModel()

    public init() {}

    public var body: some Scene {
        WindowGroup("Personal AI") {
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
    }

    @MainActor private var selectedSession: ChatSession? {
        model.selection.flatMap { model.session(for: $0) }
    }
}
