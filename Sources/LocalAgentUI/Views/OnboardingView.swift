import AppKit
import LocalAgentCore
import SwiftUI

/// First launch: welcome → download the AI model → access to personal data → done.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var step: Step

    enum Step: Int, CaseIterable {
        case welcome, model, access, done
    }

    init(initialStep: Step = .welcome) {
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch step {
                case .welcome: WelcomeStep()
                case .model: ModelStep()
                case .access: AccessStep()
                case .done: DoneStep()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 40)
            .padding(.top, 36)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            .id(step)

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    ForEach(Step.allCases, id: \.rawValue) { item in
                        Circle()
                            .fill(item == step ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                            .frame(width: 7, height: 7)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
                Spacer()
                if step != .welcome && step != .done {
                    Button("Back") { go(to: step.rawValue - 1) }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                }
                Button(primaryTitle) {
                    if step == .done {
                        dismiss()
                    } else {
                        go(to: step.rawValue + 1)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
            }
            .padding(20)
        }
        .frame(width: 620, height: 560)
        .interactiveDismissDisabled()
    }

    private var primaryTitle: LocalizedStringKey {
        switch step {
        case .welcome: return "Get Started"
        case .model: return model.downloads.isRunning || model.modelState.loadedModel != nil ? "Continue" : "Skip for Now"
        case .access: return "Continue"
        case .done: return "Start Using Personal AI"
        }
    }

    private func go(to raw: Int) {
        guard let next = Step(rawValue: raw) else { return }
        withAnimation(.smooth) { step = next }
    }
}

private struct StepHeader: View {
    let symbol: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.tint)
                .frame(width: 64, height: 64)
                .glassEffect(.regular.tint(Color.accentColor.opacity(0.15)), in: .circle)
                .accessibilityHidden(true)
            Text(title)
                .font(.title.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct FeatureRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct WelcomeStep: View {
    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                Text("Welcome to Personal AI")
                    .font(.largeTitle.weight(.semibold))
                Text("An assistant that lives on your Mac.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 18) {
                FeatureRow(
                    symbol: "lock.fill", title: "Private by design",
                    text: "The AI runs on this Mac. Your questions, files and email are never sent to a server.")
                FeatureRow(
                    symbol: "tray.full.fill", title: "Knows your Mac",
                    text: "When you ask, it can read your files, email, calendar, contacts, reminders and notes.")
                FeatureRow(
                    symbol: "hand.raised.fill", title: "You stay in charge",
                    text: "It asks before it changes anything, and you choose how much it may do on its own.")
            }
            .frame(maxWidth: 440)
        }
    }
}

private struct ModelStep: View {
    @Environment(AppModel.self) private var model
    @State private var showingLibrary = false

    var body: some View {
        VStack(spacing: 24) {
            StepHeader(
                symbol: "arrow.down.circle", title: "Download the AI model",
                subtitle: "Personal AI needs an AI model on this Mac. It's downloaded once and then works without the internet.")
            if let recommendation = model.recommendation {
                let entry = recommendation.model
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.displayName).font(.headline)
                            Text("The best choice for this Mac: good answers at a good speed.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(String(localized: "\(String(format: "%.1f", entry.weightsGB)) GB · \(Formatting.downloadEstimate(gigabytes: entry.weightsGB))"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        status(for: entry)
                    }
                    DownloadStatusView()
                    if case .loading(let fraction, _) = model.modelState {
                        ProgressView(value: fraction) {
                            Text("Getting the model ready…").font(.caption)
                        }
                    }
                }
                .padding(16)
                .background(Color.secondary.opacity(0.07), in: .rect(cornerRadius: 16))
                .frame(maxWidth: 480)
                Text("You can keep going while it downloads.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Choose Another Model…") {
                    showingLibrary = true
                }
                .buttonStyle(.link)
                .sheet(isPresented: $showingLibrary) {
                    ModelLibraryView()
                        .environment(model)
                        .frame(minWidth: 600, minHeight: 500)
                }
            } else {
                Text("None of the models fits this Mac's memory, or this Mac doesn't have an Apple chip. You can still look at the model library later.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    @ViewBuilder private func status(for entry: CatalogModel) -> some View {
        if model.modelState.loadedModel?.id == entry.id {
            Label("Ready", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else if model.downloads.downloader.isDownloaded(entry.id) || model.downloads.activeRepo == entry.id {
            EmptyView()
        } else {
            Button("Download") { model.downloads.start(repo: entry.id) }
                .buttonStyle(.glassProminent)
                .disabled(model.downloads.isRunning)
        }
    }
}

private struct AccessStep: View {
    var body: some View {
        VStack(spacing: 24) {
            StepHeader(
                symbol: "person.badge.shield.checkmark", title: "Your information, on your terms",
                subtitle: "Personal AI can read the apps below when you ask it something about them. It never changes or sends anything there.")
            VStack(alignment: .leading, spacing: 14) {
                FeatureRow(symbol: "envelope.fill", title: "Mail", text: "Find and summarize email in the Mail app.")
                FeatureRow(symbol: "calendar", title: "Calendar and Reminders", text: "Tell you what's coming up and what's left to do.")
                FeatureRow(symbol: "person.crop.circle.fill", title: "Contacts", text: "Look up phone numbers, addresses and birthdays.")
                FeatureRow(symbol: "note.text", title: "Notes and files", text: "Find what you wrote and the documents you saved.")
            }
            .frame(maxWidth: 440)
            Text("The first time, macOS asks whether Personal AI may open each app, and Personal AI asks you again in every conversation. You can change this in Settings → Access.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480)
        }
    }
}

private struct DoneStep: View {
    var body: some View {
        VStack(spacing: 24) {
            StepHeader(
                symbol: "checkmark", title: "You're all set",
                subtitle: "A few tips to get started:")
            VStack(alignment: .leading, spacing: 16) {
                FeatureRow(
                    symbol: "text.bubble", title: "Ask in your own words",
                    text: "“What did Anna write about the trip?” or “Make a shopping list from my notes.”")
                FeatureRow(
                    symbol: "hand.raised", title: "Approve or decline",
                    text: "When Personal AI wants to do something, it asks first. Choose Allow or Don't Allow.")
                FeatureRow(
                    symbol: "bolt.shield", title: "Decide how free it is",
                    text: "Use the button at the top of each conversation to let it ask less, or more.")
            }
            .frame(maxWidth: 440)
        }
    }
}
