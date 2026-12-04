import LocalAgentCore
import SwiftUI

/// Model picker: hardware summary, the recommendation for this Mac, downloads and local models.
struct FirstRunView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var availability: [String: Bool] = [:]
    @State private var customRepo = ""
    @State private var downloaded: [String] = []
    @State private var pendingDelete: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Models").font(.title2.bold())
                    Text(hardwareSummary).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !model.hardware.isAppleSilicon {
                        Label("This Mac does not have Apple Silicon. MLX models need an M-series chip.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                    DownloadStatusView()
                    if let recommendation = model.recommendation {
                        recommendedSection(recommendation)
                    } else {
                        Text("No catalog model fits this Mac's memory budget. You can still try a small model by repository name below.")
                            .foregroundStyle(.secondary)
                    }
                    downloadedSection
                    catalogSection
                    customSection
                }
                .padding(20)
            }
        }
        .task {
            refreshDownloaded()
            await checkAvailability()
        }
        .onChange(of: model.downloads.state) { _, _ in refreshDownloaded() }
        .confirmationDialog(
            "Delete \(pendingDelete ?? "")?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            Button("Delete", role: .destructive) {
                if let repo = pendingDelete {
                    Task {
                        if model.modelState.loadedModel?.id == repo { await model.unloadModel() }
                        try? await model.downloads.downloader.delete(repo: repo)
                        refreshDownloaded()
                    }
                }
                pendingDelete = nil
            }
        } message: {
            Text("The model files are removed from disk. You can download them again later.")
        }
    }

    private var hardwareSummary: String {
        let hw = model.hardware
        var text = "\(hw.chip) · \(Int(hw.memoryGB.rounded())) GB unified memory"
        if let free = hw.freeDiskBytes { text += String(format: " · %.0f GB free disk", Double(free) / 1_073_741_824) }
        return text
    }

    private func refreshDownloaded() {
        downloaded = model.downloads.downloader.downloadedRepos()
    }

    private func checkAvailability() async {
        guard let catalog = model.catalog else { return }
        let downloader = model.downloads.downloader
        for entry in catalog.models where availability[entry.id] == nil {
            let available = await downloader.checkAvailability(repo: entry.id)
            availability[entry.id] = available
        }
    }

    @ViewBuilder
    private func recommendedSection(_ recommendation: ModelRecommendation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recommended for this Mac").font(.headline)
            ModelRow(entry: recommendation.model, availability: availability[recommendation.model.id], highlighted: true)
            Text(recommendation.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
            if availability[recommendation.model.id] == false, let alternative = recommendation.alternatives.first(where: { availability[$0.id] != false }) {
                Text("The recommended repository is not available right now. Try \(alternative.displayName) instead.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var downloadedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("On this Mac").font(.headline)
            if downloaded.isEmpty {
                Text("No models downloaded yet.").foregroundStyle(.secondary)
            }
            ForEach(downloaded, id: \.self) { repo in
                HStack {
                    VStack(alignment: .leading) {
                        Text(model.displayName(for: repo))
                        Text(repo).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.modelState.loadedModel?.id == repo {
                        Label("Loaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Load") { Task { await model.loadModel(id: repo) } }
                            .disabled({ if case .loading = model.modelState { return true } else { return false } }())
                    }
                    Button(role: .destructive) {
                        pendingDelete = repo
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete \(repo)")
                }
            }
        }
    }

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("All catalog models").font(.headline)
            ForEach(model.catalog?.models ?? []) { entry in
                ModelRow(entry: entry, availability: availability[entry.id], highlighted: false)
            }
        }
    }

    private var customSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Other MLX model").font(.headline)
            Text("Any Hugging Face repository in MLX format (for example from mlx-community). Text models only.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                TextField("organization/model-name", text: $customRepo)
                    .textFieldStyle(.roundedBorder)
                Button("Download") {
                    model.downloads.start(repo: customRepo.trimmingCharacters(in: .whitespaces))
                }
                .disabled(!isValidRepo(customRepo) || model.downloads.isRunning)
            }
        }
    }

    private func isValidRepo(_ text: String) -> Bool {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/")
        return parts.count == 2 && parts.allSatisfy { part in
            part.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        }
    }
}

struct ModelRow: View {
    @Environment(AppModel.self) private var model
    let entry: CatalogModel
    let availability: Bool?
    let highlighted: Bool

    var body: some View {
        let budget = model.catalog?.budgetGB(memoryBytes: model.hardware.memoryBytes) ?? 0
        let context = model.catalog?.fittingContext(for: entry, budgetGB: budget)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.displayName).font(highlighted ? .headline : .body)
                    if !entry.verified {
                        Text("unverified").font(.caption2).padding(.horizontal, 4)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                    }
                    if availability == false {
                        Text("not found on Hugging Face").font(.caption2).foregroundStyle(.red)
                    }
                }
                Text("\(entry.parameters) · \(entry.quantization) · ~\(Int(entry.weightsGB.rounded())) GB · \(entry.license)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(entry.notes).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let context {
                    Text("Fits with a \(context / 1024)k-token context").font(.caption).foregroundStyle(.green)
                } else {
                    Text("Too large for this Mac's memory budget").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if model.downloads.downloader.isDownloaded(entry.id) {
                if model.modelState.loadedModel?.id == entry.id {
                    Label("Loaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Load") { Task { await model.loadModel(id: entry.id) } }
                }
            } else {
                Button("Download") {
                    model.downloads.start(repo: entry.id)
                }
                .buttonStyle(.borderedProminent)
                .tint(highlighted ? Color.accentColor : Color.gray)
                .disabled(model.downloads.isRunning || availability == false)
            }
        }
        .padding(highlighted ? 12 : 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(highlighted ? 0.1 : 0.04)))
        .accessibilityElement(children: .combine)
    }
}

struct DownloadStatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let downloads = model.downloads
        switch downloads.state {
        case .idle:
            EmptyView()
        case .running(let repo), .paused(let repo):
            VStack(alignment: .leading, spacing: 6) {
                Text("\(downloads.isRunning ? "Downloading" : "Paused"): \(model.displayName(for: repo))").font(.headline)
                if let progress = downloads.progress {
                    ProgressView(value: progress.fraction)
                        .accessibilityLabel("Download progress")
                        .accessibilityValue("\(Int(progress.fraction * 100)) percent")
                    Text(progressText(progress)).font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                HStack {
                    if downloads.isRunning {
                        Button("Pause") { downloads.pause() }
                    } else {
                        Button("Resume") { downloads.resume() }
                    }
                    Button("Cancel and Delete", role: .destructive) { downloads.cancel() }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08)))
        case .failed(let repo, let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Download of \(repo) failed", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                Text(message).font(.caption).textSelection(.enabled)
                HStack {
                    Button("Retry") { downloads.resume() }
                    Button("Delete Partial Files", role: .destructive) { downloads.cancel() }
                }
            }
        case .finished(let repo):
            Label("\(model.displayName(for: repo)) is downloaded and loading.", systemImage: "checkmark.circle")
                .foregroundStyle(.green)
        }
    }

    private func progressText(_ progress: DownloadProgress) -> String {
        let done = ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)
        var text = "\(done) of \(total)"
        if progress.bytesPerSecond > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(progress.bytesPerSecond), countStyle: .file) + "/s"
        }
        if let remaining = progress.secondsRemaining {
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = remaining > 3600 ? [.hour, .minute] : [.minute, .second]
            formatter.unitsStyle = .abbreviated
            text += " · \(formatter.string(from: remaining) ?? "") left"
        }
        if progress.phase == .verifying { text += " · verifying \(progress.currentFile)" }
        return text
    }
}
