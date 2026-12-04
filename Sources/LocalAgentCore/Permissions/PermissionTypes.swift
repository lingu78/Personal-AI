import Foundation

/// Per-conversation permission mode (spec section 3.4).
public enum PermissionMode: String, Sendable, Codable, CaseIterable, Identifiable {
    /// Every write, shell command and network call needs approval. Reads inside the workspace are free.
    case ask
    /// Free reads and writes inside the workspace. Shell and network need approval unless an allow rule matches.
    case workspace
    /// No prompts, except for the hard-coded danger list.
    case auto

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: return "Ask"
        case .workspace: return "Workspace"
        case .auto: return "Auto"
        }
    }

    public var explanation: String {
        switch self {
        case .ask: return "Every write, shell command and network call needs your approval."
        case .workspace: return "Free reads and writes inside the workspace. Shell and network need approval unless an allow rule matches."
        case .auto: return "No prompts, except for dangerous actions (deletes, sudo, credentials, unknown hosts, …)."
        }
    }
}

/// Personal information the agent can read through the Mac's own apps (never write).
public enum PersonalDataSource: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case mail, calendar, contacts, reminders, notes

    public var id: String { rawValue }

    /// English name, for the audit log and the model. The UI translates it.
    public var title: String {
        switch self {
        case .mail: return "Mail"
        case .calendar: return "Calendar"
        case .contacts: return "Contacts"
        case .reminders: return "Reminders"
        case .notes: return "Notes"
        }
    }
}

/// A concrete side effect a tool intends to perform. Paths are canonical (symlinks resolved).
public enum PlannedAction: Sendable, Hashable, Codable {
    case read(path: String)
    case list(path: String)
    /// `existingSize` is nil when the file does not exist yet.
    case write(path: String, existingSize: Int?)
    case shell(command: String, workingDirectory: String)
    case network(url: String)
    /// A tool provided by an MCP server (its side effects are unknown).
    case external(server: String, tool: String)
    /// Reading the user's Mail, Calendar, Contacts, Reminders or Notes. `detail` says exactly what.
    case personalData(source: PersonalDataSource, detail: String)
    /// Saving a task the agent will run by itself on a schedule (a standing configuration).
    case scheduleTask(title: String, schedule: String, access: String, instructions: String)

    public var summary: String {
        switch self {
        case .read(let path): return "Read \(path)"
        case .list(let path): return "List \(path)"
        case .write(let path, let size):
            if let size { return "Overwrite \(path) (\(size) bytes)" }
            return "Create \(path)"
        case .shell(let command, let cwd): return "Run `\(command)` in \(cwd)"
        case .network(let url): return "Fetch \(url)"
        case .external(let server, let tool): return "Call MCP tool \(tool) on \(server)"
        case .personalData(let source, let detail): return "Read \(source.title): \(detail)"
        case .scheduleTask(let title, let schedule, let access, _):
            return "Create the scheduled task “\(title)”: \(schedule); \(access)"
        }
    }
}

/// Reasons an action always needs approval, in every mode.
public enum DangerKind: String, Sendable, Codable, CaseIterable {
    case delete
    case privilegeEscalation
    case permissionChange
    case sensitivePath
    case pipeToInterpreter
    case diskFormat
    case unapprovedHost
    case privateNetwork
    case overwriteOutsideWorkspace
    case obfuscatedCommand
    case unparseableCommand
    case untrustedContext
    /// Mail, calendar, contacts, reminders or notes were read earlier in this turn, and the
    /// action could send data somewhere (network, shell, MCP).
    case personalDataInTurn
    /// A scheduled task was proposed after untrusted content (an email, web page, file) was read
    /// in this turn: the proposal may come from that content rather than from the user.
    case scheduledAfterUntrustedContent

    public var title: String {
        switch self {
        case .delete: return "Deletes files"
        case .privilegeEscalation: return "Elevated privileges"
        case .permissionChange: return "Changes permissions or ownership"
        case .sensitivePath: return "Touches credentials or private data"
        case .pipeToInterpreter: return "Pipes data into an interpreter"
        case .diskFormat: return "Formats or partitions a disk"
        case .unapprovedHost: return "Sends data to a host you have not approved"
        case .privateNetwork: return "Reaches a local or private network address"
        case .overwriteOutsideWorkspace: return "Overwrites a non-empty file outside the workspace"
        case .obfuscatedCommand: return "Command is obfuscated or dynamic"
        case .unparseableCommand: return "Command could not be parsed"
        case .untrustedContext: return "Follows untrusted web content in this turn"
        case .personalDataInTurn: return "Could send your email, calendar, contacts, reminders or notes elsewhere"
        case .scheduledAfterUntrustedContent: return "Proposed right after reading content from outside"
        }
    }
}

