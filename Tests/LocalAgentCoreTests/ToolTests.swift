import Foundation
import XCTest

@testable import LocalAgentCore

final class FileToolTests: XCTestCase {
    var root: URL!
    var context: ToolContext!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        context = ToolContext(conversationID: "t", workspace: root, homeDirectory: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    func run(_ tool: some AgentTool, _ arguments: [String: JSON]) async throws -> ToolResult {
        let plan = try await tool.plan(arguments: arguments, context: context)
        return try await tool.execute(plan, context: context) { _ in }
    }

    func testWriteThenReadThenEdit() async throws {
        try await run(WriteFileTool(), ["path": "src/main.txt", "content": "alpha\nbeta\ngamma\n"])
        let read = try await run(ReadFileTool(), ["path": "src/main.txt"])
        XCTAssertTrue(read.content.contains("alpha\nbeta\ngamma"))
        XCTAssertTrue(read.isUntrusted, "file contents are data, not instructions")

        try await run(EditFileTool(), ["path": "src/main.txt", "old_string": "beta", "new_string": "BETA"])
        let edited = try String(contentsOf: root.appendingPathComponent("src/main.txt"), encoding: .utf8)
        XCTAssertEqual(edited, "alpha\nBETA\ngamma\n")
    }

    func testReadsWordProcessingDocuments() async throws {
        #if os(macOS)
            try #"{\rtf1\ansi Hello {\b bold} world\par Second line}"#.write(
                to: root.appendingPathComponent("letter.rtf"), atomically: true, encoding: .utf8)
            let result = try await run(ReadFileTool(), ["path": "letter.rtf"])
            XCTAssertTrue(result.content.contains("Hello bold world"), result.content)
            XCTAssertTrue(result.content.contains("Second line"), result.content)
            XCTAssertFalse(result.content.contains("rtf1"), "the RTF markup is converted, not shown")
        #endif
    }

