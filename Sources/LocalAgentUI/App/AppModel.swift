import AppKit
import Foundation
import LocalAgentCore
import LocalAgentMCP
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
    let engine: MLXEngine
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
    var memory: EngineMemory = .zero
    var allowRules: [AllowRule] = []
    var mcpStatuses: [UUID: MCPStatus] = [:]
    var showFirstRun = false
    var alertMessage: String?
    @ObservationIgnored private var sessions: [String: ChatSession] = [:]
    @ObservationIgnored private var memoryTask: Task<Void, Never>?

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
            startupProblem = "Could not open the conversation database (\(error.localizedDescription)). Conversations will not be saved."
            // An in-memory SQLite database only fails if SQLite itself is broken.
            store = try! ConversationStore()  // swiftlint:disable:this force_try
        }
        self.store = store
        let loadedSettings = (try? store.loadSettings()) ?? AppSettings()
        self.settings = loadedSettings
        self.engine = MLXEngine(cacheLimitMB: loadedSettings.mlxCacheLimitMB)
        self.registry = ToolRegistry.builtIn()
        self.audit = FileAuditLog(fileURL: Self.appSupportDirectory.appendingPathComponent("audit.jsonl"))
        self.catalog = try? ModelCatalog.bundled()
        self.hardware = HardwareInfo.current(diskPath: Self.appSupportDirectory)
        self.downloads = DownloadController(
            downloader: ModelDownloader(
                modelsDirectory: Self.appSupportDirectory.appendingPathComponent("Models", isDirectory: true),
                token: KeychainStore.read(.huggingFaceToken)))
        self.mcp = MCPManager(registry: registry)
        alertMessage = startupProblem

        reloadConversations()
        allowRules = (try? store.allowRules()) ?? []
        downloads.onFinished = { [weak self] repo in
            guard let self else { return }
            Task { await self.loadModel(id: repo) }
        }

        if let id = settings.selectedModelID, downloads.downloader.isDownloaded(id) {
            Task { await loadModel(id: id) }
        } else if let first = downloads.downloader.downloadedRepos().first {
            Task { await loadModel(id: first) }
        } else {
            showFirstRun = true
        }
        Task { await applyMCPServers() }
        if settings.serverEnabled { startServer() }
        startMemoryMonitor()
    }

    // MARK: - Settings

    private func persistSettings(oldValue: AppSettings) {
        do {
            try store.saveSettings(settings)
        } catch {
            alertMessage = "Could not save settings: \(error.localizedDescription)"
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
        catalog?.recommend(memoryBytes: hardware.memoryBytes)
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
            showFirstRun = false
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
            alertMessage = "Could not load conversations: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func newConversation() -> Conversation {
        let conversation = Conversation(
            mode: settings.defaultMode, agentMode: settings.defaultAgentMode, modelID: settings.selectedModelID)
        do {
            try store.save(conversation)
        } catch {
            alertMessage = "Could not create the conversation: \(error.localizedDescription)"
        }
        searchText = ""
        reloadConversations()
        selection = conversation.id
        return conversation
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
            alertMessage = "Could not save the conversation: \(error.localizedDescription)"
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
    }

    func chooseWorkspace(for session: ChatSession) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Use as Workspace"
        panel.message = "The agent can read and write freely inside this folder (in Workspace and Auto modes)."
        if panel.runModal() == .OK, let url = panel.url {
            let canonical = PathPolicy.canonicalize(url.path)
            if PathPolicy.isInside(canonical, root: PathPolicy.canonicalize(Self.appSupportDirectory.path)) {
                alertMessage = "Personal AI's own data folder can't be used as a work folder."
                return
            }
            if canonical.path == FileManager.default.homeDirectoryForCurrentUser.path || canonical.path == "/" {
                alertMessage = "Choose a project folder, not your whole home folder or the disk root."
                return
            }
            update(session) { $0.workspacePath = canonical.path }
        }
    }

    // MARK: - Running turns

    func send(_ text: String, in session: ChatSession) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !session.isRunning else { return }
        let message = ChatMessage.user(trimmed)
        append(message, stats: nil, to: session)
        if session.conversation.title == "New conversation" {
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

    private func append(_ message: ChatMessage, stats: GenerationStats?, to session: ChatSession) {
        session.messages.append(StoredMessage(message: message, stats: stats))
        do {
            try store.append(message, stats: stats, conversationID: session.conversation.id)
        } catch {
            session.errorMessage = "Could not save a message: \(error.localizedDescription)"
        }
    }

    private func makeSearchProvider() -> (any SearchProvider)? {
        settings.makeSearchProvider(braveKey: settings.searchProvider == .brave ? KeychainStore.read(.braveAPIKey) : nil)
    }

    private func run(_ session: ChatSession) {
        guard let model = modelState.loadedModel else {
            session.errorMessage = "No model is loaded. Choose or download a model first."
            return
        }
        session.resetLiveState()
        session.isRunning = true
        let conversation = session.conversation
        let workspace = conversation.workspacePath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let searchProvider = conversation.agentMode ? makeSearchProvider() : nil
        let toolContext = ToolContext(
            conversationID: conversation.id, workspace: workspace, settings: settings.tools, searchProvider: searchProvider)
        let permissionContext = PermissionContext(
            mode: conversation.mode, workspace: workspace, approvedHosts: Set(conversation.approvedHosts),
            implicitlyApprovedHosts: searchProvider?.hosts ?? [], allowRules: allowRules, untrustedContentInTurn: false,
            protectedDirectories: [Self.appSupportDirectory])
        let request = AgentRequest(
            conversationID: conversation.id, history: session.messages.map(\.message),
            userSystemPrompt: conversation.systemPrompt, agentMode: conversation.agentMode, options: settings.generation,
            maxIterations: settings.maxAgentIterations, contextLength: effectiveContextLength(for: model),
            toolContext: toolContext, permissionContext: permissionContext)
        let loop = AgentLoop(
            engine: engine, registry: registry,
            executor: ToolExecutor(registry: registry, audit: audit),
            approver: UIApprovalProvider(center: approvals))

        session.task = Task { [weak self, weak session] in
            var pendingStats: GenerationStats?
            do {
                for try await event in loop.run(request) {
                    guard let self, let session else { return }
                    switch event {
                    case .generationStarted(let iteration):
                        session.statusLine = iteration == 1 ? "Thinking…" : "Working… (step \(iteration))"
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
                        session.statusLine = record.status == .awaitingApproval ? "Waiting for your approval…" : nil
                    case .toolMessage(let message, let record):
                        session.toolCalls[record.id] = record
                        session.liveToolCalls.removeAll { $0.id == record.id }
                        try? self.store.save(record, conversationID: session.conversation.id)
                        self.append(message, stats: nil, to: session)
                    case .permissionChange(let change):
                        self.apply(change, to: session)
                    case .malformedToolCall:
                        session.statusLine = "The model produced an unreadable tool call; asking it to retry…"
                    case .contextTrimmed:
                        session.contextTrimmed = true
                    case .finished(let reason):
                        switch reason {
                        case .completed: session.statusLine = nil
                        case .cancelled: session.statusLine = "Stopped."
                        case .iterationLimit(let limit):
                            session.statusLine = "Stopped after \(limit) steps (the agent step limit). Send a message to continue."
                        }
                    }
                }
            } catch {
                session?.errorMessage = error.localizedDescription
            }
            guard let session else { return }
            // Keep partial text if generation was interrupted before the message was finished.
            if !session.streamingText.isEmpty {
                self?.append(.assistant(session.streamingText), stats: pendingStats, to: session)
                session.streamingText = ""
            }
            session.streamingReasoning = ""
            session.liveToolCalls = []
            session.isRunning = false
            session.task = nil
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
    }

    func deleteRule(_ rule: AllowRule) {
        try? store.deleteAllowRule(id: rule.id)
        allowRules.removeAll { $0.id == rule.id }
    }
}
