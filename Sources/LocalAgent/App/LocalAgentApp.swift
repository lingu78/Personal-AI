import AppKit
import SwiftUI

@main
struct LocalAgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("LocalAgent") {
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

/// Makes the SwiftPM executable behave like a regular app (Dock icon, menu bar, focus).
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
