import LocalAgentCore
import SwiftUI

/// The model library: what fits this Mac, what is downloaded, downloads in progress.
struct ModelLibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var availability: [String: Bool] = [:]
    @State private var customRepo = ""
    @State private var downloaded: [String] = []
    @State private var pendingDelete: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI Models").font(.title2.weight(.semibold))
                    Text(hardwareSummary).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
            }
            .padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !model.hardware.isAppleSilicon {
                        NoticeBanner(
                            symbol: "exclamationmark.triangle.fill", tint: .red,
                            text: String(localized: "This Mac doesn't have an Apple chip (M1 or later), which Personal AI needs to run AI models."),
                            onDismiss: nil)
                    }
                    DownloadStatusView()
                    if let recommendation = model.recommendation {
                        recommendedSection(recommendation)
                    } else {
                        Text("None of the models in the list fits this Mac's memory.")
                            .foregroundStyle(.secondary)
                    }
                    downloadedSection
                    catalogSection
                    customSection
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
        .task {
            refreshDownloaded()
            await checkAvailability()
        }
        .onChange(of: model.downloads.state) { _, _ in refreshDownloaded() }
        .confirmationDialog(
            "Remove \(model.displayName(for: pendingDelete ?? ""))?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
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
            Text("The model is deleted from this Mac to free up space. You can download it again later.")
        }
    }

    private var hardwareSummary: String {
        let hw = model.hardware
        var text = String(localized: "This Mac: \(hw.chip) · \(Int(hw.memoryGB.rounded())) GB memory")
        if let free = hw.freeDiskBytes {
            text += " · " + String(localized: "\(Formatting.gigabytes(Int(free))) free")
        }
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
            SectionTitle("Recommended for This Mac")
            ModelRow(entry: recommendation.model, availability: availability[recommendation.model.id], highlighted: true)
            if availability[recommendation.model.id] == false,
                let alternative = recommendation.alternatives.first(where: { availability[$0.id] != false })
            {
                Text("The recommended model can't be downloaded right now. Try \(alternative.displayName) instead.")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var downloadedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("On This Mac")
            if downloaded.isEmpty {
                Text("No models downloaded yet.").foregroundStyle(.secondary)
            }
            ForEach(downloaded, id: \.self) { repo in
                HStack(spacing: 12) {
                    Image(systemName: "cpu")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.displayName(for: repo))
                        Text(repo).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.modelState.loadedModel?.id == repo {
                        Label("In Use", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button("Use") { Task { await model.loadModel(id: repo) } }
                            .buttonStyle(.glass)
                            .disabled({ if case .loading = model.modelState { return true } else { return false } }())
                    }
                    Button(role: .destructive) {
                        pendingDelete = repo
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove from this Mac")
                    .accessibilityLabel("Remove \(model.displayName(for: repo))")
                }
                .padding(12)
                .background(Color.secondary.opacity(0.06), in: .rect(cornerRadius: 14))
            }
        }
    }

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("All Models")
            ForEach(model.catalog?.models ?? []) { entry in
                ModelRow(entry: entry, availability: availability[entry.id], highlighted: false)
            }
        }
    }

    private var customSection: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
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
            .padding(.top, 6)
        } label: {
            Text("Other Model (Advanced)")
                .font(.headline)
        }
    }

    private func isValidRepo(_ text: String) -> Bool {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/")
        return parts.count == 2 && parts.allSatisfy { part in
            part.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        }
    }
}

struct SectionTitle: View {
    let text: LocalizedStringKey

    init(_ text: LocalizedStringKey) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.headline)
    }
}

struct ModelRow: View {
    @Environment(AppModel.self) private var model
    @AppStorage(showTechnicalDetailsKey) private var showTechnical = false
    let entry: CatalogModel
    let availability: Bool?
    let highlighted: Bool

