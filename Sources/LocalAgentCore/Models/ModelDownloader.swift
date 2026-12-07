import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A file in a Hugging Face model repository.
public struct RemoteFile: Sendable, Hashable, Codable {
    public var path: String
    public var size: Int64
    /// SHA-256 of the content for LFS files (weights), nil for small git files.
    public var sha256: String?
}

public struct DownloadProgress: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable {
        case listing, downloading, verifying, finished
    }

    public var phase: Phase
    public var totalBytes: Int64
    public var downloadedBytes: Int64
    public var currentFile: String
    public var bytesPerSecond: Double

    public var fraction: Double {
        totalBytes > 0 ? min(Double(downloadedBytes) / Double(totalBytes), 1) : 0
    }

    public var secondsRemaining: Double? {
        guard bytesPerSecond > 1, totalBytes > downloadedBytes else { return nil }
        return Double(totalBytes - downloadedBytes) / bytesPerSecond
    }
}

public enum DownloadError: Error, LocalizedError, Sendable, Equatable {
    case repositoryNotFound(String)
    case accessDenied(String)
    case http(Int, String)
    case notEnoughDiskSpace(needed: Int64, available: Int64)
    case checksumMismatch(String)
    case sizeMismatch(String)
    case noWeights(String)
    case unsupportedArchitecture(repo: String, modelType: String)
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .repositoryNotFound(let repo): return "The model \(repo) was not found on Hugging Face."
        case .accessDenied(let repo):
            return "Access to \(repo) was denied. The model may be gated: accept its license on huggingface.co and add a token in Settings."
        case .http(let code, let file): return "Download failed with HTTP \(code) (\(file))."
        case .notEnoughDiskSpace(let needed, let available):
            return "Not enough disk space: \(formatBytes(Int(needed))) needed, \(formatBytes(Int(available))) available."
        case .checksumMismatch(let file): return "Checksum mismatch for \(file). The partial file was deleted; try again."
        case .sizeMismatch(let file): return "Unexpected size for \(file). Try again."
        case .noWeights(let repo): return "\(repo) contains no .safetensors weights in MLX format."
        case .unsupportedArchitecture(let repo, let modelType):
            return
                "Personal AI can't run \(repo) yet: its model type “\(modelType)” is newer than the AI engine in this version. Nothing was downloaded. Choose another model, or try again after updating Personal AI."
        case .unsupportedPlatform: return "Model downloads are only implemented on macOS."
        }
    }
}

