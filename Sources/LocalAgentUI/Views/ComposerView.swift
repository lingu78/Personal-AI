import LocalAgentCore
import SwiftUI

/// The floating glass message field at the bottom of the window.
struct ComposerView<Accessory: View>: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: String
    var isRunning = false
    let onSend: (String) -> Void
    var onStop: () -> Void = {}
    @ViewBuilder var accessory: () -> Accessory
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            accessory()
            TextField(placeholder, text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineLimit(1...10)
                .focused($focused)
                .onSubmit(submit)
                .padding(.vertical, 7)
                .padding(.leading, 4)
                .accessibilityLabel("Message")
                .help("Return sends. Option-Return starts a new line.")
            if isRunning {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .help("Stop (⌘.)")
                .accessibilityLabel("Stop")
            } else {
                Button(action: submit) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(!canSend)
                .help("Send (Return)")
                .accessibilityLabel("Send")
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .onAppear { focused = true }
    }

    private var placeholder: String {
        switch model.modelState {
        case .loaded: return String(localized: "Ask anything")
        case .loading: return String(localized: "The AI model is loading…")
        case .none, .failed: return String(localized: "Choose an AI model to start")
        }
    }

    private var canSend: Bool {
        model.modelState.loadedModel != nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        guard !isRunning, canSend else { return }
        let text = draft
        draft = ""
        onSend(text)
    }
}

extension ComposerView where Accessory == EmptyView {
    init(draft: Binding<String>, isRunning: Bool = false, onSend: @escaping (String) -> Void, onStop: @escaping () -> Void = {}) {
        self.init(draft: draft, isRunning: isRunning, onSend: onSend, onStop: onStop, accessory: { EmptyView() })
    }
}

/// The greeting and suggestion buttons shown before the first message.
struct GreetingView: View {
    @Environment(AppModel.self) private var model
    let onSuggestion: (Suggestion) -> Void

    struct Suggestion: Identifiable {
        let id = UUID()
        let title: String
        let symbol: String
        let prompt: String
        /// False: the prompt is put in the message field to be completed.
        let sendsImmediately: Bool
    }

    static var suggestions: [Suggestion] {
        [
            Suggestion(
                title: String(localized: "Summarize my latest email"), symbol: "envelope",
                prompt: String(localized: "Summarize the emails I received in the last two days. Group them by what needs an answer."),
                sendsImmediately: true),
            Suggestion(
                title: String(localized: "What's on my calendar today?"), symbol: "calendar",
                prompt: String(localized: "What's on my calendar today and tomorrow?"), sendsImmediately: true),
            Suggestion(
                title: String(localized: "Find a file"), symbol: "doc.text.magnifyingglass",
                prompt: String(localized: "Help me find a file on my Mac. It's about "), sendsImmediately: false),
            Suggestion(
                title: String(localized: "Help me write something"), symbol: "pencil.line",
                prompt: String(localized: "Help me write "), sendsImmediately: false),
        ]
    }

    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.31, green: 0.42, blue: 1.0), Color(red: 0.54, green: 0.30, blue: 1.0)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .symbolEffect(.breathe, options: .nonRepeating)
                    .accessibilityHidden(true)
                Text(greeting)
                    .font(.system(size: 28, weight: .semibold))
                    .multilineTextAlignment(.center)
                Text("Runs privately on this Mac. Nothing leaves it unless you allow it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            GlassEffectContainer(spacing: 12) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(Self.suggestions) { suggestion in
                        Button {
                            onSuggestion(suggestion)
                        } label: {
                            Label(suggestion.title, systemImage: suggestion.symbol)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                        .disabled(model.modelState.loadedModel == nil)
                    }
                }
            }
            .frame(maxWidth: 520)
        }
        .padding(32)
    }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<10: return String(localized: "Good morning! What can I help with?")
        case 18..<24: return String(localized: "Good evening! What can I help with?")
        default: return String(localized: "What can I help with?")
        }
    }
}

/// Shown when no conversation is selected: greeting, suggestions and a message field that
/// starts a new conversation.
struct StartView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            GreetingView { suggestion in
                if suggestion.sendsImmediately {
                    model.startConversation(with: suggestion.prompt)
                } else {
                    draft = suggestion.prompt
                }
            }
            Spacer(minLength: 0)
            ComposerView(draft: $draft) { text in
                model.startConversation(with: text)
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Personal AI")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.newConversation()
                } label: {
                    Label("New Conversation", systemImage: "square.and.pencil")
                }
                .help("New conversation (⌘N)")
            }
        }
    }
}