    var body: some View {
        let budget = model.catalog?.budgetGB(memoryBytes: model.hardware.memoryBytes) ?? 0
        let context = model.catalog?.fittingContext(for: entry, budgetGB: budget)
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.displayName).font(highlighted ? .headline : .body)
                    if !entry.verified {
                        Text("Untested")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2), in: .capsule)
                    }
                }
                Text(showTechnical ? entry.notes : friendlyDescription(fits: context != nil))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(String(localized: "\(String(format: "%.1f", entry.weightsGB)) GB download"))
                    Text("·")
                    if context != nil {
                        Text("Fits this Mac").foregroundStyle(.green)
                    } else {
                        Text("Needs more memory than this Mac has").foregroundStyle(.orange)
                    }
                    if availability == false {
                        Text("·")
                        Text("Not available right now").foregroundStyle(.red)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if showTechnical {
                    Text(technicalLine(context: context))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.downloads.downloader.isDownloaded(entry.id) {
                if model.modelState.loadedModel?.id == entry.id {
                    Label("In Use", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Use") { Task { await model.loadModel(id: entry.id) } }
                        .buttonStyle(.glass)
                }
            } else {
                let download = Button("Download") {
                    model.downloads.start(repo: entry.id)
                }
                .disabled(model.downloads.isRunning || availability == false)
                if highlighted {
                    download.buttonStyle(.glassProminent)
                } else {
                    download.buttonStyle(.glass)
                }
            }
        }
        .padding(highlighted ? 14 : 12)
        .background(Color.secondary.opacity(highlighted ? 0.1 : 0.05), in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    /// Plain-language description relative to the model recommended for this Mac.
    private func friendlyDescription(fits: Bool) -> String {
        guard fits else { return String(localized: "Too large for this Mac.") }
        guard let recommended = model.recommendation?.model else {
            return String(localized: "Fits this Mac.")
        }
        if entry.id == recommended.id {
            return String(localized: "The best choice for this Mac: good answers at a good speed.")
        }
        if entry.weightsGB < recommended.weightsGB {
            return String(localized: "Smaller and faster, but makes more mistakes with longer tasks.")
        }
        return String(localized: "Larger and smarter, but slower, and leaves less memory for other apps.")
    }

    private func technicalLine(context: Int?) -> String {
        var parts = [entry.id, entry.parameters, entry.quantization, entry.license]
        if let context { parts.append("\(context / 1024)k context") }
        return parts.joined(separator: " · ")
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
            VStack(alignment: .leading, spacing: 8) {
                Text(downloads.isRunning ? "Downloading \(model.displayName(for: repo))" : "Paused: \(model.displayName(for: repo))")
                    .font(.headline)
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
                    Button("Cancel", role: .destructive) { downloads.cancel() }
                }
                .buttonStyle(.glass)
            }
            .padding(14)
            .background(Color.accentColor.opacity(0.08), in: .rect(cornerRadius: 14))
        case .failed(let repo, let message):
            VStack(alignment: .leading, spacing: 8) {
                Label("The download of \(model.displayName(for: repo)) stopped", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.headline)
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Button("Try Again") { downloads.resume() }
                        .buttonStyle(.glassProminent)
                    Button("Cancel", role: .destructive) { downloads.cancel() }
                        .buttonStyle(.glass)
                }
            }
            .padding(14)
            .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: 14))
        case .finished(let repo):
            Label("\(model.displayName(for: repo)) is downloaded.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        }
    }

    private func progressText(_ progress: DownloadProgress) -> String {
        let done = ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)
        var text = String(localized: "\(done) of \(total)")
        if let remaining = progress.secondsRemaining {
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = remaining > 3600 ? [.hour, .minute] : [.minute, .second]
            formatter.unitsStyle = .abbreviated
            formatter.maximumUnitCount = 2
            text += " · " + String(localized: "\(formatter.string(from: remaining) ?? "") left")
        }
        if progress.phase == .verifying { text += " · " + String(localized: "checking the files") }
        return text
    }
}
