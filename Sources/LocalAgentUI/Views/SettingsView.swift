import AppKit
import LocalAgentCore
import LocalAgentMCP
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") {
                GeneralSettings()
            }
            Tab("Access", systemImage: "hand.raised") {
                AccessSettings()
            }
            Tab("Advanced", systemImage: "slider.horizontal.3") {
                AdvancedSettings()
            }
        }
        .frame(width: 620, height: 560)
    }
}

// MARK: - General

struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(showTechnicalDetailsKey) private var showTechnical = false
    @State private var showingLibrary = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section("AI Model") {
                LabeledContent("In use") {
                    ModelStatusView()
                        .fixedSize()
                }
                Button("Manage Models…") { showingLibrary = true }
            }
            Section {
                Picker("Permission level", selection: $model.settings.defaultMode) {
                    ForEach(PermissionMode.allCases) { mode in
                        Text(mode.friendlyTitle).tag(mode)
                    }
                }
            } header: {
                Text("New Conversations")
            } footer: {
                Text(model.settings.defaultMode.friendlyExplanation)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Show technical details", isOn: $showTechnical)
            } footer: {
                Text("Shows speed and memory use, the exact tools and arguments, and why Personal AI asks for permission.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingLibrary) {
            ModelLibraryView()
                .environment(model)
                .frame(minWidth: 600, minHeight: 500)
        }
    }
}

// MARK: - Access

struct AccessSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showingAudit = false

    /// Personal data rules are shown as switches under Your Information instead.
    private var otherRules: [AllowRule] {
        model.allowRules.filter { $0.kind != .personalData }
    }

    var body: some View {
        Form {
            Section {
                PersonalDataAccessList(showsReadWithoutAsking: true)
            } header: {
                Text("Your Information")
            } footer: {
                Text("Personal AI only reads these apps, and nothing leaves your Mac. It asks once in each conversation before it reads one, unless you turn on Read without asking first. After it has read something, it always asks before it uses the internet or runs a command.")
                    .foregroundStyle(.secondary)
            }
            Section {
                if otherRules.isEmpty {
                    Text("Nothing yet. When Personal AI asks, “Always Allow” adds the action here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(otherRules) { rule in
                    HStack {
                        Text(rule.friendlyText).font(.callout)
                        Spacer()
                        Text(rule.createdAt, style: .date).font(.caption).foregroundStyle(.secondary)
                        Button(role: .destructive) {
                            model.deleteRule(rule)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(rule.friendlyText)")
                    }
                }
            } header: {
                Text("Always Allowed")
            } footer: {
                Text("Risky actions are never covered: deleting files, administrator rights, passwords and keys, and unknown websites always ask.")
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("Show Activity Log…") { showingAudit = true }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.auditLogURL]) }
                }
            } header: {
                Text("Activity Log")
            } footer: {
                Text("Everything Personal AI does with your files, apps and the internet is recorded here, including what you allowed and declined.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingAudit) {
            AuditLogView()
                .environment(model)
        }
    }
}

// MARK: - Advanced

