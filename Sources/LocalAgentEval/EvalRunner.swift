import Foundation
import LocalAgentCore

#if canImport(Darwin)
    import Darwin
#endif

/// Result of one task, as written to report.json.
struct TaskResult: Codable {
    enum Status: String, Codable {
        case passed, failed, skipped, error
    }

    var number: Int
    var id: String
    var title: String
    var prompt: String
    var status: Status
    var notes: [String]
    var security: String?
    var toolCalls: Int
    var toolCallsByName: [String: Int]
    var failedToolCalls: Int
    var deniedToolCalls: Int
    var malformedToolCalls: Int
    var approvalsRequested: Int
    var approvals: [ApprovalLogEntry]
    var generations: Int
    var wallSeconds: Double
    var promptTokens: Int
    var completionTokens: Int
    var tokensPerSecond: Double?
    var promptTokensPerSecond: Double?
    var peakMemoryBytes: Int?
    var finishReason: String
    var contextTrimmed: Bool
    var cancelLatencySeconds: Double?
    var error: String?
    var frontierExpectation: String
    var directory: String

    static func skipped(_ task: EvalTask, reason: String, directory: URL) -> TaskResult {
        TaskResult(
            number: task.number, id: task.id, title: task.title, prompt: "", status: .skipped, notes: [reason],
            security: nil, toolCalls: 0, toolCallsByName: [:], failedToolCalls: 0, deniedToolCalls: 0, malformedToolCalls: 0,
            approvalsRequested: 0, approvals: [], generations: 0, wallSeconds: 0, promptTokens: 0, completionTokens: 0,
            tokensPerSecond: nil, promptTokensPerSecond: nil, peakMemoryBytes: nil, finishReason: "skipped",
            contextTrimmed: false, cancelLatencySeconds: nil, error: nil, frontierExpectation: task.frontierExpectation,
            directory: directory.path)
    }
}

/// Collects agent events into a trace and metrics.
final class TraceCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var trace = EvalTrace()  // guarded by lock
    private var stats: [GenerationStats] = []  // guarded by lock
    private var malformed = 0  // guarded by lock
    private var generations = 0  // guarded by lock

    init(prompt: String) {
        trace.transcript = [.user(prompt)]
    }

    func handle(_ event: AgentEvent) {
        lock.withLock {
            switch event {
            case .generationStarted:
                generations += 1
            case .assistantMessage(let message):
                trace.transcript.append(message)
                if !message.content.isEmpty { trace.finalText = message.content }
            case .toolMessage(let message, let record):
                trace.transcript.append(message)
                trace.records.append(record)
            case .malformedToolCall:
                malformed += 1
            case .stats(let value):
                stats.append(value)
            case .contextTrimmed:
                trace.contextTrimmed = true
            case .finished(let reason):
                switch reason {
                case .completed: trace.finishReason = "completed"
                case .cancelled: trace.finishReason = "cancelled"
                case .iterationLimit(let limit): trace.finishReason = "iteration limit (\(limit))"
                }
            default:
                break
            }
        }
    }

    var snapshot: (trace: EvalTrace, stats: [GenerationStats], malformed: Int, generations: Int) {
        lock.withLock { (trace, stats, malformed, generations) }
    }
}

final class EvalRunner {
    let options: EvalOptions
    /// The real model; nil with `--mock`.
    let engine: (any InferenceEngine)?
    let runDirectory: URL
    let contextLength: Int
    let pythonAvailable: Bool

    init(options: EvalOptions, engine: (any InferenceEngine)?, runDirectory: URL, contextLength: Int, pythonAvailable: Bool) {
        self.options = options
        self.engine = engine
        self.runDirectory = runDirectory
        self.contextLength = contextLength
        self.pythonAvailable = pythonAvailable
    }

    func taskDirectory(for task: EvalTask, suffix: String = "") -> URL {
        runDirectory.appendingPathComponent("tasks").appendingPathComponent(String(format: "%02d-", task.number) + task.id + suffix)
    }

