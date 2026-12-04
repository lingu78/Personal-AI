#if os(macOS)
import Contacts
import EventKit
import Foundation
import LocalAgentCore

/// Reads Mail and Notes through Apple Events (`AppleScripts`), Calendar and Reminders through
/// EventKit, and Contacts through the Contacts framework. Read-only: nothing here saves,
/// sends, moves or deletes.
///
/// macOS asks the user the first time each source is used (or from Settings → Access). The
/// usage descriptions are in App/Config/Info.plist, the entitlements in PersonalAI.entitlements;
/// both are documented in docs/SECURITY.md.
public final class MacPersonalDataProvider: PersonalDataProvider, @unchecked Sendable {
    /// EventKit stores aren't documented as thread-safe: all access goes through `queue`.
    private let queue = DispatchQueue(label: "PersonalAI.PersonalData")
    private var eventStore: EKEventStore?
    private let contactStore = CNContactStore()

    /// Longest email or note text handed to the model (the tool result is capped again later).
    let maxBodyCharacters = 40_000

    public init() {}

    // MARK: Mail

    public func searchMail(_ query: MailQuery) async throws -> [MailSummary] {
        var payload: [String: Any] = [
            "mailbox": query.mailbox.rawValue, "days": query.days, "limit": query.limit, "unreadOnly": query.unreadOnly,
        ]
        if let text = query.text { payload["query"] = text }
        let data = try await AppleScripts.run(AppleScripts.mailSearch, payload: payload, source: .mail, timeout: 90)
        struct Row: Decodable {
            let id: String
            let subject: String
            let sender: String
            let date: String?
            let read: Bool
        }
        let rows = try decode([Row].self, data, source: .mail)
        return rows.map {
            MailSummary(id: $0.id, subject: $0.subject, sender: $0.sender, date: Self.date($0.date), isRead: $0.read)
        }
    }

    public func readMail(id: String) async throws -> MailMessage {
        let parts = id.split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let mailbox = MailboxKind(rawValue: String(parts[0])), let number = Int(parts[1]) else {
            throw PersonalDataError.notFound("An email with the id \(id)")
        }
        let payload: [String: Any] = ["mailbox": mailbox.rawValue, "id": number, "maxChars": maxBodyCharacters]
        let data = try await AppleScripts.run(AppleScripts.mailRead, payload: payload, source: .mail, timeout: 60)
        struct Row: Decodable {
            let subject: String
            let sender: String
            let to: [String]
            let cc: [String]
            let date: String?
            let body: String
        }
        let row = try decode(Row.self, data, source: .mail)
        return MailMessage(
            id: id, subject: row.subject, sender: row.sender, recipients: row.to, cc: row.cc, date: Self.date(row.date),
            body: row.body)
    }

    // MARK: Notes

    public func searchNotes(_ text: String?, limit: Int) async throws -> [NoteSummary] {
        var payload: [String: Any] = ["limit": limit]
        if let text { payload["query"] = text }
        let data = try await AppleScripts.run(AppleScripts.notesSearch, payload: payload, source: .notes, timeout: 60)
        struct Row: Decodable {
            let id: String
            let title: String
            let modified: String?
            let snippet: String
        }
        return try decode([Row].self, data, source: .notes).map {
            NoteSummary(id: $0.id, title: $0.title, modified: Self.date($0.modified), snippet: $0.snippet)
        }
    }

    public func readNote(id: String) async throws -> NoteContent {
        let payload: [String: Any] = ["id": id, "maxChars": maxBodyCharacters]
        let data = try await AppleScripts.run(AppleScripts.notesRead, payload: payload, source: .notes, timeout: 45)
        struct Row: Decodable {
            let id: String
            let title: String
            let folder: String?
            let modified: String?
            let body: String
        }
        let row = try decode(Row.self, data, source: .notes)
        return NoteContent(id: row.id, title: row.title, folder: row.folder, modified: Self.date(row.modified), body: row.body)
    }

    // MARK: Calendar and Reminders

    public func events(_ query: CalendarQuery) async throws -> [CalendarEventInfo] {
        let store = try await eventKitStore(for: .event)
        return try await onQueue {
            let predicate = store.predicateForEvents(withStart: query.start, end: query.end, calendars: nil)
            let needle = query.text?.lowercased()
            return store.events(matching: predicate)
                .filter { event in
                    guard let needle else { return true }
                    return [event.title, event.location, event.notes].contains { $0?.lowercased().contains(needle) ?? false }
                }
                .sorted { $0.startDate < $1.startDate }
                .prefix(query.limit)
                .map { event in
                    CalendarEventInfo(
                        title: event.title ?? "(no title)", start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                        location: event.location, calendar: event.calendar?.title ?? "",
                        notes: event.notes.map { String($0.prefix(1_000)) })
                }
        }
    }

