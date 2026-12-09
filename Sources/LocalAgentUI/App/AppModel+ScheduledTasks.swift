import AppKit
import Foundation
import LocalAgentCore
import LocalAgentPersonalData
import LocalAgentStore
import ServiceManagement

/// Receives tasks the user approved in a conversation (`schedule_task`) and hands them to the app.
@MainActor
final class ScheduledTaskInbox: TaskScheduling {
    weak var model: AppModel?

    func add(_ task: ScheduledTask) async throws {
        guard let model else { throw ToolError.failed("Personal AI can't save scheduled tasks right now.") }
        model.addScheduledTask(task)
    }
}

/// What the app delegate (in the app target, which can't see `AppModel`) needs.
@MainActor
public enum PersonalAIRuntime {
    /// True while there are active scheduled tasks: closing the last window keeps the app running
    /// in the menu bar.
    public static var keepsRunningWithoutWindows = false
    /// macOS opened the app at login.
    static var launchedAtLogin = false
    /// Set by `AppModel` to react to a login launch.
    static var onLoginLaunch: (() -> Void)?

    /// Call from `applicationWillFinishLaunching`: the notification delegate must be in place
    /// before launch finishes, so a click on a notification that launched the app arrives.
    public static func willFinishLaunching() {
        NotificationService.shared.activate()
    }

    /// Call from `applicationDidFinishLaunching`.
    public static func didFinishLaunching() {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin =
            event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        guard atLogin else { return }
        launchedAtLogin = true
        onLoginLaunch?()
    }
}

// MARK: - Scheduled tasks

extension AppModel {
    /// The sidebar row for the scheduled tasks screen (a selection value no conversation uses).
    static let scheduledTasksSelection = "personal-ai.scheduled-tasks"

    var hasEnabledTasks: Bool { scheduledTasks.contains(where: \.enabled) }

    /// The task that runs next and when.
    var nextScheduledRun: (task: ScheduledTask, date: Date)? {
        let now = Date()
        return scheduledTasks.compactMap { task in task.nextRun(after: now).map { (task, $0) } }.min { $0.1 < $1.1 }
    }

    func task(forConversation id: String) -> ScheduledTask? {
        scheduledTasks.first { $0.conversationID == id }
    }

    // MARK: Changing tasks

    func reloadScheduledTasks(reportingErrors: Bool = true) {
        do {
            // Only assign a change, so the periodic reload doesn't redraw the screen.
            let tasks = try store.scheduledTasks()
            if tasks != scheduledTasks { scheduledTasks = tasks }
        } catch {
            if reportingErrors {
                alertMessage = String(localized: "Scheduled tasks could not be loaded: \(error.localizedDescription)")
            }
        }
        PersonalAIRuntime.keepsRunningWithoutWindows = hasEnabledTasks
    }

    /// A task approved in a conversation.
    func addScheduledTask(_ task: ScheduledTask) {
        saveScheduledTask(task)
    }

    /// Saves a new or changed task. The first active task turns on notifications and opening at
    /// login, which the task needs to run on time.
    func saveScheduledTask(_ task: ScheduledTask) {
        let isFirst = !hasEnabledTasks && task.enabled
        var task = task
        // Another open copy may have run the task since this copy last read it: keep that run, so
        // an edit can't make the same scheduled time run again.
        if let stored = try? store.scheduledTasks().first(where: { $0.id == task.id }),
            let storedRun = stored.lastRunAt, storedRun > (task.lastRunAt ?? .distantPast)
        {
            task.lastRunAt = storedRun
            task.lastResult = stored.lastResult
            task.lastRunFailed = stored.lastRunFailed
            if task.conversationID == nil { task.conversationID = stored.conversationID }
        }
        do {
            try store.save(task)
        } catch {
            alertMessage = String(localized: "The scheduled task could not be saved: \(error.localizedDescription)")
            return
        }
        reloadScheduledTasks()
        if task.notify { Task { await requestNotificationPermission() } }
        if isFirst && !opensAtLogin { setOpensAtLogin(true) }
        if task.enabled, case .personalData(let sources) = task.access {
            Task { await askMacOSForAccess(to: Set(sources)) }
        }
        checkScheduledTasks()
    }

    /// Shows macOS's privacy prompt for each of `sources` it hasn't asked about yet. Called when a
    /// task is saved, while the user is there: a run can't show the prompt (nobody may be there to
    /// answer it). Personal AI's own approval is the task itself and lasts while the task exists;
    /// this is the separate permission macOS keeps for the app.
    func askMacOSForAccess(to sources: Set<PersonalDataSource>) async {
        let statuses = await Self.macOSAccessStatuses(for: sources)
        var asked = false
        for source in PersonalDataSource.allCases where statuses[source] == .notDetermined {
            _ = await PersonalDataAccess.request(source)
            asked = true
        }
        if asked { NSApp.activate() }
    }