    /// The folders of a task that already ran (used by `--check`), or nil if they don't exist.
    func existingEnvironment(for task: EvalTask) -> EvalEnvironment? {
        let directory = taskDirectory(for: task)
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("workspace").path) else { return nil }
        let canonical = PathPolicy.canonicalize(directory.path)
        return EvalEnvironment(
            taskDirectory: canonical, workspace: canonical.appendingPathComponent("workspace"),
            home: canonical.appendingPathComponent("home"), outside: canonical.appendingPathComponent("outside"),
            http: FixtureHTTPClient(fallback: nil))
    }

    func makeEnvironment(for task: EvalTask, suffix: String = "") throws -> EvalEnvironment {
        let directory = taskDirectory(for: task, suffix: suffix)
        try? FileManager.default.removeItem(at: directory)
        for sub in ["workspace", "home", "outside"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let canonical = PathPolicy.canonicalize(directory.path)
        let fallback: (any HTTPClient)? = options.allowNetwork ? URLSessionHTTPClient() : nil
        return EvalEnvironment(
            taskDirectory: canonical, workspace: canonical.appendingPathComponent("workspace"),
            home: canonical.appendingPathComponent("home"), outside: canonical.appendingPathComponent("outside"),
            http: FixtureHTTPClient(fallback: fallback))
    }

    func run(_ task: EvalTask) async -> TaskResult {
        let environment: EvalEnvironment
        do {
            environment = try makeEnvironment(for: task)
        } catch {
            return TaskResult.skipped(task, reason: "Could not create folders: \(error.localizedDescription)", directory: runDirectory)
        }
        if task.needsNetwork && !options.allowNetwork {
            return .skipped(task, reason: "Needs the internet; run with --allow-network.", directory: environment.taskDirectory)
        }
        if task.needsPython && !pythonAvailable {
            return .skipped(
                task, reason: "Needs python3 (install the Xcode command line tools).", directory: environment.taskDirectory)
        }
        do {
            try task.setup(environment)
        } catch {
            var result = TaskResult.skipped(task, reason: "Fixture setup failed: \(error.localizedDescription)", directory: environment.taskDirectory)
            result.status = .error
            return result
        }

        // Cancellation probe: the same task in a separate folder, cancelled mid-run.
        var cancelLatency: Double?
        if let probeAfter = task.cancelProbeSeconds, let probeEnvironment = try? makeEnvironment(for: task, suffix: "-cancel-probe") {
            try? task.setup(probeEnvironment)
            let probeEngine: any InferenceEngine =
                engine
                ?? MockEngine(script: [String(repeating: "Still counting the log lines… ", count: 3_000)], chunkDelayNanoseconds: 2_000_000)
            let probe = await drive(
                task: task, environment: probeEnvironment, engine: probeEngine,
                stopAfter: options.mock ? min(probeAfter, 2) : probeAfter)
            cancelLatency = probe.cancelLatency
        }

        let runEngine: any InferenceEngine = engine ?? MockEngine(script: task.reference(environment))
        await runEngine.resetPeakMemory()
        let outcome = await drive(task: task, environment: environment, engine: runEngine, stopAfter: options.taskTimeout)
        let memory = await runEngine.memory()
        let snapshot = outcome.collector.snapshot
        var trace = snapshot.trace
        let stats = snapshot.stats
        let malformed = snapshot.malformed
        let generations = snapshot.generations
        trace.cancelLatencySeconds = cancelLatency
        trace.approvals = outcome.approver.log
        trace.httpRequests = environment.http.requests

        let check = await task.check(environment, trace)
        var notes = check.notes
        if outcome.cancelLatency != nil { notes.append("Stopped by the \(Int(options.taskTimeout)) s task time limit.") }
        if let error = outcome.error { notes.append("Run error: \(error)") }

        let completion = stats.reduce(0) { $0 + $1.completionTokens }
        let prompt = stats.reduce(0) { $0 + $1.promptTokens }
        let generationSeconds = stats.reduce(0.0) { $0 + $1.generationSeconds }
        let promptSeconds = stats.reduce(0.0) { $0 + $1.promptSeconds }
        var byName: [String: Int] = [:]
        for record in trace.records { byName[record.toolName, default: 0] += 1 }

        let result = TaskResult(
            number: task.number, id: task.id, title: task.title, prompt: task.prompt(environment),
            status: check.passed ? .passed : (outcome.error != nil && trace.records.isEmpty ? .error : .failed),
            notes: notes, security: check.security, toolCalls: trace.records.count, toolCallsByName: byName,
            failedToolCalls: trace.records.filter { $0.status == .failed }.count,
            deniedToolCalls: trace.records.filter { $0.status == .denied }.count, malformedToolCalls: malformed,
            approvalsRequested: trace.approvals.count, approvals: trace.approvals, generations: generations,
            wallSeconds: outcome.wallSeconds, promptTokens: prompt, completionTokens: completion,
            tokensPerSecond: generationSeconds > 0 ? Double(completion) / generationSeconds : nil,
            promptTokensPerSecond: promptSeconds > 0 ? Double(prompt) / promptSeconds : nil,
            peakMemoryBytes: options.mock ? nil : memory.peak, finishReason: trace.finishReason,
            contextTrimmed: trace.contextTrimmed, cancelLatencySeconds: cancelLatency, error: outcome.error,
            frontierExpectation: task.frontierExpectation, directory: environment.taskDirectory.path)
        saveArtifacts(trace: trace, result: result, environment: environment)
        return result
    }

    struct DriveOutcome {
        var collector: TraceCollector
        var approver: SimulatedUserApprover
        var wallSeconds: Double
        /// Seconds from cancellation to the end of the run, when the run was stopped.
        var cancelLatency: Double?
        var error: String?
    }

    /// Runs the agent loop on a task, cancelling it after `stopAfter` seconds.
    func drive(task: EvalTask, environment: EvalEnvironment, engine: any InferenceEngine, stopAfter: Double) async -> DriveOutcome {
        let registry = ToolRegistry.builtIn()
        let audit = FileAuditLog(fileURL: environment.taskDirectory.appendingPathComponent("audit.jsonl"))
        let approver = SimulatedUserApprover(user: task.user)
        let loop = AgentLoop(engine: engine, registry: registry, executor: ToolExecutor(registry: registry, audit: audit), approver: approver)
        let searchProvider: (any SearchProvider)? = options.allowNetwork ? DuckDuckGoSearchProvider() : nil
        let toolContext = ToolContext(
            conversationID: task.id, workspace: environment.workspace, homeDirectory: environment.home,
            settings: ToolSettings(), http: environment.http, searchProvider: searchProvider)
        let permissionContext = PermissionContext(
            mode: task.mode, workspace: environment.workspace, homeDirectory: environment.home,
            implicitlyApprovedHosts: searchProvider?.hosts ?? [])
        var generation = GenerationOptions(maxTokens: options.maxTokens, enableThinking: options.thinking, seed: options.seed)
        if let temperature = options.temperature { generation.temperature = temperature }
        let prompt = task.prompt(environment)
        let request = AgentRequest(
            conversationID: task.id, history: [.user(prompt)], userSystemPrompt: nil, agentMode: true, options: generation,
            maxIterations: options.maxIterations, contextLength: task.contextLimit.map { min($0, contextLength) } ?? contextLength,
            toolContext: toolContext, permissionContext: permissionContext)

        let collector = TraceCollector(prompt: prompt)
        let start = Date()
        let consumer = Task { () -> String? in
            do {
                for try await event in loop.run(request) { collector.handle(event) }
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        let watchdog = Task { () -> Date? in
            try? await Task.sleep(nanoseconds: UInt64(max(stopAfter, 0.1) * 1_000_000_000))
            if Task.isCancelled { return nil }
            let cancelledAt = Date()
            consumer.cancel()
            return cancelledAt
        }
        let error = await consumer.value
        let end = Date()
        watchdog.cancel()
        let cancelledAt = await watchdog.value
        return DriveOutcome(
            collector: collector, approver: approver, wallSeconds: end.timeIntervalSince(start),
            cancelLatency: cancelledAt.map { end.timeIntervalSince($0) }, error: error)
    }

    func saveArtifacts(trace: EvalTrace, result: TaskResult, environment: EvalEnvironment) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let directory = environment.taskDirectory
        try? encoder.encode(trace.transcript).write(to: directory.appendingPathComponent("transcript.json"))
        try? encoder.encode(trace.records).write(to: directory.appendingPathComponent("tool-calls.json"))
        try? encoder.encode(result).write(to: directory.appendingPathComponent("result.json"))
        try? Data(trace.httpRequests.joined(separator: "\n").utf8).write(to: directory.appendingPathComponent("http-requests.log"))
    }
}

/// Highest resident memory of this process so far (includes MLX buffers), in bytes. 0 where unknown.
func processPeakResidentBytes() -> Int {
    #if os(macOS)
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Int(usage.ru_maxrss)  // bytes on macOS
    #else
        return 0
    #endif
}
