import LocalAgentCore
import SwiftUI

/// Asks the user to approve one tool call, showing exactly what will happen.
struct ApprovalSheet: View {
    @Environment(AppModel.self) private var model
    let request: ApprovalRequest
    @State private var denyReason = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: request.dangers.isEmpty ? "hand.raised.fill" : "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(request.dangers.isEmpty ? Color.yellow : Color.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow \(request.summary)?")
                        .font(.headline)
                        .lineLimit(3)
                    Text(request.reason)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if !request.dangers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(request.dangers.enumerated()), id: \.offset) { _, danger in
                        Label {
                            Text("\(danger.kind.title): \(danger.detail)")
                        } icon: {
                            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                        }
                        .font(.callout)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Warnings: " + request.dangers.map { "\($0.kind.title), \($0.detail)" }.joined(separator: "; "))
            }

            PreviewView(preview: request.preview)

            if request.actions.count > 1 {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Actions").font(.caption.bold())
                    ForEach(Array(request.actions.enumerated()), id: \.offset) { _, action in
                        Text("• " + action.summary).font(.caption.monospaced())
                    }
                }
            }

            TextField("Reason for denying (optional, shown to the model)", text: $denyReason)
                .textFieldStyle(.roundedBorder)
                .font(.callout)

            HStack {
                Button("Deny", role: .cancel) {
                    model.approvals.answer(request.id, with: .deny(reason: denyReason.isEmpty ? nil : denyReason))
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if let rule = request.suggestedRule {
                    Button("Always allow \(rule.displayText)") {
                        model.approvals.answer(request.id, with: .allowAlways(rule))
                    }
                    .help("Saved in Settings → Permissions, where you can remove it.")
                }
                if request.dangers.isEmpty {
                    Button("Allow once") {
                        model.approvals.answer(request.id, with: .allowOnce)
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    // No default button for dangerous actions: an accidental Return must not approve them.
                    Button("Allow once") {
                        model.approvals.answer(request.id, with: .allowOnce)
                    }
                    .tint(.red)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 640, maxWidth: 820)
    }
}

struct PreviewView: View {
    let preview: ApprovalPreview

    var body: some View {
        switch preview {
        case .none:
            EmptyView()
        case .command(let command, let workingDirectory):
            VStack(alignment: .leading, spacing: 4) {
                Text("Command (in \(workingDirectory))")
                    .font(.caption.bold())
                CodeBox(text: command, maxHeight: 160)
            }
        case .fileWrite(let path, let content, let isNew):
            VStack(alignment: .leading, spacing: 4) {
                Text("\(isNew ? "Create" : "Overwrite") \(path) (\(content.count) characters)")
                    .font(.caption.bold())
                CodeBox(text: String(content.prefix(20_000)), maxHeight: 260)
            }
        case .diff(let path, let unified):
            VStack(alignment: .leading, spacing: 4) {
                Text("Changes to \(path)")
                    .font(.caption.bold())
                DiffBox(unified: unified)
            }
        case .url(let url):
            VStack(alignment: .leading, spacing: 4) {
                Text("URL").font(.caption.bold())
                CodeBox(text: url, maxHeight: 60)
            }
        case .text(let text):
            CodeBox(text: text, maxHeight: 200)
        }
    }
}

struct CodeBox: View {
    let text: String
    let maxHeight: CGFloat

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .frame(maxHeight: maxHeight)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
    }
}

struct DiffBox: View {
    let unified: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(unified.components(separatedBy: "\n").prefix(2_000).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(color(for: line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line))
                }
            }
            .textSelection(.enabled)
            .padding(8)
        }
        .frame(maxHeight: 300)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
        .accessibilityLabel("Diff of the proposed changes")
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("@@") { return .purple }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.08) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.08) }
        return .clear
    }
}
