import Foundation

// MARK: - run_shell

/// Runs a command with `/bin/zsh -c` in the workspace, with a scrubbed environment, a timeout,
/// an output cap and streamed output. The command text is analysed by `ShellAnalyzer` in the
/// permission check; this tool itself never decides whether a command is safe.
public struct RunShellTool: AgentTool {
    public init() {}

    public let definition = ToolDefinition(
        name: "run_shell",
        description: """
            Run a shell command (zsh) and return its combined stdout and stderr. The working directory \
            defaults to the workspace. Commands run non-interactively with no stdin; use flags such as \
            `-y` where needed. Long output is truncated in the middle.
            """,
        parameters: Schema.object(
            [
                "command": Schema.string("The command line to run."),
                "working_directory": Schema.string("Directory to run in, relative to the workspace. Default: workspace root."),
                "timeout_seconds": Schema.integer("Timeout in seconds (default 120, max 600).", minimum: 1, maximum: 3600),
            ],
            required: ["command"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let command = arguments.string("command")?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            throw ToolError.invalidArguments("`command` must not be empty")
        }
        let directory = context.resolve(arguments.string("working_directory") ?? ".")
        guard isDirectory(directory) else {
            throw ToolError.notFound("working directory \(context.display(directory)) does not exist")
        }
        let requested = Double(arguments.int("timeout_seconds") ?? Int(context.settings.shellTimeoutSeconds))
        let timeout = min(max(requested, 1), context.settings.shellMaxTimeoutSeconds)
        let shortCommand = command.count > 80 ? String(command.prefix(77)) + "…" : command
        return ToolPlan(
            toolName: definition.name, arguments: arguments,
            actions: [.shell(command: command, workingDirectory: directory.path)],
            summary: "Run `\(shortCommand)`",
            preview: .command(command: command, workingDirectory: directory.path),
            resolved: [
                "command": .string(command), "cwd": .string(directory.path), "timeout": .double(timeout),
            ])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let command = plan.resolved["command"]?.stringValue, let cwd = plan.resolved["cwd"]?.stringValue else {
            throw ToolError.failed("missing resolved command")
        }
        let timeout = plan.resolved["timeout"]?.doubleValue ?? context.settings.shellTimeoutSeconds
        let environment = ProcessRunner.scrubbedEnvironment(
            home: context.homeDirectory, extra: context.settings.shellExtraEnvironment)
        let outcome = try await ProcessRunner.run(
            command: command, workingDirectory: URL(fileURLWithPath: cwd), environment: environment,
            timeout: timeout, outputCapBytes: context.settings.shellOutputCapBytes, onOutput: output)
        try Task.checkCancellation()
        return Self.format(outcome, timeout: timeout)
    }

    static func format(_ outcome: ProcessOutcome, timeout: Double) -> ToolResult {
        var status: String
        if outcome.timedOut {
            status = "Timed out after \(Int(timeout)) s; the process group was killed."
        } else if outcome.cancelled {
            status = "Cancelled by the user."
        } else if let code = outcome.exitCode {
            status = "Exit code \(code)."
        } else if let signal = outcome.signal {
            status = "Terminated by signal \(signal)."
        } else {
            status = "Finished."
        }
        status += String(format: " (%.1f s)", outcome.duration)
        let body = outcome.output.isEmpty ? "(no output)" : outcome.output
        let failed = outcome.timedOut || outcome.cancelled || (outcome.exitCode ?? 1) != 0
        return ToolResult(content: "\(status)\n\(body)", isError: failed, isUntrusted: true, source: "shell output")
    }
}
