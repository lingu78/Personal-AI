import AppKit
import LocalAgentCore
import LocalAgentPersonalData
import ServiceManagement
import SwiftUI

/// Tasks Personal AI runs by itself at set times: the list, a new task, and what keeps them
/// running while the window is closed.
struct ScheduledTasksView: View {
    @Environment(AppModel.self) private var model
    @State private var editing: ScheduledTask?
    @State private var pendingDelete: ScheduledTask?
    /// What macOS allows for the apps the tasks read.
    @State private var macOSAccess: [PersonalDataSource: PersonalDataAccessStatus] = [:]
    @State private var requestingAccess: PersonalDataSource?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Personal AI does these by itself at the times you choose and sends you a notification with the answer. A task can either read your information or use websites, never both, and it can't change anything.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !model.runsScheduledTasksHere && model.hasEnabledTasks {
                    Label {
                        Text("Another open copy of Personal AI runs these tasks, so they don't run twice. This copy takes over when that one quits.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "rectangle.on.rectangle")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                }

                if model.scheduledTasks.isEmpty {
                    EmptyTasksView { editing = $0 }
                } else {
                    ForEach(model.scheduledTasks) { task in
                        ScheduledTaskCard(
                            task: task, blockedSources: blockedSources(of: task), macOSAccess: macOSAccess,
                            requestingAccess: requestingAccess, allowAccess: { source in Task { await allow(source) } },
                            edit: { editing = task }, delete: { pendingDelete = task })
                    }
                }

                BackgroundRunningSection()
                    .padding(.top, 8)
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Scheduled Tasks")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editing = ScheduledTask.draft()
                } label: {
                    Label("New Task", systemImage: "plus")
                }
                .help("Create a scheduled task")
            }
        }
        .sheet(item: $editing) { task in
            ScheduledTaskEditor(task: task, isNew: !model.scheduledTasks.contains { $0.id == task.id })
                .environment(model)
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.title ?? "")”?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let pendingDelete { model.deleteScheduledTask(pendingDelete.id) }
                pendingDelete = nil
            }
        } message: {
            Text("The task stops running. Its conversation stays in the sidebar until you delete it.")
        }
        .task { await model.refreshNotificationStatus() }
        .task(id: readSources) { await refreshMacOSAccess() }
        // A run that just failed, or a task saved with a macOS prompt, may have changed the answer.
        .onChange(of: model.runningScheduledTaskID) { Task { await refreshMacOSAccess() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLoginItemStatus()
            Task { await model.refreshNotificationStatus() }
            // The user may come back from System Settings with a changed answer.
            Task { await refreshMacOSAccess() }
        }
    }

    /// The apps that active tasks read.
    private var readSources: Set<PersonalDataSource> {
        var sources: Set<PersonalDataSource> = []
        for task in model.scheduledTasks where task.enabled {
            if case .personalData(let read) = task.access { sources.formUnion(read) }
        }
        return sources
    }

    private func blockedSources(of task: ScheduledTask) -> [PersonalDataSource] {
        guard task.enabled, case .personalData(let read) = task.access else { return [] }
        return AppModel.sourcesMacOSBlocks(macOSAccess).filter(read.contains)
    }

    private func refreshMacOSAccess() async {
        macOSAccess = await AppModel.macOSAccessStatuses(for: readSources)
    }

    private func allow(_ source: PersonalDataSource) async {
        requestingAccess = source
        macOSAccess[source] = await PersonalDataAccess.request(source)
        requestingAccess = nil
        NSApplication.shared.activate()
    }
}

extension ScheduledTask {
    /// A new task as the editor starts it.
    static func draft() -> ScheduledTask {
        ScheduledTask(
            title: "", prompt: "", schedule: TaskSchedule(times: [TimeOfDay(hour: 7, minute: 0)].compactMap { $0 }),
            access: .personalData([.calendar]))
    }

    /// The example from the empty list: the calendar every morning and evening.
    static func calendarExample() -> ScheduledTask {
        ScheduledTask(
            title: String(localized: "My calendar"),
            prompt: String(
                localized: "Look at my calendar for today and tomorrow. Tell me briefly what's coming up and if I need to prepare anything."),
            schedule: TaskSchedule(times: [TimeOfDay(hour: 7, minute: 0), TimeOfDay(hour: 21, minute: 0)].compactMap { $0 }),
            access: .personalData([.calendar]))
    }
}

private struct EmptyTasksView: View {
    let create: (ScheduledTask) -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "clock.badge.checkmark")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("No scheduled tasks yet")
                .font(.title3.weight(.semibold))
            Text("Ask in a conversation, for example “check my calendar every morning at 7 and send me a notification”, or create a task here.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    create(.calendarExample())
                } label: {
                    Label("Calendar Every Morning and Evening", systemImage: "calendar")
                }
                .buttonStyle(.glass)
                Button {
                    create(.draft())
                } label: {
                    Label("New Task", systemImage: "plus")
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 18))
    }
}