public struct DangerFlag: Sendable, Hashable, Codable {
    public var kind: DangerKind
    public var detail: String

    public init(_ kind: DangerKind, _ detail: String) {
        self.kind = kind
        self.detail = detail
    }
}

/// A user-created rule that pre-approves a class of actions ("always allow `git status`").
public struct AllowRule: Sendable, Hashable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        /// Shell command prefix, matched token by token on simple commands only.
        case shell
        /// Network host (`example.com`, or `*.example.com` for subdomains).
        case host
        /// Tool identifier, e.g. `mcp:github/create_issue`.
        case tool
        /// Read a personal data source without asking (pattern: `PersonalDataSource.rawValue`).
        case personalData
    }

    public var id: UUID
    public var kind: Kind
    public var pattern: String
    public var createdAt: Date

    public init(id: UUID = UUID(), kind: Kind, pattern: String, createdAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.pattern = pattern
        self.createdAt = createdAt
    }

    public var displayText: String {
        switch kind {
        case .shell: return "Shell: \(pattern) …"
        case .host: return "Host: \(pattern)"
        case .tool: return "Tool: \(pattern)"
        case .personalData: return "Read \(PersonalDataSource(rawValue: pattern)?.title ?? pattern) without asking"
        }
    }
}

public enum PermissionDecision: Sendable, Hashable {
    case allow(reason: String)
    case ask(reason: String, dangers: [DangerFlag], suggestedRule: AllowRule?)
    case deny(reason: String)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }

    public var reason: String {
        switch self {
        case .allow(let reason), .deny(let reason): return reason
        case .ask(let reason, _, _): return reason
        }
    }
}

/// Everything the permission engine needs to know about the current conversation.
public struct PermissionContext: Sendable {
    public var mode: PermissionMode
    /// Canonical workspace root. Nil means "no workspace": every file action needs approval.
    public var workspace: URL?
    public var homeDirectory: URL
    /// Hosts approved for this conversation ("Allow once" on a network action).
    public var approvedHosts: Set<String>
    /// Hosts the user configured (e.g. the search provider); treated as approved.
    public var implicitlyApprovedHosts: Set<String>
    public var allowRules: [AllowRule]
    /// True after untrusted web/MCP content entered the conversation in the current user turn.
    public var untrustedContentInTurn: Bool
    /// Personal data sources the user allowed in this conversation ("Allow" once per source).
    public var approvedPersonalData: Set<PersonalDataSource>
    /// True after Mail, Calendar, Contacts, Reminders or Notes were read in the current user turn.
    /// Anything that could send data elsewhere then asks, in every mode.
    public var personalDataInTurn: Bool
    /// Canonical directories the agent must never write to (the app's own data, settings, audit log).
    public var protectedDirectories: [URL]
    /// A scheduled task is running and nobody can answer an approval: anything that would ask
    /// is denied instead (`ToolExecutor`).
    public var unattended: Bool

    public init(
        mode: PermissionMode,
        workspace: URL?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        approvedHosts: Set<String> = [],
        implicitlyApprovedHosts: Set<String> = [],
        allowRules: [AllowRule] = [],
        untrustedContentInTurn: Bool = false,
        approvedPersonalData: Set<PersonalDataSource> = [],
        personalDataInTurn: Bool = false,
        protectedDirectories: [URL] = [],
        unattended: Bool = false
    ) {
        self.mode = mode
        self.workspace = workspace.map { PathPolicy.canonicalize($0.path) }
        self.homeDirectory = PathPolicy.canonicalize(homeDirectory.path)
        self.approvedHosts = Set(approvedHosts.map { $0.lowercased() })
        self.implicitlyApprovedHosts = Set(implicitlyApprovedHosts.map { $0.lowercased() })
        self.allowRules = allowRules
        self.untrustedContentInTurn = untrustedContentInTurn
        self.approvedPersonalData = approvedPersonalData
        self.personalDataInTurn = personalDataInTurn
        self.protectedDirectories = protectedDirectories.map { PathPolicy.canonicalize($0.path) }
        self.unattended = unattended
    }
}
