import Foundation
import LocalAgentCore
import Observation

/// UI state for model downloads (one at a time). Pause keeps partial files; cancel deletes them.
@MainActor
@Observable
final class DownloadController {
    enum State: Equatable {
        case idle
        case running(repo: String)
        case paused(repo: String)
        case failed(repo: String, message: String)
        case finished(repo: String)
    }

    private(set) var state: State = .idle
    private(set) var progress: DownloadProgress?
    /// Models on this Mac ("org/name"), sorted.
    private(set) var downloaded: [String] = []
    let downloader: ModelDownloader
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Called on the main actor when a download completes.
    @ObservationIgnored var onFinished: ((String) -> Void)?

    init(downloader: ModelDownloader) {
        self.downloader = downloader
        refreshDownloaded()
    }

    func refreshDownloaded() {
        let repos = downloader.downloadedRepos()
        if repos != downloaded { downloaded = repos }
    }

    /// Deletes a downloaded model from disk.
    func delete(repo: String) async {
        try? await downloader.delete(repo: repo)
        refreshDownloaded()
    }

    var activeRepo: String? {
        switch state {
        case .running(let repo), .paused(let repo), .failed(let repo, _), .finished(let repo): return repo
        case .idle: return nil
        }
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    func start(repo: String) {
        task?.cancel()
        state = .running(repo: repo)
        progress = nil
        let downloader = self.downloader
        task = Task { [weak self] in
            do {
                _ = try await downloader.download(repo: repo) { value in
                    Task { @MainActor [weak self] in
                        guard let self, case .running(let current) = self.state, current == repo else { return }
                        self.progress = value
                    }
                }
                await MainActor.run {
                    self?.state = .finished(repo: repo)
                    self?.refreshDownloaded()
                    self?.onFinished?(repo)
                }
            } catch is CancellationError {
                // Paused or cancelled: state was already set by pause()/cancel().
            } catch {
                await MainActor.run {
                    if Task.isCancelled { return }
                    self?.state = .failed(repo: repo, message: Self.message(for: error))
                }
            }
        }
    }

    private static func message(for error: Error) -> String {
        if case DownloadError.unsupportedArchitecture(_, let modelType) = error {
            return String(
                localized:
                    "Personal AI can't run this model yet: its type (“\(modelType)”) is newer than the AI engine in this version. Nothing was downloaded. Choose another model, or try again after updating Personal AI.")
        }
        return error.localizedDescription
    }

    func pause() {
        guard case .running(let repo) = state else { return }
        state = .paused(repo: repo)
        task?.cancel()
        task = nil
    }

    func resume() {
        switch state {
        case .paused(let repo), .failed(let repo, _): start(repo: repo)
        default: break
        }
    }

    func cancel() {
        guard let repo = activeRepo else { return }
        task?.cancel()
        task = nil
        state = .idle
        progress = nil
        let downloader = self.downloader
        Task {
            // Give the running request a moment to stop writing before deleting.
            try? await Task.sleep(nanoseconds: 500_000_000)
            try? await downloader.delete(repo: repo)
        }
    }
}
