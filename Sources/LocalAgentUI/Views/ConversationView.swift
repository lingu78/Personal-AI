import LocalAgentCore
import LocalAgentStore
import SwiftUI

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(showTechnicalDetailsKey) private var showTechnical = false
    let session: ChatSession
    @State private var draft = ""
    @State private var editingLastMessage = false
    @State private var showingInstructions = false
    @State private var showingAccess = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmingDelete = false

    var body: some View {
        TranscriptView(
            session: session,
            onEditLast: { editingLastMessage = true },
            onSuggestion: { suggestion in
                if suggestion.sendsImmediately {
                    model.send(suggestion.prompt, in: session)
                } else {
                    draft = suggestion.prompt
                }
            }
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let error = session.errorMessage {
                    NoticeBanner(symbol: "exclamationmark.triangle.fill", tint: .orange, text: error) {
                        session.errorMessage = nil
                    }
                }
                if session.turnTainted && session.isRunning {
                    NoticeBanner(
                        symbol: "checkmark.shield.fill", tint: .yellow,
                        text: String(localized: "Content from the internet was read. Until this answer is done, Personal AI asks before changing anything."),
                        onDismiss: nil)
                }
                ComposerView(
                    draft: $draft, isRunning: session.isRunning,
                    onSend: { model.send($0, in: session) },
                    onStop: { model.stop(session) })
                if showTechnical {
                    TechnicalStatsLine(session: session)
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(session.conversation.title)
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAccess.toggle()
                } label: {
                    Label(session.conversation.mode.friendlyTitle, systemImage: session.conversation.mode.symbol)
                        .labelStyle(.titleAndIcon)
                }
                .help("What Personal AI may do in this conversation")
                .popover(isPresented: $showingAccess, arrowEdge: .bottom) {
                    AccessPopover(session: session)
                        .environment(model)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Rename…") {
                        renameText = session.conversation.title
                        renaming = true
                    }
                    Button("Custom Instructions…") { showingInstructions = true }
                    Divider()
                    Button("Try Again") { model.regenerate(session) }
                        .disabled(!session.canRegenerate)
                    Divider()
                    Button("Delete Conversation…", role: .destructive) { confirmingDelete = true }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .help("More")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.newConversation()
                } label: {
                    Label("New Conversation", systemImage: "square.and.pencil")
                }
                .help("New conversation (⌘N)")
            }
        }
        .sheet(isPresented: $editingLastMessage) {
            EditMessageSheet(original: session.lastUserMessage?.message.content ?? "") { text in
                model.editLastUserMessage(session, to: text)
            }
        }
        .sheet(isPresented: $showingInstructions) {
            InstructionsEditor(initial: session.conversation.systemPrompt ?? "") { text in
                model.update(session) { $0.systemPrompt = text.isEmpty ? nil : text }
            }
        }
        .alert("Rename Conversation", isPresented: $renaming) {
            TextField("Name", text: $renameText)
            Button("Rename") { model.rename(session.conversation.id, to: renameText) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete “\(session.conversation.title)”?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { model.delete(session.conversation.id) }
        } message: {
            Text("The conversation is removed from this Mac. The activity log keeps its record of what Personal AI did.")
        }
    }

    private var subtitle: String {
        if let path = session.conversation.workspacePath {
            let name = (path as NSString).lastPathComponent
            return String(localized: "\(session.conversation.mode.friendlyTitle) · Folder: \(name)")
        }
        return session.conversation.mode.friendlyTitle
    }
}

// MARK: - Access popover