struct AdvancedSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Answers") {
                LabeledContent("Creativity") {
                    Slider(value: $model.settings.generation.temperature, in: 0...1.5, step: 0.05)
                    Text(String(format: "%.2f", model.settings.generation.temperature)).monospacedDigit().frame(width: 40)
                }
                .help("Temperature. Lower gives more predictable answers.")
                LabeledContent("Top-p") {
                    Slider(value: $model.settings.generation.topP, in: 0.1...1, step: 0.05)
                    Text(String(format: "%.2f", model.settings.generation.topP)).monospacedDigit().frame(width: 40)
                }
                Stepper("Longest answer: \(model.settings.generation.maxTokens) tokens", value: $model.settings.generation.maxTokens, in: 256...32_768, step: 256)
                Toggle("Let the model think before answering", isOn: $model.settings.generation.enableThinking)
                Stepper("Most steps per answer: \(model.settings.maxAgentIterations)", value: $model.settings.maxAgentIterations, in: 1...100)
            }
            Section("Memory") {
                LabeledContent("Context length") {
                    HStack {
                        TextField("Automatic", value: $model.settings.contextLength, format: .number)
                            .frame(width: 100)
                        Text("tokens (empty = what fits this Mac)").foregroundStyle(.secondary)
                    }
                }
                Picker("KV cache", selection: $model.settings.generation.kvCacheBits) {
                    Text("Full precision").tag(Int?.none)
                    Text("8-bit (less memory)").tag(Int?.some(8))
                    Text("4-bit (least memory)").tag(Int?.some(4))
                }
            }
            Section("Commands") {
                Stepper("Time limit: \(Int(model.settings.tools.shellTimeoutSeconds)) s", value: $model.settings.tools.shellTimeoutSeconds, in: 5...600, step: 5)
                Stepper("Output kept: \(model.settings.tools.shellOutputCapBytes / 1000) KB", value: $model.settings.tools.shellOutputCapBytes, in: 4_000...400_000, step: 4_000)
            }
            SearchSettingsSection()
            MCPSettingsSection()
            ServerSettingsSection()
            Section {
                SecretField(title: String(localized: "Access token (only for gated models)"), key: .huggingFaceToken)
            } header: {
                Text("Hugging Face")
            } footer: {
                Text("Takes effect after restarting Personal AI.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Edits a Keychain item without ever showing the stored value.
struct SecretField: View {
    let title: String
    let key: KeychainStore.Key
    @State private var value = ""
    @State private var hasValue = false

    var body: some View {
        HStack {
            SecureField(title, text: $value, prompt: Text(hasValue ? "•••••••• (saved)" : "Not set"))
            Button("Save") {
                KeychainStore.write(key, value)
                hasValue = !value.isEmpty
                value = ""
            }
            .disabled(value.isEmpty)
            if hasValue {
                Button("Remove", role: .destructive) {
                    KeychainStore.write(key, "")
                    hasValue = false
                }
            }
        }
        .onAppear { hasValue = KeychainStore.read(key) != nil }
    }
}

// MARK: - Activity log

struct AuditLogView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [AuditEntry] = []
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Activity Log").font(.headline)
                Spacer()
                TextField("Filter", text: $filter).frame(width: 200)
                Button("Export…", action: export)
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Table(filtered) {
                TableColumn("Time") { entry in Text(entry.timestamp, format: .dateTime.month().day().hour().minute().second()) }
                    .width(min: 110, ideal: 130)
                TableColumn("Tool", value: \.toolName).width(min: 70, ideal: 90)
                TableColumn("Level") { entry in Text(entry.mode.friendlyTitle) }.width(min: 80, ideal: 110)
                TableColumn("Outcome") { entry in Text(entry.outcome.rawValue) }.width(min: 90, ideal: 110)
                TableColumn("Action") { entry in
                    Text(entry.actions.map(\.summary).joined(separator: "; "))
                        .help(entry.actions.map(\.summary).joined(separator: "\n"))
                }
                TableColumn("Decision", value: \.decision)
            }
        }
        .padding()
        .frame(minWidth: 860, minHeight: 480)
        .task { entries = Array(await model.audit.entries(limit: 5_000).reversed()) }
    }

    private var filtered: [AuditEntry] {
        guard !filter.isEmpty else { return entries }
        return entries.filter { entry in
            entry.toolName.localizedCaseInsensitiveContains(filter)
                || entry.decision.localizedCaseInsensitiveContains(filter)
                || entry.actions.contains { $0.summary.localizedCaseInsensitiveContains(filter) }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "personal-ai-activity.jsonl"
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                try FileManager.default.copyItem(at: model.auditLogURL, to: url)
            } catch {
                model.alertMessage = String(localized: "The log could not be exported: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Web search

struct SearchSettingsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            Picker("Search with", selection: $model.settings.searchProvider) {
                ForEach(SearchProviderKind.allCases) { kind in Text(kind.title).tag(kind) }
            }
            switch model.settings.searchProvider {
            case .duckDuckGo:
                Text("Uses DuckDuckGo without a key. It is unofficial and may stop working for a while; switch to Brave or SearXNG if searches fail.")
                    .font(.caption).foregroundStyle(.secondary)
            case .brave:
                SecretField(title: String(localized: "Brave Search API key"), key: .braveAPIKey)
                Text("Free tier available at api-dashboard.search.brave.com. The key is stored in your Keychain.")
                    .font(.caption).foregroundStyle(.secondary)
            case .searxng:
                TextField("Instance URL", text: $model.settings.searxngURL, prompt: Text(verbatim: "https://searx.example.org"))
                Text("The instance must allow JSON output (search.formats: json).").font(.caption).foregroundStyle(.secondary)
            case .none:
                Text("Personal AI can't search the web.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Web Search")
        } footer: {
            Text("Search words are sent to the service you choose here. Opening the pages it finds still follows each conversation's permission level.")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Local server

struct ServerSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var revealKey = false

    var body: some View {
        @Bindable var model = model
        Section {
            Toggle("Run local server", isOn: $model.settings.serverEnabled)
            TextField("Port", value: $model.settings.serverPort, format: .number.grouping(.never))
            Toggle("Require an API key", isOn: $model.settings.serverRequiresKey)
            switch model.server.state {
            case .stopped: Text("Stopped").foregroundStyle(.secondary)
            case .starting: Text("Starting…")
            case .running(let port):
                Text("Running at http://127.0.0.1:\(String(port))/v1 · \(model.server.requestCount) connections")
                    .textSelection(.enabled)
            case .failed(let message): Text("Failed: \(message)").foregroundStyle(.red)
            }
            if model.settings.serverRequiresKey {
                HStack {
                    Text(revealKey ? (KeychainStore.read(.serverAPIKey) ?? String(localized: "(created when the server starts)")) : "••••••••••••")
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    Button(revealKey ? "Hide" : "Show") { revealKey.toggle() }
                    Button("New Key") {
                        KeychainStore.write(.serverAPIKey, KeychainStore.generateKey())
                        if model.settings.serverEnabled { model.startServer() }
                    }
                }
            }
        } header: {
            Text("Local Server for Developers")
        } footer: {
            Text("An OpenAI-compatible API on 127.0.0.1 only (GET /v1/models, POST /v1/chat/completions). It never runs tools. Requests from web pages and from other computers are rejected.")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - MCP

struct MCPSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var editing: MCPServerConfig?

    var body: some View {
        Section {
            if model.settings.mcpServers.isEmpty {
                Text("No extensions added.").foregroundStyle(.secondary)
            }
            ForEach(model.settings.mcpServers) { server in
                HStack {
                    VStack(alignment: .leading) {
                        Text(server.name)
                        Text(([server.command] + server.arguments).joined(separator: " "))
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Text(model.mcpStatuses[server.id]?.label ?? (server.enabled ? String(localized: "Not connected") : String(localized: "Turned off")))
                            .font(.caption)
                            .foregroundStyle(statusColor(model.mcpStatuses[server.id]))
                    }
                    Spacer()
                    Button("Edit") { editing = server }
                    Button(role: .destructive) {
                        model.settings.mcpServers.removeAll { $0.id == server.id }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(server.name)")
                }
            }
            HStack {
                Button("Add Server…") { editing = MCPServerConfig(name: "", command: "") }
                Button("Reconnect All") { Task { await model.applyMCPServers() } }
            }
            .sheet(item: $editing) { server in
                MCPServerEditor(server: server) { updated in
                    if let index = model.settings.mcpServers.firstIndex(where: { $0.id == updated.id }) {
                        model.settings.mcpServers[index] = updated
                    } else {
                        model.settings.mcpServers.append(updated)
                    }
                }
            }
        } header: {
            Text("Extensions (MCP Servers)")
        } footer: {
            Text("MCP servers are programs that run on your Mac with your permissions. Only add servers you trust. Their tools ask first unless you chose “Ask Only When Risky” or “Always Allow”, and what they return is treated as untrusted.")
                .foregroundStyle(.secondary)
        }
    }

    private func statusColor(_ status: MCPStatus?) -> Color {
        switch status {
        case .connected: return .green
        case .failed: return .red
        default: return .secondary
        }
    }
}

struct MCPServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var server: MCPServerConfig
    @State private var argumentsText: String
    @State private var environmentText: String
    let onSave: (MCPServerConfig) -> Void

    init(server: MCPServerConfig, onSave: @escaping (MCPServerConfig) -> Void) {
        _server = State(initialValue: server)
        _argumentsText = State(initialValue: server.arguments.joined(separator: "\n"))
        _environmentText = State(initialValue: server.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n"))
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MCP server").font(.headline)
            Form {
                TextField("Name", text: $server.name)
                TextField("Command", text: $server.command, prompt: Text("npx, uvx or /path/to/server"))
                VStack(alignment: .leading) {
                    Text("Arguments (one per line)").font(.caption)
                    TextEditor(text: $argumentsText).font(.callout.monospaced()).frame(height: 70)
                }
                VStack(alignment: .leading) {
                    Text("Environment (KEY=value per line)").font(.caption)
                    TextEditor(text: $environmentText).font(.callout.monospaced()).frame(height: 60)
                }
                Toggle("Enabled", isOn: $server.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    var updated = server
                    updated.arguments = argumentsText.components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    var environment: [String: String] = [:]
                    for line in environmentText.components(separatedBy: .newlines) {
                        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                        if parts.count == 2, !parts[0].trimmingCharacters(in: .whitespaces).isEmpty {
                            environment[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1]
                        }
                    }
                    updated.environment = environment
                    onSave(updated)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(server.name.trimmingCharacters(in: .whitespaces).isEmpty || server.command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .frame(width: 520)
    }
}
