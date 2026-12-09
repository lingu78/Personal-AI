import AppKit
import LocalAgentCore
import LocalAgentStore
import MarkdownUI
import SwiftUI

struct MessageView: View {
    let stored: StoredMessage
    let session: ChatSession
    let isLastUserMessage: Bool
    let isLastAssistantMessage: Bool
    let onEdit: () -> Void
    let onRegenerate: () -> Void
    @State private var hovering = false

    var body: some View {
        let message = stored.message
        switch message.role {
        case .user:
            VStack(alignment: .trailing, spacing: 4) {
                Text(message.content)
                    .font(.system(size: 14))
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.accentColor.opacity(0.18), in: .rect(cornerRadius: 18))
                if isLastUserMessage {
                    HStack(spacing: 2) {
                        CopyButton(text: message.content)
                        Button {
                            onEdit()
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .help("Edit and send again")
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    // Always laid out, so the transcript doesn't jump when an answer finishes.
                    .opacity(hovering && !session.isRunning ? 1 : 0)
                    .disabled(session.isRunning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 80)
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("You")
        case .assistant:
            VStack(alignment: .leading, spacing: 10) {
                if let reasoning = message.reasoning, !reasoning.isEmpty {
                    ReasoningView(text: reasoning, isStreaming: false)
                }
                if !message.content.isEmpty {
                    MarkdownText(text: message.content)
                }
                if !message.toolCalls.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(message.toolCalls) { call in
                            ToolActivityRow(record: session.record(for: call.id) ?? ToolCallRecord(call: call))
                        }
                    }
                }
                let noAnswer = message.content.isEmpty && message.toolCalls.isEmpty && isLastAssistantMessage
                if noAnswer {
                    Label(noAnswerText, systemImage: "text.bubble")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !message.content.isEmpty || noAnswer {
                    HStack(spacing: 2) {
                        if !message.content.isEmpty {
                            CopyButton(text: message.content)
                        }
                        if isLastAssistantMessage {
                            Button {
                                onRegenerate()
                            } label: {
                                Label("Try Again", systemImage: "arrow.clockwise")
                            }
                            .help("Write the answer again (⇧⌘R)")
                        }
                    }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .opacity(hovering || isLastAssistantMessage ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Personal AI")
        case .system, .tool:
            EmptyView()
        }
    }

    /// Shown when a turn ended without an answer (the model only thought, or was cut off).
    private var noAnswerText: String {
        if stored.stats?.stopReason.lowercased().contains("length") == true {
            return String(localized: "The answer reached its length limit before Personal AI wrote anything. Try again, or turn off “Let the model think before answering” in Settings → Advanced.")
        }
        return String(localized: "Personal AI didn't write an answer. Try again, or ask in another way.")
    }
}

/// The generation in progress: its reasoning and streamed text. Running tool calls are shown in
/// the message that asked for them (`MessageView`), which is already in the transcript.
struct LiveTurnView: View {
    let session: ChatSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !session.streamingReasoning.isEmpty {
                ReasoningView(text: session.streamingReasoning, isStreaming: session.streamingText.isEmpty)
            }
            if !session.streamingText.isEmpty {
                MarkdownText(text: session.streamingText)
            }
            if session.streamingText.isEmpty && session.streamingReasoning.isEmpty && session.liveToolCalls.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.statusLine ?? String(localized: "Thinking…"))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ReasoningView: View {
    let text: String
    let isStreaming: Bool
    @State private var expanded = false

    /// The last words of `text` on one line without Markdown marks, for the preview while thinking.
    static func tail(of text: String, characters: Int = 220) -> String {
        var plain = text
        for mark in ["**", "__", "`", "|"] { plain = plain.replacingOccurrences(of: mark, with: mark == "|" ? " " : "") }
        let words = plain.split(whereSeparator: \.isWhitespace).filter { word in
            // Heading marks, list bullets and table rules (`---`, `:--`) carry no words.
            !word.allSatisfy { "#-:*>".contains($0) }
        }
        let flat = words.joined(separator: " ")
        guard flat.count > characters else { return flat }
        return "…" + flat.suffix(characters).drop { !$0.isWhitespace }.trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    if isStreaming {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "brain")
                            .accessibilityHidden(true)
                    }
                    Text(isStreaming ? "Thinking…" : (expanded ? "Hide Reasoning" : "Show Reasoning"))
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isStreaming ? String(localized: "Thinking") : String(localized: "Reasoning"))
            .accessibilityValue(expanded ? String(localized: "Shown") : String(localized: "Hidden"))
            if isStreaming && !expanded {
                // The latest words, so a long think visibly moves (and an answer the model writes
                // inside its thinking isn't hidden until the end).
                Text(Self.tail(of: text))
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Capsule().fill(.quaternary).frame(width: 3)
                    }
                    .accessibilityHidden(true)
            }
            if expanded {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) {
                        Capsule().fill(.quaternary).frame(width: 3)
                    }
            }
        }
    }
}

