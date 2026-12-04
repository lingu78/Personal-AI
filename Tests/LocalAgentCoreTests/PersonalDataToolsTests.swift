import Foundation
import XCTest

@testable import LocalAgentCore

/// In-memory personal data with the same filtering rules as the macOS provider.
final class MockPersonalDataProvider: PersonalDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    var messages: [MailMessage] = []
    var events: [CalendarEventInfo] = []
    var reminderItems: [ReminderInfo] = []
    var contacts: [ContactInfo] = []
    var notes: [NoteContent] = []
    var denied: Set<PersonalDataSource> = []
    private var _mailQueries: [MailQuery] = []
    private var _calendarQueries: [CalendarQuery] = []
    private var _reminderQueries: [ReminderQuery] = []

    var mailQueries: [MailQuery] { lock.withLock { _mailQueries } }
    var calendarQueries: [CalendarQuery] { lock.withLock { _calendarQueries } }
    var reminderQueries: [ReminderQuery] { lock.withLock { _reminderQueries } }

    func check(_ source: PersonalDataSource) throws {
        if denied.contains(source) { throw PersonalDataError.accessDenied(source) }
    }

    func searchMail(_ query: MailQuery) async throws -> [MailSummary] {
        try check(.mail)
        lock.withLock { _mailQueries.append(query) }
        return messages.filter { message in
            guard let text = query.text?.lowercased() else { return true }
            return message.subject.lowercased().contains(text) || message.sender.lowercased().contains(text)
        }
        .map { MailSummary(id: $0.id, subject: $0.subject, sender: $0.sender, date: $0.date, isRead: false) }
    }

    func readMail(id: String) async throws -> MailMessage {
        try check(.mail)
        guard let message = messages.first(where: { $0.id == id }) else { throw PersonalDataError.notFound("Email \(id)") }
        return message
    }

    func events(_ query: CalendarQuery) async throws -> [CalendarEventInfo] {
        try check(.calendar)
        lock.withLock { _calendarQueries.append(query) }
        return events.filter { $0.end > query.start && $0.start < query.end }
    }

    func reminders(_ query: ReminderQuery) async throws -> [ReminderInfo] {
        try check(.reminders)
        lock.withLock { _reminderQueries.append(query) }
        return reminderItems.filter { query.includeCompleted || !$0.isCompleted }
    }

    func searchContacts(_ text: String, limit: Int) async throws -> [ContactInfo] {
        try check(.contacts)
        return contacts.filter { $0.name.lowercased().contains(text.lowercased()) }
    }

    func searchNotes(_ text: String?, limit: Int) async throws -> [NoteSummary] {
        try check(.notes)
        return notes.filter { note in text.map { note.title.contains($0) || note.body.contains($0) } ?? true }
            .map { NoteSummary(id: $0.id, title: $0.title, modified: $0.modified, snippet: $0.body) }
    }

    func readNote(id: String) async throws -> NoteContent {
        try check(.notes)
        guard let note = notes.first(where: { $0.id == id }) else { throw PersonalDataError.notFound("Note \(id)") }
        return note
    }
}

