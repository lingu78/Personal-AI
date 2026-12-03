import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Result of running a child process.
public struct ProcessOutcome: Sendable, Hashable {
    public var exitCode: Int32?
    public var signal: Int32?
    public var output: String
    public var timedOut: Bool
    public var cancelled: Bool
    public var truncatedBytes: Int
    public var duration: TimeInterval
}

/// Runs a command in its own process group with a scrubbed environment, a timeout, an output cap
/// and streamed output. Cancellation or timeout kills the whole process group (SIGTERM, then SIGKILL).
public enum ProcessRunner {
    /// Environment for agent shell commands. Nothing is inherited from the app's environment
    /// (so API keys or tokens in the app's environment never leak), except the user's identity.
    public static func scrubbedEnvironment(home: URL, extra: [String: String]) -> [String: String] {
        let info = ProcessInfo.processInfo.environment
        var env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": home.path,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "TERM": "dumb",
            "NO_COLOR": "1",
            "PAGER": "cat",
            "GIT_PAGER": "cat",
            "GIT_TERMINAL_PROMPT": "0",
            "SHELL": "/bin/zsh",
            "TMPDIR": NSTemporaryDirectory(),
        ]
        if let user = info["USER"] { env["USER"] = user; env["LOGNAME"] = user }
        for (key, value) in extra { env[key] = value }
        return env
    }

    public static func defaultShell() -> String {
        FileManager.default.isExecutableFile(atPath: "/bin/zsh") ? "/bin/zsh" : "/bin/sh"
    }

    public static func run(
        command: String,
        workingDirectory: URL,
        environment: [String: String],
        timeout: TimeInterval,
        outputCapBytes: Int,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> ProcessOutcome {
        let shell = defaultShell()
        let start = Date()
        let process = try SpawnedProcess(
            executable: shell, arguments: [shell, "-c", command], environment: environment,
            workingDirectory: workingDirectory.path)
        let collector = OutputCollector(capBytes: outputCapBytes, onOutput: onOutput)

        // Read output on a dedicated thread (blocking I/O stays off the cooperative pool).
        // After the shell exits, keep draining for at most 2 s: a daemonized grandchild that
        // still holds the pipe open must not hang the tool.
        let exited = Flag()
        let readDone = Task {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    var buffer = [UInt8](repeating: 0, count: 65_536)
                    var graceDeadline: Date?
                    while true {
                        var descriptor = pollfd(fd: process.outputFD, events: Int16(POLLIN), revents: 0)
                        let ready = poll(&descriptor, 1, 200)
                        if ready > 0 {
                            let count = buffer.withUnsafeMutableBytes { read(process.outputFD, $0.baseAddress, 65_536) }
                            if count > 0 {
                                collector.append(Array(buffer[0..<count]))
                                continue
                            }
                            if count < 0 && errno == EINTR { continue }
                            break  // EOF or error
                        } else if ready < 0 && errno != EINTR {
                            break
                        }
                        if exited.isSet {
                            let deadline = graceDeadline ?? Date().addingTimeInterval(2)
                            graceDeadline = deadline
                            if Date() > deadline { break }
                        }
                    }
                    continuation.resume()
                }
            }
        }

        let timeoutTask = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 1) * 1_000_000_000))
            if !Task.isCancelled {
                collector.markTimedOut()
                process.terminateGroup()
            }
        }

        let status: Int32 = await withTaskCancellationHandler {
            await process.waitForExit()
        } onCancel: {
            collector.markCancelled()
            process.terminateGroup()
        }
        timeoutTask.cancel()
        exited.set()
        _ = await readDone.value
        process.closeOutput()

        let exitedNormally = status & 0x7f == 0
        return ProcessOutcome(
            exitCode: exitedNormally ? (status >> 8) & 0xff : nil,
            signal: exitedNormally ? nil : status & 0x7f,
            output: collector.text,
            timedOut: collector.timedOut,
            cancelled: collector.cancelled,
            truncatedBytes: collector.droppedBytes,
            duration: Date().timeIntervalSince(start))
    }
}

/// A child process started with posix_spawn in a new process group, stdout+stderr on one pipe.
final class SpawnedProcess: @unchecked Sendable {
    let pid: pid_t
    let outputFD: Int32
    private let lock = NSLock()
    private var outputClosed = false  // guarded by lock

