import Foundation
import LocalAgentCore
import MCP

#if canImport(System)
    import System
#else
    import SystemPackage
#endif

/// Connection state of one MCP server.
public enum MCPStatus: Sendable, Hashable {
    case disconnected
    case connecting
    case connected(toolCount: Int)
    case failed(String)

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .connected(let count): return "Connected (\(count) tools)"
        case .failed(let message): return "Failed: \(message)"
        }
    }
}

/// A stdio MCP server process and its client session.
///
/// The server runs as a child process with a scrubbed environment (only the variables the user
/// configured are added). Its tools are exposed as `MCPTool`s, which go through the normal
/// permission check (`PlannedAction.external`) and return untrusted content.
public actor MCPConnection {
    public let config: MCPServerConfig
    public private(set) var status: MCPStatus = .disconnected
    public private(set) var tools: [MCPTool] = []
    private var client: Client?
    private var process: Process?
    private let stderrBuffer = StderrBuffer()

    public init(config: MCPServerConfig) {
        self.config = config
    }

    /// Last lines the server wrote to stderr (for the Settings screen).
    public var diagnostics: String { stderrBuffer.text }

    public func connect() async throws -> [MCPTool] {
        await disconnect()
        status = .connecting
        do {
            let executable = try Self.resolve(command: config.command)
            let process = Process()
            process.executableURL = executable
            process.arguments = config.arguments
            process.environment = ProcessRunner.scrubbedEnvironment(
                home: FileManager.default.homeDirectoryForCurrentUser, extra: config.environment)
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let toServer = Pipe()
            let fromServer = Pipe()
            let errors = Pipe()
            process.standardInput = toServer
            process.standardOutput = fromServer
            process.standardError = errors
            let buffer = stderrBuffer
            errors.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    buffer.append(data)
                }
            }
            try process.run()
            self.process = process

            let transport = StdioTransport(
                input: FileDescriptor(rawValue: fromServer.fileHandleForReading.fileDescriptor),
                output: FileDescriptor(rawValue: toServer.fileHandleForWriting.fileDescriptor))
            let client = Client(name: "LocalAgent", version: "0.1.0")
            _ = try await withTimeout(seconds: 30) {
                try await client.connect(transport: transport)
            }
            self.client = client

            var discovered: [MCP.Tool] = []
            var cursor: String?
            repeat {
                let page = try await client.listTools(cursor: cursor)
                discovered += page.tools
                cursor = page.nextCursor
            } while cursor != nil && discovered.count < 500

            let tools = discovered.map { MCPTool(server: config, remote: $0, connection: self) }
            self.tools = tools
            status = .connected(toolCount: tools.count)
            return tools
        } catch {
            status = .failed(error.localizedDescription)
            await teardown()
            throw error
        }
    }

    public func disconnect() async {
        await teardown()
        tools = []
        status = .disconnected
    }

    private func teardown() async {
        if let client {
            await client.disconnect()
        }
        client = nil
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
    }

    func call(tool: String, arguments: [String: JSON]) async throws -> (text: String, isError: Bool) {
        guard let client, let process, process.isRunning else {
            status = .failed("The server is not running")
            throw ToolError.failed("MCP server \(config.name) is not connected")
        }
        let converted = arguments.mapValues(MCPValues.value)
        let result: (content: [MCP.Tool.Content], isError: Bool?) = try await client.callTool(
            name: tool, arguments: converted.isEmpty ? nil : converted)
        return (MCPValues.text(result.content), result.isError ?? false)
    }

    /// Finds an executable: an absolute path, or a name on the scrubbed PATH.
    static func resolve(command: String) throws -> URL {
        let expanded = (command as NSString).expandingTildeInPath
        if expanded.contains("/") {
            guard FileManager.default.isExecutableFile(atPath: expanded) else {
                throw ToolError.notFound("\(expanded) is not an executable file")
            }
            return URL(fileURLWithPath: expanded)
        }
        let path = ProcessRunner.scrubbedEnvironment(home: FileManager.default.homeDirectoryForCurrentUser, extra: [:])["PATH"] ?? ""
        for directory in path.split(separator: ":") {
            let candidate = "\(directory)/\(expanded)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return URL(fileURLWithPath: candidate) }
        }
        throw ToolError.notFound("`\(command)` was not found on PATH (\(path)). Use an absolute path.")
    }
}

/// Collects the tail of a server's stderr.
final class StderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = ""  // guarded by lock

    func append(_ data: Data) {
        lock.lock()
        buffer += String(decoding: data, as: UTF8.self)
        if buffer.count > 8_000 { buffer = String(buffer.suffix(8_000)) }
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }
}

