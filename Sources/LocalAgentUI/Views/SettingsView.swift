import AppKit
import LocalAgentCore
import LocalAgentMCP
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            PermissionSettings()
                .tabItem { Label("Permissions", systemImage: "lock.shield") }
            SearchSettings()
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
            ServerSettings()
                .tabItem { Label("Server", systemImage: "network") }
            MCPSettings()
                .tabItem { Label("MCP", systemImage: "puzzlepiece.extension") }
        }
        .frame(width: 640, height: 520)
    }
}

// MARK: - General

struct GeneralSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Model") {
                ModelStatusView()
                LabeledContent("Context length") {
                    HStack {
                        TextField(
                            "Automatic", value: $model.settings.contextLength,
                            format: .number)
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
            Section("Generation") {
                LabeledContent("Temperature") {
                    Slider(value: $model.settings.generation.temperature, in: 0...1.5, step: 0.05)
                    Text(String(format: "%.2f", model.settings.generation.temperature)).monospacedDigit().frame(width: 40)
                }
                LabeledContent("Top-p") {
                    Slider(value: $model.settings.generation.topP, in: 0.1...1, step: 0.05)
                    Text(String(format: "%.2f", model.settings.generation.topP)).monospacedDigit().frame(width: 40)
                }
                Stepper("Max answer length: \(model.settings.generation.maxTokens) tokens", value: $model.settings.generation.maxTokens, in: 256...32_768, step: 256)
                Toggle("Let models think before answering", isOn: $model.settings.generation.enableThinking)
            }
            Section("New conversations") {
                Toggle("Start in agent mode", isOn: $model.settings.defaultAgentMode)
                Picker("Default permission mode", selection: $model.settings.defaultMode) {
                    ForEach(PermissionMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                Text(model.settings.defaultMode.explanation).font(.caption).foregroundStyle(.secondary)
                Stepper("Agent step limit: \(model.settings.maxAgentIterations)", value: $model.settings.maxAgentIterations, in: 1...100)
            }
            Section("Shell") {
                Stepper("Default timeout: \(Int(model.settings.tools.shellTimeoutSeconds)) s", value: $model.settings.tools.shellTimeoutSeconds, in: 5...600, step: 5)
                Stepper("Output kept: \(model.settings.tools.shellOutputCapBytes / 1000) KB", value: $model.settings.tools.shellOutputCapBytes, in: 4_000...400_000, step: 4_000)
            }
            Section("Hugging Face") {
                SecretField(title: "Access token (only for gated models)", key: .huggingFaceToken)
                Text("Takes effect after restarting Personal AI.").font(.caption).foregroundStyle(.secondary)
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

// MARK: - Permissions

struct PermissionSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showingAudit = false

    var body: some View {
        Form {
            Section("Always-allow rules") {
                if model.allowRules.isEmpty {
                    Text("No rules. Choose “Always allow” in an approval prompt to add one.").foregroundStyle(.secondary)
                }
                ForEach(model.allowRules) { rule in
                    HStack {
                        Text(rule.displayText).font(.callout.monospaced())
                        Spacer()
                        Text(rule.createdAt, style: .date).font(.caption).foregroundStyle(.secondary)
                        Button(role: .destructive) {
                            model.deleteRule(rule)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove rule \(rule.displayText)")
                    }
                }
                Text("Rules never cover dangerous actions: deletes, sudo, credentials, piping downloads into a shell, unknown hosts and similar always ask.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Audit log") {
                Text("Every tool call is recorded in an append-only log: \(model.auditLogURL.path)")
                    .font(.caption)
                    .textSelection(.enabled)
                HStack {
                    Button("Show Audit Log…") { showingAudit = true }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.auditLogURL]) }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingAudit) {
            AuditLogView()
                .environment(model)
        }
    }
}

struct AuditLogView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [AuditEntry] = []
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Audit log").font(.headline)
                Spacer()
                TextField("Filter", text: $filter).frame(width: 200)
                Button("Export…", action: export)
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Table(filtered) {
                TableColumn("Time") { entry in Text(entry.timestamp, format: .dateTime.month().day().hour().minute().second()) }
                    .width(min: 110, ideal: 130)
                TableColumn("Tool", value: \.toolName).width(min: 70, ideal: 90)
                TableColumn("Mode") { entry in Text(entry.mode.title) }.width(60)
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
        panel.nameFieldStringValue = "localagent-audit.jsonl"
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                try FileManager.default.copyItem(at: model.auditLogURL, to: url)
            } catch {
                model.alertMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Search

struct SearchSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Web search provider") {
                Picker("Provider", selection: $model.settings.searchProvider) {
                    ForEach(SearchProviderKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                switch model.settings.searchProvider {
                case .duckDuckGo:
                    Text("Uses DuckDuckGo's HTML page without a key. It is unofficial and may be rate-limited; switch to Brave or SearXNG if searches fail.")
                        .font(.caption).foregroundStyle(.secondary)
                case .brave:
                    SecretField(title: "Brave Search API key", key: .braveAPIKey)
                    Text("Free tier available at api-dashboard.search.brave.com. The key is stored in your Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                case .searxng:
                    TextField("Instance URL", text: $model.settings.searxngURL, prompt: Text("https://searx.example.org"))
                    Text("The instance must allow JSON output (search.formats: json).").font(.caption).foregroundStyle(.secondary)
                case .none:
                    Text("The web_search tool is disabled.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Search queries are sent to the provider you choose here. Choosing a provider approves its host for web_search; fetching result pages still follows the conversation's permission mode.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Server

struct ServerSettings: View {
    @Environment(AppModel.self) private var model
    @State private var revealKey = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section("OpenAI-compatible API") {
                Toggle("Run local server", isOn: $model.settings.serverEnabled)
                TextField("Port", value: $model.settings.serverPort, format: .number.grouping(.never))
                Toggle("Require an API key", isOn: $model.settings.serverRequiresKey)
                switch model.server.state {
                case .stopped: Text("Stopped").foregroundStyle(.secondary)
                case .starting: Text("Starting…")
                case .running(let port):
                    Text("Running at http://127.0.0.1:\(port)/v1 · \(model.server.requestCount) connections")
                        .textSelection(.enabled)
                case .failed(let message): Text("Failed: \(message)").foregroundStyle(.red)
                }
                if model.settings.serverRequiresKey {
                    HStack {
                        Text(revealKey ? (KeychainStore.read(.serverAPIKey) ?? "(generated when the server starts)") : "••••••••••••")
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                        Button(revealKey ? "Hide" : "Show") { revealKey.toggle() }
                        Button("New Key") {
                            KeychainStore.write(.serverAPIKey, KeychainStore.generateKey())
                            if model.settings.serverEnabled { model.startServer() }
                        }
                    }
                }
            }
            Section {
                Text("""
                    The server listens on 127.0.0.1 only and serves GET /v1/models and POST /v1/chat/completions \
                    (streaming and tool calls). Tools are never executed by the server. Requests from web pages \
                    (with an Origin header) and requests with a non-local Host header are rejected.
                    """)
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - MCP

struct MCPSettings: View {
    @Environment(AppModel.self) private var model
    @State private var editing: MCPServerConfig?

    var body: some View {
        Form {
            Section("MCP servers (stdio)") {
                if model.settings.mcpServers.isEmpty {
                    Text("No servers configured.").foregroundStyle(.secondary)
                }
                ForEach(model.settings.mcpServers) { server in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(server.name)
                            Text(([server.command] + server.arguments).joined(separator: " "))
                                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            Text(model.mcpStatuses[server.id]?.label ?? (server.enabled ? "Not connected" : "Disabled"))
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
            }
            Section {
                Text("""
                    MCP servers are programs that run on your Mac with your user's permissions. Only add servers \
                    you trust. Their tools need approval unless the conversation is in Auto mode or you added an \
                    “Always allow” rule, and their output is treated as untrusted.
                    """)
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { server in
            MCPServerEditor(server: server) { updated in
                if let index = model.settings.mcpServers.firstIndex(where: { $0.id == updated.id }) {
                    model.settings.mcpServers[index] = updated
                } else {
                    model.settings.mcpServers.append(updated)
                }
            }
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
