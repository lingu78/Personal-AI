import Foundation
import LocalAgentCore
import LocalAgentMLX

// localagent-eval: the M4 evaluation harness. See `EvalOptions.usage` and docs/EVALUATION.md.

func report(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Prints download progress in 5 % steps.
final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1  // guarded by lock

    func update(_ percent: Int) {
        let shouldPrint: Bool = lock.withLock {
            guard percent != last, percent % 5 == 0 else { return false }
            last = percent
            return true
        }
        if shouldPrint { report("  \(percent)%") }
    }
}

func runEvaluation(_ options: EvalOptions) async -> Int32 {
    let stamp: String = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }()
    let output =
        options.outputDirectory
        ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("eval-results/\(stamp)")
    do {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    } catch {
        report("Cannot create \(output.path): \(error.localizedDescription)")
        return 1
    }

    // Model.
    var engine: (any InferenceEngine)?
    var modelName = "mock (reference solutions)"
    var contextLength = options.contextLength ?? 32_768
    var loadSeconds: Double?
    if let model = options.model {
        let downloader = ModelDownloader(modelsDirectory: options.modelsDirectory ?? ModelDownloader.defaultModelsDirectory)
        var directory = URL(fileURLWithPath: EvalOptions.expandTilde(model))
        var isDirectory: ObjCBool = false
        if !(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
            if downloader.isDownloaded(model) {
                directory = downloader.directory(for: model)
            } else if options.download {
                report("Downloading \(model)…")
                do {
                    let printer = ProgressPrinter()
                    directory = try await downloader.download(repo: model) { progress in
                        printer.update(Int(progress.fraction * 100))
                    }
                } catch {
                    report("Download failed: \(error.localizedDescription)")
                    return 1
                }
            } else {
                report("\(model) is not downloaded. Download it in LocalAgent, pass a model folder, or add --download.")
                return 1
            }
        }
        let mlx = MLXEngine(cacheLimitMB: 1024)
        report("Loading \(model)…")
        let started = Date()
        do {
            try await mlx.load(modelDirectory: directory, id: model, displayName: model) { _ in }
        } catch {
            report("Could not load the model: \(error.localizedDescription)")
            return 1
        }
        loadSeconds = Date().timeIntervalSince(started)
        let modelContext = await mlx.loadedModel?.contextLength ?? 32_768
        contextLength = options.contextLength ?? min(modelContext, 32_768)
        engine = mlx
        modelName = model
    }

    let hardware = HardwareInfo.current()
    let scratchHome = output.appendingPathComponent(".python-check")
    try? FileManager.default.createDirectory(at: scratchHome, withIntermediateDirectories: true)
    let python = await Shell.pythonAvailable(home: scratchHome)
    try? FileManager.default.removeItem(at: scratchHome)
    if !python { report("python3 is not available: tasks 2 and 6 will be skipped.") }

    let runner = EvalRunner(options: options, engine: engine, runDirectory: output, contextLength: contextLength, pythonAvailable: python)
    let selected = EvalTasks.all().filter { options.taskNumbers?.contains($0.number) ?? true }
    var results: [TaskResult] = []
    for task in selected {
        report("[\(task.number)/10] \(task.title)…")
        let result = await runner.run(task)
        results.append(result)
        let summary =
            result.status == .skipped
            ? "skipped: \(result.notes.first ?? "")"
            : "\(result.status.rawValue) — \(result.toolCalls) tool calls, \(Int(result.wallSeconds)) s"
                + (result.tokensPerSecond.map { String(format: ", %.1f tok/s", $0) } ?? "")
        report("      \(summary)")
    }

    let evaluation = EvalReport(
        meta: .init(
            date: Date(), model: modelName, mock: options.mock, chip: hardware.chip, memoryGB: hardware.memoryGB,
            contextLength: contextLength, maxTokens: options.maxTokens, maxIterations: options.maxIterations,
            thinking: options.thinking, temperature: options.temperature, allowNetwork: options.allowNetwork,
            loadSeconds: loadSeconds, processPeakResidentBytes: processPeakResidentBytes()),
        tasks: results)
    do {
        try evaluation.write(to: output)
    } catch {
        report("Could not write the report: \(error.localizedDescription)")
        return 1
    }
    report("")
    report("Passed \(evaluation.passed) of \(evaluation.ran) tasks run. Report: \(output.appendingPathComponent("report.md").path)")
    return 0
}

let parsed: EvalOptions
do {
    parsed = try EvalOptions.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    report("error: \(error.localizedDescription)\n")
    report(EvalOptions.usage)
    exit(2)
}
if parsed.showHelp {
    print(EvalOptions.usage)
    exit(0)
}
exit(await runEvaluation(parsed))
