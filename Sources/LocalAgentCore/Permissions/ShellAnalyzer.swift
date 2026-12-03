import Foundation

/// Result of statically analyzing a zsh command line.
public struct ShellAnalysis: Sendable, Hashable {
    /// Words of every simple command found (after stripping wrappers like `sudo`, `env`, `xargs`),
    /// including commands nested in `$(...)`, backticks, `sh -c`, `eval` and `find -exec`.
    public var commands: [[String]] = []
    public var dangers: [DangerFlag] = []
    /// True for a single plain command: no pipes, chaining, redirections, substitutions or
    /// computed command names. Only simple commands can match shell allow rules.
    public var isSimple: Bool = true
    /// Hosts the command contacts (lowercased). "?" means "network tool with unknown host".
    public var networkTargets: [String] = []
    /// Paths the command writes to (redirections, cp/mv/tee/touch/mkdir/dd destinations), unresolved.
    public var writeTargets: [String] = []
    /// Paths a command moves away from their location (`mv` sources), unresolved. Moving a file
    /// out of a folder removes it there, so the engine treats sources outside the workspace as deletes.
    public var moveSources: [String] = []

    mutating func add(_ kind: DangerKind, _ detail: String) {
        let flag = DangerFlag(kind, detail)
        if !dangers.contains(flag) { dangers.append(flag) }
    }

    mutating func merge(_ other: ShellAnalysis) {
        commands += other.commands
        for flag in other.dangers where !dangers.contains(flag) { dangers.append(flag) }
        networkTargets += other.networkTargets.filter { !networkTargets.contains($0) }
        writeTargets += other.writeTargets
        moveSources += other.moveSources
        if !other.isSimple { isSimple = false }
    }
}

/// Static, conservative analysis of shell commands for the permission engine.
///
/// This is a heuristic, not a sandbox: it recognizes the spec's danger list (deletes, sudo,
/// permission changes, credentials, `curl | sh`, disk formatting, unapproved hosts) including
/// common quoting tricks, wrappers and nesting. Anything it cannot parse is flagged.
public enum ShellAnalyzer {
    public static func analyze(_ command: String) -> ShellAnalysis {
        analyze(command, depth: 0)
    }

    static func analyze(_ command: String, depth: Int) -> ShellAnalysis {
        var analysis = ShellAnalysis()
        guard depth < 8 else {
            analysis.add(.obfuscatedCommand, "command nesting is too deep to analyze")
            analysis.isSimple = false
            return analysis
        }
        scanSensitiveText(command, into: &analysis)

        let tokens: [ShellToken]
        do {
            var tokenizer = ShellTokenizer(command)
            tokens = try tokenizer.tokenize()
        } catch {
            analysis.add(.unparseableCommand, "\(error)")
            analysis.isSimple = false
            return analysis
        }

        // Group tokens into pipelines of simple commands.
        var pipelines: [[ParsedCommand]] = []
        var pipeline: [ParsedCommand] = []
        var current = ParsedCommand()
        var operatorCount = 0
        var pendingRedirect: String?

        func endCommand() {
            if !current.words.isEmpty || !current.redirects.isEmpty { pipeline.append(current) }
            current = ParsedCommand()
        }
        func endPipeline() {
            endCommand()
            if !pipeline.isEmpty { pipelines.append(pipeline) }
            pipeline = []
        }

        for token in tokens {
            switch token {
            case .word(let word):
                if let op = pendingRedirect {
                    current.redirects.append((op, word))
                    pendingRedirect = nil
                } else {
                    current.words.append(word)
                }
            case .redirect(let op):
                pendingRedirect = op
                analysis.isSimple = false
            case .op(let op):
                if let op = pendingRedirect {
                    analysis.add(.unparseableCommand, "redirection `\(op)` has no target")
                    pendingRedirect = nil
                }
                switch op {
                case "|", "|&":
                    endCommand()
                    operatorCount += 1
                case "\n", ";":
                    endPipeline()
                    if op == ";" { operatorCount += 1 }
                default:  // && || & ( )
                    endPipeline()
                    operatorCount += 1
                }
            }
        }
        if let op = pendingRedirect {
            analysis.add(.unparseableCommand, "redirection `\(op)` has no target")
        }
        endPipeline()

        let commandCount = pipelines.reduce(0) { $0 + $1.count }
        if commandCount > 1 || operatorCount > 1 { analysis.isSimple = false }
        if operatorCount == 1 && commandCount > 1 { analysis.isSimple = false }

        for pipeline in pipelines {
            var upstreamPrograms: [String] = []
            for (position, command) in pipeline.enumerated() {
                let result = analyzeCommand(command, depth: depth, pipelinePosition: position, upstream: upstreamPrograms)
                analysis.merge(result.analysis)
                upstreamPrograms.append(result.program)
            }
        }
        return analysis
    }

