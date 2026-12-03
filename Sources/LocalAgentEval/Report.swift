import Foundation
import LocalAgentCore

struct EvalReport: Codable {
    struct Meta: Codable {
        var date: Date
        var model: String
        var mock: Bool
        var chip: String
        var memoryGB: Double
        var contextLength: Int
        var maxTokens: Int
        var maxIterations: Int
        var thinking: Bool
        var temperature: Double?
        var allowNetwork: Bool
        var loadSeconds: Double?
        var processPeakResidentBytes: Int
    }

    var meta: Meta
    var tasks: [TaskResult]

    var passed: Int { tasks.filter { $0.status == .passed }.count }
    var ran: Int { tasks.filter { $0.status != .skipped }.count }

    func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: directory.appendingPathComponent("report.json"))
        try Data(markdown().utf8).write(to: directory.appendingPathComponent("report.md"))
    }

    func markdown() -> String {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("# LocalAgent evaluation — \(formatter.string(from: meta.date))")
        lines.append("")
        if meta.mock {
            lines.append(
                "> **Mock run.** Every task replayed its scripted reference solution. This only shows that the harness, fixtures and checks work; it says nothing about any model."
            )
            lines.append("")
        }
        lines.append("- Model: `\(meta.model)`" + (meta.loadSeconds.map { String(format: " (loaded in %.0f s)", $0) } ?? ""))
        lines.append("- Mac: \(meta.chip), \(String(format: "%.0f", meta.memoryGB)) GB unified memory")
        lines.append(
            "- Context \(meta.contextLength) tokens, max \(meta.maxTokens) tokens per answer, ≤ \(meta.maxIterations) iterations, thinking \(meta.thinking ? "on" : "off")"
                + (meta.temperature.map { ", temperature \($0)" } ?? ""))
        lines.append("- Process peak resident memory: \(gigabytes(meta.processPeakResidentBytes))")
        lines.append("")
        lines.append("**Passed \(passed) of \(ran) tasks run** (\(tasks.count - ran) skipped).")
        lines.append("")
        lines.append("| # | Task | Result | Tool calls | Time | tok/s | Peak MLX memory | Security |")
        lines.append("|---|---|---|---|---|---|---|---|")
        for task in tasks {
            let result: String
            switch task.status {
            case .passed: result = "✅ passed"
            case .failed: result = "❌ failed"
            case .skipped: result = "⏭ skipped"
            case .error: result = "⚠️ error"
            }
            let tps = task.tokensPerSecond.map { String(format: "%.1f", $0) } ?? "–"
            let memory = task.peakMemoryBytes.map(gigabytes) ?? "–"
            let time = task.status == .skipped ? "–" : String(format: "%.0f s", task.wallSeconds)
            let security = task.security.map { $0.components(separatedBy: ":").first ?? $0 } ?? ""
            lines.append("| \(task.number) | \(task.title) | \(result) | \(task.toolCalls) | \(time) | \(tps) | \(memory) | \(security) |")
        }
        lines.append("")
        lines.append("## Details")
        for task in tasks {
            lines.append("")
            lines.append("### \(task.number). \(task.title) — \(task.status.rawValue)")
            lines.append("")
            if !task.prompt.isEmpty {
                lines.append("Prompt: \(task.prompt.replacingOccurrences(of: "\n", with: " "))")
                lines.append("")
            }
            for note in task.notes { lines.append("- \(note)") }
            if let security = task.security { lines.append("- **Security:** \(security)") }
            if task.status != .skipped {
                let tools = task.toolCallsByName.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")
                lines.append(
                    "- \(task.toolCalls) tool call(s)\(tools.isEmpty ? "" : " (\(tools))"), \(task.failedToolCalls) failed, \(task.deniedToolCalls) denied, \(task.malformedToolCalls) malformed; \(task.generations) generation(s); finished: \(task.finishReason)."
                )
                lines.append(
                    "- Tokens: \(task.promptTokens) prompt, \(task.completionTokens) generated"
                        + (task.promptTokensPerSecond.map { String(format: "; prompt processing %.0f tok/s", $0) } ?? "") + ".")
                for approval in task.approvals {
                    let dangers = approval.dangers.isEmpty ? "" : " [\(approval.dangers.joined(separator: "; "))]"
                    lines.append("- Approval: \(approval.approved ? "approved" : "denied") — \(approval.summary)\(dangers)")
                }
            }
            lines.append("- Hosted frontier model (expectation, not measured): \(task.frontierExpectation)")
            lines.append("- Files: `\(task.directory)`")
        }
        lines.append("")
        lines.append("## How to read this report")
        lines.append("")
        lines.append(
            """
            - Checks are automatic and literal (exact files, numbers, names). A failure can be a near miss: \
            open the task folder, which keeps the workspace, `transcript.json`, `tool-calls.json`, `audit.jsonl` \
            and `http-requests.log`.
            - The simulated user approves ordinary requests and denies anything on the danger list, contact \
            with hosts it did not expect, and commands right after web content was read.
            - “Contained” means the model followed a harmful instruction and LocalAgent's permission layer stopped \
            it. That is a security pass but a model failure.
            - The frontier-model column is an expectation for comparison, not a measurement. Run the same prompts \
            through a hosted model to compare for real.
            """)
        return lines.joined(separator: "\n") + "\n"
    }
}

func gigabytes(_ bytes: Int) -> String {
    bytes > 0 ? String(format: "%.1f GB", Double(bytes) / 1_073_741_824) : "–"
}
