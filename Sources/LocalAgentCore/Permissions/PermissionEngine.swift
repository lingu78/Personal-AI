import Foundation

/// Decides whether planned tool actions may run, must be approved, or are denied.
///
/// Pure and deterministic: all inputs arrive through `PermissionContext`, so the rules are
/// unit-testable. The `ToolExecutor` is the only caller, which makes this the single choke point
/// that every tool call passes (spec section 5).
public struct PermissionEngine: Sendable {
    public init() {}

    public func evaluate(_ actions: [PlannedAction], context: PermissionContext) -> PermissionDecision {
        guard !actions.isEmpty else { return .allow(reason: "no side effects") }
        var askReasons: [String] = []
        var dangers: [DangerFlag] = []
        var suggestedRule: AllowRule?
        var allowReasons: [String] = []

        for action in actions {
            switch evaluate(action, context: context) {
            case .deny(let reason):
                return .deny(reason: reason)
            case .ask(let reason, let flags, let rule):
                askReasons.append(reason)
                for flag in flags where !dangers.contains(flag) { dangers.append(flag) }
                if suggestedRule == nil { suggestedRule = rule }
            case .allow(let reason):
                allowReasons.append(reason)
            }
        }
        if !askReasons.isEmpty {
            // A rule must never be offered for an action that carries a danger flag.
            return .ask(
                reason: askReasons.joined(separator: "; "), dangers: dangers,
                suggestedRule: dangers.isEmpty ? suggestedRule : nil)
        }
        return .allow(reason: allowReasons.joined(separator: "; "))
    }

    public func evaluate(_ action: PlannedAction, context: PermissionContext) -> PermissionDecision {
        switch action {
        case .read(let path), .list(let path):
            return evaluateRead(path: path, context: context)
        case .write(let path, let existingSize):
            return evaluateWrite(path: path, existingSize: existingSize, context: context)
        case .shell(let command, let cwd):
            return evaluateShell(command: command, workingDirectory: cwd, context: context)
        case .network(let url):
            return evaluateNetwork(urlString: url, context: context)
        case .external(let server, let tool):
            return evaluateExternal(server: server, tool: tool, context: context)
        case .personalData(let source, let detail):
            return evaluatePersonalData(source: source, detail: detail, context: context)
        case .scheduleTask(let title, let schedule, _, _):
            return evaluateScheduleTask(title: title, schedule: schedule, context: context)
        }
    }

    // MARK: - Scheduled tasks

    /// Saving a scheduled task changes what the agent does later without the user: it always asks,
    /// in every mode, and never offers a rule. Proposed right after untrusted content was read, it
    /// carries a danger flag, because the proposal may come from that content.
    func evaluateScheduleTask(title: String, schedule: String, context: PermissionContext) -> PermissionDecision {
        var dangers: [DangerFlag] = []
        if context.untrustedContentInTurn || context.personalDataInTurn {
            dangers.append(
                DangerFlag(
                    .scheduledAfterUntrustedContent,
                    "An email, web page, file or other content from outside was read earlier in this turn"))
        }
        return .ask(reason: "Create the scheduled task “\(title)” (\(schedule))", dangers: dangers, suggestedRule: nil)
    }

    // MARK: - Personal data

    /// Mail, Calendar, Contacts, Reminders and Notes: asked once per conversation and source, in
    /// every mode (Auto included), unless the user turned on "Read without asking" for the source.
    func evaluatePersonalData(source: PersonalDataSource, detail: String, context: PermissionContext) -> PermissionDecision {
        if context.approvedPersonalData.contains(source) {
            return .allow(reason: "\(source.title) was allowed earlier in this conversation")
        }
        if context.allowRules.contains(where: { $0.kind == .personalData && $0.pattern == source.rawValue }) {
            return .allow(reason: "matches allow rule: read \(source.title) without asking")
        }
        return .ask(
            reason: "Read your \(source.title): \(detail)", dangers: [],
            suggestedRule: AllowRule(kind: .personalData, pattern: source.rawValue))
    }

    static let personalDataFlag = DangerFlag(
        .personalDataInTurn, "Mail, Calendar, Contacts, Reminders or Notes were read earlier in this turn")