final class PersonalDataToolsTests: XCTestCase {
    let provider = MockPersonalDataProvider()
    let context = ToolContext(conversationID: "test", workspace: nil)
    var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Stockholm") ?? .current
        return calendar
    }()
    /// Friday 2026-12-04 10:00 in Stockholm.
    let now = Date(timeIntervalSince1970: 1_796_374_800)

    func runTool(_ tool: any AgentTool, _ arguments: [String: JSON]) async throws -> (ToolPlan, ToolResult) {
        let validated = try ArgumentValidator.validate(arguments, schema: tool.definition.parameters)
        let plan = try await tool.plan(arguments: validated, context: context)
        let result = try await tool.execute(plan, context: context) { _ in }
        return (plan, result)
    }

    func source(of plan: ToolPlan) -> PersonalDataSource? {
        guard case .personalData(let source, _)? = plan.actions.first, plan.actions.count == 1 else { return nil }
        return source
    }

    func testToolsAreRegisteredOnlyWithAProvider() async {
        let without = await ToolRegistry.builtIn().names
        XCTAssertFalse(without.contains("mail_search"))
        let with = await ToolRegistry.builtIn(personalData: provider).names
        for name in ["mail_search", "mail_read", "calendar_events", "reminders_list", "contacts_search", "notes_search", "notes_read"] {
            XCTAssertTrue(with.contains(name), name)
        }
    }

    func testEveryToolPlansOnePersonalDataActionAndReturnsUntrustedTaintedData() async throws {
        provider.messages = [
            MailMessage(
                id: "inbox-1", subject: "Trip to Rome", sender: "Anna <anna@example.com>", recipients: ["me@example.com"],
                cc: [], date: now, body: "See you at 9.")
        ]
        provider.notes = [NoteContent(id: "note-1", title: "Shopping", folder: "Notes", modified: now, body: "Milk, bread")]
        provider.contacts = [ContactInfo(name: "Anna Svensson", phones: ["mobile: +46 70 123 45 67"])]
        let cases: [(any AgentTool, [String: JSON], PersonalDataSource)] = [
            (MailSearchTool(provider: provider), ["query": "rome"], .mail),
            (MailReadTool(provider: provider), ["id": "inbox-1"], .mail),
            (CalendarEventsTool(provider: provider, now: { [now] in now }, calendar: calendar), [:], .calendar),
            (RemindersListTool(provider: provider, now: { [now] in now }, calendar: calendar), [:], .reminders),
            (ContactsSearchTool(provider: provider), ["query": "anna"], .contacts),
            (NotesSearchTool(provider: provider), ["query": "Milk"], .notes),
            (NotesReadTool(provider: provider), ["id": "note-1"], .notes),
        ]
        for (tool, arguments, expected) in cases {
            let (plan, result) = try await runTool(tool, arguments)
            XCTAssertEqual(source(of: plan), expected, tool.name)
            XCTAssertFalse(result.isError, tool.name)
            XCTAssertTrue(result.isUntrusted, tool.name)
            XCTAssertTrue(result.taintsTurn, tool.name)
            XCTAssertEqual(result.source, expected.title)
        }
    }

    func testMailSearchDefaultsAndPlanDetail() async throws {
        provider.messages = [
            MailMessage(id: "inbox-9", subject: "Faktura december", sender: "Shop <a@shop.se>", recipients: [], cc: [], date: now, body: "")
        ]
        let (plan, result) = try await runTool(MailSearchTool(provider: provider), ["query": " faktura ", "days": "30"])
        XCTAssertEqual(provider.mailQueries.last, MailQuery(text: "faktura", days: 30, limit: 20, unreadOnly: false, mailbox: .inbox))
        guard case .personalData(_, let detail)? = plan.actions.first else { return XCTFail() }
        XCTAssertTrue(detail.contains("“faktura”"), detail)
        XCTAssertTrue(detail.contains("last 30 days"), detail)
        XCTAssertTrue(result.content.contains("id: inbox-9"))
        XCTAssertTrue(result.content.contains("Subject: Faktura december"))
        XCTAssertTrue(result.content.contains("unread"))
    }

    func testArgumentValidation() {
        let search = MailSearchTool(provider: provider).definition.parameters
        XCTAssertThrowsError(try ArgumentValidator.validate(["days": 0], schema: search))
        XCTAssertThrowsError(try ArgumentValidator.validate(["limit": 500], schema: search))
        XCTAssertThrowsError(try ArgumentValidator.validate(["mailbox": "trash"], schema: search))
        XCTAssertThrowsError(try ArgumentValidator.validate([:], schema: MailReadTool(provider: provider).definition.parameters))
        XCTAssertThrowsError(try ArgumentValidator.validate([:], schema: ContactsSearchTool(provider: provider).definition.parameters))
        XCTAssertNoThrow(try ArgumentValidator.validate([:], schema: search))
    }

    func testEmptyQueriesAndBadDatesAreRejectedAtPlanning() async {
        do {
            _ = try await ContactsSearchTool(provider: provider).plan(arguments: ["query": "   "], context: context)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("query"))
        }
        let tool = CalendarEventsTool(provider: provider, now: { [now] in now }, calendar: calendar)
        for bad in ["next week", "2026-02-30", "2026-13-01"] {
            do {
                _ = try await tool.plan(arguments: ["start": .string(bad)], context: context)
                XCTFail("expected an error for \(bad)")
            } catch {}
        }
    }

    func testCalendarRangeAndFormatting() async throws {
        let tool = CalendarEventsTool(provider: provider, now: { [now] in now }, calendar: calendar)
        let meetingStart = now.addingTimeInterval(4 * 3600)  // 14:00
        provider.events = [
            CalendarEventInfo(
                title: "Dentist", start: meetingStart, end: meetingStart.addingTimeInterval(1800), isAllDay: false,
                location: "Storgatan 1", calendar: "Home", notes: nil)
        ]
        let (plan, result) = try await runTool(tool, ["start": "tomorrow", "days": 7])
        let query = try XCTUnwrap(provider.calendarQueries.last)
        XCTAssertEqual(PersonalDataTools.day(query.start, timeZone: calendar.timeZone), "Sat 2026-12-05")
        XCTAssertEqual(query.end.timeIntervalSince(query.start), 7 * 86_400)
        guard case .personalData(_, let detail)? = plan.actions.first else { return XCTFail() }
        XCTAssertEqual(detail, "events from Sat 2026-12-05 to Fri 2026-12-11")
        XCTAssertEqual(result.content, "No events (Sat 2026-12-05 – Fri 2026-12-11).")

        let (_, today) = try await runTool(tool, [:])
        XCTAssertTrue(today.content.contains("Fri 2026-12-04 14:00–14:30 | Dentist | calendar: Home | place: Storgatan 1"), today.content)
    }

    func testRemindersDueFilterAndOverdueMarker() async throws {
        let tool = RemindersListTool(provider: provider, now: { [now] in now }, calendar: calendar)
        provider.reminderItems = [
            ReminderInfo(title: "Pay rent", list: "Home", due: now.addingTimeInterval(-86_400), dueHasTime: false, isCompleted: false, priority: 1, notes: nil),
            ReminderInfo(title: "Old task", list: "Home", due: nil, dueHasTime: false, isCompleted: true, priority: 0, notes: nil),
        ]
        let (_, result) = try await runTool(tool, ["due_within_days": 0])
        let query = try XCTUnwrap(provider.reminderQueries.last)
        XCTAssertEqual(query.dueBefore.map { PersonalDataTools.day($0, timeZone: calendar.timeZone) }, "Sat 2026-12-05")
        XCTAssertFalse(query.includeCompleted)
        XCTAssertTrue(result.content.contains("Pay rent | list: Home | due: Thu 2026-12-03 (overdue) | high priority"), result.content)
        XCTAssertFalse(result.content.contains("Old task"))
    }

    func testAccessDeniedTellsTheModelNotToRetry() async throws {
        provider.denied = [.calendar]
        let tool = CalendarEventsTool(provider: provider, now: { [now] in now }, calendar: calendar)
        let plan = try await tool.plan(arguments: [:], context: context)
        do {
            _ = try await tool.execute(plan, context: context) { _ in }
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? PersonalDataError, .accessDenied(.calendar))
            XCTAssertTrue(error.localizedDescription.contains("Do not try again"))
            XCTAssertTrue(error.localizedDescription.contains("Settings → Access"))
        }
    }

    func testDayParsing() {
        XCTAssertEqual(PersonalDataTools.parseDay("today", now: now, calendar: calendar), calendar.startOfDay(for: now))
        XCTAssertEqual(
            PersonalDataTools.parseDay("2027-01-31", now: now, calendar: calendar).map { PersonalDataTools.day($0, timeZone: calendar.timeZone) },
            "Sun 2027-01-31")
        XCTAssertNil(PersonalDataTools.parseDay("31/01/2027", now: now, calendar: calendar))
    }
}