/// Permission level and folder for one conversation, in plain words.
struct AccessPopover: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What may Personal AI do?")
                .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(PermissionMode.allCases) { mode in
                    let selected = session.conversation.mode == mode
                    Button {
                        model.update(session) { $0.mode = mode }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                .font(.title3)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.friendlyTitle)
                                    .fontWeight(.medium)
                                Text(mode.friendlyExplanation)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .background(selected ? Color.accentColor.opacity(0.1) : .clear, in: .rect(cornerRadius: 10))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint(mode.friendlyExplanation)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Folder")
                    .font(.headline)
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(folderName ?? String(localized: "No folder chosen"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(folderName == nil ? .secondary : .primary)
                        .help(session.conversation.workspacePath ?? "")
                    Spacer()
                    Button(folderName == nil ? "Choose…" : "Change…") { model.chooseWorkspace(for: session) }
                    if folderName != nil {
                        Button("Remove") { model.clearWorkspace(for: session) }
                    }
                }
                .disabled(session.isRunning)
                Text("Personal AI works in this folder. With “Free in Chosen Folder” it may change files here without asking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Label {
                Text("Always asked, whatever you choose: deleting files, administrator rights, passwords and keys, and websites you haven't approved.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "lock.shield")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .frame(width: 380)
    }

    private var folderName: String? {
        session.conversation.workspacePath.map { ($0 as NSString).lastPathComponent }
    }
}

// MARK: - Transcript

struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    let onEditLast: () -> Void
    let onSuggestion: (GreetingView.Suggestion) -> Void

    var body: some View {
        let lastAssistantID = session.isRunning ? nil : session.visibleMessages.last(where: { $0.message.role == .assistant })?.id
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if session.visibleMessages.isEmpty && !session.isRunning {
                        GreetingView(onSuggestion: onSuggestion)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    ForEach(session.visibleMessages) { stored in
                        MessageView(
                            stored: stored, session: session,
                            isLastUserMessage: stored.id == session.lastUserMessage?.id,
                            isLastAssistantMessage: stored.id == lastAssistantID,
                            onEdit: onEditLast,
                            onRegenerate: { model.regenerate(session) })
                    }
                    if session.isRunning {
                        LiveTurnView(session: session)
                    } else if let status = session.statusLine {
                        Text(status)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if session.contextTrimmed {
                        Label("This conversation is long, so the oldest parts are no longer remembered.", systemImage: "text.badge.minus")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 12)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .onChange(of: session.streamingText) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.messages.count) { _, _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: session.liveToolCalls.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.streamingReasoning.isEmpty) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.isRunning) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }
}

/// A short message above the message field (errors, the untrusted-content notice).
struct NoticeBanner: View {
    let symbol: String
    let tint: Color
    let text: String
    let onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            // No `fixedSize` here: the banner sits outside the transcript's scroll view, so its
            // height counts toward the window's minimum size. Measured at the narrow width used
            // for that, a fixed-height text asked for more height than the screen has, and the
            // whole window content moved up under the toolbar while the banner was shown.
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular.tint(tint.opacity(0.12)), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }
}

/// Speed, token and memory figures (Settings → Advanced → Show technical details).
struct TechnicalStatsLine: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession

    var body: some View {
        HStack(spacing: 14) {
            if let stats = session.lastStats {
                Text(String(format: "%.1f tok/s", stats.tokensPerSecond))
                    .help(String(format: "Prompt: %d tokens at %.0f tok/s", stats.promptTokens, stats.promptTokensPerSecond))
                Text("\(stats.promptTokens + stats.completionTokens) tokens")
            }
            Spacer()
            Text("Memory \(Formatting.gigabytes(model.memory.active)) (peak \(Formatting.gigabytes(model.memory.peak)))")
                .help("MLX memory in use; cache \(Formatting.gigabytes(model.memory.cache))")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }
}

struct InstructionsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    let onSave: (String) -> Void

    init(initial: String, onSave: @escaping (String) -> Void) {
        _text = State(initialValue: initial)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom Instructions")
                .font(.title3.weight(.semibold))
            Text("Tell Personal AI how to answer in this conversation, for example “Answer briefly” or “I'm a teacher”. Instructions can't turn off the permission checks.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 10))
                .frame(minHeight: 160)
                .accessibilityLabel("Custom instructions")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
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
            Text("Edit Message")
                .font(.title3.weight(.semibold))
            Text("The answer to this message is replaced.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 10))
                .frame(minWidth: 480, minHeight: 160)
                .accessibilityLabel("Message")
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Send") {
                    onSubmit(text)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
    }
}
