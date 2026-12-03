import Foundation

/// An MCP server the user configured (stdio transport).
public struct MCPServerConfig: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    /// Executable path or a command name found on the PATH (e.g. `npx`, `uvx`).
    public var command: String
    public var arguments: [String]
    /// Extra environment variables for the server process (nothing else is inherited).
    public var environment: [String: String]
    public var enabled: Bool

    public init(id: UUID = UUID(), name: String, command: String, arguments: [String] = [], environment: [String: String] = [:], enabled: Bool = true) {
        self.id = id
        self.name = name
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.enabled = enabled
    }

    /// Prefix used for this server's tool names (`mcp_<name>_<tool>`), safe for every chat template.
    public var toolPrefix: String {
        let cleaned = name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return "mcp_" + String(cleaned.prefix(24)) + "_"
    }
}

public enum SearchProviderKind: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case duckDuckGo = "duckduckgo"
    case brave
    case searxng
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .duckDuckGo: return "DuckDuckGo (no key)"
        case .brave: return "Brave Search API"
        case .searxng: return "SearXNG"
        case .none: return "Off"
        }
    }
}

/// User settings. Secrets (Brave key, server key, Hugging Face token) are kept in the Keychain, not here.
public struct AppSettings: Sendable, Hashable, Codable {
    public var selectedModelID: String?
    public var generation: GenerationOptions
    /// Context length override in tokens (nil = the recommended value for this Mac).
    public var contextLength: Int?
    public var defaultMode: PermissionMode
    public var defaultAgentMode: Bool
    public var maxAgentIterations: Int
    public var tools: ToolSettings
    public var searchProvider: SearchProviderKind
    public var searxngURL: String
    public var serverEnabled: Bool
    public var serverPort: Int
    public var serverRequiresKey: Bool
    public var serverAllowedOrigins: [String]
    public var mcpServers: [MCPServerConfig]
    /// MLX buffer cache limit in MB (nil = MLX default).
    public var mlxCacheLimitMB: Int?

    public init() {
        selectedModelID = nil
        generation = GenerationOptions()
        contextLength = nil
        defaultMode = .workspace
        defaultAgentMode = true
        maxAgentIterations = 25
        tools = ToolSettings()
        searchProvider = .duckDuckGo
        searxngURL = ""
        serverEnabled = false
        serverPort = 8765
        serverRequiresKey = false
        serverAllowedOrigins = []
        mcpServers = []
        mlxCacheLimitMB = 1024
    }

    // Decoding tolerates missing keys so older settings files keep working.
    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        selectedModelID = try container.decodeIfPresent(String.self, forKey: .selectedModelID)
        generation = try container.decodeIfPresent(GenerationOptions.self, forKey: .generation) ?? generation
        contextLength = try container.decodeIfPresent(Int.self, forKey: .contextLength)
        defaultMode = try container.decodeIfPresent(PermissionMode.self, forKey: .defaultMode) ?? defaultMode
        defaultAgentMode = try container.decodeIfPresent(Bool.self, forKey: .defaultAgentMode) ?? defaultAgentMode
        maxAgentIterations = try container.decodeIfPresent(Int.self, forKey: .maxAgentIterations) ?? maxAgentIterations
        tools = try container.decodeIfPresent(ToolSettings.self, forKey: .tools) ?? tools
        searchProvider = try container.decodeIfPresent(SearchProviderKind.self, forKey: .searchProvider) ?? searchProvider
        searxngURL = try container.decodeIfPresent(String.self, forKey: .searxngURL) ?? searxngURL
        serverEnabled = try container.decodeIfPresent(Bool.self, forKey: .serverEnabled) ?? serverEnabled
        serverPort = try container.decodeIfPresent(Int.self, forKey: .serverPort) ?? serverPort
        serverRequiresKey = try container.decodeIfPresent(Bool.self, forKey: .serverRequiresKey) ?? serverRequiresKey
        serverAllowedOrigins = try container.decodeIfPresent([String].self, forKey: .serverAllowedOrigins) ?? serverAllowedOrigins
        mcpServers = try container.decodeIfPresent([MCPServerConfig].self, forKey: .mcpServers) ?? mcpServers
        mlxCacheLimitMB = try container.decodeIfPresent(Int.self, forKey: .mlxCacheLimitMB)
    }

    /// Builds the configured search provider (nil when search is off or not configured).
    public func makeSearchProvider(braveKey: String?) -> (any SearchProvider)? {
        switch searchProvider {
        case .duckDuckGo: return DuckDuckGoSearchProvider()
        case .brave:
            guard let braveKey, !braveKey.isEmpty else { return nil }
            return BraveSearchProvider(apiKey: braveKey)
        case .searxng:
            guard let url = URL(string: searxngURL), url.scheme == "https" || url.scheme == "http", url.host != nil else { return nil }
            return SearXNGSearchProvider(baseURL: url)
        case .none: return nil
        }
    }
}