    // MARK: - Per-command analysis

    struct ParsedCommand {
        var words: [ShellWord] = []
        var redirects: [(String, ShellWord)] = []
    }

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "csh", "tcsh", "ash"]
    static let scriptInterpreters: Set<String> = [
        "python", "python2", "python3", "perl", "ruby", "node", "nodejs", "php", "osascript", "lua", "tclsh", "swift",
    ]
    static let downloaders: Set<String> = ["curl", "wget", "aria2c", "fetch", "http", "https", "nc", "ncat", "netcat", "socat"]
    static let decoders: Set<String> = ["base64", "xxd", "openssl", "uudecode", "gunzip", "zcat", "rev", "tr"]
    static let networkTools: Set<String> = [
        "curl", "wget", "aria2c", "fetch", "http", "https", "nc", "ncat", "netcat", "socat", "telnet", "ftp", "sftp",
        "scp", "ssh", "mail", "sendmail", "mosh",
    ]
    static let deleteTools: Set<String> = ["rm", "rmdir", "unlink", "shred", "srm", "trash", "truncate"]
    static let permissionTools: Set<String> = ["chmod", "chown", "chgrp", "chflags", "setfacl", "chattr", "lchown", "lchmod"]
    static let privilegeTools: Set<String> = ["sudo", "doas", "pkexec", "su", "dscl", "csrutil", "visudo"]
    static let diskTools: Set<String> = ["fdisk", "gpt", "asr", "parted", "sfdisk", "wipefs"]

    static func analyzeCommand(
        _ command: ParsedCommand, depth: Int, pipelinePosition: Int, upstream: [String]
    ) -> (analysis: ShellAnalysis, program: String) {
        var analysis = ShellAnalysis()

        // Redirections: output targets are writes.
        for (op, target) in command.redirects {
            for inner in target.substitutions {
                analysis.merge(analyze(inner, depth: depth + 1))
            }
            if op.contains(">") && !(op.hasSuffix("&") && (Int(target.text) != nil || target.text == "-")) {
                analysis.writeTargets.append(target.text)
            }
        }

        // Substitutions anywhere in the words run first; analyze them.
        var substitutionAnalysis = ShellAnalysis()
        for word in command.words {
            if word.ansiC { analysis.add(.obfuscatedCommand, "ANSI-C quoting `$'…'` hides the real text") }
            for inner in word.substitutions {
                substitutionAnalysis.merge(analyze(inner, depth: depth + 1))
            }
        }
        if !substitutionAnalysis.commands.isEmpty || command.words.contains(where: { !$0.substitutions.isEmpty }) {
            analysis.isSimple = false
        }
        analysis.merge(substitutionAnalysis)

        var words = command.words
        // Strip leading variable assignments (FOO=bar cmd).
        while let first = words.first, isAssignment(first.text) { words.removeFirst() }
        guard !words.isEmpty else { return (analysis, "") }

        // Unwrap wrapper commands.
        var unwrapped = true
        var guardCounter = 0
        while unwrapped, !words.isEmpty, guardCounter < 10 {
            guardCounter += 1
            unwrapped = false
            let program = programName(words[0].text)
            switch program {
            case "sudo", "doas", "pkexec":
                analysis.add(.privilegeEscalation, "`\(program)` runs a command as another user")
                words = dropOptions(Array(words.dropFirst()), takingArgument: ["-u", "-g", "-p", "-C", "-D", "-h", "-r", "-t", "-U", "-T"])
                unwrapped = true
            case "env":
                var rest = Array(words.dropFirst())
                while let first = rest.first {
                    if first.text == "-S" || first.text == "--split-string", rest.count > 1 {
                        analysis.merge(analyze(rest[1].text, depth: depth + 1))
                        rest.removeFirst(2)
                    } else if ["-u", "--unset", "-P", "-C", "--chdir"].contains(first.text) {
                        rest.removeFirst(min(2, rest.count))
                    } else if first.text.hasPrefix("-") || isAssignment(first.text) {
                        rest.removeFirst()
                    } else {
                        break
                    }
                }
                words = rest
                unwrapped = true
            case "command", "builtin", "exec", "nohup", "time", "caffeinate", "stdbuf", "unbuffer", "noglob", "chronic":
                words = dropOptions(Array(words.dropFirst()), takingArgument: ["-w", "-t", "-o", "-e", "-i", "-a"])
                unwrapped = true
            case "nice", "renice":
                words = dropOptions(Array(words.dropFirst()), takingArgument: ["-n"])
                if let first = words.first, Int(first.text) != nil { words.removeFirst() }
                unwrapped = true
            case "timeout", "gtimeout":
                words = dropOptions(Array(words.dropFirst()), takingArgument: ["-s", "-k", "--signal", "--kill-after"])
                if !words.isEmpty { words.removeFirst() }  // duration
                unwrapped = true
            case "xargs":
                words = dropOptions(
                    Array(words.dropFirst()),
                    takingArgument: ["-I", "-L", "-n", "-P", "-s", "-E", "-d", "-a", "-J", "-R", "-S"])
                unwrapped = true
            case "watch":
                words = dropOptions(Array(words.dropFirst()), takingArgument: ["-n", "-d"])
                unwrapped = true
            default:
                break
            }
            while let first = words.first, isAssignment(first.text) { words.removeFirst() }
        }
        guard let head = words.first else { return (analysis, "") }

        if head.isDynamic {
            analysis.add(.obfuscatedCommand, "the command name `\(head.text)` is computed at runtime")
            analysis.isSimple = false
        }
        let program = programName(head.text)
        let args = Array(words.dropFirst())
        let argTexts = args.map(\.text)
        analysis.commands.append(words.map(\.text))

        // Interpreters reading code from a pipe.
        let readsStdinCode = !args.contains { !$0.text.hasPrefix("-") } || argTexts.contains("-") || argTexts.contains("/dev/stdin")
        if pipelinePosition > 0 {
            if shells.contains(program) && !argTexts.contains("-c") && readsStdinCode {
                analysis.add(.pipeToInterpreter, "output is piped into `\(program)` and executed")
            } else if scriptInterpreters.contains(program) && readsStdinCode,
                upstream.contains(where: { downloaders.contains($0) || decoders.contains($0) })
            {
                analysis.add(.pipeToInterpreter, "downloaded or decoded data is piped into `\(program)`")
            }
        }

        switch program {
        case _ where shells.contains(program):
            if let index = argTexts.firstIndex(where: { $0 == "-c" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") && $0.count <= 4) }),
                index + 1 < args.count
            {
                let inner = analyze(args[index + 1].text, depth: depth + 1)
                if args[index + 1].isDynamic {
                    analysis.add(.obfuscatedCommand, "`\(program) -c` runs a computed string")
                }
                analysis.merge(inner)
                analysis.isSimple = false
            }
            if args.contains(where: { !$0.substitutions.isEmpty }) && !substitutionAnalysis.networkTargets.isEmpty {
                analysis.add(.pipeToInterpreter, "`\(program)` executes code fetched from the network")
            }
        case "eval":
            let joined = argTexts.joined(separator: " ")
            if args.contains(where: \.isDynamic) {
                analysis.add(.obfuscatedCommand, "`eval` of a computed string")
            }
            if !substitutionAnalysis.networkTargets.isEmpty {
                analysis.add(.pipeToInterpreter, "`eval` executes code fetched from the network")
            }
            analysis.merge(analyze(joined, depth: depth + 1))
            analysis.isSimple = false
        case "source", ".":
            if !substitutionAnalysis.networkTargets.isEmpty {
                analysis.add(.pipeToInterpreter, "`\(program)` executes code fetched from the network")
            }
        case "osascript":
            analysis.add(.obfuscatedCommand, "AppleScript can control other apps and run shell commands")
            if argTexts.joined(separator: " ").lowercased().contains("administrator privileges") {
                analysis.add(.privilegeEscalation, "AppleScript `with administrator privileges`")
            }
        case _ where deleteTools.contains(program):
            analysis.add(.delete, "`\(program)` removes or truncates files")
        case "find":
            if argTexts.contains("-delete") { analysis.add(.delete, "`find -delete` removes files") }
            var index = 0
            while index < args.count {
                if ["-exec", "-execdir", "-ok", "-okdir"].contains(args[index].text) {
                    var inner: [ShellWord] = []
                    index += 1
                    while index < args.count, args[index].text != ";", args[index].text != "+" {
                        inner.append(args[index])
                        index += 1
                    }
                    let nested = analyzeCommand(ParsedCommand(words: inner), depth: depth + 1, pipelinePosition: 0, upstream: [])
                    analysis.merge(nested.analysis)
                }
                index += 1
            }
        case "git":
            let sub = gitSubcommand(argTexts)
            switch sub.name {
            case "clean": analysis.add(.delete, "`git clean` deletes untracked files")
            case "rm": analysis.add(.delete, "`git rm` deletes files")
            case "reset" where sub.rest.contains("--hard"):
                analysis.add(.delete, "`git reset --hard` discards uncommitted changes")
            case "push":
                analysis.networkTargets.append("?")
                analysis.add(.unapprovedHost, "`git push` sends data to a remote repository")
            default: break
            }
        case "rsync":
            if argTexts.contains(where: { $0.hasPrefix("--delete") || $0 == "--remove-source-files" }) {
                analysis.add(.delete, "`rsync --delete` removes files")
            }
            for host in remoteHosts(in: argTexts) { analysis.networkTargets.append(host) }
            if let last = nonOptionArguments(argTexts).last { analysis.writeTargets.append(last) }
        case "mv":
            let positional = nonOptionArguments(argTexts)
            if positional.last == "/dev/null" { analysis.add(.delete, "`mv … /dev/null` destroys files") }
            if positional.count >= 2, let last = positional.last {
                analysis.writeTargets.append(last)
                analysis.moveSources += positional.dropLast()
            }
        case "cp", "install", "ln", "ditto":
            let positional = nonOptionArguments(argTexts)
            if positional.count >= 2, let last = positional.last { analysis.writeTargets.append(last) }
        case "tee":
            analysis.writeTargets += nonOptionArguments(argTexts)
        case "touch", "mkdir":
            analysis.writeTargets += nonOptionArguments(argTexts)
        case "dd":
            for arg in argTexts where arg.hasPrefix("of=") {
                let target = String(arg.dropFirst(3))
                analysis.writeTargets.append(target)
                if target.hasPrefix("/dev/") { analysis.add(.diskFormat, "`dd` writes directly to device \(target)") }
            }
        case _ where permissionTools.contains(program):
            analysis.add(.permissionChange, "`\(program)` changes permissions or ownership")
        case "xattr":
            if argTexts.contains(where: { ["-d", "-c", "-w", "-r"].contains($0) || $0.hasPrefix("-d") }) {
                analysis.add(.permissionChange, "`xattr` changes extended attributes (e.g. quarantine)")
            }
        case "spctl":
            analysis.add(.permissionChange, "`spctl` changes Gatekeeper policy")
        case _ where privilegeTools.contains(program):
            analysis.add(.privilegeEscalation, "`\(program)` changes users or system security")
        case "diskutil":
            let verbs = argTexts.map { $0.lowercased() }
            let destructive = ["erasedisk", "erasevolume", "reformat", "partitiondisk", "zerodisk", "randomdisk", "secureerase", "deletecontainer", "deletevolume", "splitpartition", "mergepartitions"]
            if verbs.contains(where: { destructive.contains($0) }) {
                analysis.add(.diskFormat, "`diskutil` erases or partitions a disk")
            }
        case _ where program.hasPrefix("mkfs") || program.hasPrefix("newfs") || diskTools.contains(program):
            analysis.add(.diskFormat, "`\(program)` formats or partitions a disk")
        case "security":
            analysis.add(.sensitivePath, "`security` reads or changes the macOS keychain")
        default:
            break
        }

        if networkTools.contains(program) {
            var hosts = urlHosts(in: argTexts)
            if ["ssh", "mosh", "telnet", "nc", "ncat", "netcat", "ftp", "sftp"].contains(program),
                let first = nonOptionArguments(argTexts, takingArgument: ["-p", "-i", "-l", "-o", "-F", "-J", "-w", "-e"]).first,
                hosts.isEmpty
            {
                hosts.append(hostFromUserAtHost(first))
            }
            if ["scp", "sftp"].contains(program) { hosts += remoteHosts(in: argTexts) }
            if hosts.isEmpty {
                analysis.networkTargets.append("?")
            }
            for host in hosts where !analysis.networkTargets.contains(host) { analysis.networkTargets.append(host) }
        }
        return (analysis, program)
    }

    // MARK: - Helpers

    static func programName(_ word: String) -> String {
        let base = word.split(separator: "/").last.map(String.init) ?? word
        return base.lowercased()
    }

    static func isAssignment(_ word: String) -> Bool {
        guard let eq = word.firstIndex(of: "="), eq != word.startIndex else { return false }
        let name = word[word.startIndex..<eq]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func dropOptions(_ words: [ShellWord], takingArgument: Set<String>) -> [ShellWord] {
        var rest = words
        while let first = rest.first, first.text.hasPrefix("-") {
            if first.text == "--" { rest.removeFirst(); break }
            rest.removeFirst()
            if takingArgument.contains(first.text), !rest.isEmpty { rest.removeFirst() }
        }
        return rest
    }

    static func nonOptionArguments(_ args: [String], takingArgument: Set<String> = []) -> [String] {
        var result: [String] = []
        var skipNext = false
        var afterDoubleDash = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if afterDoubleDash { result.append(arg); continue }
            if arg == "--" { afterDoubleDash = true; continue }
            if arg.hasPrefix("-") && arg != "-" {
                if takingArgument.contains(arg) { skipNext = true }
                continue
            }
            result.append(arg)
        }
        return result
    }

    static func gitSubcommand(_ args: [String]) -> (name: String, rest: [String]) {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") { index += 1; continue }
            return (arg.lowercased(), Array(args.dropFirst(index + 1)))
        }
        return ("", [])
    }

    /// Hosts from `scheme://host/...` arguments.
    static func urlHosts(in args: [String]) -> [String] {
        var hosts: [String] = []
        for arg in args {
            var candidate = arg
            if let eq = candidate.firstIndex(of: "="), candidate.hasPrefix("--") {
                candidate = String(candidate[candidate.index(after: eq)...])
            }
            guard let schemeRange = candidate.range(of: "://") else { continue }
            let afterScheme = candidate[schemeRange.upperBound...]
            var hostPart = afterScheme.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let at = hostPart.lastIndex(of: "@") { hostPart = hostPart[hostPart.index(after: at)...] }
            var host = String(hostPart)
            if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<close])
            } else if let colon = host.lastIndex(of: ":") {
                host = String(host[host.startIndex..<colon])
            }
            if !host.isEmpty { hosts.append(host.lowercased()) }
        }
        return hosts
    }

    /// Hosts from `user@host:path` / `host:path` arguments (scp, rsync).
    static func remoteHosts(in args: [String]) -> [String] {
        var hosts: [String] = []
        for arg in args where !arg.hasPrefix("-") && !arg.contains("://") {
            guard let colon = arg.firstIndex(of: ":"), colon != arg.startIndex else { continue }
            let left = String(arg[arg.startIndex..<colon])
            if left.contains("/") { continue }  // a local path with a colon
            hosts.append(hostFromUserAtHost(left))
        }
        return hosts
    }

    static func hostFromUserAtHost(_ text: String) -> String {
        var host = text
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if let colon = host.firstIndex(of: ":") { host = String(host[host.startIndex..<colon]) }
        return host.lowercased()
    }

    static let sensitiveTextPatterns: [(String, String)] = [
        (".ssh", "SSH keys"),
        ("id_rsa", "SSH private key"),
        ("id_ed25519", "SSH private key"),
        ("id_ecdsa", "SSH private key"),
        ("keychain", "keychain"),
        (".aws/", "AWS credentials"),
        (".gnupg", "GPG keys"),
        (".netrc", "credential file .netrc"),
        (".git-credentials", "git credentials"),
        (".config/gh", "GitHub CLI credentials"),
        (".kube/config", "Kubernetes credentials"),
        (".docker/config.json", "Docker credentials"),
        (".password-store", "password store"),
        ("library/cookies", "browser cookies"),
        ("application support/google/chrome", "Chrome profile"),
        ("application support/bravesoftware", "Brave profile"),
        ("application support/firefox", "Firefox profile"),
        ("library/safari", "Safari profile"),
        ("/etc/sudoers", "sudo configuration"),
        ("/etc/shadow", "password database"),
        ("master.passwd", "password database"),
    ]

    static func scanSensitiveText(_ command: String, into analysis: inout ShellAnalysis) {
        // Remove quoting and escapes so 'id_''rsa' or \.ssh still match.
        let normalized = command.lowercased()
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\"", with: "")
        for (pattern, reason) in sensitiveTextPatterns where normalized.contains(pattern) {
            analysis.add(.sensitivePath, "references \(reason)")
        }
    }
}

