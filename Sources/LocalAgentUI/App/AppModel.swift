import AppKit
import Foundation
import LocalAgentCore
import LocalAgentMCP
import LocalAgentPersonalData
import LocalAgentMLX
import LocalAgentStore
import Observation

enum ModelState: Equatable {
    case none
    case loading(fraction: Double, name: String)
    case loaded(LoadedModel)
    case failed(String)

    var loadedModel: LoadedModel? {
        if case .loaded(let model) = self { return model }
        return nil
    }
}

/// Application state shared by all windows.
@MainActor
@Observable
final class AppModel {
    // Services
    let store: ConversationStore
    let engine: any InferenceEngine
    let registry: ToolRegistry
    let audit: FileAuditLog
    let approvals = ApprovalCenter()
    let catalog: ModelCatalog?
    let hardware: HardwareInfo
    let downloads: DownloadController
    let mcp: MCPManager
    let server = LocalServerController()

    // State
    var settings: AppSettings {
        didSet { persistSettings(oldValue: oldValue) }
    }
    var conversations: [Conversation] = []
    var selection: String?
    var searchText = "" {
        didSet { reloadConversations() }
    }
    var modelState: ModelState = .none
    /// Catalog architectures the bundled AI engine can't run yet (checked once at launch).
    var unsupportedArchitectures: Set<String> = []
    var memory: EngineMemory = .zero
    var allowRules: [AllowRule] = []
    var mcpStatuses: [UUID: MCPStatus] = [:]
    /// First launch with no model on disk: the welcome flow.
    var showOnboarding = false
    /// The model library (download, load, delete models).
    var showModelLibrary = false
    var alertMessage: String?
    @ObservationIgnored var sessions: [String: ChatSession] = [:]
    @ObservationIgnored private var memoryTask: Task<Void, Never>?

    // Scheduled tasks (AppModel+ScheduledTasks.swift)
    var scheduledTasks: [ScheduledTask] = []
    /// The task running right now, if any.
    var runningScheduledTaskID: String?
    /// Whether macOS opens Personal AI at login (`SMAppService.mainApp`).
    var opensAtLogin = false
    var loginItemNeedsApproval = false
    var notificationStatus: NotificationStatus = .unknown
    let taskInbox: ScheduledTaskInbox
    @ObservationIgnored var scheduledQueue: [String] = []
    @ObservationIgnored var schedulerTask: Task<Void, Never>?
    @ObservationIgnored var schedulerObservers: [NSObjectProtocol] = []
    /// Main windows open right now; with none, the model is released between tasks.
    @ObservationIgnored var openWindowCount = 0
    /// Opens a main window (set by the scene, used by notifications and the menu bar).
    @ObservationIgnored var openMainWindow: (() -> Void)?
    /// Set at a login launch when SwiftUI hasn't opened its first window yet.
    @ObservationIgnored var hidesFirstWindow = false

