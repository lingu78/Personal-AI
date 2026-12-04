import LocalAgentCore
import LocalAgentStore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            if let id = model.selection, let session = model.session(for: id) {
                ConversationView(session: session)
                    .id(id)
            } else {
                StartView()
            }
        }
        .sheet(isPresented: $model.showOnboarding) {
            OnboardingView()
                .environment(model)
        }
        .sheet(isPresented: $model.showModelLibrary) {
            ModelLibraryView()
                .environment(model)
                .frame(minWidth: 640, idealWidth: 700, minHeight: 540, idealHeight: 640)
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

/// The model's name and load state; opens the model library.
struct ModelStatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.showModelLibrary = true
        } label: {
            HStack(spacing: 8) {
                switch model.modelState {
                case .none:
                    Image(systemName: "cpu")
                        .foregroundStyle(.secondary)
                    Text("No AI model loaded")
                        .foregroundStyle(.secondary)
                case .loading(let fraction, let name):
                    ProgressView(value: fraction)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Text("Loading \(name)…")
                        .foregroundStyle(.secondary)
                case .loaded(let loaded):
                    Image(systemName: "cpu.fill")
                        .foregroundStyle(.tint)
                    Text(loaded.displayName)
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("The AI model couldn't load")
                }
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .font(.callout)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens the model library")
    }

    private var helpText: String {
        if case .failed(let message) = model.modelState { return message }
        return String(localized: "Choose, download or remove AI models")
    }

    private var accessibilityText: String {
        switch model.modelState {
        case .none: return String(localized: "No AI model loaded")
        case .loading(let fraction, let name): return String(localized: "Loading \(name), \(Int(fraction * 100)) percent")
        case .loaded(let loaded): return String(localized: "AI model: \(loaded.displayName)")
        case .failed(let message): return String(localized: "The AI model couldn't load: \(message)")
        }
    }
}
