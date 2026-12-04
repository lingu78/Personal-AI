import Foundation

/// Holds every tool available to the agent: built-in tools and tools from MCP servers.
public actor ToolRegistry {
    private var tools: [String: any AgentTool] = [:]
    private var order: [String] = []
    private var disabled: Set<String> = []

    public init(tools: [any AgentTool] = []) {
        for tool in tools {
            self.tools[tool.name] = tool
            order.append(tool.name)
        }
    }

    public func register(_ tool: any AgentTool) {
        if tools[tool.name] == nil { order.append(tool.name) }
        tools[tool.name] = tool
    }

    public func unregister(_ name: String) {
        tools.removeValue(forKey: name)
        order.removeAll { $0 == name }
    }

    /// Removes every tool whose name starts with `prefix` (used when an MCP server disconnects).
    public func unregisterAll(prefix: String) {
        for name in order where name.hasPrefix(prefix) { tools.removeValue(forKey: name) }
        order.removeAll { $0.hasPrefix(prefix) }
    }

    public func setEnabled(_ name: String, _ enabled: Bool) {
        if enabled { disabled.remove(name) } else { disabled.insert(name) }
    }

    public func tool(named name: String) -> (any AgentTool)? {
        guard !disabled.contains(name) else { return nil }
        return tools[name]
    }

    public func allTools() -> [any AgentTool] {
        order.compactMap { name in disabled.contains(name) ? nil : tools[name] }
    }

    public func definitions() -> [ToolDefinition] {
        allTools().map(\.definition)
    }

    public var names: [String] { order }

    /// The standard built-in tool set, plus the Mail, Calendar, Contacts, Reminders and Notes
    /// tools when a provider is given (the app passes the macOS one; tests pass a mock), and
    /// `schedule_task` when a scheduler is given.
    public static func builtIn(
        personalData: (any PersonalDataProvider)? = nil, scheduler: (any TaskScheduling)? = nil
    ) -> ToolRegistry {
        var tools: [any AgentTool] = [
            ListDirTool(), ReadFileTool(), WriteFileTool(), EditFileTool(), SearchFilesTool(),
            RunShellTool(), FetchURLTool(), WebSearchTool(),
        ]
        if let personalData { tools += PersonalDataTools.all(provider: personalData) }
        if let scheduler { tools.append(ScheduleTaskTool(scheduler: scheduler)) }
        return ToolRegistry(tools: tools)
    }
}
