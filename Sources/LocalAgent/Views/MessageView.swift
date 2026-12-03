import AppKit
import LocalAgentCore
import LocalAgentStore
import MarkdownUI
import SwiftUI

struct MessageView: View {
    let stored: StoredMessage
    let session: ChatSession
    let isLastUserMessage: Bool
    let onEdit: () -> Void

    var body: some View {
        let message = stored.message
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 80)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(message.content)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(0.15)))
                    if isLastUserMessage {
                        HStack(spacing: 10) {
                            CopyButton(text: message.content)
                            Button("Edit", action: onEdit)
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .accessibilityLabel("Edit your last message")
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("You said")
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                if let reasoning = message.reasoning, !reasoning.isEmpty {
                    ReasoningView(text: reasoning, isStreaming: false)
                }
                if !message.content.isEmpty {
                    MarkdownText(text: message.content)
                }
                ForEach(message.toolCalls) { call in
                    if let record = session.record(for: call.id) {
                        ToolCallCard(record: record)
                    } else {
                        ToolCallCard(record: ToolCallRecord(call: call))
                    }
                }
                if !message.content.isEmpty {
                    CopyButton(text: message.content)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Assistant")
        case .system, .tool:
            EmptyView()
        }
    }
}

/// The turn being generated: reasoning, streamed text and running tool calls.
struct LiveTurnView: View {
    let session: ChatSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !session.streamingReasoning.isEmpty {
                ReasoningView(text: session.streamingReasoning, isStreaming: session.streamingText.isEmpty)
            }
            if !session.streamingText.isEmpty {
                MarkdownText(text: session.streamingText)
            }
            ForEach(session.liveToolCalls) { record in
                ToolCallCard(record: record)
            }
            if session.streamingText.isEmpty && session.streamingReasoning.isEmpty && session.liveToolCalls.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(session.statusLine ?? "Thinking…")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct ReasoningView: View {
    let text: String
    let isStreaming: Bool
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                if isStreaming { ProgressView().controlSize(.mini) }
                Text(isStreaming ? "Thinking…" : "Thought process")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(isStreaming ? "Model is thinking" : "Thought process, collapsed")
    }
}

struct MarkdownText: View {
    let text: String

    var body: some View {
        Markdown(text)
            .markdownTheme(.gitHub)
            .markdownBlockStyle(\.codeBlock) { configuration in
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(configuration.language ?? "code")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        CopyButton(text: configuration.content)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    ScrollView(.horizontal) {
                        configuration.label
                            .markdownTextStyle {
                                FontFamilyVariant(.monospaced)
                                FontSize(.em(0.88))
                            }
                            .padding(10)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
                .markdownMargin(top: 4, bottom: 12)
            }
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
                .font(.caption)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(copied ? "Copied" : "Copy to clipboard")
    }
}

/// A tool call: what was requested, the permission decision, live output and the result.
struct ToolCallCard: View {
    let record: ToolCallRecord
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    statusIcon
                    Text(record.summary)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if let duration = record.duration {
                        Text(String(format: "%.1f s", duration))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tool \(record.toolName): \(record.summary), \(statusText)")
            .accessibilityHint(expanded ? "Collapse details" : "Show details")

            if record.status == .running, !record.output.isEmpty {
                Text(String(record.output.suffix(1_500)))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Tool", value: record.toolName)
                    if !record.decision.isEmpty {
                        LabeledContent("Permission", value: record.decision)
                    }
                    Text("Arguments")
                        .font(.caption.bold())
                    Text(JSON.object(record.arguments).prettyString)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    if let result = record.result {
                        Text(result.isError ? "Error" : "Result")
                            .font(.caption.bold())
                        ScrollView {
                            Text(result.content)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 240)
                        if result.isUntrusted {
                            Label("Shown to the model as untrusted data", systemImage: "shield.lefthalf.filled")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.caption)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(borderColor.opacity(0.4)))
    }

    private var statusText: String {
        switch record.status {
        case .planning: return "preparing"
        case .awaitingApproval: return "waiting for approval"
        case .running: return "running"
        case .succeeded: return "done"
        case .failed: return "failed"
        case .denied: return "denied"
        case .cancelled: return "cancelled"
        }
    }

    private var borderColor: Color {
        switch record.status {
        case .failed: return .red
        case .denied, .cancelled: return .orange
        case .awaitingApproval: return .yellow
        default: return .secondary
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch record.status {
        case .planning, .running:
            ProgressView().controlSize(.small)
        case .awaitingApproval:
            Image(systemName: "hand.raised.fill").foregroundStyle(.yellow)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .denied:
            Image(systemName: "nosign").foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}
