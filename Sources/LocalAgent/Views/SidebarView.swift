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
            ForEach(model.conversations) { conversation in
                ConversationRow(conversation: conversation)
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
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search conversations")
        .toolbar {
            ToolbarItem {
                Button {
                    model.newConversation()
                } label: {
                    Label("New Conversation", systemImage: "square.and.pencil")
                }
                .help("New conversation (⌘N)")
            }
        }
        .safeAreaInset(edge: .bottom) {
            ModelStatusView()
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
        }
        .alert("Rename Conversation", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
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
            Text("The conversation and its tool call history are deleted. The audit log is kept.")
        }
    }
}

struct ConversationRow: View {
    let conversation: Conversation

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(conversation.title)
                .lineLimit(1)
            HStack(spacing: 4) {
                Image(systemName: conversation.agentMode ? "hammer" : "text.bubble")
                    .accessibilityHidden(true)
                Text(conversation.agentMode ? conversation.mode.title : "Chat")
                Text("·")
                Text(conversation.updatedAt, style: .relative)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(conversation.title), \(conversation.agentMode ? "agent, \(conversation.mode.title) mode" : "chat")")
    }
}
