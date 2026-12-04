import Foundation
import UserNotifications

enum NotificationStatus: Equatable {
    case unknown, notDetermined, allowed, denied
}

/// Local notifications for scheduled tasks. Nothing leaves the Mac: macOS shows them. Clicking one
/// opens the task's conversation.
@MainActor
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationService()

    /// Called with the conversation id when the user clicks a notification. A click that arrives
    /// before the app set this (the click launched the app) is delivered when it's set.
    var onOpenConversation: ((String) -> Void)? {
        didSet {
            if let pending, let onOpenConversation {
                self.pending = nil
                onOpenConversation(pending)
            }
        }
    }
    private var pending: String?

    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    override private init() {
        super.init()
    }

    /// Becomes the notification center's delegate (call once at launch).
    func activate() {
        center.delegate = self
    }

    func status() async -> NotificationStatus {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized, .provisional, .ephemeral: return .allowed
        @unknown default: return .unknown
        }
    }

    /// Asks macOS once; later calls return the current status.
    func requestAuthorization() async -> NotificationStatus {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        return await status()
    }

    func post(title: String, body: String, conversationID: String?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let conversationID { content.userInfo = ["conversationID": conversationID] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { _ in }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Show the banner even when Personal AI is the active app.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = response.notification.request.content.userInfo["conversationID"] as? String else { return }
        await MainActor.run {
            if let open = self.onOpenConversation {
                open(id)
            } else {
                self.pending = id
            }
        }
    }
}
