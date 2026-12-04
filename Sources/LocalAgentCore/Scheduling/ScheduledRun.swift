import Foundation

/// Builds one unattended run of a scheduled task.
///
/// Three layers keep a run from doing more than the user set up:
/// 1. Its own `ToolRegistry` holds only read tools (files and the chosen apps) or only web tools.
///    Writes, commands, extensions and `schedule_task` are never offered, so a task can't create
///    tasks.
/// 2. Its `PermissionContext` pre-approves exactly the chosen apps or sites, with no "Always Allow"
///    rules, and is marked `unattended`.
/// 3. `ToolExecutor` denies (by policy) anything the `PermissionEngine` would have asked about,
///    because nobody is there to answer.
public enum ScheduledRun {
    static let fileReadTools: Set<String> = ["read_file", "list_dir", "search_files"]
    static let webTools: Set<String> = ["fetch_url", "web_search"]

    /// The tool names a run with `access` may see.
    public static func allowedToolNames(for access: TaskAccess) -> Set<String> {
        switch access {
        case .personalData(let sources):
            var names = fileReadTools
            for name in ["mail_search", "mail_read", "calendar_events", "reminders_list", "contacts_search", "notes_search", "notes_read"] {
                if let source = PersonalDataTools.source(forTool: name), sources.contains(source) { names.insert(name) }
            }
            return names
        case .websites:
            return webTools
        }
    }

    /// A registry with only the tools a run with `access` may use, taken from the app's registry.
    public static func registry(for access: TaskAccess, from registry: ToolRegistry) async -> ToolRegistry {
        let allowed = allowedToolNames(for: access)
        return ToolRegistry(tools: await registry.allTools().filter { allowed.contains($0.name) })
    }

    /// The permission state of a run: the chosen apps or sites are approved, nothing else is, and
    /// nothing can be asked.
    public static func permissionContext(
        for access: TaskAccess, searchHosts: Set<String>,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, protectedDirectories: [URL]
    ) -> PermissionContext {
        switch access {
        case .personalData(let sources):
            return PermissionContext(
                mode: .ask, workspace: nil, homeDirectory: homeDirectory, approvedPersonalData: Set(sources),
                protectedDirectories: protectedDirectories, unattended: true)
        case .websites(let sites):
            let rules = sites.compactMap(TaskAccess.normalizedSite).map { AllowRule(kind: .host, pattern: "*.\($0)") }
            return PermissionContext(
                mode: .workspace, workspace: nil, homeDirectory: homeDirectory, implicitlyApprovedHosts: searchHosts,
                allowRules: rules, protectedDirectories: protectedDirectories, unattended: true)
        }
    }

    /// The user message of a run: the task's instructions with the moment it started. Earlier
    /// runs are not included, so every run starts from fresh information.
    public static func message(for task: ScheduledTask, startedAt: Date, timeZone: TimeZone = .current) -> String {
        "Scheduled task “\(task.title)”, started \(PersonalDataTools.dateTime(startedAt, timeZone: timeZone)).\n\n\(task.prompt)"
    }

    public static func request(
        for task: ScheduledTask, conversationID: String, startedAt: Date, options: GenerationOptions, maxIterations: Int,
        contextLength: Int, toolContext: ToolContext, permissionContext: PermissionContext
    ) -> AgentRequest {
        AgentRequest(
            conversationID: conversationID, history: [.user(message(for: task, startedAt: startedAt))],
            userSystemPrompt: nil, agentMode: true, options: options, maxIterations: maxIterations,
            contextLength: contextLength, toolContext: toolContext, permissionContext: permissionContext)
    }

    /// The first sentence or line of an answer, without Markdown, for a notification.
    public static func notificationText(from answer: String, limit: Int = 250) -> String {
        var lines: [String] = []
        for raw in answer.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("|") || line.hasPrefix("---") { continue }
            while let first = line.first, "#>-*+ ".contains(first) { line.removeFirst() }
            line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
            if !line.isEmpty { lines.append(line) }
            if lines.joined(separator: " ").count >= limit { break }
        }
        let text = lines.joined(separator: " ")
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}
