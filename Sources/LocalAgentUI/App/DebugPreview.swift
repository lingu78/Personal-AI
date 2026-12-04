#if DEBUG
import Foundation
import LocalAgentCore
import SwiftUI

/// Debug builds only: `PERSONAL_AI_PREVIEW=<screen>` shows one screen in the main window instead
/// of the conversation UI, so it can be captured with `PERSONAL_AI_SNAPSHOT` (sheets can't be).
/// Screens: onboarding, onboarding-model, onboarding-access, onboarding-done, library, settings,
/// settings-access, settings-advanced, approval, approval-danger, access.
struct DebugPreviewView: View {
    @Environment(AppModel.self) private var model
    let screen: String

    var body: some View {
        switch screen {
        case "onboarding": OnboardingView(initialStep: .welcome)
        case "onboarding-model": OnboardingView(initialStep: .model)
        case "onboarding-access": OnboardingView(initialStep: .access)
        case "onboarding-done": OnboardingView(initialStep: .done)
        case "library": ModelLibraryView()
        case "settings": GeneralSettings()
        case "settings-access": AccessSettings()
        case "settings-advanced": AdvancedSettings()
        case "approval": ApprovalSheet(request: Self.sampleRequest(dangerous: false))
        case "approval-danger": ApprovalSheet(request: Self.sampleRequest(dangerous: true))
        case "access":
            if let conversation = model.conversations.first, let session = model.session(for: conversation.id) {
                AccessPopover(session: session)
            }
        default: Text(verbatim: "Unknown preview \(screen)")
        }
    }

    static func sampleRequest(dangerous: Bool) -> ApprovalRequest {
        if dangerous {
            return ApprovalRequest(
                conversationID: "preview", toolCallID: "1", toolName: "run_shell",
                arguments: ["command": .string("rm -rf ~/Documents/Old\\ Projects")],
                summary: "Run `rm -rf ~/Documents/Old\\ Projects`",
                actions: [.shell(command: "rm -rf ~/Documents/Old\\ Projects", workingDirectory: "/Users/example")],
                preview: .command(command: "rm -rf ~/Documents/Old\\ Projects", workingDirectory: "/Users/example"),
                reason: "Deletes need approval in every mode", dangers: [DangerFlag(.delete, "rm -rf")], suggestedRule: nil)
        }
        return ApprovalRequest(
            conversationID: "preview", toolCallID: "2", toolName: "write_file",
            arguments: ["path": .string("/Users/example/Documents/Shopping list.txt"), "content": .string("Milk\nBread\nCoffee\n")],
            summary: "Create /Users/example/Documents/Shopping list.txt",
            actions: [.write(path: "/Users/example/Documents/Shopping list.txt", existingSize: nil)],
            preview: .fileWrite(path: "/Users/example/Documents/Shopping list.txt", content: "Milk\nBread\nCoffee\n", isNew: true),
            reason: "Writes need approval in Ask mode", dangers: [], suggestedRule: nil)
    }
}
#endif
