import AppKit
import LocalAgentCore
import LocalAgentPersonalData
import SwiftUI

/// Mail, Calendar, Contacts, Reminders and Notes: what macOS allows, a button to ask, and
/// (in Settings) whether Personal AI reads the source without asking first.
struct PersonalDataAccessList: View {
    /// Settings shows the "Read without asking" switches; onboarding doesn't.
    var showsReadWithoutAsking: Bool

    @State private var statuses: [PersonalDataSource: PersonalDataAccessStatus] = [:]
    @State private var requesting: PersonalDataSource?

    var body: some View {
        ForEach(PersonalDataSource.allCases) { source in
            PersonalDataSourceRow(
                source: source, status: statuses[source], isRequesting: requesting == source,
                showsReadWithoutAsking: showsReadWithoutAsking
            ) {
                Task { await request(source) }
            }
        }
        .task { await refresh() }
        // The user may come back from System Settings with a changed answer.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        // Asking macOS about Mail and Notes can take a moment: keep it off the main thread.
        let result = await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: PersonalDataSource.allCases.map { ($0, PersonalDataAccess.status($0)) })
        }.value
        statuses = result
    }

    private func request(_ source: PersonalDataSource) async {
        requesting = source
        let status = await PersonalDataAccess.request(source)
        statuses[source] = status
        requesting = nil
        NSApplication.shared.activate()
    }
}

private struct PersonalDataSourceRow: View {
    @Environment(AppModel.self) private var model
    let source: PersonalDataSource
    let status: PersonalDataAccessStatus?
    let isRequesting: Bool
    let showsReadWithoutAsking: Bool
    let requestAccess: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: source.symbol)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.friendlyName).font(.headline)
                    Text(source.friendlyPurpose)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                control
            }
            if showsReadWithoutAsking {
                Toggle(isOn: readWithoutAsking) {
                    Text("Read without asking first")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.leading, 40)
                .help("When this is off, Personal AI asks once in each conversation before it reads \(source.friendlyName).")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var control: some View {
        if isRequesting {
            ProgressView().controlSize(.small)
        } else {
            switch status {
            case .allowed?:
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
            case .denied?:
                VStack(alignment: .trailing, spacing: 4) {
                    Text("Not allowed").font(.callout).foregroundStyle(.secondary)
                    Button("Open System Settings") {
                        if let url = PersonalDataAccess.settingsURL(source) { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            case .notDetermined?, .unknown?:
                Button("Allow Access…", action: requestAccess)
                    .buttonStyle(.glass)
                    .help(
                        source == .mail || source == .notes
                            ? String(localized: "Opens \(source.friendlyName) so macOS can ask you.")
                            : String(localized: "macOS asks you whether Personal AI may read \(source.friendlyName)."))
            case nil:
                ProgressView().controlSize(.small)
            }
        }
    }

    private var readWithoutAsking: Binding<Bool> {
        Binding(
            get: { model.readsWithoutAsking(source) },
            set: { model.setReadsWithoutAsking(source, $0) })
    }
}
