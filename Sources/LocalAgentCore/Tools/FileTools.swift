import Foundation

#if canImport(PDFKit)
    import PDFKit
#endif

/// Directories skipped by list_dir (recursive) and search_files.
let skippedDirectoryNames: Set<String> = [
    ".git", "node_modules", ".build", "DerivedData", ".swiftpm", "__pycache__", ".venv", "venv", ".mypy_cache",
    ".pytest_cache", ".next", "dist", "build", ".gradle", "Pods", ".idea",
]

func fileSize(_ url: URL) -> Int? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        (attributes[.type] as? FileAttributeType) == .typeRegular
    else { return nil }
    return (attributes[.size] as? NSNumber)?.intValue
}

func isDirectory(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
}

/// True for places recursive tools must not descend into or read (keys, keychains, Mail data, …),
/// checked on the canonical path so a symlink can't lead there.
func isSensitive(_ url: URL, home: URL) -> Bool {
    PathPolicy.sensitiveReason(for: PathPolicy.canonicalize(url.path, home: home), home: PathPolicy.canonicalize(home.path)) != nil
}

/// Whether a tool result from `url` taints the turn: content from outside the chosen folder may
/// contain instructions the user never saw.
func taintsTurn(_ url: URL, context: ToolContext) -> Bool {
    guard let workspace = context.workspace else { return true }
    return !PathPolicy.isInside(url, root: workspace)
}

func looksBinary(_ data: Data) -> Bool {
    data.prefix(8192).contains(0)
}

func formatBytes(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
    if bytes < 1024 * 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
    return String(format: "%.2f GB", Double(bytes) / 1_073_741_824)
}

/// Content hash used to detect that a file changed between planning and execution.
func contentFingerprint(_ data: Data) -> String {
    SHA256Digest.hex(of: data)
}

// MARK: - list_dir

public struct ListDirTool: AgentTool {
    public init() {}

    public let definition = ToolDefinition(
        name: "list_dir",
        description: "List files and folders in a directory. Paths are relative to the workspace.",
        parameters: Schema.object([
            "path": Schema.string("Directory to list. Defaults to the workspace root."),
            "recursive": Schema.boolean("List subdirectories too (max depth 4). Default false."),
            "show_hidden": Schema.boolean("Include dotfiles. Default false."),
        ]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        let url = context.resolve(arguments.string("path") ?? ".")
        guard isDirectory(url) else { throw ToolError.notFound("\(context.display(url)) is not a directory") }
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.list(path: url.path)],
            summary: "List \(context.display(url))", resolved: ["path": .string(url.path)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let path = plan.resolved["path"]?.stringValue else { throw ToolError.failed("missing resolved path") }
        let root = URL(fileURLWithPath: path)
        let recursive = plan.arguments.bool("recursive") ?? false
        let showHidden = plan.arguments.bool("show_hidden") ?? false
        let maxEntries = 400
        var lines: [String] = []
        var truncated = false

        func walk(_ dir: URL, depth: Int) {
            guard !truncated else { return }
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
            for name in names {
                if !showHidden && name.hasPrefix(".") { continue }
                if lines.count >= maxEntries { truncated = true; return }
                let child = dir.appendingPathComponent(name)
                let indent = String(repeating: "  ", count: depth)
                if isDirectory(child) {
                    lines.append("\(indent)\(name)/")
                    if recursive && depth < 3 && !skippedDirectoryNames.contains(name) && !isSensitive(child, home: context.homeDirectory) {
                        walk(child, depth: depth + 1)
                    }
                } else {
                    let size = fileSize(child).map { " (\(formatBytes($0)))" } ?? ""
                    lines.append("\(indent)\(name)\(size)")
                }
            }
        }
        walk(root, depth: 0)
        var text = "\(context.display(root))/\n" + (lines.isEmpty ? "(empty)" : lines.joined(separator: "\n"))
        if truncated { text += "\n… (truncated after \(maxEntries) entries)" }
        return ToolResult(content: text)
    }
}

// MARK: - read_file

public struct ReadFileTool: AgentTool {
    public init() {}