    init(executable: String, arguments: [String], environment: [String: String], workingDirectory: String) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ToolError.failed("pipe() failed: \(errno)") }
        let readFD = fds[0]
        let writeFD = fds[1]

        #if canImport(Darwin)
            var actions: posix_spawn_file_actions_t? = nil
            var attributes: posix_spawnattr_t? = nil
        #else
            var actions = posix_spawn_file_actions_t()
            var attributes = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)
        // New process group, so timeouts and cancellation can kill every child.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var childPID: pid_t = 0
        let result = posix_spawn(&childPID, executable, &actions, &attributes, argv, envp)
        close(writeFD)
        guard result == 0 else {
            close(readFD)
            throw ToolError.failed("could not start \(executable): error \(result)")
        }
        pid = childPID
        outputFD = readFD
    }

    /// Waits for the process on a background thread and returns the raw wait status.
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let pid = self.pid
            DispatchQueue.global(qos: .userInitiated).async {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                continuation.resume(returning: status)
            }
        }
    }

    func terminateGroup() {
        kill(-pid, SIGTERM)
        let pid = self.pid
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            kill(-pid, SIGKILL)
        }
    }

    func closeOutput() {
        lock.lock()
        defer { lock.unlock() }
        if !outputClosed {
            close(outputFD)
            outputClosed = true
        }
    }
}

/// Collects output with a head+tail cap and forwards decoded chunks to the UI.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let capBytes: Int
    private let onOutput: @Sendable (String) -> Void
    // All fields below are guarded by `lock`.
    private var head: [UInt8] = []
    private var tail: [UInt8] = []
    private var dropped = 0
    private var pendingUTF8: [UInt8] = []
    private var _timedOut = false
    private var _cancelled = false

    init(capBytes: Int, onOutput: @escaping @Sendable (String) -> Void) {
        self.capBytes = max(capBytes, 1024)
        self.onOutput = onOutput
    }

    func append(_ bytes: [UInt8]) {
        lock.lock()
        let headCap = capBytes * 2 / 3
        let tailCap = capBytes - headCap
        var remaining = bytes[...]
        if head.count < headCap {
            let take = min(headCap - head.count, remaining.count)
            head += remaining.prefix(take)
            remaining = remaining.dropFirst(take)
        }
        if !remaining.isEmpty {
            tail += remaining
            if tail.count > tailCap {
                dropped += tail.count - tailCap
                tail.removeFirst(tail.count - tailCap)
            }
        }
        // Decode complete UTF-8 sequences for streaming display.
        pendingUTF8 += bytes
        let cut = Self.completeUTF8Prefix(pendingUTF8)
        let chunk = String(decoding: pendingUTF8[..<cut], as: UTF8.self)
        pendingUTF8.removeFirst(cut)
        lock.unlock()
        if !chunk.isEmpty { onOutput(chunk) }
    }

    /// Length of the longest prefix that does not end in the middle of a UTF-8 sequence.
    static func completeUTF8Prefix(_ bytes: [UInt8]) -> Int {
        var index = bytes.count
        var back = 0
        while index > 0 && back < 4 {
            let byte = bytes[index - 1]
            if byte & 0b1100_0000 == 0b1000_0000 {  // continuation byte
                index -= 1
                back += 1
                continue
            }
            let needed: Int
            if byte & 0b1000_0000 == 0 { needed = 1 } else if byte & 0b1110_0000 == 0b1100_0000 { needed = 2 } else if byte & 0b1111_0000 == 0b1110_0000 { needed = 3 } else { needed = 4 }
            return back + 1 >= needed ? bytes.count : index - 1
        }
        return bytes.count
    }

    func markTimedOut() { lock.lock(); _timedOut = true; lock.unlock() }
    func markCancelled() { lock.lock(); _cancelled = true; lock.unlock() }

    var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return _timedOut }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    var droppedBytes: Int { lock.lock(); defer { lock.unlock() }; return dropped }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        if dropped == 0 { return String(decoding: head + tail, as: UTF8.self) }
        return String(decoding: head, as: UTF8.self) + "\n\n[… \(dropped) bytes of output omitted …]\n\n"
            + String(decoding: tail, as: UTF8.self)
    }
}

/// A thread-safe boolean flag.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false  // guarded by lock

    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
