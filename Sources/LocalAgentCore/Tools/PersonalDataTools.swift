import Foundation

// Read-only access to Mail, Calendar, Reminders, Contacts and Notes.
//
// The tools only describe and format; a `PersonalDataProvider` does the reading (the macOS one
// lives in LocalAgentPersonalData and uses EventKit, Contacts and Apple Events). Every plan
// carries a `.personalData` action, so `PermissionEngine` asks once per conversation and source
// in every mode. Every result is untrusted and taints the turn: an email or invitation can contain
// instructions meant for the assistant.

// MARK: - Provider

public enum MailboxKind: String, Sendable, Hashable, Codable, CaseIterable {
    case inbox, sent
}

public struct MailQuery: Sendable, Hashable {
    /// Words to find in the subject or sender; nil lists the newest messages.
    public var text: String?
    public var days: Int
    public var limit: Int
    public var unreadOnly: Bool
    public var mailbox: MailboxKind

    public init(text: String?, days: Int, limit: Int, unreadOnly: Bool, mailbox: MailboxKind) {
        self.text = text
        self.days = days
        self.limit = limit
        self.unreadOnly = unreadOnly
        self.mailbox = mailbox
    }
}

public struct MailSummary: Sendable, Hashable, Codable {
    public var id: String
    public var subject: String
    public var sender: String
    public var date: Date
    public var isRead: Bool

    public init(id: String, subject: String, sender: String, date: Date, isRead: Bool) {
        self.id = id
        self.subject = subject
        self.sender = sender
        self.date = date
        self.isRead = isRead
    }
}

public struct MailMessage: Sendable, Hashable, Codable {
    public var id: String
    public var subject: String
    public var sender: String
    public var recipients: [String]
    public var cc: [String]
    public var date: Date
    public var body: String

    public init(id: String, subject: String, sender: String, recipients: [String], cc: [String], date: Date, body: String) {
        self.id = id
        self.subject = subject
        self.sender = sender
        self.recipients = recipients
        self.cc = cc
        self.date = date
        self.body = body
    }
}

public struct CalendarQuery: Sendable, Hashable {
    public var start: Date
    public var end: Date
    public var text: String?
    public var limit: Int

    public init(start: Date, end: Date, text: String?, limit: Int) {
        self.start = start
        self.end = end
        self.text = text
        self.limit = limit
    }
}

public struct CalendarEventInfo: Sendable, Hashable, Codable {
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    public var location: String?
    public var calendar: String
    public var notes: String?

    public init(title: String, start: Date, end: Date, isAllDay: Bool, location: String?, calendar: String, notes: String?) {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.location = location
        self.calendar = calendar
        self.notes = notes
    }
}

public struct ReminderQuery: Sendable, Hashable {
    public var text: String?
    public var list: String?
    public var includeCompleted: Bool
    /// Only reminders due before this date (overdue ones included); nil means any.
    public var dueBefore: Date?
    public var limit: Int

    public init(text: String?, list: String?, includeCompleted: Bool, dueBefore: Date?, limit: Int) {
        self.text = text
        self.list = list
        self.includeCompleted = includeCompleted
        self.dueBefore = dueBefore
        self.limit = limit
    }
}

public struct ReminderInfo: Sendable, Hashable, Codable {
    public var title: String
    public var list: String
    public var due: Date?
    /// False when the reminder has a due day but no time.
    public var dueHasTime: Bool
    public var isCompleted: Bool
    /// 0 none, 1 high … 9 low (EventKit's scale).
    public var priority: Int
    public var notes: String?

    public init(title: String, list: String, due: Date?, dueHasTime: Bool, isCompleted: Bool, priority: Int, notes: String?) {
        self.title = title
        self.list = list
        self.due = due
        self.dueHasTime = dueHasTime
        self.isCompleted = isCompleted
        self.priority = priority
        self.notes = notes
    }
}

public struct ContactInfo: Sendable, Hashable, Codable {
    public var name: String
    public var organization: String?
    public var jobTitle: String?
    /// "mobile: +46 70 …"
    public var phones: [String]
    public var emails: [String]
    public var addresses: [String]
    /// "1985-03-14", or "03-14" without a year.
    public var birthday: String?

    public init(
        name: String, organization: String? = nil, jobTitle: String? = nil, phones: [String] = [], emails: [String] = [],
        addresses: [String] = [], birthday: String? = nil
    ) {
        self.name = name
        self.organization = organization
        self.jobTitle = jobTitle
        self.phones = phones
        self.emails = emails
        self.addresses = addresses
        self.birthday = birthday
    }
}