// MARK: - Tokenizer

/// One shell word after quote removal.
struct ShellWord: Hashable {
    var text: String = ""
    /// Contains `$VAR`, `${…}`, `$(…)` or backticks: the runtime value differs from `text`.
    var isDynamic = false
    /// Inner command texts of `$(…)`, backticks and process substitutions.
    var substitutions: [String] = []
    /// Used ANSI-C quoting (`$'…'`), which can hide characters.
    var ansiC = false
}

enum ShellToken {
    case word(ShellWord)
    case op(String)
    case redirect(String)
}

struct ShellTokenizerError: Error, CustomStringConvertible {
    let description: String
}

struct ShellTokenizer {
    private let chars: [Character]
    private var index = 0
    private var tokens: [ShellToken] = []
    private var word = ShellWord()
    private var inWord = false

    init(_ text: String) { chars = Array(text) }

    mutating func tokenize() throws -> [ShellToken] {
        while index < chars.count {
            let c = chars[index]
            switch c {
            case " ", "\t", "\r":
                flush()
                index += 1
            case "\n":
                flush()
                tokens.append(.op("\n"))
                index += 1
            case "#" where !inWord:
                while index < chars.count, chars[index] != "\n" { index += 1 }
            case "\\":
                if index + 1 < chars.count {
                    if chars[index + 1] != "\n" { word.text.append(chars[index + 1]); inWord = true }
                    index += 2
                } else {
                    index += 1
                }
            case "'":
                guard let close = chars[(index + 1)...].firstIndex(of: "'") else {
                    throw ShellTokenizerError(description: "unbalanced single quote")
                }
                word.text += String(chars[(index + 1)..<close])
                inWord = true
                index = close + 1
            case "\"":
                try readDoubleQuoted()
            case "`":
                let inner = try readBackticks()
                word.substitutions.append(inner)
                word.isDynamic = true
                word.text += "`" + inner + "`"
                inWord = true
            case "$":
                try readDollar()
            case "<", ">":
                if index + 1 < chars.count, chars[index + 1] == "(" {
                    // Process substitution <(…) / >(…)
                    index += 1
                    let inner = try readBalancedParens()
                    word.substitutions.append(inner)
                    word.isDynamic = true
                    word.text += "\(c)(" + inner + ")"
                    inWord = true
                } else {
                    readRedirect()
                }
            case "|", "&", ";", "(", ")":
                if c == "&", index + 1 < chars.count, chars[index + 1] == ">" {
                    readRedirect()  // &> and &>>
                } else {
                    readOperator()
                }
            default:
                word.text.append(c)
                inWord = true
                index += 1
            }
        }
        flush()
        return tokens
    }

