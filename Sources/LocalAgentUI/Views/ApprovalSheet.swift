import LocalAgentCore
import SwiftUI

/// Asks the user to approve one tool call: a plain question first, exact details on request.
///
/// Dangerous actions (anything on the always-ask list) show their warnings, open the details
/// automatically, have no default button (Return must not approve them) and never offer
/// "Always Allow" (the engine sends no suggested rule for them, and the sheet checks again).
struct ApprovalSheet: View {
    @Environment(AppModel.self) private var model
    @AppStorage(showTechnicalDetailsKey) private var showTechnical = false
    let request: ApprovalRequest
    @State private var denyReason = ""
    @State private var showingDetails: Bool

    init(request: ApprovalRequest) {
        self.request = request
        _showingDetails = State(initialValue: !request.dangers.isEmpty)
    }

    private var isDangerous: Bool { !request.dangers.isEmpty }
    private var presentation: ToolPresentation { ToolPresentation(toolName: request.toolName, arguments: request.arguments) }

    private var isNewFile: Bool? {
        if case .fileWrite(_, _, let isNew) = request.preview { return isNew }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: isDangerous ? "exclamationmark.triangle.fill" : presentation.symbol)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(isDangerous ? Color.red : Color.accentColor)
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.tint((isDangerous ? Color.red : Color.accentColor).opacity(0.18)), in: .circle)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(presentation.requestTitle(isNewFile: isNewFile))
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(presentation.requestExplanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if request.toolName == "schedule_task", let task = try? ScheduleTaskTool.task(from: request.arguments) {
                ScheduledTaskSummary(task: task)
            }

            if isDangerous {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(request.dangers.enumerated()), id: \.offset) { _, danger in
                        Label {
                            Text(danger.kind.friendlyText)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                        }
                        .font(.callout)
                    }
                    Text("Only allow this if you asked for it and understand what it does.")
                        .font(.callout.weight(.medium))
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: .rect(cornerRadius: 12))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    String(localized: "Warning: ") + request.dangers.map(\.kind.friendlyText).joined(separator: " "))
            }

            DisclosureGroup(isExpanded: $showingDetails) {
                VStack(alignment: .leading, spacing: 10) {
                    PreviewView(preview: request.preview)
                    if request.actions.count > 1 || showTechnical {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Everything this does").font(.caption.weight(.semibold))
                            ForEach(Array(request.actions.enumerated()), id: \.offset) { _, action in
                                Text("• " + action.summary)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    if showTechnical {
                        LabeledContent("Tool", value: request.toolName)
                        LabeledContent("Why it asks", value: request.reason)
                    }
                    TextField("Why not? (optional, Personal AI sees this)", text: $denyReason)
                        .textFieldStyle(.roundedBorder)
                }
                .font(.callout)
                .padding(.top, 6)
            } label: {
                Text("Details")
                    .font(.callout.weight(.medium))
            }

            HStack(spacing: 10) {
                if let rule = request.suggestedRule, !isDangerous {
                    Button("Always Allow") {
                        model.approvals.answer(request.id, with: .allowAlways(rule))
                    }
                    .help(String(localized: "Don't ask again for: \(rule.friendlyText). You can undo this in Settings → Access."))
                }
                Spacer()
                Button("Don't Allow", role: .cancel) {
                    model.approvals.answer(request.id, with: .deny(reason: denyReason.isEmpty ? nil : denyReason))
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                if isDangerous {
                    // No default button for dangerous actions: an accidental Return must not approve them.
                    Button("Allow Once") {
                        model.approvals.answer(request.id, with: .allowOnce)
                    }
                    .tint(.red)
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                } else {
                    Button("Allow") {
                        model.approvals.answer(request.id, with: .allowOnce)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 520, idealWidth: 580, maxWidth: 760)
    }
}

/// Everything a proposed scheduled task will do, in plain words, so the user approves the task
/// itself and not just a tool name.
struct ScheduledTaskSummary: View {
    let task: ScheduledTask

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(task.title)
                .font(.headline)
            Text(task.prompt)
                .font(.callout)
                .italic()
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Divider()
            Label(task.schedule.friendlyText, systemImage: "clock")
            Label(task.access.friendlyText, systemImage: task.access.symbol)
            Label(
                task.access.websites.isEmpty
                    ? String(localized: "Can't use the internet, run commands or change anything")
                    : String(localized: "Can't read your files, email or other apps, run commands or change anything"),
                systemImage: "lock")
            if task.notify {
                Label("Sends you a notification with the answer", systemImage: "bell")
            }
        }
        .font(.callout)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .combine)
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
                Text("Command (runs in \(workingDirectory))")
                    .font(.caption.weight(.semibold))
                CodeBox(text: command, maxHeight: 160)
            }
        case .fileWrite(let path, let content, let isNew):
            VStack(alignment: .leading, spacing: 4) {
                Text(isNew ? "New file \(path)" : "New contents for \(path)")
                    .font(.caption.weight(.semibold))
                CodeBox(text: String(content.prefix(20_000)), maxHeight: 240)
            }
        case .diff(let path, let unified):
            VStack(alignment: .leading, spacing: 4) {
                Text("Changes to \(path)")
                    .font(.caption.weight(.semibold))
                DiffBox(unified: unified)
            }
        case .url(let url):
            VStack(alignment: .leading, spacing: 4) {
                Text("Address").font(.caption.weight(.semibold))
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
                .padding(10)
        }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 10))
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
            .padding(10)
        }
        .frame(maxHeight: 300)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.secondary.opacity(0.08), in: .rect(cornerRadius: 10))
        .accessibilityLabel("The proposed changes")
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("@@") { return .purple }
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.1) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.1) }
        return .clear
    }
}