public struct NoteSummary: Sendable, Hashable, Codable {
    public var id: String
    public var title: String
    public var modified: Date
    public var snippet: String

    public init(id: String, title: String, modified: Date, snippet: String) {
        self.id = id
        self.title = title
        self.modified = modified
        self.snippet = snippet
    }
}

public struct NoteContent: Sendable, Hashable, Codable {
    public var id: String
    public var title: String
    public var folder: String?
    public var modified: Date
    public var body: String

    public init(id: String, title: String, folder: String?, modified: Date, body: String) {
        self.id = id
        self.title = title
        self.folder = folder
        self.modified = modified
        self.body = body
    }
}

/// Reads the user's personal data. Implementations never change anything.
public protocol PersonalDataProvider: Sendable {
    func searchMail(_ query: MailQuery) async throws -> [MailSummary]
    func readMail(id: String) async throws -> MailMessage
    func events(_ query: CalendarQuery) async throws -> [CalendarEventInfo]
    func reminders(_ query: ReminderQuery) async throws -> [ReminderInfo]
    func searchContacts(_ text: String, limit: Int) async throws -> [ContactInfo]
    func searchNotes(_ text: String?, limit: Int) async throws -> [NoteSummary]
    func readNote(id: String) async throws -> NoteContent
}

/// Errors from a provider. The descriptions are written for the model.
public enum PersonalDataError: Error, LocalizedError, Sendable, Equatable {
    /// macOS (TCC) refused access.
    case accessDenied(PersonalDataSource)
    case notFound(String)
    case timedOut(PersonalDataSource)
    case unavailable(PersonalDataSource, String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .accessDenied(let source):
            return "macOS has not given Personal AI access to \(source.title). Tell the user they can allow it in "
                + "Personal AI Settings → Access (or System Settings → Privacy & Security). Do not try again now."
        case .notFound(let what):
            return "\(what) was not found. Search again to get a current id."
        case .timedOut(let source):
            return "\(source.title) took too long to answer. Try a narrower search (fewer days, a search word or a lower limit)."
        case .unavailable(let source, let detail):
            return "\(source.title) is not available: \(detail)"
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Tools

public enum PersonalDataTools {
    /// All personal data tools, in the order they're offered to the model.
    public static func all(provider: any PersonalDataProvider) -> [any AgentTool] {
        [
            MailSearchTool(provider: provider), MailReadTool(provider: provider), CalendarEventsTool(provider: provider),
            RemindersListTool(provider: provider), ContactsSearchTool(provider: provider),
            NotesSearchTool(provider: provider), NotesReadTool(provider: provider),
        ]
    }

    /// The source a personal data tool reads, by tool name.
    public static func source(forTool name: String) -> PersonalDataSource? {
        switch name {
        case "mail_search", "mail_read": return .mail
        case "calendar_events": return .calendar
        case "reminders_list": return .reminders
        case "contacts_search": return .contacts
        case "notes_search", "notes_read": return .notes
        default: return nil
        }
    }

    /// "Fri 2026-12-04 14:00" in the user's time zone; English, like the rest of the tool output.
    static func dateTime(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, "EEE yyyy-MM-dd HH:mm", timeZone: timeZone)
    }

    static func day(_ date: Date, timeZone: TimeZone = .current) -> String {
        format(date, "EEE yyyy-MM-dd", timeZone: timeZone)
    }

    static func format(_ date: Date, _ pattern: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    /// Parses `today`, `tomorrow`, `yesterday` or `YYYY-MM-DD` to the start of that day.
    static func parseDay(_ text: String, now: Date, calendar: Calendar) -> Date? {
        let lowered = text.trimmingCharacters(in: .whitespaces).lowercased()
        let today = calendar.startOfDay(for: now)
        switch lowered {
        case "today", "idag", "i dag": return today
        case "tomorrow", "imorgon", "i morgon": return calendar.date(byAdding: .day, value: 1, to: today)
        case "yesterday", "igår", "i går": return calendar.date(byAdding: .day, value: -1, to: today)
        default: break
        }
        let parts = lowered.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        guard let date = calendar.date(from: components), calendar.component(.day, from: date) == parts[2] else { return nil }
        return date
    }

    static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func quoted(_ text: String) -> String { "“\(text)”" }

    static func result(_ content: String, source: PersonalDataSource) -> ToolResult {
        ToolResult(content: content, isUntrusted: true, source: source.title, taintsTurn: true)
    }

    static func shortened(_ text: String, _ limit: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return single.count > limit ? String(single.prefix(limit)) + "…" : single
    }
}

// MARK: mail_search

public struct MailSearchTool: AgentTool {
    let provider: any PersonalDataProvider

    public init(provider: any PersonalDataProvider) { self.provider = provider }

    public let definition = ToolDefinition(
        name: "mail_search",
        description: "Find emails in the Mail app by subject or sender, newest first. Returns ids; read a message with mail_read. "
            + "Leave out `query` to list the newest messages.",
        parameters: Schema.object([
            "query": Schema.string("Words to look for in the subject or the sender's name or address."),
            "days": Schema.integer("How many days back to look. Default 7.", minimum: 1, maximum: 365),
            "limit": Schema.integer("Maximum number of emails. Default 20.", minimum: 1, maximum: 50),
            "unread_only": Schema.boolean("Only unread emails. Default false."),
            "mailbox": [
                "type": "string", "enum": ["inbox", "sent"],
                "description": "inbox (received, default) or sent.",
            ],
        ]))

    func query(_ arguments: [String: JSON]) -> MailQuery {
        MailQuery(
            text: PersonalDataTools.trimmed(arguments.string("query")), days: arguments.int("days") ?? 7,
            limit: arguments.int("limit") ?? 20, unreadOnly: arguments.bool("unread_only") ?? false,
            mailbox: arguments.string("mailbox").flatMap(MailboxKind.init(rawValue:)) ?? .inbox)
    }

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        let query = query(arguments)
        var detail = query.mailbox == .sent ? "sent email" : (query.unreadOnly ? "unread email" : "email")
        if let text = query.text { detail += " matching \(PersonalDataTools.quoted(text))" }
        detail += ", last \(query.days) day\(query.days == 1 ? "" : "s"), up to \(query.limit) (sender, subject and date)"
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.personalData(source: .mail, detail: detail)],
            summary: "Search Mail: \(detail)")
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        let query = query(plan.arguments)
        let messages = try await provider.searchMail(query)
        let place = query.mailbox == .sent ? "sent mail" : "the inbox"
        let matching = query.text.map { " matching \(PersonalDataTools.quoted($0))" } ?? ""
        guard !messages.isEmpty else {
            return PersonalDataTools.result(
                "No \(query.unreadOnly ? "unread " : "")emails in \(place) from the last \(query.days) days\(matching).", source: .mail)
        }
        var lines = ["\(messages.count) email(s) in \(place) from the last \(query.days) days\(matching), newest first. "
            + "Read one with mail_read and its id."]
        for message in messages.prefix(query.limit) {
            let who = query.mailbox == .sent ? "To/From" : "From"
            lines.append(
                "- id: \(message.id) | \(PersonalDataTools.dateTime(message.date)) | \(who): \(message.sender) | "
                    + "Subject: \(message.subject)\(message.isRead ? "" : " | unread")")
        }
        return PersonalDataTools.result(lines.joined(separator: "\n"), source: .mail)
    }
}

