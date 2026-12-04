import SwiftUI

/// The app's windows and menus. The `@main` app in App/PersonalAI.xcodeproj only hosts this,
/// so the whole UI stays in the package (testable with `xcodebuild` on the package scheme).
public struct PersonalAIScenes: Scene {
    @State private var model = AppModel()

    public init() {}

    public var body: some Scene {
        WindowGroup("Personal AI") {
            ContentView()
                .environment(model)
                .frame(minWidth: 820, minHeight: 560)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Conversation") { model.newConversation() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Conversation") {
                Button("Stop Generating") {
                    if let id = model.selection, let session = model.session(for: id) { model.stop(session) }
                }
                .keyboardShortcut(".", modifiers: .command)
                Button("Regenerate Last Answer") {
                    if let id = model.selection, let session = model.session(for: id) { model.regenerate(session) }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
