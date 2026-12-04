import LocalAgentCore
import SwiftUI

/// Creates or changes a scheduled task. The user fills it in here, so it saves without an
/// approval prompt (tasks proposed by the assistant go through `schedule_task`, which always asks).
struct ScheduledTaskEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let original: ScheduledTask
    let isNew: Bool

    @State private var title: String
    @State private var prompt: String
    @State private var times: [TimeEntry]
    @State private var weekdays: Set<Weekday>
    @State private var usesWebsites: Bool
    @State private var sources: Set<PersonalDataSource>
    @State private var sites: [String]
    @State private var newSite = ""
    @State private var siteProblem: String?
    @State private var notify: Bool

    private struct TimeEntry: Identifiable, Equatable {
        let id = UUID()
        var date: Date
    }

    init(task: ScheduledTask, isNew: Bool) {
        original = task
        self.isNew = isNew
        _title = State(initialValue: task.title)
        _prompt = State(initialValue: task.prompt)
        _times = State(initialValue: task.schedule.times.map { TimeEntry(date: $0.date()) })
        _weekdays = State(initialValue: task.schedule.weekdays)
        if case .websites = task.access {
            _usesWebsites = State(initialValue: true)
        } else {
            _usesWebsites = State(initialValue: false)
        }
        _sources = State(initialValue: Set(task.access.sources))
        _sites = State(initialValue: task.access.websites)
        _notify = State(initialValue: task.notify)
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var schedule: TaskSchedule {
        TaskSchedule(times: times.compactMap { TimeOfDay.of($0.date) }, weekdays: weekdays)
    }
    private var access: TaskAccess {
        usesWebsites ? .websites(sites) : .personalData(PersonalDataSource.allCases.filter(sources.contains))
    }
    private var canSave: Bool {
        !trimmedTitle.isEmpty && !trimmedPrompt.isEmpty && !times.isEmpty && !weekdays.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $title, prompt: Text("For example: My calendar"))
                } header: {
                    Text(isNew ? "New Scheduled Task" : "Change Scheduled Task")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                }

                Section("What should Personal AI do?") {
                    TextField(
                        "What should Personal AI do?", text: $prompt,
                        prompt: Text("For example: Summarize today's calendar and what I need to prepare."), axis: .vertical
                    )
                    .labelsHidden()
                    .lineLimit(3...8)
                }

                Section("When") {
                    ForEach($times) { $entry in
                        HStack {
                            DatePicker("Time", selection: $entry.date, displayedComponents: .hourAndMinute)
                            if times.count > 1 {
                                Button {
                                    times.removeAll { $0.id == entry.id }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove this time")
                            }
                        }
                    }
                    if times.count < TaskSchedule.maxTimesPerDay {
                        Button {
                            let last = times.last?.date ?? Date()
                            times.append(TimeEntry(date: last.addingTimeInterval(3_600)))
                        } label: {
                            Label("Add Time", systemImage: "plus")
                        }
                    }
                    LabeledContent("Days") {
                        HStack(spacing: 4) {
                            ForEach(Weekday.allCases, id: \.self) { day in
                                Toggle(day.shortName, isOn: Binding(
                                    get: { weekdays.contains(day) },
                                    set: { if $0 { weekdays.insert(day) } else { weekdays.remove(day) } }))
                                .toggleStyle(.button)
                                .accessibilityLabel(day.friendlyName)
                            }
                        }
                    }
                    if weekdays.isEmpty {
                        Text("Choose at least one day.")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Picker("May use", selection: $usesWebsites) {
                        Text("Your information").tag(false)
                        Text("Websites").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if usesWebsites {
                        ForEach(sites, id: \.self) { site in
                            HStack {
                                Label(site, systemImage: "globe")
                                Spacer()
                                Button {
                                    sites.removeAll { $0 == site }
                                } label: {
                                    Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(String(localized: "Remove \(site)"))
                            }
                        }
                        HStack {
                            TextField("Website", text: $newSite, prompt: Text("For example: smhi.se"))
                                .onSubmit(addSite)
                            Button("Add", action: addSite)
                                .disabled(newSite.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        if let siteProblem {
                            Text(siteProblem)
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        ForEach(PersonalDataSource.allCases) { source in
                            Toggle(isOn: Binding(
                                get: { sources.contains(source) },
                                set: { if $0 { sources.insert(source) } else { sources.remove(source) } })
                            ) {
                                Label(source.friendlyName, systemImage: source.symbol)
                            }
                        }
                    }
                } header: {
                    Text("May use")
                } footer: {
                    Text(
                        usesWebsites
                            ? "Web search is always allowed. The task can't read your files, email or other apps."
                            : "Files in your home folder can always be read. The task can't use the internet, run commands or change anything."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Send me a notification with the answer", isOn: $notify)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Create Task" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(!canSave)
            }
            .controlSize(.large)
            .padding(16)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 680)
    }

    private func addSite() {
        let text = newSite.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        guard let site = TaskAccess.normalizedSite(text) else {
            siteProblem = String(localized: "“\(text)” isn't a public website. Type a name like smhi.se.")
            return
        }
        if !sites.contains(site) { sites.append(site) }
        newSite = ""
        siteProblem = nil
    }

    private func save() {
        // A site typed but not added yet still counts.
        if usesWebsites && !newSite.trimmingCharacters(in: .whitespaces).isEmpty {
            addSite()
            if siteProblem != nil { return }
        }
        // Start from the saved task: a run may have finished while the editor was open.
        var task = model.scheduledTasks.first { $0.id == original.id } ?? original
        task.title = String(trimmedTitle.prefix(80))
        task.prompt = trimmedPrompt
        task.notify = notify
        let newSchedule = schedule
        if isNew {
            task.createdAt = Date()
            task.scheduleChangedAt = task.createdAt
        } else if newSchedule != task.schedule || access != task.access {
            // Times that already passed today don't run because of the change.
            task.scheduleChangedAt = Date()
        }
        task.schedule = newSchedule
        task.access = access
        model.saveScheduledTask(task)
        dismiss()
    }
}