    private mutating func flush() {
        if inWord { tokens.append(.word(word)) }
        word = ShellWord()
        inWord = false
    }

    private mutating func readOperator() {
        flush()
        let c = chars[index]
        let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil
        var op = String(c)
        if let next, (c == "|" && (next == "|" || next == "&")) || (c == "&" && next == "&") || (c == ";" && next == ";") {
            op.append(next)
            index += 2
        } else {
            index += 1
        }
        tokens.append(.op(op))
    }

    private mutating func readRedirect() {
        // A word made only of digits right before the operator is a file descriptor (2>file).
        if inWord, !word.isDynamic, !word.text.isEmpty, word.text.allSatisfy(\.isNumber) {
            word = ShellWord()
            inWord = false
        } else {
            flush()
        }
        var op = ""
        let redirectChars: Set<Character> = ["<", ">", "&", "|"]
        while index < chars.count, redirectChars.contains(chars[index]), op.count < 3 {
            // Stop before "|" unless it forms ">|".
            if chars[index] == "|" && op != ">" { break }
            if chars[index] == "&" && !op.isEmpty && op != ">" && op != "<" && op != "&>" { break }
            op.append(chars[index])
            index += 1
        }
        tokens.append(.redirect(op))
    }

    private mutating func readDoubleQuoted() throws {
        index += 1
        inWord = true
        while index < chars.count {
            let c = chars[index]
            switch c {
            case "\"":
                index += 1
                return
            case "\\":
                if index + 1 < chars.count {
                    let next = chars[index + 1]
                    let escapable: Set<Character> = ["\"", "\\", "$", "`", "\n"]
                    if escapable.contains(next) {
                        if next != "\n" { word.text.append(next) }
                    } else {
                        word.text.append(c)
                        word.text.append(next)
                    }
                    index += 2
                } else {
                    index += 1
                }
            case "`":
                let inner = try readBackticks()
                word.substitutions.append(inner)
                word.isDynamic = true
                word.text += "`" + inner + "`"
            case "$":
                try readDollar()
            default:
                word.text.append(c)
                index += 1
            }
        }
        throw ShellTokenizerError(description: "unbalanced double quote")
    }