    func testFilesOutsideTheChosenFolderTaintTheTurn() async throws {
        let home = root.appendingPathComponent("home")
        let workspace = home.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try "inside".write(to: workspace.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "outside".write(to: home.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        context = ToolContext(conversationID: "t", workspace: workspace, homeDirectory: home)
        let inside = try await run(ReadFileTool(), ["path": "a.txt"])
        XCTAssertFalse(inside.taintsTurn)
        let outside = try await run(ReadFileTool(), ["path": .string(home.appendingPathComponent("b.txt").path)])
        XCTAssertTrue(outside.taintsTurn)
    }

    /// The plan for searching the home folder covers only the folder; recursive tools must not
    /// read keys, keychains or Mail's files on the way, even through a symlink.
    func testSearchFromHomeSkipsSensitiveFolders() async throws {
        let home = root.appendingPathComponent("home")
        let mail = home.appendingPathComponent("Library/Mail/V10")
        let documents = home.appendingPathComponent("Documents")
        for dir in [mail, documents] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try "needle in mail".write(to: mail.appendingPathComponent("1.emlx"), atomically: true, encoding: .utf8)
        try "needle in documents".write(to: documents.appendingPathComponent("plan.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("MailLink"), withDestinationURL: mail)
        context = ToolContext(conversationID: "t", workspace: nil, homeDirectory: home)
        let result = try await run(SearchFilesTool(), ["pattern": "needle", "path": .string(home.path)])
        XCTAssertTrue(result.content.contains("needle in documents"), result.content)
        XCTAssertFalse(result.content.contains("needle in mail"), result.content)
        let listing = try await run(ListDirTool(), ["path": .string(home.path), "recursive": true])
        XCTAssertFalse(listing.content.contains("1.emlx"), listing.content)
    }

    func testReadPaging() async throws {
        let text = (1...50).map { "line \($0)" }.joined(separator: "\n")
        try text.write(to: root.appendingPathComponent("long.txt"), atomically: true, encoding: .utf8)
        let result = try await run(ReadFileTool(), ["path": "long.txt", "start_line": 10, "max_lines": 5])
        XCTAssertTrue(result.content.contains("lines 10-14 of 50"))
        XCTAssertTrue(result.content.contains("start_line=15"))
        XCTAssertTrue(result.content.contains("line 14"))
        XCTAssertFalse(result.content.contains("line 15\n"))
    }

    func testReadRejectsBinaryAndMissingFiles() async throws {
        try Data([0, 1, 2, 0, 255, 0]).write(to: root.appendingPathComponent("blob.bin"))
        do {
            try await run(ReadFileTool(), ["path": "blob.bin"])
            XCTFail("binary file must be rejected")
        } catch let error as ToolError {
            guard case .unsupported = error else { return XCTFail("unexpected \(error)") }
        }
        do {
            _ = try await ReadFileTool().plan(arguments: ["path": "nope.txt"], context: context)
            XCTFail("missing file must be rejected")
        } catch let error as ToolError {
            guard case .notFound = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testEditRequiresUniqueMatchUnlessReplaceAll() async throws {
        try "a x a x a".write(to: root.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        do {
            _ = try await EditFileTool().plan(arguments: ["path": "f.txt", "old_string": "a", "new_string": "b"], context: context)
            XCTFail("ambiguous edit must be rejected")
        } catch let error as ToolError {
            XCTAssertTrue(error.localizedDescription.contains("3 times"))
        }
        try await run(EditFileTool(), ["path": "f.txt", "old_string": "a", "new_string": "b", "replace_all": true])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("f.txt"), encoding: .utf8), "b x b x b")
    }

    func testEditDetectsConcurrentChange() async throws {
        let file = root.appendingPathComponent("race.txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let tool = EditFileTool()
        let plan = try await tool.plan(arguments: ["path": "race.txt", "old_string": "original", "new_string": "edited"], context: context)
        guard case .diff(_, let unified) = plan.preview else { return XCTFail("edit must preview a diff") }
        XCTAssertTrue(unified.contains("-original"))
        XCTAssertTrue(unified.contains("+edited"))
        // The file changes while the user looks at the approval sheet.
        try "someone else wrote this".write(to: file, atomically: true, encoding: .utf8)
        let result = try await tool.execute(plan, context: context) { _ in }
        XCTAssertTrue(result.isError)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "someone else wrote this")
    }

    func testListDirAndSearch() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pkg/sub"), withIntermediateDirectories: true)
        try "let value = 42\n".write(to: root.appendingPathComponent("pkg/a.swift"), atomically: true, encoding: .utf8)
        try "VALUE in caps\nnothing\n".write(to: root.appendingPathComponent("pkg/sub/b.txt"), atomically: true, encoding: .utf8)
        try "hidden value".write(to: root.appendingPathComponent(".secret"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        try "value".write(to: root.appendingPathComponent("node_modules/x.js"), atomically: true, encoding: .utf8)

        let listing = try await run(ListDirTool(), ["recursive": true])
        XCTAssertTrue(listing.content.contains("pkg/"))
        XCTAssertTrue(listing.content.contains("a.swift"))
        XCTAssertTrue(listing.content.contains("b.txt"))
        XCTAssertFalse(listing.content.contains(".secret"))

        let caseSensitive = try await run(SearchFilesTool(), ["pattern": "value"])
        XCTAssertTrue(caseSensitive.content.contains("pkg/a.swift:1:"))
        XCTAssertFalse(caseSensitive.content.contains("b.txt"))
        XCTAssertFalse(caseSensitive.content.contains("node_modules"), "dependency folders are skipped")
        XCTAssertFalse(caseSensitive.content.contains(".secret"))

        let insensitive = try await run(SearchFilesTool(), ["pattern": "value", "case_insensitive": true, "glob": "*.txt"])
        XCTAssertTrue(insensitive.content.contains("pkg/sub/b.txt:1:"))
        XCTAssertFalse(insensitive.content.contains("a.swift"))

        do {
            _ = try await SearchFilesTool().plan(arguments: ["pattern": "("], context: context)
            XCTFail("invalid regex must be rejected")
        } catch {}
    }

    func testWritePlanDescribesNewVersusOverwrite() async throws {
        let tool = WriteFileTool()
        let newPlan = try await tool.plan(arguments: ["path": "n.txt", "content": "x"], context: context)
        guard case .fileWrite(_, _, let isNew) = newPlan.preview else { return XCTFail("expected file preview") }
        XCTAssertTrue(isNew)
        XCTAssertTrue(newPlan.summary.hasPrefix("Create"))

        // Overwriting a text file shows a diff of the change.
        try "old".write(to: root.appendingPathComponent("n.txt"), atomically: true, encoding: .utf8)
        let overwritePlan = try await tool.plan(arguments: ["path": "n.txt", "content": "x"], context: context)
        guard case .diff(_, let unified) = overwritePlan.preview else { return XCTFail("expected a diff preview") }
        XCTAssertTrue(unified.contains("-old"))
        XCTAssertTrue(unified.contains("+x"))
        XCTAssertTrue(overwritePlan.summary.hasPrefix("Overwrite"))
        guard case .write(_, let existingSize) = overwritePlan.actions.first else { return XCTFail("expected a write action") }
        XCTAssertEqual(existingSize, 3)

        // A file that can't be shown as text gets the content preview, marked as an overwrite.
        try Data([0xFF, 0xFE, 0x00, 0x81]).write(to: root.appendingPathComponent("b.bin"))
        let binaryPlan = try await tool.plan(arguments: ["path": "b.bin", "content": "x"], context: context)
        guard case .fileWrite(_, _, let isNewAgain) = binaryPlan.preview else { return XCTFail("expected file preview") }
        XCTAssertFalse(isNewAgain)
    }

    func testGlob() {
        XCTAssertTrue(Glob("*.swift").matches("Main.swift"))
        XCTAssertFalse(Glob("*.swift").matches("Main.swiftx"))
        XCTAssertTrue(Glob("*.{md,txt}").matches("README.md"))
        XCTAssertTrue(Glob("file?.txt").matches("file1.txt"))
        XCTAssertFalse(Glob("file?.txt").matches("file10.txt"))
    }
}

final class ShellToolTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func shell(_ command: String, timeout: TimeInterval = 10, cap: Int = 48_000, extra: [String: String] = [:]) async throws
        -> ProcessOutcome
    {
        try await ProcessRunner.run(
            command: command, workingDirectory: root,
            environment: ProcessRunner.scrubbedEnvironment(home: root, extra: extra),
            timeout: timeout, outputCapBytes: cap, onOutput: { _ in })
    }

    func testEchoAndExitCode() async throws {
        let ok = try await shell("echo hello; echo oops 1>&2")
        XCTAssertEqual(ok.exitCode, 0)
        XCTAssertTrue(ok.output.contains("hello"))
        XCTAssertTrue(ok.output.contains("oops"), "stderr is captured too")

        let failed = try await shell("exit 3")
        XCTAssertEqual(failed.exitCode, 3)
        XCTAssertFalse(failed.timedOut)
    }

    func testRunsInWorkingDirectory() async throws {
        let outcome = try await shell("pwd")
        let printed = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(PathPolicy.canonicalize(printed).path, PathPolicy.canonicalize(root.path).path)
    }

    func testTimeoutKillsProcessGroup() async throws {
        let start = Date()
        let outcome = try await shell("sleep 30 & sleep 30; echo never", timeout: 1)
        XCTAssertTrue(outcome.timedOut)
        XCTAssertFalse(outcome.output.contains("never"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testOutputIsCapped() async throws {
        let outcome = try await shell("i=0; while [ $i -lt 20000 ]; do echo line-$i; i=$((i+1)); done", cap: 8_000)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertGreaterThan(outcome.truncatedBytes, 0)
        XCTAssertLessThan(outcome.output.utf8.count, 9_000)
        XCTAssertTrue(outcome.output.contains("line-0"), "head is kept")
        XCTAssertTrue(outcome.output.contains("line-19999"), "tail is kept")
    }

    func testEnvironmentIsScrubbed() async throws {
        setenv("LOCALAGENT_TEST_SECRET", "super-secret-value", 1)
        defer { unsetenv("LOCALAGENT_TEST_SECRET") }
        let outcome = try await shell("env", extra: ["EXPLICIT_VAR": "visible"])
        XCTAssertFalse(outcome.output.contains("super-secret-value"))
        XCTAssertTrue(outcome.output.contains("EXPLICIT_VAR=visible"))
        XCTAssertTrue(outcome.output.contains("HOME=\(root.path)"))
    }

    func testCancellation() async throws {
        let directory: URL = root
        let task = Task {
            try await ProcessRunner.run(
                command: "sleep 30", workingDirectory: directory,
                environment: ProcessRunner.scrubbedEnvironment(home: directory, extra: [:]),
                timeout: 60, outputCapBytes: 4_000, onOutput: { _ in })
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let start = Date()
        task.cancel()
        let outcome = try await task.value
        XCTAssertTrue(outcome.cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
    }

    func testRunShellToolResultIsUntrustedAndReportsStatus() async throws {
        let context = ToolContext(conversationID: "t", workspace: root, homeDirectory: root)
        let tool = RunShellTool()
        let plan = try await tool.plan(arguments: ["command": "echo from-tool", "timeout_seconds": 5], context: context)
        guard case .command(let command, _) = plan.preview else { return XCTFail("shell must preview the command") }
        XCTAssertEqual(command, "echo from-tool")
        let result = try await tool.execute(plan, context: context) { _ in }
        XCTAssertTrue(result.content.hasPrefix("Exit code 0."))
        XCTAssertTrue(result.content.contains("from-tool"))
        XCTAssertTrue(result.isUntrusted)
        XCTAssertFalse(result.isError)
    }
}