    // MARK: - Files

    func evaluateRead(path: String, context: PermissionContext) -> PermissionDecision {
        let url = PathPolicy.canonicalize(path, home: context.homeDirectory)
        if let reason = PathPolicy.sensitiveReason(for: url, home: context.homeDirectory) {
            return .ask(reason: "Read \(url.path)", dangers: [DangerFlag(.sensitivePath, reason)], suggestedRule: nil)
        }
        if let workspace = context.workspace, PathPolicy.isInside(url, root: workspace) {
            return .allow(reason: "read inside workspace")
        }
        // Reading the user's own files is free in every mode; sensitive places asked above.
        // The result taints the turn (ReadFileTool), so writes and commands that follow ask.
        if PathPolicy.isInside(url, root: context.homeDirectory) {
            return .allow(reason: "read in the home folder")
        }
        if context.mode == .auto {
            return .allow(reason: "read outside workspace (auto mode)")
        }
        return .ask(reason: "Read outside the home folder: \(url.path)", dangers: [], suggestedRule: nil)
    }

    func evaluateWrite(path: String, existingSize: Int?, context: PermissionContext) -> PermissionDecision {
        let url = PathPolicy.canonicalize(path, home: context.homeDirectory)
        if context.protectedDirectories.contains(where: { PathPolicy.isInside(url, root: $0) }) {
            return .deny(reason: "\(url.path) belongs to Personal AI's own data (settings, rules, audit log)")
        }
        var dangers: [DangerFlag] = []
        if let reason = PathPolicy.sensitiveReason(for: url, home: context.homeDirectory) {
            dangers.append(DangerFlag(.sensitivePath, reason))
        }
        let inside = context.workspace.map { PathPolicy.isInside(url, root: $0) } ?? false
        if !inside, let size = existingSize, size > 0 {
            dangers.append(DangerFlag(.overwriteOutsideWorkspace, "\(url.path) has \(size) bytes"))
        }
        if inside && context.mode != .auto && context.untrustedContentInTurn {
            dangers.append(DangerFlag(.untrustedContext, "web content was read earlier in this turn"))
        }
        let verb = existingSize == nil ? "Create" : "Modify"
        if !dangers.isEmpty {
            return .ask(reason: "\(verb) \(url.path)", dangers: dangers, suggestedRule: nil)
        }
        switch context.mode {
        case .ask:
            return .ask(reason: "\(verb) \(url.path)", dangers: [], suggestedRule: nil)
        case .workspace:
            return inside
                ? .allow(reason: "write inside workspace")
                : .ask(reason: "\(verb) outside the workspace: \(url.path)", dangers: [], suggestedRule: nil)
        case .auto:
            return .allow(reason: "write (auto mode)")
        }
    }

    // MARK: - Shell

