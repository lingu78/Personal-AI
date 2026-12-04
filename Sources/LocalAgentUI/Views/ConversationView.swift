import LocalAgentCore
import LocalAgentStore
import SwiftUI

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    @State private var draft = ""
    @State private var showingSystemPrompt = false
    @State private var editingLastMessage = false

    var body: some View {
        VStack(spacing: 0) {
            ConversationHeader(session: session, showingSystemPrompt: $showingSystemPrompt)
            Divider()
            TranscriptView(session: session, onEditLast: { editingLastMessage = true })
            if let error = session.errorMessage {
                ErrorBanner(message: error) { session.errorMessage = nil }
            }
            ComposerView(session: session, draft: $draft)
            FooterView(session: session)
        }
        .sheet(isPresented: $editingLastMessage) {
            EditMessageSheet(original: session.lastUserMessage?.message.content ?? "") { text in
                model.editLastUserMessage(session, to: text)
            }
        }
        .navigationTitle(session.conversation.title)
    }
}

// MARK: - Header

struct ConversationHeader: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    @Binding var showingSystemPrompt: Bool

    var body: some View {
        HStack(spacing: 12) {
            Picker("Mode", selection: Binding(get: { session.conversation.agentMode }, set: { value in model.update(session) { $0.agentMode = value } })) {
                Text("Chat").tag(false)
                Text("Agent").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 140)
            .labelsHidden()
            .help("Chat answers from the model only. Agent can use tools (files, shell, web).")
            .accessibilityLabel("Conversation type")

            if session.conversation.agentMode {
                Picker("Permissions", selection: Binding(get: { session.conversation.mode }, set: { value in model.update(session) { $0.mode = value } })) {
                    ForEach(PermissionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .frame(width: 170)
                .help(session.conversation.mode.explanation)
                .accessibilityLabel("Permission mode")

                Button {
                    model.chooseWorkspace(for: session)
                } label: {
                    Label(workspaceLabel, systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(session.conversation.workspacePath ?? "Choose the folder the agent works in")
                .accessibilityLabel("Workspace: \(workspaceLabel)")
                .disabled(session.isRunning)
            }
            Spacer()
            if session.turnTainted {
                Label("Untrusted content in this turn", systemImage: "exclamationmark.shield")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Web or MCP content was read in this turn. Shell commands and file writes now always ask for approval.")
            }
            Button {
                showingSystemPrompt = true
            } label: {
                Label("System Prompt", systemImage: "text.badge.star")
            }
            .help("Instructions for this conversation")
            .popover(isPresented: $showingSystemPrompt, arrowEdge: .bottom) {
                SystemPromptEditor(initial: session.conversation.systemPrompt ?? "") { text in
                    model.update(session) { $0.systemPrompt = text.isEmpty ? nil : text }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var workspaceLabel: String {
        guard let path = session.conversation.workspacePath else { return "No workspace" }
        return (path as NSString).lastPathComponent
    }
}

struct SystemPromptEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    let onSave: (String) -> Void

    init(initial: String, onSave: @escaping (String) -> Void) {
        _text = State(initialValue: initial)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("System prompt for this conversation")
                .font(.headline)
            Text("In agent mode this is added to Personal AI's own rules; it cannot turn off the permission checks.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(width: 420, height: 180)
                .border(Color.secondary.opacity(0.3))
                .accessibilityLabel("System prompt")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    onSave(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }
}

// MARK: - Transcript

struct TranscriptView: View {
    let session: ChatSession
    let onEditLast: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(session.visibleMessages) { stored in
                        MessageView(
                            stored: stored, session: session,
                            isLastUserMessage: stored.id == session.lastUserMessage?.id && !session.isRunning,
                            onEdit: onEditLast)
                    }
                    if session.isRunning {
                        LiveTurnView(session: session)
                    }
                    if !session.isRunning, session.canRegenerate {
                        RegenerateBar(session: session)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .frame(maxWidth: 860)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: session.streamingText) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.messages.count) { _, _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: session.liveToolCalls.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }
}

struct RegenerateBar: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession

    var body: some View {
        HStack {
            Button {
                model.regenerate(session)
            } label: {
                Label("Regenerate", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Generate the last answer again (⇧⌘R)")
            if let stats = session.messages.last(where: { $0.message.role == .assistant })?.stats {
                Text(String(format: "%.1f tokens/s · %d tokens", stats.tokensPerSecond, stats.completionTokens))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
            Spacer()
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.borderless)
        }
        .padding(10)
        .background(Color.red.opacity(0.1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Error: \(message)")
    }
}

struct EditMessageSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    let onSubmit: (String) -> Void

    init(original: String, onSubmit: @escaping (String) -> Void) {
        _text = State(initialValue: original)
        self.onSubmit = onSubmit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Edit message")
                .font(.headline)
            Text("The answer to this message is replaced.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .frame(minWidth: 480, minHeight: 160)
                .border(Color.secondary.opacity(0.3))
                .accessibilityLabel("Message text")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Send") {
                    onSubmit(text)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
    }
}

// MARK: - Composer and footer

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    @Binding var draft: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 8)
                        .accessibilityHidden(true)
                }
                TextEditor(text: $draft)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 36, maxHeight: 160)
                    .fixedSize(horizontal: false, vertical: true)
                    .focused($focused)
                    .accessibilityLabel("Message")
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                        submit()
                        return .handled
                    }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.25)))

            if session.isRunning {
                Button {
                    model.stop(session)
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 26))
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(".", modifiers: .command)
                .help("Stop (⌘.)")
                .accessibilityLabel("Stop generating")
            } else {
                Button {
                    submit()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 26))
                }
                .buttonStyle(.borderless)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.modelState.loadedModel == nil)
                .help("Send (Return). Shift-Return for a new line.")
                .accessibilityLabel("Send message")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .onAppear { focused = true }
    }

    private var placeholder: String {
        if model.modelState.loadedModel == nil { return "Load a model to start…" }
        return session.conversation.agentMode ? "Ask the agent to do something…" : "Message…"
    }

    private func submit() {
        guard !session.isRunning, model.modelState.loadedModel != nil else { return }
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        model.send(text, in: session)
    }
}

struct FooterView: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession

    var body: some View {
        HStack(spacing: 14) {
            if let status = session.statusLine {
                Text(status)
            }
            if session.contextTrimmed {
                Label("Older messages trimmed to fit the context", systemImage: "scissors")
            }
            Spacer()
            if let stats = session.lastStats {
                Text(String(format: "%.1f tok/s", stats.tokensPerSecond))
                    .help(String(format: "Prompt: %d tokens at %.0f tok/s", stats.promptTokens, stats.promptTokensPerSecond))
                Text("\(stats.promptTokens + stats.completionTokens) tokens")
            }
            Text("Memory \(formatGB(model.memory.active)) (peak \(formatGB(model.memory.peak)))")
                .help("MLX memory in use; cache \(formatGB(model.memory.cache))")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
    }

    private func formatGB(_ bytes: Int) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }
}