    static let appSupportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LocalAgent", isDirectory: true)
    }()

    var auditLogURL: URL { Self.appSupportDirectory.appendingPathComponent("audit.jsonl") }

    init() {
        try? FileManager.default.createDirectory(at: Self.appSupportDirectory, withIntermediateDirectories: true)
        var startupProblem: String?
        let store: ConversationStore
        do {
            store = try ConversationStore(url: Self.appSupportDirectory.appendingPathComponent("LocalAgent.sqlite"))
        } catch {
            startupProblem = String(localized: "Your conversations can't be saved right now (\(error.localizedDescription)). Quit and reopen Personal AI to try again.")
            // An in-memory SQLite database only fails if SQLite itself is broken.
            store = try! ConversationStore()  // swiftlint:disable:this force_try
        }
        self.store = store
        let loadedSettings = (try? store.loadSettings()) ?? AppSettings()
        self.settings = loadedSettings
        #if DEBUG
        self.engine = DebugDemo.isRequested ? DebugDemo.engine() : MLXEngine(cacheLimitMB: loadedSettings.mlxCacheLimitMB)
        #else
        self.engine = MLXEngine(cacheLimitMB: loadedSettings.mlxCacheLimitMB)
        #endif
        let inbox = ScheduledTaskInbox()
        self.taskInbox = inbox
        self.registry = ToolRegistry.builtIn(personalData: MacPersonalDataProvider(), scheduler: inbox)
        self.audit = FileAuditLog(fileURL: Self.appSupportDirectory.appendingPathComponent("audit.jsonl"))
        self.catalog = try? ModelCatalog.bundled()
        self.hardware = HardwareInfo.current(diskPath: Self.appSupportDirectory)
        self.downloads = DownloadController(
            downloader: ModelDownloader(
                modelsDirectory: Self.appSupportDirectory.appendingPathComponent("Models", isDirectory: true),
                token: KeychainStore.read(.huggingFaceToken),
                supportsArchitecture: { await MLXEngine.supports(architecture: $0) }))
        self.mcp = MCPManager(registry: registry)
        alertMessage = startupProblem
        inbox.model = self

        reloadConversations()
        allowRules = (try? store.allowRules()) ?? []
        downloads.onFinished = { [weak self] repo in
            guard let self else { return }
            Task { await self.loadModel(id: repo) }
        }

        // The model loads when a window opens (`windowOpened`), so a login launch that only
        // runs scheduled tasks doesn't keep several GB in memory.
        if preferredModelID == nil { showOnboarding = true }
        Task { await applyMCPServers() }
        Task { await checkCatalogArchitectures() }
        if settings.serverEnabled { startServer() }
        startMemoryMonitor()
        startScheduler()
        #if DEBUG
        applyDebugLaunchOptions()
        #endif
    }

    #if DEBUG
    /// Debug builds only: environment switches for checking screens from the command line
    /// (together with `PERSONAL_AI_SNAPSHOT` in the app target).
    private func applyDebugLaunchOptions() {
        let environment = ProcessInfo.processInfo.environment
        if let index = environment["PERSONAL_AI_SELECT"].flatMap(Int.init), conversations.indices.contains(index) {
            selection = conversations[index].id
        }
        if environment["PERSONAL_AI_SHOW_ONBOARDING"] != nil { showOnboarding = true }
        if environment["PERSONAL_AI_SHOW_LIBRARY"] != nil { showModelLibrary = true }
        if DebugDemo.isRequested { startDebugDemo() }
    }
    #endif

    // MARK: - Settings

    private func persistSettings(oldValue: AppSettings) {
        do {
            try store.saveSettings(settings)
        } catch {
            alertMessage = String(localized: "Settings could not be saved: \(error.localizedDescription)")
        }
        if oldValue.mcpServers != settings.mcpServers {
            Task { await applyMCPServers() }
        }
        if oldValue.serverEnabled != settings.serverEnabled || oldValue.serverPort != settings.serverPort
            || oldValue.serverRequiresKey != settings.serverRequiresKey
            || oldValue.serverAllowedOrigins != settings.serverAllowedOrigins
        {
            if settings.serverEnabled { startServer() } else { server.stop() }
        }
    }

    func applyMCPServers() async {
        mcpStatuses = await mcp.apply(settings.mcpServers)
    }

    func startServer() {
        var key: String?
        if settings.serverRequiresKey {
            key = KeychainStore.read(.serverAPIKey)
            if key == nil || key?.isEmpty == true {
                let generated = KeychainStore.generateKey()
                KeychainStore.write(.serverAPIKey, generated)
                key = generated
            }
        }
        server.start(
            engine: engine,
            configuration: ServerConfiguration(
                port: settings.serverPort, apiKey: key, allowedOrigins: Set(settings.serverAllowedOrigins)),
            options: settings.generation)
    }

    // MARK: - Models

    var recommendation: ModelRecommendation? {
        let unsupported = unsupportedArchitectures
        return catalog?.recommend(memoryBytes: hardware.memoryBytes, supports: { !unsupported.contains($0) })
    }

    /// False for catalog models whose architecture the AI engine in this version doesn't know.
    func canRun(_ entry: CatalogModel) -> Bool {
        entry.isRunnable { !unsupportedArchitectures.contains($0) }
    }

    private func checkCatalogArchitectures() async {
        var unsupported: Set<String> = []
        for architecture in Set(catalog?.models.compactMap(\.architecture) ?? [])
        where await !MLXEngine.supports(architecture: architecture) {
            unsupported.insert(architecture)
        }
        unsupportedArchitectures = unsupported
    }

    func displayName(for repo: String) -> String {
        catalog?.model(id: repo)?.displayName ?? repo.split(separator: "/").last.map(String.init) ?? repo
    }

    func loadModel(id: String) async {
        let directory = downloads.downloader.directory(for: id)
        let name = displayName(for: id)
        modelState = .loading(fraction: 0, name: name)
        do {
            try await engine.load(modelDirectory: directory, id: id, displayName: name) { progress in
                Task { @MainActor [weak self] in
                    guard let self, case .loading = self.modelState else { return }
                    self.modelState = .loading(fraction: progress.fractionCompleted, name: name)
                }
            }
            if let loaded = await engine.loadedModel {
                modelState = .loaded(loaded)
            }
            if settings.selectedModelID != id { settings.selectedModelID = id }
        } catch {
            modelState = .failed(error.localizedDescription)
        }
    }

    func unloadModel() async {
        await engine.unload()
        modelState = .none
    }

    /// Context window used for conversations: the user's override, or what fits this Mac.
    func effectiveContextLength(for model: LoadedModel) -> Int {
        let catalogModel = catalog?.model(id: model.id)
        let fitting = catalogModel.flatMap { catalog?.fittingContext(for: $0, budgetGB: catalog?.budgetGB(memoryBytes: hardware.memoryBytes) ?? 0) }
        let preferred = settings.contextLength ?? fitting ?? min(model.contextLength, 32_768)
        return max(4_096, min(preferred, model.contextLength))
    }

    private func startMemoryMonitor() {
        memoryTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.memory = await self.engine.memory()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    // MARK: - Conversations

    func reloadConversations() {
        do {
            conversations = try store.conversations(search: searchText)
        } catch {
            alertMessage = String(localized: "Conversations could not be loaded: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func newConversation() -> Conversation {
        // Chat and agent are one kind of conversation now: tools are always available and the
        // permission level decides what needs approval.
        let conversation = Conversation(
            title: String(localized: "New Conversation"), mode: settings.defaultMode, agentMode: true,
            modelID: settings.selectedModelID)
        do {
            try store.save(conversation)
        } catch {
            alertMessage = String(localized: "The conversation could not be created: \(error.localizedDescription)")
        }
        searchText = ""
        reloadConversations()
        selection = conversation.id
        return conversation
    }

    /// Starts a new conversation with a first message (start screen and suggestions).
    func startConversation(with text: String) {
        let conversation = newConversation()
        if let session = session(for: conversation.id) {
            send(text, in: session)
        }
    }

    func session(for id: String) -> ChatSession? {
        if let session = sessions[id] { return session }
        guard let conversation = (try? store.conversation(id: id)) ?? nil else { return nil }
        let session = ChatSession(conversation: conversation)
        session.messages = (try? store.messages(conversationID: id)) ?? []
        for record in (try? store.toolCalls(conversationID: id)) ?? [] { session.toolCalls[record.id] = record }
        sessions[id] = session
        return session
    }

    func update(_ session: ChatSession, _ change: (inout Conversation) -> Void) {
        change(&session.conversation)
        session.conversation.updatedAt = Date()
        do {
            try store.save(session.conversation)
        } catch {
            alertMessage = String(localized: "The conversation could not be saved: \(error.localizedDescription)")
        }
        reloadConversations()
    }

    func rename(_ id: String, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let session = session(for: id) {
            update(session) { $0.title = trimmed }
        }
    }

    func delete(_ id: String) {
        if let session = sessions[id] {
            stop(session)
            sessions[id] = nil
        }
        try? store.deleteConversation(id: id)
        if selection == id { selection = nil }
        reloadConversations()
        // A task whose conversation was deleted starts a new one on its next run.
        reloadScheduledTasks()
    }

    func chooseWorkspace(for session: ChatSession) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Choose Folder")
        panel.message = String(localized: "Personal AI works in this folder. With “Free in Chosen Folder” it may change files here without asking.")
        if panel.runModal() == .OK, let url = panel.url {
            let canonical = PathPolicy.canonicalize(url.path)
            if PathPolicy.isInside(canonical, root: PathPolicy.canonicalize(Self.appSupportDirectory.path)) {
                alertMessage = String(localized: "Personal AI's own data folder can't be used as a work folder.")
                return
            }
            if canonical.path == FileManager.default.homeDirectoryForCurrentUser.path || canonical.path == "/" {
                alertMessage = String(localized: "Choose a specific folder, not your whole home folder or the whole disk.")
                return
            }
            update(session) { $0.workspacePath = canonical.path }
        }
    }

    func clearWorkspace(for session: ChatSession) {
        update(session) { $0.workspacePath = nil }
    }

    // MARK: - Running turns

    func send(_ text: String, in session: ChatSession) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !session.isRunning else { return }
        let message = ChatMessage.user(trimmed)
        append(message, stats: nil, to: session)
        if session.messages.filter({ $0.message.role == .user }).count == 1 {
            let firstLine = trimmed.components(separatedBy: .newlines).first ?? trimmed
            let title = firstLine.count > 48 ? String(firstLine.prefix(47)) + "…" : firstLine
            update(session) { $0.title = title }
        }
        run(session)
    }

    /// Removes the last answer (everything after the last user message) and generates it again.
    func regenerate(_ session: ChatSession) {
        guard !session.isRunning, let lastUser = session.lastUserMessage,
            let index = session.messages.firstIndex(where: { $0.id == lastUser.id }), index + 1 < session.messages.count
        else { return }
        let firstAfter = session.messages[index + 1]
        try? store.deleteMessages(from: firstAfter.id, conversationID: session.conversation.id)
        session.messages.removeSubrange((index + 1)...)
        run(session)
    }

    /// Replaces the last user message (and the answer to it) with `text`.
    func editLastUserMessage(_ session: ChatSession, to text: String) {
        guard !session.isRunning, let lastUser = session.lastUserMessage,
            let index = session.messages.firstIndex(where: { $0.id == lastUser.id })
        else { return }
        try? store.deleteMessages(from: lastUser.id, conversationID: session.conversation.id)
        session.messages.removeSubrange(index...)
        send(text, in: session)
    }

    func stop(_ session: ChatSession) {
        session.task?.cancel()
        approvals.denyAll(conversationID: session.conversation.id)
    }

    func append(_ message: ChatMessage, stats: GenerationStats?, to session: ChatSession) {
        session.messages.append(StoredMessage(message: message, stats: stats))
        do {
            try store.append(message, stats: stats, conversationID: session.conversation.id)
        } catch {
            session.errorMessage = String(localized: "A message could not be saved: \(error.localizedDescription)")
        }
    }

    func makeSearchProvider() -> (any SearchProvider)? {
        settings.makeSearchProvider(braveKey: settings.searchProvider == .brave ? KeychainStore.read(.braveAPIKey) : nil)
    }

    private func run(_ session: ChatSession) {
        guard let model = modelState.loadedModel else {
            session.errorMessage = String(localized: "The AI model isn't loaded yet. Wait for it to load, or choose one in the model library.")
            return
        }
        let conversation = session.conversation
        let workspace = conversation.workspacePath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let searchProvider = makeSearchProvider()
        let toolContext = ToolContext(
            conversationID: conversation.id, workspace: workspace, settings: settings.tools, searchProvider: searchProvider)
        let permissionContext = PermissionContext(
            mode: conversation.mode, workspace: workspace, approvedHosts: Set(conversation.approvedHosts),
            implicitlyApprovedHosts: searchProvider?.hosts ?? [], allowRules: allowRules, untrustedContentInTurn: false,
            approvedPersonalData: Set(conversation.approvedPersonalData), personalDataInTurn: false,
            protectedDirectories: [Self.appSupportDirectory])
        let request = AgentRequest(
            conversationID: conversation.id, history: session.messages.map(\.message),
            userSystemPrompt: conversation.systemPrompt, agentMode: true, options: settings.generation,
            maxIterations: settings.maxAgentIterations, contextLength: effectiveContextLength(for: model),
            toolContext: toolContext, permissionContext: permissionContext)
        let loop = AgentLoop(
            engine: engine, registry: registry,
            executor: ToolExecutor(registry: registry, audit: audit),
            approver: UIApprovalProvider(center: approvals))
        consume(loop.run(request), in: session)
    }

    /// Feeds an agent run's events into a session: streaming text, tool cards, persistence and
    /// permission changes. `onFinish` runs on the main actor once the session is idle again, with
    /// the error message if the run failed.
    func consume(
        _ events: AsyncThrowingStream<AgentEvent, Error>, in session: ChatSession,
        onFinish: (@MainActor (_ error: String?) -> Void)? = nil
    ) {
        session.resetLiveState()
        session.isRunning = true
        session.task = Task { [weak self, weak session] in
            var pendingStats: GenerationStats?
            var failure: String?
            do {
                for try await event in events {
                    // Closed (deleted) mid-run: stop reading, but still report the end below.
                    guard let self, let session else { break }
                    switch event {
                    case .generationStarted(let iteration):
                        session.statusLine = iteration == 1 ? String(localized: "Thinking…") : String(localized: "Working…")
                    case .textDelta(let chunk):
                        session.streamingText += chunk
                        session.statusLine = nil
                    case .reasoningDelta(let chunk):
                        session.streamingReasoning += chunk
                    case .stats(let stats):
                        pendingStats = stats
                        session.lastStats = stats
                    case .assistantMessage(let message):
                        self.append(message, stats: pendingStats, to: session)
                        pendingStats = nil
                        session.streamingText = ""
                        session.streamingReasoning = ""
                    case .toolCallUpdated(let record):
                        if let index = session.liveToolCalls.firstIndex(where: { $0.id == record.id }) {
                            session.liveToolCalls[index] = record
                        } else {
                            session.liveToolCalls.append(record)
                        }
                        session.statusLine = record.status == .awaitingApproval ? String(localized: "Waiting for your answer…") : nil
                    case .toolMessage(let message, let record):
                        session.toolCalls[record.id] = record
                        session.liveToolCalls.removeAll { $0.id == record.id }
                        try? self.store.save(record, conversationID: session.conversation.id)
                        self.append(message, stats: nil, to: session)
                    case .permissionChange(let change):
                        self.apply(change, to: session)
                    case .malformedToolCall:
                        session.statusLine = String(localized: "Trying again…")
                    case .contextTrimmed:
                        session.contextTrimmed = true
                    case .finished(let reason):
                        switch reason {
                        case .completed: session.statusLine = nil
                        case .cancelled: session.statusLine = String(localized: "Stopped.")
                        case .iterationLimit(let limit):
                            session.statusLine = String(localized: "Paused after \(limit) steps. Send a message to continue.")
                        }
                    }
                }
            } catch {
                failure = error.localizedDescription
                session?.errorMessage = error.localizedDescription
            }
            guard let session else {
                onFinish?(failure ?? String(localized: "The conversation was closed."))
                return
            }
            // Keep partial text if generation was interrupted before the message was finished.
            if !session.streamingText.isEmpty {
                self?.append(.assistant(session.streamingText), stats: pendingStats, to: session)
                session.streamingText = ""
            }
            session.streamingReasoning = ""
            session.liveToolCalls = []
            session.isRunning = false
            session.task = nil
            onFinish?(failure)
        }
    }

    private func apply(_ change: PermissionStateChange, to session: ChatSession) {
        if change.taintsTurn { session.turnTainted = true }
        for rule in change.newRules where !allowRules.contains(where: { $0.kind == rule.kind && $0.pattern == rule.pattern }) {
            try? store.add(rule)
            allowRules.append(rule)
        }
        if !change.approvedHosts.isEmpty {
            let hosts = Set(session.conversation.approvedHosts).union(change.approvedHosts)
            update(session) { $0.approvedHosts = hosts.sorted() }
        }
        if !change.approvedPersonalData.isEmpty {
            let sources = Set(session.conversation.approvedPersonalData).union(change.approvedPersonalData)
            update(session) { $0.approvedPersonalData = PersonalDataSource.allCases.filter(sources.contains) }
        }
    }

    // MARK: - Personal data

    /// Whether the agent reads `source` without asking first (an `AllowRule` of kind `.personalData`).
    func readsWithoutAsking(_ source: PersonalDataSource) -> Bool {
        allowRules.contains { $0.kind == .personalData && $0.pattern == source.rawValue }
    }

    func setReadsWithoutAsking(_ source: PersonalDataSource, _ enabled: Bool) {
        if enabled {
            guard !readsWithoutAsking(source) else { return }
            let rule = AllowRule(kind: .personalData, pattern: source.rawValue)
            try? store.add(rule)
            allowRules.append(rule)
        } else {
            for rule in allowRules where rule.kind == .personalData && rule.pattern == source.rawValue {
                deleteRule(rule)
            }
        }
    }

    func deleteRule(_ rule: AllowRule) {
        try? store.deleteAllowRule(id: rule.id)
        allowRules.removeAll { $0.id == rule.id }
    }
}