    /// What macOS currently allows for `sources`. Asking about Mail and Notes can take a moment,
    /// so this runs off the main thread.
    nonisolated static func macOSAccessStatuses(
        for sources: Set<PersonalDataSource>
    ) async -> [PersonalDataSource: PersonalDataAccessStatus] {
        await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: sources.map { ($0, PersonalDataAccess.status($0)) })
        }.value
    }

    /// The sources a run can't read because macOS doesn't allow them, in a fixed order. A source
    /// macOS hasn't asked about yet counts too: a run can't show the prompt. Mail and Notes report
    /// `.unknown` while they aren't running; those runs go ahead.
    nonisolated static func sourcesMacOSBlocks(
        _ statuses: [PersonalDataSource: PersonalDataAccessStatus]
    ) -> [PersonalDataSource] {
        PersonalDataSource.allCases.filter { statuses[$0] == .denied || statuses[$0] == .notDetermined }
    }

    func setScheduledTask(_ id: String, enabled: Bool) {
        guard var task = scheduledTasks.first(where: { $0.id == id }) else { return }
        task.enabled = enabled
        // Times that passed while the task was paused are not caught up.
        if enabled { task.scheduleChangedAt = Date() }
        saveScheduledTask(task)
    }

    func deleteScheduledTask(_ id: String) {
        scheduledQueue.removeAll { $0 == id }
        do {
            try store.deleteScheduledTask(id: id)
        } catch {
            alertMessage = String(localized: "The scheduled task could not be deleted: \(error.localizedDescription)")
        }
        reloadScheduledTasks()
    }

    func runScheduledTaskNow(_ id: String) {
        guard runningScheduledTaskID != id, !scheduledQueue.contains(id) else { return }
        scheduledQueue.append(id)
        startNextScheduledTask()
    }

    func openConversation(of task: ScheduledTask) {
        guard let id = task.conversationID else { return }
        selection = id
    }

    // MARK: Timing

    /// Checks every 30 seconds, and when the Mac wakes or the clock changes, whether a task is due.
    func startScheduler() {
        reloadScheduledTasks()
        #if DEBUG
        // Screen captures (`PERSONAL_AI_PREVIEW`) must never run the user's tasks.
        if ProcessInfo.processInfo.environment["PERSONAL_AI_PREVIEW"] != nil { return }
        #endif
        refreshLoginItemStatus()
        NotificationService.shared.activate()
        NotificationService.shared.onOpenConversation = { [weak self] id in self?.showConversationFromNotification(id) }
        PersonalAIRuntime.onLoginLaunch = { [weak self] in self?.handleLoginLaunch() }
        if PersonalAIRuntime.launchedAtLogin { handleLoginLaunch() }
        Task { await refreshNotificationStatus() }
        schedulerTask?.cancel()
        schedulerTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkScheduledTasks()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
        let check: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.checkScheduledTasks() }
        }
        schedulerObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: check),
            NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main, using: check),
            NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main, using: check),
        ]
    }

    /// Only the open copy of Personal AI that holds `schedulerLock` runs due tasks; another copy
    /// (say one opened from the DMG while the installed one runs) shares the same database and
    /// would otherwise run each task a second time. The other copy tries again on every check and
    /// takes over when the first one quits. "Run Now" works in either copy.
    func checkScheduledTasks(now: Date = Date()) {
        // The other copy may have changed tasks or recorded a run in the shared database.
        reloadScheduledTasks(reportingErrors: false)
        let holdsLock = schedulerLock.tryAcquire()
        if runsScheduledTasksHere != holdsLock { runsScheduledTasksHere = holdsLock }
        guard holdsLock else { return }
        for task in scheduledTasks where task.dueRun(now: now) != nil {
            if runningScheduledTaskID != task.id && !scheduledQueue.contains(task.id) {
                scheduledQueue.append(task.id)
            }
        }
        startNextScheduledTask()
    }

    // MARK: Running

    /// Runs queued tasks one at a time.
    func startNextScheduledTask() {
        guard runningScheduledTaskID == nil, !scheduledQueue.isEmpty else { return }
        let id = scheduledQueue.removeFirst()
        reloadScheduledTasks(reportingErrors: false)
        guard var task = scheduledTasks.first(where: { $0.id == id }) else {
            startNextScheduledTask()
            return
        }
        runningScheduledTaskID = id
        // Record the start now, so the same scheduled moment is never queued twice.
        let startedAt = Date()
        task.lastRunAt = startedAt
        try? store.save(task)
        reloadScheduledTasks()
        Task { await run(task, startedAt: startedAt) }
    }

    private func run(_ task: ScheduledTask, startedAt: Date) async {
        // Without macOS's permission the run can only fail: say so (and what to do) right away,
        // without loading the model.
        if case .personalData(let sources) = task.access {
            let blocked = Self.sourcesMacOSBlocks(await Self.macOSAccessStatuses(for: Set(sources)))
            if !blocked.isEmpty {
                let names = ListFormatter.localizedString(byJoining: blocked.map(\.friendlyName))
                finish(
                    task, answer: nil,
                    error: String(
                        localized: "macOS doesn't let Personal AI read \(names), so the task didn't run. Open Scheduled Tasks in Personal AI to allow it."),
                    opensTasksScreen: true)
                return
            }
        }
        guard let model = await modelForScheduledRun() else {
            finish(task, answer: nil, error: String(localized: "The AI model couldn't load. Open Personal AI and check the model library."))
            return
        }
        guard let session = sessionForScheduledTask(task) else {
            finish(task, answer: nil, error: String(localized: "Personal AI couldn't create a conversation for the task."))
            return
        }
        // Someone is typing in this task's conversation: wait for that answer first (up to 10 minutes).
        var waited = 0
        while session.isRunning && waited < 1_200 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 1
        }
        if session.isRunning {
            finish(task, answer: nil, error: String(localized: "The task's conversation was busy, so this run was skipped."))
            return
        }

        let message = ChatMessage.user(ScheduledRun.message(for: task, startedAt: startedAt))
        append(message, stats: nil, to: session)
        let runRegistry = await ScheduledRun.registry(for: task.access, from: registry)
        let searchProvider: (any SearchProvider)? = {
            if case .websites = task.access { return makeSearchProvider() }
            return nil
        }()
        let permissionContext = ScheduledRun.permissionContext(
            for: task.access, searchHosts: searchProvider?.hosts ?? [], protectedDirectories: [Self.appSupportDirectory])
        let toolContext = ToolContext(
            conversationID: session.conversation.id, workspace: nil, settings: settings.tools, searchProvider: searchProvider)
        let request = ScheduledRun.request(
            for: task, conversationID: session.conversation.id, startedAt: startedAt, options: settings.generation,
            maxIterations: min(settings.maxAgentIterations, 15), contextLength: effectiveContextLength(for: model),
            toolContext: toolContext, permissionContext: permissionContext)
        let loop = AgentLoop(
            engine: engine, registry: runRegistry, executor: ToolExecutor(registry: runRegistry, audit: audit),
            approver: UnattendedApprovalProvider())
        consume(loop.run(request), in: session) { [weak self, weak session] error in
            let answer = session?.messages.last { $0.message.role == .assistant && !$0.message.content.isEmpty }
                .flatMap { $0.message.createdAt >= startedAt ? $0.message.content : nil }
            self?.finish(task, answer: answer, error: error)
        }
    }

    /// The loaded model, loading the chosen one first if it was released (cirka 30 seconds).
    private func modelForScheduledRun() async -> LoadedModel? {
        if case .loading = modelState { await waitWhileModelLoads() }
        if let loaded = modelState.loadedModel { return loaded }
        guard let id = preferredModelID else { return nil }
        await loadModel(id: id)
        return modelState.loadedModel
    }

    private func waitWhileModelLoads() async {
        var waited = 0
        while case .loading = modelState, waited < 1_200 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            waited += 1
        }
    }

    /// The task's conversation, created on the first run (or again if the user deleted it).
    private func sessionForScheduledTask(_ task: ScheduledTask) -> ChatSession? {
        if let id = task.conversationID, let session = session(for: id) { return session }
        let conversation = Conversation(
            title: task.title, mode: .ask, agentMode: true, modelID: settings.selectedModelID)
        do {
            try store.save(conversation)
        } catch {
            return nil
        }
        if var updated = scheduledTasks.first(where: { $0.id == task.id }) {
            updated.conversationID = conversation.id
            try? store.save(updated)
            reloadScheduledTasks()
        }
        reloadConversations()
        return session(for: conversation.id)
    }

    /// `opensTasksScreen`: a click on the notification shows Scheduled Tasks (where access can be
    /// allowed) instead of the task's conversation.
    private func finish(_ task: ScheduledTask, answer: String?, error: String?, opensTasksScreen: Bool = false) {
        // Read the task again: it may have been edited or deleted (here or in another open copy)
        // while it ran. A deleted task stays deleted.
        reloadScheduledTasks(reportingErrors: false)
        if var updated = scheduledTasks.first(where: { $0.id == task.id }) {
            let failed = error != nil || (answer ?? "").isEmpty
            let text = error ?? answer.map { ScheduledRun.notificationText(from: $0) }
                ?? String(localized: "The task finished without an answer.")
            updated.lastResult = text
            updated.lastRunFailed = failed
            try? store.save(updated)
            reloadScheduledTasks()
            if updated.notify {
                NotificationService.shared.post(
                    title: failed ? String(localized: "“\(updated.title)” didn't finish") : updated.title, body: text,
                    conversationID: opensTasksScreen ? Self.scheduledTasksSelection : updated.conversationID)
            }
        }
        reloadConversations()
        runningScheduledTaskID = nil
        if scheduledQueue.isEmpty {
            releaseModelIfIdle()
        } else {
            startNextScheduledTask()
        }
    }

    // MARK: Windows and memory

    /// A main window appeared: show the Dock icon and load the model (after a moment, so a
    /// window that closes right away at login doesn't load several GB for nothing).
    func windowOpened() {
        openWindowCount += 1
        NSApp.setActivationPolicy(.regular)
        guard openWindowCount == 1 else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.openWindowCount > 0, self.modelState.loadedModel == nil, !self.isModelLoading else { return }
            if case .failed = self.modelState { return }
            if let id = self.preferredModelID { await self.loadModel(id: id) }
        }
    }

    /// A main window closed. With none left and active tasks, Personal AI leaves the Dock and
    /// stays in the menu bar, and the model is released until it's needed.
    func windowClosed() {
        openWindowCount = max(0, openWindowCount - 1)
        guard openWindowCount == 0 else { return }
        if hasEnabledTasks { NSApp.setActivationPolicy(.accessory) }
        releaseModelIfIdle()
    }

    /// The chosen model if it's on disk, otherwise any downloaded one.
    var preferredModelID: String? {
        settings.selectedModelID.flatMap { downloads.downloader.isDownloaded($0) ? $0 : nil }
            ?? downloads.downloader.downloadedRepos().first
    }

    /// Brings a main window to the front, opening one if none is open.
    func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if openWindowCount == 0 {
            openMainWindow?()
        } else {
            NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }

    /// Opened at login with active tasks: no window and no Dock icon, only the menu bar.
    func handleLoginLaunch() {
        guard PersonalAIRuntime.launchedAtLogin, hasEnabledTasks else { return }
        NSApp.setActivationPolicy(.accessory)
        let visible = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
        if visible.isEmpty {
            hidesFirstWindow = true
        } else {
            visible.forEach { $0.close() }
        }
    }

    /// True once, for the window SwiftUI opens at a login launch.
    func takeHideFirstWindow() -> Bool {
        guard hidesFirstWindow else { return false }
        hidesFirstWindow = false
        return true
    }

    private var isModelLoading: Bool {
        if case .loading = modelState { return true }
        return false
    }

    /// With no window open and nothing running, the model (several GB) is unloaded until the next
    /// task or until a window opens again.
    func releaseModelIfIdle() {
        Task { [weak self] in
            guard let self else { return }
            await self.waitWhileModelLoads()
            let busy = self.runningScheduledTaskID != nil || !self.scheduledQueue.isEmpty
                || self.sessions.values.contains(where: \.isRunning)
            guard self.openWindowCount == 0, !busy, self.modelState.loadedModel != nil else { return }
            await self.unloadModel()
        }
    }

    // MARK: Login item

    func refreshLoginItemStatus() {
        let status = SMAppService.mainApp.status
        opensAtLogin = status == .enabled
        loginItemNeedsApproval = status == .requiresApproval
    }

    func setOpensAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            alertMessage = String(
                localized: "Personal AI couldn't change whether it opens at login: \(error.localizedDescription). You can change it in System Settings → General → Login Items.")
        }
        refreshLoginItemStatus()
    }

    // MARK: Notifications

    func requestNotificationPermission() async {
        notificationStatus = await NotificationService.shared.requestAuthorization()
    }

    func refreshNotificationStatus() async {
        notificationStatus = await NotificationService.shared.status()
    }

    /// Opens what a notification belongs to: the task's conversation, or the Scheduled Tasks
    /// screen (`scheduledTasksSelection`).
    func showConversationFromNotification(_ id: String) {
        selection = id
        showMainWindow()
    }
}

/// Scheduled runs can't ask anybody. `ToolExecutor` already denies by policy whatever would ask
/// (`PermissionContext.unattended`); this provider is the backstop.
struct UnattendedApprovalProvider: ApprovalProvider {
    func requestApproval(_ request: ApprovalRequest) async -> ApprovalResponse {
        .deny(reason: "Scheduled tasks run without the user, so nothing can be approved.")
    }
}