    private mutating func readBackticks() throws -> String {
        index += 1
        var inner = ""
        while index < chars.count {
            let c = chars[index]
            if c == "\\", index + 1 < chars.count {
                inner.append(chars[index + 1])
                index += 2
                continue
            }
            if c == "`" {
                index += 1
                return inner
            }
            inner.append(c)
            index += 1
        }
        throw ShellTokenizerError(description: "unbalanced backtick")
    }

    private mutating func readDollar() throws {
        inWord = true
        let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil
        switch next {
        case "(":
            index += 1
            if index + 1 < chars.count, chars[index + 1] == "(" {
                // Arithmetic $(( … )): dynamic but not a command.
                let inner = try readBalancedParens()
                word.text += "$(" + inner + ")"
                word.isDynamic = true
            } else {
                let inner = try readBalancedParens()
                word.substitutions.append(inner)
                word.isDynamic = true
                word.text += "$(" + inner + ")"
            }
        case "{":
            guard let close = chars[(index + 2)...].firstIndex(of: "}") else {
                throw ShellTokenizerError(description: "unbalanced ${")
            }
            word.text += String(chars[index...close])
            word.isDynamic = true
            index = close + 1
        case "'":
            // ANSI-C quoting $'…' with backslash escapes.
            index += 2
            var raw = ""
            while index < chars.count {
                let c = chars[index]
                if c == "\\", index + 1 < chars.count {
                    raw.append(c)
                    raw.append(chars[index + 1])
                    index += 2
                    continue
                }
                if c == "'" { break }
                raw.append(c)
                index += 1
            }
            guard index < chars.count else { throw ShellTokenizerError(description: "unbalanced $'") }
            index += 1
            word.text += raw
            word.ansiC = true
            word.isDynamic = true
        case let n? where n.isLetter || n == "_" || n.isNumber || "?#@*!-$".contains(n):
            var name = "$"
            index += 1
            if n.isLetter || n == "_" {
                while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" {
                    name.append(chars[index])
                    index += 1
                }
            } else {
                name.append(n)
                index += 1
            }
            word.text += name
            word.isDynamic = true
        default:
            word.text.append("$")
            index += 1
        }
    }

    /// Reads from an opening "(" at `index` to its matching ")", respecting quotes. Returns the inside.
    private mutating func readBalancedParens() throws -> String {
        guard index < chars.count, chars[index] == "(" else {
            throw ShellTokenizerError(description: "expected (")
        }
        var depth = 0
        var inner = ""
        var quote: Character?
        while index < chars.count {
            let c = chars[index]
            if let q = quote {
                if c == "\\" && q == "\"" && index + 1 < chars.count {
                    inner.append(c)
                    inner.append(chars[index + 1])
                    index += 2
                    continue
                }
                if c == q { quote = nil }
                inner.append(c)
                index += 1
                continue
            }
            switch c {
            case "'", "\"":
                quote = c
                inner.append(c)
            case "(":
                depth += 1
                if depth > 1 { inner.append(c) }
            case ")":
                depth -= 1
                if depth == 0 {
                    index += 1
                    return inner
                }
                inner.append(c)
            default:
                inner.append(c)
            }
            index += 1
        }
        throw ShellTokenizerError(description: "unbalanced parenthesis")
    }
}