/// Downloads MLX model repositories from Hugging Face with resume (HTTP Range on `.partial`
/// files), SHA-256 verification of weight files and a disk-space check.
///
/// Pause = cancel the task running `download` (partial files are kept and resumed later).
/// Cancel = cancel the task and call `delete(repo:)`.
public actor ModelDownloader {
    public let modelsDirectory: URL
    public let endpoint: URL
    private let token: String?
    /// Whether the inference engine can run a `model_type`. When set, `download` reads the
    /// repository's `config.json` first and refuses architectures the engine doesn't know.
    private let supportsArchitecture: (@Sendable (String) async -> Bool)?

    // The force unwrap below parses a constant, valid URL literal and cannot fail.
    public init(
        modelsDirectory: URL, endpoint: URL = URL(string: "https://huggingface.co")!, token: String? = nil,
        supportsArchitecture: (@Sendable (String) async -> Bool)? = nil
    ) {
        self.modelsDirectory = modelsDirectory
        self.endpoint = endpoint
        self.token = token?.isEmpty == true ? nil : token
        self.supportsArchitecture = supportsArchitecture
    }

    public static var defaultModelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("LocalAgent/Models", isDirectory: true)
    }

    public nonisolated func directory(for repo: String) -> URL {
        repo.split(separator: "/").reduce(modelsDirectory) { $0.appendingPathComponent(String($1), isDirectory: true) }
    }

    nonisolated func markerURL(for repo: String) -> URL {
        directory(for: repo).appendingPathComponent(".localagent-complete.json")
    }

    /// True when a previous download finished and was verified.
    public nonisolated func isDownloaded(_ repo: String) -> Bool {
        FileManager.default.fileExists(atPath: markerURL(for: repo).path) && ModelDirectoryInfo.looksComplete(directory(for: repo))
    }

    /// Repos downloaded so far (directories with a completion marker), as "org/name".
    public nonisolated func downloadedRepos() -> [String] {
        let fm = FileManager.default
        var repos: [String] = []
        for org in (try? fm.contentsOfDirectory(atPath: modelsDirectory.path)) ?? [] where !org.hasPrefix(".") {
            let orgURL = modelsDirectory.appendingPathComponent(org)
            for name in (try? fm.contentsOfDirectory(atPath: orgURL.path)) ?? [] where !name.hasPrefix(".") {
                let repo = "\(org)/\(name)"
                if isDownloaded(repo) { repos.append(repo) }
            }
        }
        return repos.sorted()
    }

    public func delete(repo: String) throws {
        let directory = directory(for: repo)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// Which files of a repo are needed to run it with MLX.
    public static func isNeeded(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        if path.contains("/") && !path.hasPrefix("tokenizer") { return false }  // subfolders (onnx/, original/, …)
        if name.hasPrefix(".") || name == "readme.md" { return false }
        let wanted = [".safetensors", ".json", ".jinja", ".model", ".tiktoken", ".txt"]
        let unwanted = ["pytorch_model", "consolidated", ".gguf", ".bin", ".pth", ".onnx", ".msgpack", ".h5"]
        if unwanted.contains(where: { name.contains($0) }) { return false }
        return wanted.contains { name.hasSuffix($0) }
    }

    static func parseTree(_ data: Data) throws -> [RemoteFile] {
        guard let json = JSON.parse(data: data), let entries = json.arrayValue else {
            throw DownloadError.http(200, "file list")
        }
        return entries.compactMap { entry in
            guard entry["type"]?.stringValue == "file", let path = entry["path"]?.stringValue else { return nil }
            let lfs = entry["lfs"]
            let size = Int64(lfs?["size"]?.intValue ?? entry["size"]?.intValue ?? 0)
            return RemoteFile(path: path, size: size, sha256: lfs?["oid"]?.stringValue)
        }
    }

    /// Parses the `next` URL from an RFC 8288 Link header.
    static func nextLink(_ header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.components(separatedBy: ",") where part.contains("rel=\"next\"") {
            if let start = part.firstIndex(of: "<"), let end = part.firstIndex(of: ">"), start < end {
                return URL(string: String(part[part.index(after: start)..<end]))
            }
        }
        return nil
    }

    #if canImport(Darwin)
        private func authorizedRequest(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
            request.setValue("LocalAgent", forHTTPHeaderField: "User-Agent")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            return request
        }

        /// Checks that a repository exists and is accessible (used before recommending it).
        public func checkAvailability(repo: String) async -> Bool {
            let url = endpoint.appendingPathComponent("api/models").appendingPathComponent(repo)
            guard let result = try? await URLSession.shared.data(for: authorizedRequest(url)),
                let http = result.1 as? HTTPURLResponse
            else { return false }
            return http.statusCode == 200
        }

        /// The repository's `model_type` (a few kB from `config.json`), or nil if it can't be read.
        public func remoteArchitecture(repo: String) async -> String? {
            let url = endpoint.appendingPathComponent(repo).appendingPathComponent("resolve/main/config.json")
            guard let (data, response) = try? await URLSession.shared.data(for: authorizedRequest(url)),
                (response as? HTTPURLResponse)?.statusCode == 200
            else { return nil }
            return ModelDirectoryInfo.architecture(fromConfig: data)
        }

        /// Lists the files needed to run `repo`.
        public func listFiles(repo: String) async throws -> [RemoteFile] {
            var url: URL? = endpoint.appendingPathComponent("api/models").appendingPathComponent(repo)
                .appendingPathComponent("tree/main")
            if let base = url, var components = URLComponents(url: base, resolvingAgainstBaseURL: false) {
                components.queryItems = [URLQueryItem(name: "recursive", value: "true")]
                url = components.url
            }
            var files: [RemoteFile] = []
            var pages = 0
            while let next = url, pages < 20 {
                let (data, response) = try await URLSession.shared.data(for: authorizedRequest(next))
                guard let http = response as? HTTPURLResponse else { throw DownloadError.http(0, "file list") }
                switch http.statusCode {
                case 200: break
                case 401, 403: throw DownloadError.accessDenied(repo)
                case 404: throw DownloadError.repositoryNotFound(repo)
                default: throw DownloadError.http(http.statusCode, "file list")
                }
                files += try Self.parseTree(data)
                url = Self.nextLink(http.value(forHTTPHeaderField: "Link"))
                pages += 1
            }
            let needed = files.filter { Self.isNeeded($0.path) }
            guard needed.contains(where: { $0.path.hasSuffix(".safetensors") }) else { throw DownloadError.noWeights(repo) }
            return needed.sorted { $0.size < $1.size }  // small config files first: fail fast on access problems
        }

        /// Downloads (or resumes) `repo` and returns its local directory.
        public func download(repo: String, progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> URL {
            progress(DownloadProgress(phase: .listing, totalBytes: 0, downloadedBytes: 0, currentFile: "", bytesPerSecond: 0))
            let files = try await listFiles(repo: repo)
            if let supportsArchitecture, let modelType = await remoteArchitecture(repo: repo),
                await !supportsArchitecture(modelType)
            {
                throw DownloadError.unsupportedArchitecture(repo: repo, modelType: modelType)
            }
            let directory = directory(for: repo)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let total = files.reduce(Int64(0)) { $0 + $1.size }
            var done: Int64 = 0
            var remaining: Int64 = 0
            for file in files {
                let final = directory.appendingPathComponent(file.path)
                let partial = final.appendingPathExtension("partial")
                if let size = Self.size(of: final), size == file.size {
                    done += size
                } else {
                    let have = Self.size(of: partial) ?? 0
                    done += have
                    remaining += max(file.size - have, 0)
                }
            }
            if let free = HardwareInfo.freeDiskSpace(at: directory), free < remaining + 2_000_000_000 {
                throw DownloadError.notEnoughDiskSpace(needed: remaining + 2_000_000_000, available: free)
            }

            let meter = ThroughputMeter(initialBytes: done)
            for file in files {
                try Task.checkCancellation()
                let final = directory.appendingPathComponent(file.path)
                if let size = Self.size(of: final), size == file.size { continue }
                try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
                let partial = final.appendingPathExtension("partial")
                let url = endpoint.appendingPathComponent(repo).appendingPathComponent("resolve/main")
                    .appendingPathComponent(file.path)
                try await downloadFile(from: url, to: partial, expectedSize: file.size) { delta in
                    let snapshot = meter.add(delta)
                    progress(
                        DownloadProgress(
                            phase: .downloading, totalBytes: total, downloadedBytes: snapshot.bytes, currentFile: file.path,
                            bytesPerSecond: snapshot.rate))
                }
                if let expected = file.sha256 {
                    progress(
                        DownloadProgress(
                            phase: .verifying, totalBytes: total, downloadedBytes: meter.bytes, currentFile: file.path,
                            bytesPerSecond: 0))
                    let actual = try SHA256Digest.hex(ofFile: partial)
                    guard actual.lowercased() == expected.lowercased() else {
                        try? FileManager.default.removeItem(at: partial)
                        throw DownloadError.checksumMismatch(file.path)
                    }
                } else if file.size > 0, Self.size(of: partial) != file.size {
                    try? FileManager.default.removeItem(at: partial)
                    throw DownloadError.sizeMismatch(file.path)
                }
                if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
                try FileManager.default.moveItem(at: partial, to: final)
            }

            let marker = try JSONEncoder().encode(files)
            try marker.write(to: markerURL(for: repo), options: .atomic)
            progress(DownloadProgress(phase: .finished, totalBytes: total, downloadedBytes: total, currentFile: "", bytesPerSecond: 0))
            return directory
        }

        private func downloadFile(
            from url: URL, to partial: URL, expectedSize: Int64, onBytes: @escaping @Sendable (Int64) -> Void
        ) async throws {
            let existing = Self.size(of: partial) ?? 0
            if expectedSize > 0 && existing == expectedSize { return }
            if existing > expectedSize && expectedSize > 0 { try FileManager.default.removeItem(at: partial) }
            if !FileManager.default.fileExists(atPath: partial.path) {
                FileManager.default.createFile(atPath: partial.path, contents: nil)
            }
            var request = authorizedRequest(url)
            let offset = Self.size(of: partial) ?? 0
            if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            try handle.seekToEnd()
            let delegate = FileDownloadDelegate(handle: handle, partial: partial, resumeOffset: offset, onBytes: onBytes)
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: queue)
            defer { session.finishTasksAndInvalidate() }
            let task = session.dataTask(with: request)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    delegate.setContinuation(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
            if let status = delegate.statusCode, status == 416, Self.size(of: partial) == expectedSize { return }
        }
    #else
        public func checkAvailability(repo: String) async -> Bool { false }

        public func remoteArchitecture(repo: String) async -> String? { nil }

        public func listFiles(repo: String) async throws -> [RemoteFile] { throw DownloadError.unsupportedPlatform }

        public func download(repo: String, progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> URL {
            throw DownloadError.unsupportedPlatform
        }
    #endif

    static func size(of url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value
    }
}

/// Tracks downloaded bytes and a smoothed transfer rate.
final class ThroughputMeter: @unchecked Sendable {
    private let lock = NSLock()
    // Guarded by `lock`.
    private var total: Int64
    private var windowStart = Date()
    private var windowBytes: Int64 = 0
    private var rate: Double = 0

    init(initialBytes: Int64) {
        total = initialBytes
    }

    var bytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return total
    }

    func add(_ delta: Int64) -> (bytes: Int64, rate: Double) {
        lock.lock()
        defer { lock.unlock() }
        total += delta
        windowBytes += delta
        let elapsed = Date().timeIntervalSince(windowStart)
        if elapsed >= 1 {
            let current = Double(windowBytes) / elapsed
            rate = rate == 0 ? current : rate * 0.7 + current * 0.3
            windowBytes = 0
            windowStart = Date()
        }
        return (total, rate)
    }
}

#if canImport(Darwin)
    /// Writes a data task's body to a file handle as it arrives. Callbacks run on a serial queue.
    final class FileDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let handle: FileHandle
        private let partial: URL
        private let resumeOffset: Int64
        private let onBytes: @Sendable (Int64) -> Void
        private let lock = NSLock()
        // Guarded by `lock`.
        private var continuation: CheckedContinuation<Void, Error>?
        private var failure: Error?
        private(set) var statusCode: Int?
        private var checkedResponse = false

        init(handle: FileHandle, partial: URL, resumeOffset: Int64, onBytes: @escaping @Sendable (Int64) -> Void) {
            self.handle = handle
            self.partial = partial
            self.resumeOffset = resumeOffset
            self.onBytes = onBytes
        }

        func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            defer { lock.unlock() }
            guard failure == nil else { return }
            if !checkedResponse {
                checkedResponse = true
                let status = (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0
                statusCode = status
                if status == 200 && resumeOffset > 0 {
                    // The server ignored the Range header: start the file over.
                    do {
                        try handle.truncate(atOffset: 0)
                        try handle.seek(toOffset: 0)
                    } catch {
                        failure = error
                        dataTask.cancel()
                        return
                    }
                    onBytes(-resumeOffset)
                } else if status != 200 && status != 206 {
                    failure = DownloadError.http(status, partial.deletingPathExtension().lastPathComponent)
                    dataTask.cancel()
                    return
                }
            }
            do {
                try handle.write(contentsOf: data)
                onBytes(Int64(data.count))
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            if statusCode == nil { statusCode = (task.response as? HTTPURLResponse)?.statusCode }
            let status = statusCode ?? 0
            var outcome: Error? = failure ?? error
            if outcome == nil, status != 200, status != 206, status != 416 {
                outcome = status == 401 || status == 403
                    ? DownloadError.accessDenied(partial.lastPathComponent)
                    : DownloadError.http(status, partial.deletingPathExtension().lastPathComponent)
            }
            lock.unlock()
            if let outcome {
                if (outcome as? URLError)?.code == .cancelled {
                    continuation?.resume(throwing: CancellationError())
                } else {
                    continuation?.resume(throwing: outcome)
                }
            } else {
                continuation?.resume()
            }
        }
    }
#endif
