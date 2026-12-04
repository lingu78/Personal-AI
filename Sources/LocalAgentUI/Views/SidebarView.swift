import LocalAgentStore
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: Conversation?
    @State private var renameText = ""
    @State private var pendingDelete: Conversation?

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Section {
                Label("Scheduled Tasks", systemImage: "clock.badge.checkmark")
                    .badge(model.scheduledTasks.filter(\.enabled).count)
                    .tag(AppModel.scheduledTasksSelection)
                    .help("Things Personal AI does by itself at set times")
            }
            ForEach(groups, id: \.title) { group in
                Section(group.title) {
                    ForEach(group.conversations) { conversation in
                        ConversationRow(conversation: conversation, isTask: model.task(forConversation: conversation.id) != nil)
                            .tag(conversation.id)
                            .contextMenu {
                                Button("Rename…") {
                                    renameText = conversation.title
                                    renaming = conversation
                                }
                                Button("Delete…", role: .destructive) { pendingDelete = conversation }
                            }
                    }
                }
            }
        }
        .overlay {
            if model.conversations.isEmpty {
                ContentUnavailableView {
                    Label(model.searchText.isEmpty ? "No Conversations" : "No Results", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text(model.searchText.isEmpty ? "Your conversations appear here." : "Try another word.")
                }
            }
        }
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ModelStatusView()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(10)
        }
        .alert("Rename Conversation", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                if let renaming { model.rename(renaming.id, to: renameText) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.title ?? "")”?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let pendingDelete { model.delete(pendingDelete.id) }
                pendingDelete = nil
            }
        } message: {
            Text("The conversation is removed from this Mac. The activity log keeps its record of what Personal AI did.")
        }
    }

    private struct Group {
        let title: String
        var conversations: [Conversation]
    }

    /// Today, Yesterday, Previous 7 Days, Previous 30 Days, then by month.
    private var groups: [Group] {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)
        var result: [Group] = []
        for conversation in model.conversations {
            let date = conversation.updatedAt
            let title: String
            if date >= startOfToday {
                title = String(localized: "Today")
            } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday), date >= yesterday {
                title = String(localized: "Yesterday")
            } else if let week = calendar.date(byAdding: .day, value: -7, to: startOfToday), date >= week {
                title = String(localized: "Previous 7 Days")
            } else if let month = calendar.date(byAdding: .day, value: -30, to: startOfToday), date >= month {
                title = String(localized: "Previous 30 Days")
            } else {
                title = date.formatted(.dateTime.month(.wide).year())
            }
            if let index = result.firstIndex(where: { $0.title == title }) {
                result[index].conversations.append(conversation)
            } else {
                result.append(Group(title: title, conversations: [conversation]))
            }
        }
        return result
    }
}

struct ConversationRow: View {
    let conversation: Conversation
    /// The conversation a scheduled task writes its answers to.
    var isTask = false

    var body: some View {
        HStack(spacing: 6) {
            Text(conversation.title)
                .lineLimit(1)
            if isTask {
                Spacer(minLength: 0)
                Image(systemName: "clock")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                    .accessibilityLabel("Scheduled task")
            }
        }
        .help(conversation.title)
    }
}