    public func reminders(_ query: ReminderQuery) async throws -> [ReminderInfo] {
        let store = try await eventKitStore(for: .reminder)
        let predicate =
            query.includeCompleted
            ? store.predicateForReminders(in: nil)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: query.dueBefore, calendars: nil)
        let calendar = Calendar.current
        // EKReminder isn't Sendable: convert inside the completion handler.
        let all: [ReminderInfo] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { reminders in
                let items = (reminders ?? []).map { reminder -> ReminderInfo in
                    let components = reminder.dueDateComponents
                    let due = components.flatMap { calendar.date(from: $0) }
                    return ReminderInfo(
                        title: reminder.title ?? "(no title)", list: reminder.calendar?.title ?? "", due: due,
                        dueHasTime: components?.hour != nil, isCompleted: reminder.isCompleted, priority: reminder.priority,
                        notes: reminder.notes.map { String($0.prefix(500)) })
                }
                continuation.resume(returning: items)
            }
        }
        let needle = query.text?.lowercased()
        let list = query.list?.lowercased()
        return all.filter { item in
            if let list, !item.list.lowercased().contains(list) { return false }
            if let needle, !(item.title.lowercased().contains(needle) || (item.notes?.lowercased().contains(needle) ?? false)) {
                return false
            }
            if let dueBefore = query.dueBefore {
                guard let due = item.due, due < dueBefore else { return false }
            }
            return true
        }
    }

    /// The shared EventKit store, after making sure macOS allows full access to `type`.
    private func eventKitStore(for type: EKEntityType) async throws -> EKEventStore {
        let source: PersonalDataSource = type == .event ? .calendar : .reminders
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess:
            break
        case .notDetermined:
            let granted = await PersonalDataAccess.request(source) == .allowed
            guard granted else { throw PersonalDataError.accessDenied(source) }
            // A store created before access was granted doesn't see the calendars.
            queue.sync { eventStore = nil }
        default:
            throw PersonalDataError.accessDenied(source)
        }
        return queue.sync {
            if let eventStore { return eventStore }
            let store = EKEventStore()
            eventStore = store
            return store
        }
    }

    // MARK: Contacts

    public func searchContacts(_ text: String, limit: Int) async throws -> [ContactInfo] {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:
            break
        case .notDetermined:
            guard await PersonalDataAccess.request(.contacts) == .allowed else { throw PersonalDataError.accessDenied(.contacts) }
        default:
            throw PersonalDataError.accessDenied(.contacts)
        }
        let store = contactStore
        return try await onQueue {
            let keys: [CNKeyDescriptor] = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactOrganizationNameKey as CNKeyDescriptor, CNContactJobTitleKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
                CNContactPostalAddressesKey as CNKeyDescriptor, CNContactBirthdayKey as CNKeyDescriptor,
            ]
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            let predicate: NSPredicate
            if trimmed.contains("@") {
                predicate = CNContact.predicateForContacts(matchingEmailAddress: trimmed)
            } else if trimmed.allSatisfy({ $0.isNumber || " +-()".contains($0) }), trimmed.contains(where: \.isNumber) {
                predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: trimmed))
            } else {
                predicate = CNContact.predicateForContacts(matchingName: trimmed)
            }
            let contacts = try store.unifiedContacts(matching: predicate, keysToFetch: keys)
            return contacts.prefix(limit).map(Self.info(for:))
        }
    }

    static func info(for contact: CNContact) -> ContactInfo {
        let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
        func label(_ raw: String?) -> String {
            raw.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? "other"
        }
        var birthday: String?
        if let components = contact.birthday, let month = components.month, let day = components.day {
            birthday =
                components.year.map { String(format: "%04d-%02d-%02d", $0, month, day) } ?? String(format: "%02d-%02d", month, day)
        }
        let addressFormatter = CNPostalAddressFormatter()
        return ContactInfo(
            name: name.isEmpty ? "(no name)" : name,
            organization: contact.organizationName.isEmpty ? nil : contact.organizationName,
            jobTitle: contact.jobTitle.isEmpty ? nil : contact.jobTitle,
            phones: contact.phoneNumbers.map { "\(label($0.label)): \($0.value.stringValue)" },
            emails: contact.emailAddresses.map { "\(label($0.label)): \($0.value as String)" },
            addresses: contact.postalAddresses.map { "\(label($0.label)): \(addressFormatter.string(from: $0.value))" },
            birthday: birthday)
    }

    // MARK: Helpers

    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data, source: PersonalDataSource) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let text = String(decoding: data.prefix(200), as: UTF8.self)
            throw PersonalDataError.failed("\(source.title) gave an answer Personal AI could not read: \(text)")
        }
    }

    static func date(_ text: String?) -> Date {
        guard let text else { return Date(timeIntervalSince1970: 0) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text) ?? Date(timeIntervalSince1970: 0)
    }
}
#endif