private struct ScheduledTaskCard: View {
    @Environment(AppModel.self) private var model
    let task: ScheduledTask
    /// Apps the task reads that macOS doesn't allow right now: the task can't run until they are.
    let blockedSources: [PersonalDataSource]
    let macOSAccess: [PersonalDataSource: PersonalDataAccessStatus]
    let requestingAccess: PersonalDataSource?
    let allowAccess: (PersonalDataSource) -> Void
    let edit: () -> Void
    let delete: () -> Void

    private var isRunning: Bool { model.runningScheduledTaskID == task.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: task.enabled ? "clock.fill" : "pause.circle")
                    .font(.title3)
                    .foregroundStyle(task.enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title)
                        .font(.headline)
                    Text(task.schedule.friendlyText)
                        .font(.callout)
                    Label(task.access.friendlyText, systemImage: task.access.symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Toggle(isOn: Binding(get: { task.enabled }, set: { model.setScheduledTask(task.id, enabled: $0) })) {
                    Text("Active")
                }
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityLabel(String(localized: "Run “\(task.title)” on schedule"))
                .help(task.enabled ? String(localized: "Pause this task") : String(localized: "Turn this task back on"))
            }

            if !blockedSources.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(blockedSources) { source in
                        accessWarning(for: source)
                    }
                }
                .padding(.leading, 40)
            }

            status
                .padding(.leading, 40)

            HStack(spacing: 8) {
                Button("Run Now") { model.runScheduledTaskNow(task.id) }
                    .disabled(isRunning)
                    .help("Run the task once now, without changing its schedule")
                Button("Edit…", action: edit)
                Button("Open Conversation") { model.openConversation(of: task) }
                    .disabled(task.conversationID == nil)
                    .help("Every run writes its answer in the task's own conversation")
                Spacer()
                Button(role: .destructive, action: delete) {
                    Label("Delete…", systemImage: "trash")
                }
                .help("Delete this task")
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .padding(.leading, 40)
        }
        .padding(16)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
    }

    /// macOS asks only once per app. Before it has asked, "Allow Access…" shows its prompt; after a
    /// "Don't Allow", only System Settings can change the answer.
    private func accessWarning(for source: PersonalDataSource) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label {
                Text("macOS doesn't let Personal AI read \(source.friendlyName), so this task can't run.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Spacer(minLength: 8)
            if requestingAccess == source {
                ProgressView().controlSize(.small)
            } else if macOSAccess[source] == .notDetermined {
                Button("Allow Access…") { allowAccess(source) }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help(
                        source == .mail || source == .notes
                            ? String(localized: "Opens \(source.friendlyName) so macOS can ask you.")
                            : String(localized: "macOS asks you whether Personal AI may read \(source.friendlyName)."))
            } else {
                Button("Open System Settings") {
                    if let url = PersonalDataAccess.settingsURL(source) { NSWorkspace.shared.open(url) }
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .help("Turn on Personal AI under Privacy & Security")
            }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Running now…")
                }
                .font(.callout)
            } else if task.enabled, let next = task.nextRun(after: Date()) {
                Text("Next: \(Formatting.scheduledDate(next))")
                    .font(.callout)
            } else if !task.enabled {
                Text("Paused")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let lastRun = task.lastRunAt, !isRunning {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last run \(lastRun.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let result = task.lastResult {
                        Label {
                            Text(result)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: task.lastRunFailed ? "exclamationmark.triangle.fill" : "text.bubble")
                                .foregroundStyle(task.lastRunFailed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        }
                        .font(.callout)
                        .textSelection(.enabled)
                    }
                }
            }
        }
    }
}

/// Opening at login, notifications and memory: what makes tasks run while the window is closed.
private struct BackgroundRunningSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("While the window is closed")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(get: { model.opensAtLogin }, set: { model.setOpensAtLogin($0) })) {
                    Text("Open Personal AI when I log in")
                }
                .toggleStyle(.switch)
                if model.loginItemNeedsApproval {
                    HStack(spacing: 6) {
                        Text("macOS wants you to allow this first.")
                            .foregroundStyle(.secondary)
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(.link)
                    }
                    .font(.callout)
                }
            }

            notificationRow

            Text("Personal AI stays in the menu bar when you close its window, so tasks run on time. A sleeping Mac isn't woken: a task that was missed runs when the Mac wakes, if it's less than three hours late. Between tasks the AI model is released from memory, so each run takes about half a minute longer.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 18))
    }

    @ViewBuilder private var notificationRow: some View {
        HStack(spacing: 8) {
            switch model.notificationStatus {
            case .allowed:
                Label("Notifications are on", systemImage: "bell.badge.fill")
                    .foregroundStyle(.green)
            case .denied:
                Label("Notifications are off", systemImage: "bell.slash")
                    .foregroundStyle(.orange)
                Button("Open Notification Settings") { openNotificationSettings() }
                    .buttonStyle(.link)
            case .notDetermined, .unknown:
                Label("Notifications aren't turned on yet", systemImage: "bell")
                    .foregroundStyle(.secondary)
                Button("Turn On Notifications") { Task { await model.requestNotificationPermission() } }
                    .buttonStyle(.link)
            }
        }
        .font(.callout)
    }

    private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }
}
