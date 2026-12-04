import LocalAgentCore
import LocalAgentStore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            if let id = model.selection, let session = model.session(for: id) {
                ConversationView(session: session)
                    .id(id)
            } else {
                EmptyStateView()
            }
        }
        .sheet(isPresented: $model.showFirstRun) {
            FirstRunView()
                .environment(model)
                .frame(minWidth: 640, minHeight: 520)
        }
        .sheet(item: Binding(get: { model.approvals.current }, set: { _ in })) { request in
            ApprovalSheet(request: request)
                .environment(model)
                .interactiveDismissDisabled()
        }
        .alert(
            "Personal AI", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })
        ) {
            Button("OK") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

struct EmptyStateView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Start a conversation")
                .font(.title2)
            Text("Everything runs on this Mac. Nothing is sent anywhere unless you approve it.")
                .foregroundStyle(.secondary)
            Button("New Conversation") { model.newConversation() }
                .keyboardShortcut("n", modifiers: .command)
                .buttonStyle(.borderedProminent)
            ModelStatusView()
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Model name and load state, with a button to pick another model.
struct ModelStatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            switch model.modelState {
            case .none:
                Label("No model loaded", systemImage: "cpu")
                    .foregroundStyle(.secondary)
            case .loading(let fraction, let name):
                ProgressView(value: fraction)
                    .frame(width: 80)
                    .accessibilityLabel("Loading \(name)")
                Text("Loading \(name)…")
            case .loaded(let loaded):
                Label(loaded.displayName, systemImage: "cpu.fill")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            Button("Models…") { model.showFirstRun = true }
                .controlSize(.small)
        }
        .font(.callout)
    }
}
