import Foundation
import LocalAgentCore
import Observation

/// Shows approval requests in the UI and waits for the user's answer.
///
/// Requests are queued: one sheet at a time. If the agent task is cancelled while a request is
/// pending (the user pressed Stop), the request is answered with `.deny`.
@MainActor
@Observable
final class ApprovalCenter {
    struct Pending: Identifiable {
        let request: ApprovalRequest
        let continuation: CheckedContinuation<ApprovalResponse, Never>
        var id: UUID { request.id }
    }

    private(set) var queue: [Pending] = []

    var current: ApprovalRequest? { queue.first?.request }

    func pendingCount(for conversationID: String) -> Int {
        queue.filter { $0.request.conversationID == conversationID }.count
    }

    func answer(_ id: UUID, with response: ApprovalResponse) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let pending = queue.remove(at: index)
        pending.continuation.resume(returning: response)
    }

    /// Denies everything pending for a conversation (used when it is stopped or deleted).
    func denyAll(conversationID: String) {
        for pending in queue where pending.request.conversationID == conversationID {
            answer(pending.id, with: .deny(reason: "Stopped by the user"))
        }
    }

    fileprivate func enqueue(_ request: ApprovalRequest) async -> ApprovalResponse {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .deny(reason: "Cancelled"))
                    return
                }
                queue.append(Pending(request: request, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor in self.answer(request.id, with: .deny(reason: "Cancelled")) }
        }
    }
}

/// The `ApprovalProvider` handed to the agent loop.
struct UIApprovalProvider: ApprovalProvider {
    let center: ApprovalCenter

    func requestApproval(_ request: ApprovalRequest) async -> ApprovalResponse {
        await center.enqueue(request)
    }
}
