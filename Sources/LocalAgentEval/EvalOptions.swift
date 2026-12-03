import Foundation

struct EvalOptions {
    var model: String?
    var mock = false
    var setupOnly = false
    var checkDirectory: URL?
    var download = false
    var taskNumbers: [Int]?
    var outputDirectory: URL?
    var modelsDirectory: URL?
    var contextLength: Int?
    var maxTokens = 4_096
    var maxIterations = 25
    var taskTimeout: Double = 900
    var allowNetwork = false
    var thinking = true
    var temperature: Double?
    var seed: UInt64?
    var showHelp = false

    static let usage = """
        localagent-eval: runs LocalAgent's agent loop on 10 tasks and writes a report.

        Usage:
          localagent-eval --model <hugging-face-repo or folder> [options]
          localagent-eval --mock [options]

        Model:
          --model <id|path>      MLX model: a repository downloaded by the app (e.g. mlx-community/…)
                                 or a folder with config.json and *.safetensors.
          --download             Download the model first if it is missing.
          --models-dir <path>    Where downloaded models live (default: the app's models folder).
          --mock                 No model: replay each task's reference solution. Validates the
                                 harness and fixtures only; says nothing about model quality.
          --setup-only           No model: only create each task's fixtures and write prompts.md,
                                 so the same tasks can be given to another agent for comparison.
          --check <dir>          Grade a --setup-only folder after another agent worked in it
                                 (file-based checks only; tasks 3 and 9 need the harness).

        Run:
          --tasks <list>         Task numbers, e.g. 1,2,9 (default: all 10).
          --output <dir>         Output folder (default: ./eval-results/<timestamp>).
          --context <tokens>     Context length (default: the model's, capped at 32768).
          --max-tokens <n>       Maximum tokens per answer (default 4096).
          --max-iterations <n>   Agent loop limit per task (default 25).
          --task-timeout <s>     Stop a task after this many seconds (default 900).
          --allow-network        Allow real web access (task 3). Other tasks never need it.
          --no-thinking          Ask the model not to reason before answering.
          --temperature <t>      Sampling temperature (default 0.6).
          --seed <n>             Random seed.
          -h, --help             Show this help.
        """

    struct ParseError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func parse(_ arguments: [String]) throws -> EvalOptions {
        var options = EvalOptions()
        var index = 0
        func value(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ParseError(message: "\(flag) needs a value") }
            return arguments[index]
        }
        func number<T: LosslessStringConvertible>(_ flag: String, as type: T.Type) throws -> T {
            let text = try value(flag)
            guard let parsed = T(text) else { throw ParseError(message: "\(flag): “\(text)” is not a number") }
            return parsed
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--model": options.model = try value(flag)
            case "--mock": options.mock = true
            case "--setup-only": options.setupOnly = true
            case "--check": options.checkDirectory = URL(fileURLWithPath: expandTilde(try value(flag)))
            case "--download": options.download = true
            case "--models-dir": options.modelsDirectory = URL(fileURLWithPath: expandTilde(try value(flag)))
            case "--tasks":
                let list = try value(flag).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let numbers = list.compactMap(Int.init)
                guard numbers.count == list.count, numbers.allSatisfy({ (1...10).contains($0) }) else {
                    throw ParseError(message: "--tasks takes numbers from 1 to 10, e.g. 1,2,9")
                }
                options.taskNumbers = numbers
            case "--output": options.outputDirectory = URL(fileURLWithPath: expandTilde(try value(flag)))
            case "--context": options.contextLength = try number(flag, as: Int.self)
            case "--max-tokens": options.maxTokens = try number(flag, as: Int.self)
            case "--max-iterations": options.maxIterations = try number(flag, as: Int.self)
            case "--task-timeout": options.taskTimeout = try number(flag, as: Double.self)
            case "--allow-network": options.allowNetwork = true
            case "--no-thinking": options.thinking = false
            case "--temperature": options.temperature = try number(flag, as: Double.self)
            case "--seed": options.seed = try number(flag, as: UInt64.self)
            case "-h", "--help": options.showHelp = true
            default: throw ParseError(message: "unknown option \(flag)")
            }
            index += 1
        }
        if !options.showHelp {
            let modes = [options.model != nil, options.mock, options.setupOnly, options.checkDirectory != nil].filter { $0 }.count
            if modes != 1 { throw ParseError(message: "pass exactly one of --model <id>, --mock, --setup-only or --check <dir>") }
        }
        return options
    }

    static func expandTilde(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}