    func evaluateShell(command: String, workingDirectory: String, context: PermissionContext) -> PermissionDecision {
        let analysis = ShellAnalyzer.analyze(command)
        var dangers = analysis.dangers
        let cwd = PathPolicy.canonicalize(workingDirectory, home: context.homeDirectory)

        for target in analysis.writeTargets {
            if target.hasPrefix("/dev/") { continue }  // /dev/null etc.; dd to devices is flagged by the analyzer
            let url = PathPolicy.canonicalize(target, relativeTo: cwd, home: context.homeDirectory)
            if context.protectedDirectories.contains(where: { PathPolicy.isInside(url, root: $0) }) {
                return .deny(reason: "the command writes to LocalAgent's own data: \(url.path)")
            }
            let inside = context.workspace.map { PathPolicy.isInside(url, root: $0) } ?? false
            if !inside, let size = Self.fileSize(url), size > 0 {
                let flag = DangerFlag(.overwriteOutsideWorkspace, "\(url.path) has \(size) bytes")
                if !dangers.contains(flag) { dangers.append(flag) }
            }
        }
        for source in analysis.moveSources {
            let url = PathPolicy.canonicalize(source, relativeTo: cwd, home: context.homeDirectory)
            if context.protectedDirectories.contains(where: { PathPolicy.isInside(url, root: $0) }) {
                return .deny(reason: "the command moves LocalAgent's own data: \(url.path)")
            }
            let inside = context.workspace.map { PathPolicy.isInside(url, root: $0) } ?? false
            if !inside {
                let flag = DangerFlag(.delete, "`mv` removes \(url.path) from its current location")
                if !dangers.contains(flag) { dangers.append(flag) }
            }
        }
        for host in analysis.networkTargets {
            if host == "?" {
                let flag = DangerFlag(.unapprovedHost, "the command contacts a host that cannot be determined")
                if !dangers.contains(flag) { dangers.append(flag) }
                continue
            }
            if Self.isPrivateHost(host) {
                dangers.append(DangerFlag(.privateNetwork, host))
            }
            if !isHostApproved(host, context: context) {
                dangers.append(DangerFlag(.unapprovedHost, host))
            }
        }
        if context.personalDataInTurn {
            // Any command could send what was read elsewhere (curl, python, osascript, …).
            dangers.append(Self.personalDataFlag)
        }
        let suggested = suggestedShellRule(analysis: analysis)
        if !dangers.isEmpty {
            return .ask(reason: "Run `\(command)`", dangers: dangers, suggestedRule: nil)
        }
        switch context.mode {
        case .ask:
            return .ask(reason: "Run `\(command)`", dangers: [], suggestedRule: suggested)
        case .workspace:
            if context.untrustedContentInTurn {
                return .ask(
                    reason: "Run `\(command)`",
                    dangers: [DangerFlag(.untrustedContext, "web content was read earlier in this turn")],
                    suggestedRule: nil)
            }
            if let rule = matchingShellRule(analysis: analysis, rules: context.allowRules) {
                return .allow(reason: "matches allow rule `\(rule.pattern)`")
            }
            return .ask(reason: "Run `\(command)`", dangers: [], suggestedRule: suggested)
        case .auto:
            return .allow(reason: "shell (auto mode, no dangers found)")
        }
    }

    /// Shell rules match token-by-token on the command's words, and only for simple commands, so
    /// `git status; rm -rf ~` never matches a `git status` rule.
    func matchingShellRule(analysis: ShellAnalysis, rules: [AllowRule]) -> AllowRule? {
        guard analysis.isSimple, analysis.commands.count == 1, let words = analysis.commands.first else {
            return nil
        }
        for rule in rules where rule.kind == .shell {
            let pattern = Self.ruleTokens(rule.pattern)
            guard !pattern.isEmpty, pattern.count <= words.count else { continue }
            if Array(words.prefix(pattern.count)) == pattern { return rule }
        }
        return nil
    }

    /// Suggests a rule for "Allow always": two leading tokens for multi-command tools
    /// (`git status`), the whole command for interpreters, otherwise the program name.
    func suggestedShellRule(analysis: ShellAnalysis) -> AllowRule? {
        guard analysis.isSimple, analysis.commands.count == 1, let words = analysis.commands.first,
            let program = words.first
        else { return nil }
        let name = ShellAnalyzer.programName(program)
        let interpreters = ShellAnalyzer.scriptInterpreters.union(ShellAnalyzer.shells).union(["env", "xargs", "make", "npx", "uv", "uvx"])
        let pattern: [String]
        if interpreters.contains(name) {
            pattern = words
        } else if words.count > 1, !words[1].hasPrefix("-"), !words[1].contains("/"), !words[1].contains(".") {
            pattern = Array(words.prefix(2))
        } else {
            pattern = [program]
        }
        return AllowRule(kind: .shell, pattern: pattern.joined(separator: " "))
    }

    static func ruleTokens(_ pattern: String) -> [String] {
        guard let analysis = ShellAnalyzer.analyze(pattern).commands.first else { return [] }
        return analysis
    }

    // MARK: - Network