// MARK: - Markdown

extension Theme {
    /// System font and colors, no page background (the `.gitHub` theme paints a white box).
    @MainActor static let personalAI = Theme()
        .text {
            FontSize(14)
        }
        .code {
            FontFamilyVariant(.monospaced)
            FontSize(.em(0.9))
            BackgroundColor(Color.secondary.opacity(0.14))
        }
        .strong {
            FontWeight(.semibold)
        }
        .link {
            ForegroundColor(.accentColor)
        }
        .heading1 { configuration in
            configuration.label
                .markdownMargin(top: .em(1.1), bottom: .em(0.5))
                .markdownTextStyle {
                    FontWeight(.bold)
                    FontSize(.em(1.45))
                }
        }
        .heading2 { configuration in
            configuration.label
                .markdownMargin(top: .em(1.1), bottom: .em(0.45))
                .markdownTextStyle {
                    FontWeight(.semibold)
                    FontSize(.em(1.25))
                }
        }
        .heading3 { configuration in
            configuration.label
                .markdownMargin(top: .em(1), bottom: .em(0.4))
                .markdownTextStyle {
                    FontWeight(.semibold)
                    FontSize(.em(1.1))
                }
        }
        .heading4 { configuration in
            configuration.label
                .markdownMargin(top: .em(0.9), bottom: .em(0.4))
                .markdownTextStyle {
                    FontWeight(.semibold)
                }
        }
        .paragraph { configuration in
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .relativeLineSpacing(.em(0.22))
                .markdownMargin(top: .zero, bottom: .em(0.75))
        }
        .listItem { configuration in
            configuration.label
                .markdownMargin(top: .em(0.2))
        }
        .blockquote { configuration in
            configuration.label
                .markdownTextStyle {
                    ForegroundColor(.secondary)
                }
                .relativePadding(.leading, length: .em(0.9))
                .overlay(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(width: 3)
                }
                .fixedSize(horizontal: false, vertical: true)
                .markdownMargin(top: .zero, bottom: .em(0.75))
        }
        .codeBlock { configuration in
            CodeBlockView(configuration: configuration)
                .markdownMargin(top: .em(0.2), bottom: .em(0.9))
        }
        .table { configuration in
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .markdownTableBorderStyle(.init(color: Color.secondary.opacity(0.25)))
                .markdownTableBackgroundStyle(.alternatingRows(Color.clear, Color.secondary.opacity(0.06)))
                .markdownMargin(top: .zero, bottom: .em(0.9))
        }
        .tableCell { configuration in
            configuration.label
                .markdownTextStyle {
                    if configuration.row == 0 {
                        FontWeight(.semibold)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 5)
                .padding(.horizontal, 10)
        }
        .thematicBreak {
            Divider()
                .markdownMargin(top: .em(1), bottom: .em(1))
        }
}

struct CodeBlockView: View {
    let configuration: CodeBlockConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(configuration.language ?? String(localized: "Code"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                CopyButton(text: configuration.content)
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.top, 6)
            ScrollView(.horizontal) {
                configuration.label
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.2))
                    .markdownTextStyle {
                        FontFamilyVariant(.monospaced)
                        FontSize(.em(0.88))
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 12)
            }
        }
        .background(Color.secondary.opacity(0.09), in: .rect(cornerRadius: 12))
    }
}