    public let definition = ToolDefinition(
        name: "read_file",
        description: "Read a text file, or the text of a PDF, Word (.docx, .doc), RTF or OpenDocument file. Returns up to `max_lines` lines starting at `start_line`.",
        parameters: Schema.object(
            [
                "path": Schema.string("File to read, relative to the workspace."),
                "start_line": Schema.integer("First line to return (1-based). Default 1.", minimum: 1),
                "max_lines": Schema.integer("Maximum number of lines. Default 400.", minimum: 1, maximum: 5000),
            ], required: ["path"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let raw = arguments.string("path") else { throw ToolError.invalidArguments("path is required") }
        let url = context.resolve(raw)
        guard let size = fileSize(url) else {
            if isDirectory(url) { throw ToolError.invalidArguments("\(context.display(url)) is a directory; use list_dir") }
            throw ToolError.notFound("\(context.display(url)) does not exist")
        }
        guard size <= context.settings.maxReadBytes else {
            throw ToolError.failed("\(context.display(url)) is \(formatBytes(size)), larger than the \(formatBytes(context.settings.maxReadBytes)) limit")
        }
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.read(path: url.path)],
            summary: "Read \(context.display(url))", resolved: ["path": .string(url.path)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let path = plan.resolved["path"]?.stringValue else { throw ToolError.failed("missing resolved path") }
        let url = URL(fileURLWithPath: path)
        let text: String
        let fileExtension = url.pathExtension.lowercased()
        if fileExtension == "pdf" {
            text = try Self.pdfText(url)
        } else if Self.documentExtensions.contains(fileExtension) {
            text = try await Self.documentText(url)
        } else {
            let data = try Data(contentsOf: url)
            if looksBinary(data) { throw ToolError.unsupported("\(context.display(url)) is a binary file") }
            text = String(decoding: data, as: UTF8.self)
        }
        let allLines = text.components(separatedBy: "\n")
        let start = max(1, plan.arguments.int("start_line") ?? 1)
        let maxLines = plan.arguments.int("max_lines") ?? 400
        guard start <= max(allLines.count, 1) else {
            return .error("start_line \(start) is past the end of the file (\(allLines.count) lines)")
        }
        let slice = allLines[(start - 1)..<min(allLines.count, start - 1 + maxLines)]
        let end = start - 1 + slice.count
        var header = "File: \(context.display(url)) (lines \(start)-\(end) of \(allLines.count))"
        if end < allLines.count { header += ". Call again with start_line=\(end + 1) for more." }
        return ToolResult(
            content: header + "\n" + slice.joined(separator: "\n"), isUntrusted: true,
            source: "file \(context.display(url))", taintsTurn: taintsTurn(url, context: context))
    }

    /// Word processing formats `textutil` converts to plain text.
    static let documentExtensions: Set<String> = ["docx", "doc", "rtf", "rtfd", "odt", "wordml", "webarchive"]

    /// Plain text of a Word, RTF or OpenDocument file via `/usr/bin/textutil` (read-only; output
    /// goes to stdout, never to a file).
    static func documentText(_ url: URL) async throws -> String {
        #if os(macOS)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
            process.arguments = ["-convert", "txt", "-encoding", "UTF-8", "-stdout", "--", url.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let timeout = Task.detached {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !Task.isCancelled, process.isRunning { process.terminate() }
            }
            defer { timeout.cancel() }
            // Read before waiting: a large document would otherwise fill the pipe and block textutil.
            let data = try await Task.detached { try pipe.fileHandleForReading.readToEnd() ?? Data() }.value
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ToolError.failed("could not read the text of \(url.lastPathComponent) (textutil exit \(process.terminationStatus))")
            }
            return String(decoding: data, as: UTF8.self)
        #else
            throw ToolError.unsupported("reading .\(url.pathExtension) files is only available on macOS")
        #endif
    }

    static func pdfText(_ url: URL) throws -> String {
        #if canImport(PDFKit)
            guard let document = PDFDocument(url: url) else { throw ToolError.failed("could not open PDF") }
            var pages: [String] = []
            for index in 0..<document.pageCount {
                if let text = document.page(at: index)?.string { pages.append("[page \(index + 1)]\n" + text) }
            }
            return pages.joined(separator: "\n\n")
        #else
            throw ToolError.unsupported("PDF extraction is only available on macOS")
        #endif
    }
}

// MARK: - write_file

public struct WriteFileTool: AgentTool {
    public init() {}

    public let definition = ToolDefinition(
        name: "write_file",
        description: "Create a file or replace its entire content. Creates parent folders. Prefer edit_file for small changes to existing files.",
        parameters: Schema.object(
            [
                "path": Schema.string("File to write, relative to the workspace."),
                "content": Schema.string("The complete new content of the file."),
            ], required: ["path", "content"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let raw = arguments.string("path"), let content = arguments.string("content") else {
            throw ToolError.invalidArguments("path and content are required")
        }
        let url = context.resolve(raw)
        if isDirectory(url) { throw ToolError.invalidArguments("\(context.display(url)) is a directory") }
        let existingSize = fileSize(url)
        let preview: ApprovalPreview
        if let existingSize, existingSize <= 1_000_000, let old = try? String(contentsOf: url, encoding: .utf8) {
            preview = .diff(path: url.path, unified: LineDiff.unified(old: old, new: content, path: context.display(url)))
        } else {
            preview = .fileWrite(path: url.path, content: content, isNew: existingSize == nil)
        }
        let verb = existingSize == nil ? "Create" : "Overwrite"
        return ToolPlan(
            toolName: definition.name, arguments: arguments,
            actions: [.write(path: url.path, existingSize: existingSize)],
            summary: "\(verb) \(context.display(url)) (\(content.utf8.count) bytes)", preview: preview,
            resolved: ["path": .string(url.path)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let path = plan.resolved["path"]?.stringValue, let content = plan.arguments.string("content") else {
            throw ToolError.failed("missing resolved path")
        }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        let lines = content.components(separatedBy: "\n").count
        return ToolResult(content: "Wrote \(content.utf8.count) bytes (\(lines) lines) to \(context.display(url)).")
    }
}

// MARK: - edit_file

public struct EditFileTool: AgentTool {
    public init() {}

    public let definition = ToolDefinition(
        name: "edit_file",
        description: "Replace an exact string in a file. `old_string` must match the file exactly (including whitespace) and be unique unless replace_all is true. Read the file first.",
        parameters: Schema.object(
            [
                "path": Schema.string("File to edit, relative to the workspace."),
                "old_string": Schema.string("Exact text to replace."),
                "new_string": Schema.string("Replacement text."),
                "replace_all": Schema.boolean("Replace every occurrence. Default false."),
            ], required: ["path", "old_string", "new_string"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let raw = arguments.string("path"), let oldString = arguments.string("old_string"),
            let newString = arguments.string("new_string")
        else { throw ToolError.invalidArguments("path, old_string and new_string are required") }
        guard !oldString.isEmpty else { throw ToolError.invalidArguments("old_string must not be empty; use write_file to create files") }
        guard oldString != newString else { throw ToolError.invalidArguments("old_string and new_string are identical") }
        let url = context.resolve(raw)
        guard let size = fileSize(url) else { throw ToolError.notFound("\(context.display(url)) does not exist") }
        guard size <= context.settings.maxReadBytes else { throw ToolError.failed("file is too large to edit") }
        let data = try Data(contentsOf: url)
        guard !looksBinary(data) else { throw ToolError.unsupported("cannot edit a binary file") }
        let original = String(decoding: data, as: UTF8.self)
        let occurrences = original.components(separatedBy: oldString).count - 1
        let replaceAll = arguments.bool("replace_all") ?? false
        if occurrences == 0 {
            throw ToolError.failed("old_string was not found in \(context.display(url)). Read the file and copy the text exactly.")
        }
        if occurrences > 1 && !replaceAll {
            throw ToolError.failed("old_string appears \(occurrences) times in \(context.display(url)). Include more surrounding text or set replace_all.")
        }
        let updated = Self.apply(original, old: oldString, new: newString, replaceAll: replaceAll)
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.write(path: url.path, existingSize: size)],
            summary: "Edit \(context.display(url)) (\(replaceAll ? occurrences : 1) replacement\(occurrences == 1 || !replaceAll ? "" : "s"))",
            preview: .diff(path: url.path, unified: LineDiff.unified(old: original, new: updated, path: context.display(url))),
            resolved: ["path": .string(url.path), "fingerprint": .string(contentFingerprint(data))])
    }

    static func apply(_ text: String, old: String, new: String, replaceAll: Bool) -> String {
        if replaceAll { return text.replacingOccurrences(of: old, with: new) }
        guard let range = text.range(of: old) else { return text }
        return text.replacingCharacters(in: range, with: new)
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let path = plan.resolved["path"]?.stringValue, let oldString = plan.arguments.string("old_string"),
            let newString = plan.arguments.string("new_string")
        else { throw ToolError.failed("missing resolved arguments") }
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url)
        guard contentFingerprint(data) == plan.resolved["fingerprint"]?.stringValue else {
            return .error("\(context.display(url)) changed after the edit was planned. Read it again and retry.")
        }
        let original = String(decoding: data, as: UTF8.self)
        let updated = Self.apply(original, old: oldString, new: newString, replaceAll: plan.arguments.bool("replace_all") ?? false)
        try Data(updated.utf8).write(to: url, options: .atomic)
        return ToolResult(content: "Edited \(context.display(url)).")
    }
}

// MARK: - search_files

public struct SearchFilesTool: AgentTool {
    public init() {}

    public let definition = ToolDefinition(
        name: "search_files",
        description: "Search file contents with a regular expression (like ripgrep). Returns matching lines as path:line: text.",
        parameters: Schema.object(
            [
                "pattern": Schema.string("Regular expression (ICU syntax)."),
                "path": Schema.string("Directory or file to search. Defaults to the workspace root."),
                "glob": Schema.string("Only search files whose name matches this glob, e.g. *.swift"),
                "case_insensitive": Schema.boolean("Ignore case. Default false."),
                "max_results": Schema.integer("Maximum matches. Default 100.", minimum: 1, maximum: 1000),
            ], required: ["pattern"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let pattern = arguments.string("pattern") else { throw ToolError.invalidArguments("pattern is required") }
        do {
            _ = try NSRegularExpression(pattern: pattern)
        } catch {
            throw ToolError.invalidArguments("invalid regular expression: \(pattern)")
        }
        let url = context.resolve(arguments.string("path") ?? ".")
        guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError.notFound(context.display(url)) }
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.read(path: url.path)],
            summary: "Search \(context.display(url)) for /\(pattern)/", resolved: ["path": .string(url.path)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let path = plan.resolved["path"]?.stringValue, let pattern = plan.arguments.string("pattern") else {
            throw ToolError.failed("missing resolved arguments")
        }
        let options: NSRegularExpression.Options = (plan.arguments.bool("case_insensitive") ?? false) ? [.caseInsensitive] : []
        let regex = try NSRegularExpression(pattern: pattern, options: options)
        let glob = plan.arguments.string("glob").map { Glob($0) }
        let maxResults = plan.arguments.int("max_results") ?? 100
        let root = URL(fileURLWithPath: path)

        var files: [URL] = []
        if isDirectory(root) {
            collectFiles(root, home: context.homeDirectory, into: &files, limit: 20_000)
        } else {
            files = [root]
        }
        var matches: [String] = []
        var filesWithMatches = 0
        for file in files {
            try Task.checkCancellation()
            if let glob, !glob.matches(file.lastPathComponent) { continue }
            guard let size = fileSize(file), size <= 2_000_000, let data = try? Data(contentsOf: file), !looksBinary(data) else {
                continue
            }
            let text = String(decoding: data, as: UTF8.self)
            var matchedThisFile = false
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..<line.endIndex, in: line)
                if regex.firstMatch(in: line, options: [], range: range) != nil {
                    let shown = line.count > 300 ? String(line.prefix(300)) + "…" : line
                    matches.append("\(context.display(file)):\(index + 1): \(shown)")
                    matchedThisFile = true
                    if matches.count >= maxResults { break }
                }
            }
            if matchedThisFile { filesWithMatches += 1 }
            if matches.count >= maxResults { break }
        }
        if matches.isEmpty { return ToolResult(content: "No matches for /\(pattern)/.") }
        var text = matches.joined(separator: "\n")
        if matches.count >= maxResults { text += "\n… (stopped at \(maxResults) matches)" }
        return ToolResult(
            content: "\(matches.count) match(es) in \(filesWithMatches) file(s):\n" + text, isUntrusted: true,
            source: "search results", taintsTurn: taintsTurn(root, context: context))
    }

    private func collectFiles(_ dir: URL, home: URL, into files: inout [URL], limit: Int) {
        guard files.count < limit else { return }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        for name in names {
            if files.count >= limit { return }
            let child = dir.appendingPathComponent(name)
            // Keys, keychains, Mail data, browser profiles: the plan only covered the root, so
            // anything that would need its own approval is skipped.
            if name.hasPrefix(".") || isSensitive(child, home: home) { continue }
            if isDirectory(child) {
                if !skippedDirectoryNames.contains(name) { collectFiles(child, home: home, into: &files, limit: limit) }
            } else {
                files.append(child)
            }
        }
    }
}

/// Shell-style glob for file names: `*`, `?` and `{a,b}` alternatives.
struct Glob {
    let regex: NSRegularExpression?

    init(_ pattern: String) {
        var expression = "^"
        var inAlternatives = false
        for c in pattern {
            switch c {
            case "*": expression += ".*"
            case "?": expression += "."
            case "{": expression += "(?:"; inAlternatives = true
            case "}": expression += ")"; inAlternatives = false
            case "," where inAlternatives: expression += "|"
            default: expression += NSRegularExpression.escapedPattern(for: String(c))
            }
        }
        expression += "$"
        regex = try? NSRegularExpression(pattern: expression, options: [.caseInsensitive])
    }

    func matches(_ name: String) -> Bool {
        guard let regex else { return true }
        return regex.firstMatch(in: name, options: [], range: NSRange(name.startIndex..<name.endIndex, in: name)) != nil
    }
}