struct TimeoutError: Error, LocalizedError {
    var errorDescription: String? { "The MCP server did not answer in time." }
}

func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError()
        }
        guard let first = try await group.next() else { throw TimeoutError() }
        group.cancelAll()
        return first
    }
}

/// Converts between LocalAgent `JSON` and MCP `Value`.
enum MCPValues {
    static func value(_ json: JSON) -> Value {
        switch json {
        case .null: return .null
        case .bool(let bool): return .bool(bool)
        case .int(let int): return .int(int)
        case .double(let double): return .double(double)
        case .string(let string): return .string(string)
        case .array(let array): return .array(array.map(value))
        case .object(let object): return .object(object.mapValues(value))
        }
    }

    static func json(_ value: Value) -> JSON {
        switch value {
        case .null: return .null
        case .bool(let bool): return .bool(bool)
        case .int(let int): return .int(int)
        case .double(let double): return .double(double)
        case .string(let string): return .string(string)
        case .data(let mimeType, let data): return .string("[\(data.count) bytes of \(mimeType ?? "binary data")]")
        case .array(let array): return .array(array.map(json))
        case .object(let object): return .object(object.mapValues(json))
        }
    }

    static func text(_ content: [MCP.Tool.Content]) -> String {
        var parts: [String] = []
        for item in content {
            switch item {
            case .text(let text, _, _):
                parts.append(text)
            case .image(_, let mimeType, _, _):
                parts.append("[image: \(mimeType)]")
            case .audio(_, let mimeType, _, _):
                parts.append("[audio: \(mimeType)]")
            case .resource(let resource, _, _):
                parts.append(resource.text ?? "[resource \(resource.uri)]")
            default:
                parts.append("[unsupported content]")
            }
        }
        return parts.joined(separator: "\n")
    }
}

/// One tool from an MCP server, exposed to the agent.
public struct MCPTool: AgentTool {
    public let server: MCPServerConfig
    public let remoteName: String
    public let definition: ToolDefinition
    let connection: MCPConnection

    init(server: MCPServerConfig, remote: MCP.Tool, connection: MCPConnection) {
        self.server = server
        self.remoteName = remote.name
        self.connection = connection
        let cleaned = String(remote.name.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" })
        let name = String((server.toolPrefix + cleaned).prefix(64))
        var schema = MCPValues.json(remote.inputSchema)
        if schema["type"] == nil || schema.objectValue == nil {
            schema = Schema.object([:])
        }
        let description = (remote.description ?? remote.title ?? remote.name)
        definition = ToolDefinition(
            name: name, description: "[MCP server “\(server.name)”] \(description)", parameters: schema)
    }

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        ToolPlan(
            toolName: definition.name, arguments: arguments,
            actions: [.external(server: server.name, tool: remoteName)],
            summary: "\(server.name): \(remoteName)",
            preview: .text(JSON.object(arguments).prettyString))
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        let result = try await connection.call(tool: remoteName, arguments: plan.arguments)
        return ToolResult(
            content: result.text.isEmpty ? "(no content)" : result.text, isError: result.isError, isUntrusted: true,
            source: "MCP server \(server.name)", taintsTurn: true)
    }
}

/// Connects the configured servers and keeps the registry's MCP tools in sync.
public actor MCPManager {
    private var connections: [UUID: MCPConnection] = [:]
    private let registry: ToolRegistry

    public init(registry: ToolRegistry) {
        self.registry = registry
    }

    /// Connects every enabled server, replacing previous connections. Returns status per server.
    public func apply(_ configs: [MCPServerConfig]) async -> [UUID: MCPStatus] {
        for (id, connection) in connections {
            await connection.disconnect()
            await registry.unregisterAll(prefix: connection.config.toolPrefix)
            connections[id] = nil
        }
        var statuses: [UUID: MCPStatus] = [:]
        for config in configs where config.enabled {
            let connection = MCPConnection(config: config)
            connections[config.id] = connection
            do {
                for tool in try await connection.connect() { await registry.register(tool) }
            } catch {
                // The status carries the error.
            }
            statuses[config.id] = await connection.status
        }
        return statuses
    }

    public func status(of id: UUID) async -> MCPStatus {
        await connections[id]?.status ?? .disconnected
    }

    public func diagnostics(of id: UUID) async -> String {
        await connections[id]?.diagnostics ?? ""
    }

    public func disconnectAll() async {
        for connection in connections.values {
            await connection.disconnect()
            await registry.unregisterAll(prefix: connection.config.toolPrefix)
        }
        connections = [:]
    }
}
