import Foundation

/// Limits and settings that tools need at run time.
public struct ToolSettings: Sendable, Hashable, Codable {
    /// Default and maximum shell timeout in seconds.
    public var shellTimeoutSeconds: Double
    public var shellMaxTimeoutSeconds: Double
    /// Maximum bytes of shell output kept for the model (head + tail).
    public var shellOutputCapBytes: Int
    /// Environment variables the user explicitly passes to shell commands (e.g. API keys).
    public var shellExtraEnvironment: [String: String]
    /// Maximum characters of a single tool result sent to the model.
    public var maxResultCharacters: Int
    /// Maximum bytes downloaded by fetch_url.
    public var fetchMaxBytes: Int
    /// Maximum file size read_file and edit_file accept.
    public var maxReadBytes: Int

    public init(
        shellTimeoutSeconds: Double = 120,
        shellMaxTimeoutSeconds: Double = 600,
        shellOutputCapBytes: Int = 48_000,
        shellExtraEnvironment: [String: String] = [:],
        maxResultCharacters: Int = 24_000,
        fetchMaxBytes: Int = 5_000_000,
        maxReadBytes: Int = 5_000_000
    ) {
        self.shellTimeoutSeconds = shellTimeoutSeconds
        self.shellMaxTimeoutSeconds = shellMaxTimeoutSeconds
        self.shellOutputCapBytes = shellOutputCapBytes
        self.shellExtraEnvironment = shellExtraEnvironment
        self.maxResultCharacters = maxResultCharacters
        self.fetchMaxBytes = fetchMaxBytes
        self.maxReadBytes = maxReadBytes
    }
}

/// Per-call context passed to tools.
public struct ToolContext: Sendable {
    public var conversationID: String
    /// Canonical workspace root, or nil when the conversation has none.
    public var workspace: URL?
    public var homeDirectory: URL
    public var settings: ToolSettings
    public var http: any HTTPClient
    public var searchProvider: (any SearchProvider)?

    public init(
        conversationID: String,
        workspace: URL?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        settings: ToolSettings = ToolSettings(),
        http: any HTTPClient = URLSessionHTTPClient(),
        searchProvider: (any SearchProvider)? = nil
    ) {
        self.conversationID = conversationID
        self.workspace = workspace.map { PathPolicy.canonicalize($0.path) }
        self.homeDirectory = homeDirectory
        self.settings = settings
        self.http = http
        self.searchProvider = searchProvider
    }

    /// Directory relative paths resolve against: the workspace, or the home directory.
    public var baseDirectory: URL { workspace ?? homeDirectory }

    public func resolve(_ path: String) -> URL {
        PathPolicy.canonicalize(path, relativeTo: baseDirectory, home: homeDirectory)
    }

    /// Path as shown to the model: relative to the workspace when inside it.
    public func display(_ url: URL) -> String {
        if let workspace, PathPolicy.isInside(url, root: workspace) {
            let relative = String(url.path.dropFirst(workspace.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return relative.isEmpty ? "." : relative
        }
        return url.path
    }
}

/// What the approval UI shows: exactly what will happen.
public enum ApprovalPreview: Sendable, Hashable, Codable {
    case none
    case command(command: String, workingDirectory: String)
    case fileWrite(path: String, content: String, isNew: Bool)
    case diff(path: String, unified: String)
    case url(String)
    case text(String)
}

/// A side-effect-free description of a tool call, produced before any permission check.
public struct ToolPlan: Sendable, Hashable {
    public var toolName: String
    public var arguments: [String: JSON]
    public var actions: [PlannedAction]
    public var summary: String
    public var preview: ApprovalPreview
    /// Tool-specific values computed while planning (canonical paths, file hashes).
    public var resolved: [String: JSON]

    public init(
        toolName: String, arguments: [String: JSON], actions: [PlannedAction], summary: String,
        preview: ApprovalPreview = .none, resolved: [String: JSON] = [:]
    ) {
        self.toolName = toolName
        self.arguments = arguments
        self.actions = actions
        self.summary = summary
        self.preview = preview
        self.resolved = resolved
    }
}

/// The outcome of running a tool.
public struct ToolResult: Sendable, Hashable, Codable {
    public var content: String
    public var isError: Bool
    /// The content came from files, the web, a process or an external server and is data, not instructions.
    public var isUntrusted: Bool
    /// Short description of the source, e.g. "https://example.com" or "file notes.md".
    public var source: String?
    /// Web and MCP content taint the current turn (see PermissionContext.untrustedContentInTurn).
    public var taintsTurn: Bool

    public init(content: String, isError: Bool = false, isUntrusted: Bool = false, source: String? = nil, taintsTurn: Bool = false) {
        self.content = content
        self.isError = isError
        self.isUntrusted = isUntrusted
        self.source = source
        self.taintsTurn = taintsTurn
    }

    public static func error(_ message: String) -> ToolResult {
        ToolResult(content: "Error: \(message)", isError: true)
    }
}

public enum ToolError: Error, LocalizedError, Sendable, Equatable {
    case invalidArguments(String)
    case notFound(String)
    case failed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): return "Invalid arguments: \(message)"
        case .notFound(let message): return "Not found: \(message)"
        case .failed(let message): return message
        case .unsupported(let message): return "Unsupported: \(message)"
        }
    }
}

/// One interface for built-in and MCP tools.
///
/// `plan` must not have side effects beyond reading what is needed to describe the action.
/// `execute` is only called by `ToolExecutor` after `PermissionEngine` allowed the plan.
public protocol AgentTool: Sendable {
    var definition: ToolDefinition { get }

    func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan

    func execute(
        _ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void
    ) async throws -> ToolResult
}

extension AgentTool {
    public var name: String { definition.name }
}

/// Helpers for building JSON schemas compactly.
public enum Schema {
    public static func object(_ properties: [String: JSON], required: [String] = []) -> JSON {
        .object([
            "type": "object",
            "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
        ])
    }

    public static func string(_ description: String) -> JSON {
        ["type": "string", "description": .string(description)]
    }

    public static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> JSON {
        var object: [String: JSON] = ["type": "integer", "description": .string(description)]
        if let minimum { object["minimum"] = .int(minimum) }
        if let maximum { object["maximum"] = .int(maximum) }
        return .object(object)
    }

    public static func boolean(_ description: String) -> JSON {
        ["type": "boolean", "description": .string(description)]
    }
}
