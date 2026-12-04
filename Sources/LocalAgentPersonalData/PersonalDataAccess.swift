#if os(macOS)
import Contacts
import CoreServices
import EventKit
import Foundation
import LocalAgentCore

/// What macOS (privacy settings, TCC) currently allows Personal AI to read.
public enum PersonalDataAccessStatus: Sendable, Hashable {
    case allowed
    /// macOS hasn't asked yet; it will the first time the source is used.
    case notDetermined
    case denied
    /// Mail or Notes isn't running, so macOS can't tell yet.
    case unknown
}

/// Checks and requests the macOS permissions behind each personal data source.
public enum PersonalDataAccess {
    static func bundleIdentifier(_ source: PersonalDataSource) -> String? {
        switch source {
        case .mail: return "com.apple.mail"
        case .notes: return "com.apple.Notes"
        default: return nil
        }
    }

    /// Current status, without asking the user. Safe to call from any thread; Mail and Notes may
    /// take a moment, so call it off the main thread.
    public static func status(_ source: PersonalDataSource) -> PersonalDataAccessStatus {
        switch source {
        case .calendar: return eventKitStatus(.event)
        case .reminders: return eventKitStatus(.reminder)
        case .contacts:
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: return .allowed
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .mail, .notes:
            guard let bundleID = bundleIdentifier(source) else { return .unknown }
            let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
            guard let address = target.aeDesc else { return .unknown }
            let status = AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, false)
            switch status {
            case noErr: return .allowed
            case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
            case OSStatus(errAEEventNotPermitted): return .denied
            default: return .unknown  // procNotFound: the app isn't running
            }
        }
    }

    static func eventKitStatus(_ type: EKEntityType) -> PersonalDataAccessStatus {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return .allowed
        case .notDetermined: return .notDetermined
        default: return .denied  // denied, restricted, or write-only (reading needs full access)
        }
    }

    /// Shows macOS's permission prompt if it hasn't been answered, and returns the result.
    /// For Mail and Notes this opens the app (macOS can only ask while it runs).
    public static func request(_ source: PersonalDataSource) async -> PersonalDataAccessStatus {
        switch source {
        case .calendar:
            _ = try? await EKEventStore().requestFullAccessToEvents()
        case .reminders:
            _ = try? await EKEventStore().requestFullAccessToReminders()
        case .contacts:
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        case .mail, .notes:
            guard let bundleID = bundleIdentifier(source) else { return .unknown }
            // The user may take a while to answer the prompt.
            _ = try? await AppleScripts.run(AppleScripts.ping, payload: ["app": bundleID], source: source, timeout: 180)
        }
        return status(source)
    }

    /// The pane in System Settings → Privacy & Security where the user can change access.
    public static func settingsURL(_ source: PersonalDataSource) -> URL? {
        let anchor: String
        switch source {
        case .calendar: anchor = "Privacy_Calendars"
        case .reminders: anchor = "Privacy_Reminders"
        case .contacts: anchor = "Privacy_Contacts"
        case .mail, .notes: anchor = "Privacy_Automation"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }
}
#endif