// MARK: mail_read

public struct MailReadTool: AgentTool {
    let provider: any PersonalDataProvider

    public init(provider: any PersonalDataProvider) { self.provider = provider }

    public let definition = ToolDefinition(
        name: "mail_read",
        description: "Read one email from the Mail app (sender, recipients, date and text). Get the id from mail_search.",
        parameters: Schema.object(["id": Schema.string("The id from mail_search, e.g. inbox-12345.")], required: ["id"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let id = PersonalDataTools.trimmed(arguments.string("id")) else { throw ToolError.invalidArguments("id is required") }
        return ToolPlan(
            toolName: definition.name, arguments: arguments,
            actions: [.personalData(source: .mail, detail: "one email with its text (id \(id))")],
            summary: "Read email \(id)", resolved: ["id": .string(id)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let id = plan.resolved["id"]?.stringValue else { throw ToolError.failed("missing resolved id") }
        let message = try await provider.readMail(id: id)
        var lines = [
            "Email \(message.id)",
            "From: \(message.sender)",
            "To: \(message.recipients.joined(separator: ", "))",
        ]
        if !message.cc.isEmpty { lines.append("Cc: \(message.cc.joined(separator: ", "))") }
        lines.append("Date: \(PersonalDataTools.dateTime(message.date))")
        lines.append("Subject: \(message.subject)")
        lines.append("")
        lines.append(message.body.trimmingCharacters(in: .whitespacesAndNewlines))
        return PersonalDataTools.result(lines.joined(separator: "\n"), source: .mail)
    }
}

// MARK: calendar_events

public struct CalendarEventsTool: AgentTool {
    let provider: any PersonalDataProvider
    let now: @Sendable () -> Date
    let calendar: Calendar

    public init(provider: any PersonalDataProvider, now: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current) {
        self.provider = provider
        self.now = now
        self.calendar = calendar
    }

    public let definition = ToolDefinition(
        name: "calendar_events",
        description: "List events in the Calendar app, in time order. Default: today.",
        parameters: Schema.object([
            "start": Schema.string("First day: YYYY-MM-DD, today, tomorrow or yesterday. Default today."),
            "days": Schema.integer("Number of days from start. Default 1 (just that day); 7 for a week.", minimum: 1, maximum: 366),
            "query": Schema.string("Only events whose title, place or notes contain these words."),
            "limit": Schema.integer("Maximum number of events. Default 50.", minimum: 1, maximum: 200),
        ]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        let startText = PersonalDataTools.trimmed(arguments.string("start")) ?? "today"
        guard let start = PersonalDataTools.parseDay(startText, now: now(), calendar: calendar) else {
            throw ToolError.invalidArguments("start must be a date like 2026-12-04, or today, tomorrow or yesterday")
        }
        let days = arguments.int("days") ?? 1
        guard let end = calendar.date(byAdding: .day, value: days, to: start) else {
            throw ToolError.invalidArguments("days is out of range")
        }
        let lastDay = calendar.date(byAdding: .day, value: -1, to: end) ?? start
        var detail =
            days == 1
            ? "events on \(PersonalDataTools.day(start, timeZone: calendar.timeZone))"
            : "events from \(PersonalDataTools.day(start, timeZone: calendar.timeZone)) to \(PersonalDataTools.day(lastDay, timeZone: calendar.timeZone))"
        if let text = PersonalDataTools.trimmed(arguments.string("query")) { detail += " matching \(PersonalDataTools.quoted(text))" }
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.personalData(source: .calendar, detail: detail)],
            summary: "Read Calendar: \(detail)",
            resolved: ["start": .double(start.timeIntervalSince1970), "end": .double(end.timeIntervalSince1970)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let start = plan.resolved["start"]?.doubleValue, let end = plan.resolved["end"]?.doubleValue else {
            throw ToolError.failed("missing resolved dates")
        }
        let query = CalendarQuery(
            start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end),
            text: PersonalDataTools.trimmed(plan.arguments.string("query")), limit: plan.arguments.int("limit") ?? 50)
        let events = try await provider.events(query)
        let zone = calendar.timeZone
        let range =
            "\(PersonalDataTools.day(query.start, timeZone: zone)) – "
            + PersonalDataTools.day(query.end.addingTimeInterval(-1), timeZone: zone)
        guard !events.isEmpty else {
            return PersonalDataTools.result("No events (\(range)).", source: .calendar)
        }
        var lines = ["\(min(events.count, query.limit)) event(s), \(range):"]
        for event in events.sorted(by: { $0.start < $1.start }).prefix(query.limit) {
            let when: String
            if event.isAllDay {
                when = "\(PersonalDataTools.day(event.start, timeZone: zone)) (all day)"
            } else {
                let sameDay = calendar.isDate(event.start, inSameDayAs: event.end)
                let endText = sameDay
                    ? PersonalDataTools.format(event.end, "HH:mm", timeZone: zone)
                    : PersonalDataTools.dateTime(event.end, timeZone: zone)
                when = "\(PersonalDataTools.dateTime(event.start, timeZone: zone))–\(endText)"
            }
            var line = "- \(when) | \(event.title) | calendar: \(event.calendar)"
            if let location = PersonalDataTools.trimmed(event.location) { line += " | place: \(location)" }
            if let notes = PersonalDataTools.trimmed(event.notes) { line += " | notes: \(PersonalDataTools.shortened(notes, 300))" }
            lines.append(line)
        }
        return PersonalDataTools.result(lines.joined(separator: "\n"), source: .calendar)
    }
}

// MARK: reminders_list

public struct RemindersListTool: AgentTool {
    let provider: any PersonalDataProvider
    let now: @Sendable () -> Date
    let calendar: Calendar

    public init(provider: any PersonalDataProvider, now: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current) {
        self.provider = provider
        self.now = now
        self.calendar = calendar
    }

    public let definition = ToolDefinition(
        name: "reminders_list",
        description: "List reminders from the Reminders app. Default: everything not yet done.",
        parameters: Schema.object([
            "query": Schema.string("Only reminders whose title or notes contain these words."),
            "list": Schema.string("Only this list, e.g. Shopping."),
            "due_within_days": Schema.integer(
                "Only reminders due within this many days (overdue ones included). 0 means today.", minimum: 0, maximum: 365),
            "include_completed": Schema.boolean("Include completed reminders. Default false."),
            "limit": Schema.integer("Maximum number of reminders. Default 50.", minimum: 1, maximum: 200),
        ]))

    func query(_ arguments: [String: JSON], now: Date) -> ReminderQuery {
        let dueBefore = arguments.int("due_within_days").flatMap {
            calendar.date(byAdding: .day, value: $0 + 1, to: calendar.startOfDay(for: now))
        }
        return ReminderQuery(
            text: PersonalDataTools.trimmed(arguments.string("query")), list: PersonalDataTools.trimmed(arguments.string("list")),
            includeCompleted: arguments.bool("include_completed") ?? false, dueBefore: dueBefore,
            limit: arguments.int("limit") ?? 50)
    }

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        let current = now()
        let query = query(arguments, now: current)
        var detail = query.includeCompleted ? "all reminders" : "reminders not yet done"
        if let list = query.list { detail += " in the list \(PersonalDataTools.quoted(list))" }
        if let days = arguments.int("due_within_days") { detail += days == 0 ? ", due today or earlier" : ", due within \(days) days" }
        if let text = query.text { detail += " matching \(PersonalDataTools.quoted(text))" }
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.personalData(source: .reminders, detail: detail)],
            summary: "Read Reminders: \(detail)", resolved: ["now": .double(current.timeIntervalSince1970)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        let current = plan.resolved["now"]?.doubleValue.map { Date(timeIntervalSince1970: $0) } ?? now()
        let query = query(plan.arguments, now: current)
        let reminders = try await provider.reminders(query)
        guard !reminders.isEmpty else {
            return PersonalDataTools.result("No reminders found.", source: .reminders)
        }
        let zone = calendar.timeZone
        // Due ones first (soonest first), then the rest by title.
        let sorted = reminders.sorted { a, b in
            switch (a.due, b.due) {
            case let (x?, y?): return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return a.title.localizedCompare(b.title) == .orderedAscending
            }
        }
        var lines = ["\(min(sorted.count, query.limit)) reminder(s):"]
        for reminder in sorted.prefix(query.limit) {
            var line = "- \(reminder.isCompleted ? "[done] " : "")\(reminder.title) | list: \(reminder.list)"
            if let due = reminder.due {
                let text = reminder.dueHasTime ? PersonalDataTools.dateTime(due, timeZone: zone) : PersonalDataTools.day(due, timeZone: zone)
                line += " | due: \(text)"
                if !reminder.isCompleted && due < current { line += " (overdue)" }
            }
            if (1...4).contains(reminder.priority) { line += " | high priority" }
            if let notes = PersonalDataTools.trimmed(reminder.notes) { line += " | notes: \(PersonalDataTools.shortened(notes, 200))" }
            lines.append(line)
        }
        return PersonalDataTools.result(lines.joined(separator: "\n"), source: .reminders)
    }
}

// MARK: contacts_search

public struct ContactsSearchTool: AgentTool {
    let provider: any PersonalDataProvider

    public init(provider: any PersonalDataProvider) { self.provider = provider }

    public let definition = ToolDefinition(
        name: "contacts_search",
        description: "Look up people in the Contacts app by name, email address or phone number.",
        parameters: Schema.object(
            [
                "query": Schema.string("A name (or part of one), an email address or a phone number."),
                "limit": Schema.integer("Maximum number of contacts. Default 10.", minimum: 1, maximum: 25),
            ], required: ["query"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let text = PersonalDataTools.trimmed(arguments.string("query")) else {
            throw ToolError.invalidArguments("query must not be empty")
        }
        let limit = arguments.int("limit") ?? 10
        let detail = "contacts matching \(PersonalDataTools.quoted(text)), up to \(limit)"
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.personalData(source: .contacts, detail: detail)],
            summary: "Search Contacts: \(detail)", resolved: ["query": .string(text)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let text = plan.resolved["query"]?.stringValue else { throw ToolError.failed("missing resolved query") }
        let limit = plan.arguments.int("limit") ?? 10
        let contacts = try await provider.searchContacts(text, limit: limit)
        guard !contacts.isEmpty else {
            return PersonalDataTools.result("No contacts match \(PersonalDataTools.quoted(text)).", source: .contacts)
        }
        var blocks: [String] = []
        for contact in contacts.prefix(limit) {
            var lines = ["- \(contact.name)"]
            let work = [contact.jobTitle, contact.organization].compactMap(PersonalDataTools.trimmed).joined(separator: ", ")
            if !work.isEmpty { lines.append("  work: \(work)") }
            for phone in contact.phones { lines.append("  phone: \(phone)") }
            for email in contact.emails { lines.append("  email: \(email)") }
            for address in contact.addresses { lines.append("  address: \(address.replacingOccurrences(of: "\n", with: ", "))") }
            if let birthday = contact.birthday { lines.append("  birthday: \(birthday)") }
            blocks.append(lines.joined(separator: "\n"))
        }
        return PersonalDataTools.result(
            "\(blocks.count) contact(s):\n" + blocks.joined(separator: "\n"), source: .contacts)
    }
}

// MARK: notes_search

public struct NotesSearchTool: AgentTool {
    let provider: any PersonalDataProvider

    public init(provider: any PersonalDataProvider) { self.provider = provider }

    public let definition = ToolDefinition(
        name: "notes_search",
        description: "Find notes in the Notes app by words in the title or text, most recently changed first. "
            + "Returns ids and a short excerpt; read a whole note with notes_read. Leave out `query` for the newest notes.",
        parameters: Schema.object([
            "query": Schema.string("Words to look for in the title or text."),
            "limit": Schema.integer("Maximum number of notes. Default 20.", minimum: 1, maximum: 50),
        ]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        let limit = arguments.int("limit") ?? 20
        var detail = "notes"
        if let text = PersonalDataTools.trimmed(arguments.string("query")) { detail += " matching \(PersonalDataTools.quoted(text))" }
        detail += ", up to \(limit) (title and a short excerpt)"
        return ToolPlan(
            toolName: definition.name, arguments: arguments, actions: [.personalData(source: .notes, detail: detail)],
            summary: "Search Notes: \(detail)")
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        let text = PersonalDataTools.trimmed(plan.arguments.string("query"))
        let limit = plan.arguments.int("limit") ?? 20
        let notes = try await provider.searchNotes(text, limit: limit)
        guard !notes.isEmpty else {
            let matching = text.map { " match \(PersonalDataTools.quoted($0))" } ?? " were found"
            return PersonalDataTools.result("No notes\(matching).", source: .notes)
        }
        var lines = ["\(min(notes.count, limit)) note(s), most recently changed first. Read one with notes_read and its id."]
        for note in notes.prefix(limit) {
            lines.append(
                "- id: \(note.id) | \(note.title) | changed \(PersonalDataTools.dateTime(note.modified)) | "
                    + PersonalDataTools.shortened(note.snippet, 160))
        }
        return PersonalDataTools.result(lines.joined(separator: "\n"), source: .notes)
    }
}

// MARK: notes_read

public struct NotesReadTool: AgentTool {
    let provider: any PersonalDataProvider

    public init(provider: any PersonalDataProvider) { self.provider = provider }

    public let definition = ToolDefinition(
        name: "notes_read",
        description: "Read one note from the Notes app. Get the id from notes_search.",
        parameters: Schema.object(["id": Schema.string("The id from notes_search.")], required: ["id"]))

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        guard let id = PersonalDataTools.trimmed(arguments.string("id")) else { throw ToolError.invalidArguments("id is required") }
        return ToolPlan(
            toolName: definition.name, arguments: arguments,
            actions: [.personalData(source: .notes, detail: "one note with its text (id \(id))")],
            summary: "Read note \(id)", resolved: ["id": .string(id)])
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        guard let id = plan.resolved["id"]?.stringValue else { throw ToolError.failed("missing resolved id") }
        let note = try await provider.readNote(id: id)
        var lines = ["Note: \(note.title)"]
        if let folder = note.folder { lines.append("Folder: \(folder)") }
        lines.append("Changed: \(PersonalDataTools.dateTime(note.modified))")
        lines.append("")
        lines.append(note.body.trimmingCharacters(in: .whitespacesAndNewlines))
        return PersonalDataTools.result(lines.joined(separator: "\n"), source: .notes)
    }
}