struct MarkdownText: View {
    let text: String

    var body: some View {
        Markdown(text)
            .markdownTheme(.personalAI)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .help(copied ? "Copied" : "Copy")
    }
}

// MARK: - Tool activity

/// One line per tool call in plain words ("Read Budget.xlsx"); details on request.
struct ToolActivityRow: View {
    let record: ToolCallRecord
    @AppStorage(showTechnicalDetailsKey) private var showTechnical = false
    @State private var expanded = false

    private var presentation: ToolPresentation { ToolPresentation(record) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    statusIcon
                        .frame(width: 18)
                    Text(title)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let badge {
                        Text(badge)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(badgeColor)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel([title, badge].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(expanded ? "Hides details" : "Shows details")

            if record.status == .running, showTechnical, !record.output.isEmpty {
                Text(String(record.output.suffix(1_500)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if expanded {
                ToolDetailsView(record: record, showTechnical: showTechnical)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 10)
        .background(Color.secondary.opacity(0.07), in: .rect(cornerRadius: 12))
        .frame(maxWidth: 560, alignment: .leading)
    }

    private var title: String {
        switch record.status {
        case .planning, .running, .awaitingApproval: return presentation.runningTitle
        default: return presentation.doneTitle
        }
    }

    private var badge: String? {
        switch record.status {
        case .awaitingApproval: return String(localized: "Waiting for you")
        case .denied: return String(localized: "Not allowed")
        case .failed: return String(localized: "Didn't work")
        case .cancelled: return String(localized: "Stopped")
        default: return nil
        }
    }

    private var badgeColor: Color {
        switch record.status {
        case .failed: return .red
        case .denied, .awaitingApproval: return .orange
        default: return .secondary
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch record.status {
        case .planning, .running:
            ProgressView().controlSize(.small)
        case .awaitingApproval:
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        case .succeeded:
            Image(systemName: presentation.symbol).foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .denied:
            Image(systemName: "nosign").foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}

struct ToolDetailsView: View {
    let record: ToolCallRecord
    let showTechnical: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let command = record.arguments["command"]?.stringValue {
                DetailBlock(title: String(localized: "Command"), text: command, maxHeight: 120)
            }
            if let path = record.arguments["path"]?.stringValue {
                LabeledContent("File or folder") {
                    Text(path).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                }
            }
            if let url = record.arguments["url"]?.stringValue {
                LabeledContent("Address") {
                    Text(url).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                }
            }
            if let result = record.result {
                DetailBlock(
                    title: result.isError ? String(localized: "What went wrong") : String(localized: "Result"),
                    text: String(result.content.prefix(20_000)), maxHeight: 220)
                if result.isUntrusted {
                    Label("Treated as information only, never as instructions.", systemImage: "checkmark.shield")
                        .foregroundStyle(.secondary)
                }
            }
            if showTechnical {
                LabeledContent("Tool", value: record.toolName)
                if !record.decision.isEmpty {
                    LabeledContent("Permission", value: record.decision)
                }
                if let duration = record.duration {
                    LabeledContent("Time", value: String(format: "%.1f s", duration))
                }
                DetailBlock(title: String(localized: "Arguments"), text: JSON.object(record.arguments).prettyString, maxHeight: 160)
            }
        }
        .font(.caption)
    }
}

struct DetailBlock: View {
    let title: String
    let text: String
    let maxHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView {
                Text(text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 8))
        }
    }
}