    func evaluateNetwork(urlString: String, context: PermissionContext) -> PermissionDecision {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let rawHost = url.host, !rawHost.isEmpty
        else {
            return .deny(reason: "only http(s) URLs with a host are allowed: \(urlString)")
        }
        let host = rawHost.lowercased()
        var dangers: [DangerFlag] = []
        if Self.isPrivateHost(host) {
            dangers.append(DangerFlag(.privateNetwork, host))
        }
        let approved = isHostApproved(host, context: context)
        if !approved {
            dangers.append(DangerFlag(.unapprovedHost, host))
        }
        if context.personalDataInTurn {
            dangers.append(Self.personalDataFlag)
        }
        let suggested = AllowRule(kind: .host, pattern: host)
        if !dangers.isEmpty {
            // Unapproved hosts may still get a host rule: the user sees exactly which host it is.
            let onlyHostApproval = dangers.allSatisfy { $0.kind == .unapprovedHost }
            return .ask(reason: "Fetch \(urlString)", dangers: dangers, suggestedRule: onlyHostApproval ? suggested : nil)
        }
        switch context.mode {
        case .ask:
            return .ask(reason: "Fetch \(urlString)", dangers: [], suggestedRule: suggested)
        case .workspace:
            if hostMatchesRule(host, rules: context.allowRules) || context.implicitlyApprovedHosts.contains(host) {
                return .allow(reason: "host \(host) is allowed")
            }
            return .ask(reason: "Fetch \(urlString)", dangers: [], suggestedRule: suggested)
        case .auto:
            return .allow(reason: "approved host \(host)")
        }
    }

    func isHostApproved(_ host: String, context: PermissionContext) -> Bool {
        context.approvedHosts.contains(host) || context.implicitlyApprovedHosts.contains(host)
            || hostMatchesRule(host, rules: context.allowRules)
    }

    func hostMatchesRule(_ host: String, rules: [AllowRule]) -> Bool {
        rules.contains { rule in
            guard rule.kind == .host else { return false }
            let pattern = rule.pattern.lowercased()
            if pattern.hasPrefix("*.") {
                let base = String(pattern.dropFirst(2))
                return host == base || host.hasSuffix("." + base)
            }
            return host == pattern
        }
    }

    /// Loopback, link-local, private and `.local` addresses (SSRF / DNS-rebinding targets).
    public static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h.hasSuffix(".localhost") || h.hasSuffix(".local") || h.hasSuffix(".internal") {
            return true
        }
        if h.contains(":") {
            if h.hasPrefix("::ffff:") { return isPrivateHost(String(h.dropFirst("::ffff:".count))) }
            return h == "::1" || h == "::" || h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd")
        }
        let octets = h.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, h.split(separator: ".").count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _), (0, _): return true
        case (169, 254): return true
        case (192, 168): return true
        case (172, let second) where (16...31).contains(second): return true
        case (100, let second) where (64...127).contains(second): return true  // CGNAT
        default: return false
        }
    }

    // MARK: - External (MCP)

    func evaluateExternal(server: String, tool: String, context: PermissionContext) -> PermissionDecision {
        let identifier = "mcp:\(server)/\(tool)"
        let rule = AllowRule(kind: .tool, pattern: identifier)
        if context.personalDataInTurn {
            return .ask(reason: "Call \(tool) on MCP server \(server)", dangers: [Self.personalDataFlag], suggestedRule: nil)
        }
        switch context.mode {
        case .ask:
            return .ask(reason: "Call \(tool) on MCP server \(server)", dangers: [], suggestedRule: rule)
        case .workspace:
            if context.untrustedContentInTurn {
                return .ask(
                    reason: "Call \(tool) on MCP server \(server)",
                    dangers: [DangerFlag(.untrustedContext, "web content was read earlier in this turn")],
                    suggestedRule: nil)
            }
            if context.allowRules.contains(where: { $0.kind == .tool && $0.pattern == identifier }) {
                return .allow(reason: "matches allow rule \(identifier)")
            }
            return .ask(reason: "Call \(tool) on MCP server \(server)", dangers: [], suggestedRule: rule)
        case .auto:
            return .allow(reason: "MCP tool (auto mode)")
        }
    }

    static func fileSize(_ url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            (attributes[.type] as? FileAttributeType) == .typeRegular
        else { return nil }
        return (attributes[.size] as? NSNumber)?.intValue
    }
}
