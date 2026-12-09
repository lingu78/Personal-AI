import Foundation
import XCTest

@testable import LocalAgentCore

/// Records tasks saved through `schedule_task`.
actor RecordingScheduler: TaskScheduling {
    private(set) var added: [ScheduledTask] = []

    func add(_ task: ScheduledTask) async throws {
        added.append(task)
    }
}

// MARK: - When tasks run

final class TaskScheduleTests: XCTestCase {
    /// Stockholm, for the daylight saving tests.
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Stockholm") ?? .current
        return calendar
    }()

    let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, in calendar: Calendar? = nil) throws -> Date {
        try XCTUnwrap((calendar ?? self.calendar).date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
    }

    func time(_ text: String) throws -> TimeOfDay {
        try XCTUnwrap(TimeOfDay(parsing: text))
    }

    func testTimeParsing() throws {
        XCTAssertEqual(try time("7:00").text, "07:00")
        XCTAssertEqual(try time("07:00").text, "07:00")
        XCTAssertEqual(try time("21.30").text, "21:30")
        XCTAssertEqual(try time("7").text, "07:00")
        for bad in ["24:00", "7:60", "seven", "", "7:00:00", "-1", "7:", ":30", "7::30", "123"] {
            XCTAssertNil(TimeOfDay(parsing: bad), bad)
        }
    }

    func testScheduleSortsTimesAndEmptyDaysMeanEveryDay() throws {
        let schedule = TaskSchedule(times: [try time("21:00"), try time("07:00"), try time("7:00")], weekdays: [])
        XCTAssertEqual(schedule.times.map(\.text), ["07:00", "21:00"])
        XCTAssertTrue(schedule.isEveryDay)
        XCTAssertEqual(schedule.summary, "every day at 07:00, 21:00")
        XCTAssertEqual(
            TaskSchedule(times: [try time("08:00")], weekdays: Weekday.workdays).summary, "on weekdays at 08:00")
    }

    func testNextOccurrenceLaterTodayThenTomorrow() throws {
        let schedule = TaskSchedule(times: [try time("07:00"), try time("21:00")])
        XCTAssertEqual(schedule.nextOccurrence(after: try date(2026, 12, 3, 12, 0), calendar: calendar), try date(2026, 12, 3, 21, 0))
        XCTAssertEqual(schedule.nextOccurrence(after: try date(2026, 12, 3, 22, 0), calendar: calendar), try date(2026, 12, 4, 7, 0))
        // Exactly at a scheduled moment, the next one is the following moment.
        XCTAssertEqual(schedule.nextOccurrence(after: try date(2026, 12, 3, 21, 0), calendar: calendar), try date(2026, 12, 4, 7, 0))
    }

    func testWeekdaysAreRespected() throws {
        // 2026-12-04 is a Friday.
        let schedule = TaskSchedule(times: [try time("08:00")], weekdays: Weekday.workdays)
        XCTAssertEqual(schedule.nextOccurrence(after: try date(2026, 12, 4, 9, 0), calendar: calendar), try date(2026, 12, 7, 8, 0))
        XCTAssertNil(
            schedule.dueRun(now: try date(2026, 12, 5, 8, 5), since: try date(2026, 12, 4, 9, 0), calendar: calendar),
            "nothing is due on Saturday")
        let friday = TaskSchedule(times: [try time("16:00")], weekdays: [.friday])
        XCTAssertEqual(friday.nextOccurrence(after: try date(2026, 12, 4, 17, 0), calendar: calendar), try date(2026, 12, 11, 16, 0))
    }

    func testMissedRunIsCaughtUpWithinThreeHours() throws {
        let schedule = TaskSchedule(times: [try time("07:00"), try time("21:00")])
        let lastRun = try date(2026, 12, 3, 21, 0)
        // The Mac slept through 07:00 and woke at 08:30: run the 07:00 task now.
        XCTAssertEqual(schedule.dueRun(now: try date(2026, 12, 4, 8, 30), since: lastRun, calendar: calendar), try date(2026, 12, 4, 7, 0))
        // Woke at 10:30: too late, wait for 21:00.
        XCTAssertNil(schedule.dueRun(now: try date(2026, 12, 4, 10, 30), since: lastRun, calendar: calendar))
    }

    func testAMomentRunsOnlyOnce() throws {
        let schedule = TaskSchedule(times: [try time("07:00")])
        let ranAt = try date(2026, 12, 4, 7, 0).addingTimeInterval(5)
        XCTAssertNil(schedule.dueRun(now: try date(2026, 12, 4, 7, 30), since: ranAt, calendar: calendar))
        XCTAssertEqual(
            schedule.dueRun(now: try date(2026, 12, 5, 7, 0), since: ranAt, calendar: calendar), try date(2026, 12, 5, 7, 0))
    }

    func testTaskCreatedAfterTodaysTimeStartsTomorrow() throws {
        var task = ScheduledTask(
            title: "Calendar", prompt: "Summarize", schedule: TaskSchedule(times: [try time("07:00")]),
            access: .personalData([.calendar]), createdAt: try date(2026, 12, 4, 7, 30))
        XCTAssertNil(task.dueRun(now: try date(2026, 12, 4, 8, 0), calendar: calendar))
        XCTAssertEqual(task.dueRun(now: try date(2026, 12, 5, 7, 1), calendar: calendar), try date(2026, 12, 5, 7, 0))
        task.enabled = false
        XCTAssertNil(task.dueRun(now: try date(2026, 12, 5, 7, 1), calendar: calendar), "paused tasks never run")
        XCTAssertNil(task.nextRun(after: try date(2026, 12, 5, 7, 1), calendar: calendar))
    }

    /// 2026-03-29: Stockholm clocks jump from 02:00 to 03:00. A 02:30 task runs at 03:00 that night,
    /// and a 07:00 task still runs at 07:00 local time.
    func testSpringForward() throws {
        let night = TaskSchedule(times: [try time("02:30")])
        let threeCEST = try date(2026, 3, 29, 1, 0, in: utc)
        XCTAssertEqual(night.lastOccurrence(atOrBefore: threeCEST.addingTimeInterval(600), calendar: calendar), threeCEST)
        let morning = TaskSchedule(times: [try time("07:00")])
        let saturday = try date(2026, 3, 28, 7, 0)
        let sunday = try XCTUnwrap(morning.nextOccurrence(after: saturday, calendar: calendar))
        XCTAssertEqual(sunday, try date(2026, 3, 29, 7, 0))
        XCTAssertEqual(sunday.timeIntervalSince(saturday), 23 * 3_600)
    }

    /// 2026-10-25: clocks go back from 03:00 to 02:00, so 02:30 happens twice. The task runs once.
    func testFallBackRunsOnce() throws {
        let night = TaskSchedule(times: [try time("02:30")])
        let first = try date(2026, 10, 25, 0, 30, in: utc)  // 02:30 CEST
        let second = try date(2026, 10, 25, 1, 30, in: utc)  // 02:30 CET
        XCTAssertEqual(
            night.dueRun(now: first.addingTimeInterval(60), since: try date(2026, 10, 24, 3, 0), calendar: calendar), first)
        XCTAssertNil(night.dueRun(now: second.addingTimeInterval(60), since: first.addingTimeInterval(5), calendar: calendar))
    }

    func testWebsiteNormalization() {
        XCTAssertEqual(TaskAccess.normalizedSite("https://www.SMHI.se/vader?x=1"), "smhi.se")
        XCTAssertEqual(TaskAccess.normalizedSite("*.yr.no"), "yr.no")
        XCTAssertEqual(TaskAccess.normalizedSite("news.example.com:443"), "news.example.com")
        for bad in ["localhost", "192.168.1.10", "10.0.0.1", "intranet", "exa mple.com", ".com", "", "user@"] {
            XCTAssertNil(TaskAccess.normalizedSite(bad), bad)
        }
    }

    func testNotificationTextDropsMarkdown() {
        let answer = "## Today\n\n- **Dentist** at 10:30\n- Lunch with `Anna`\n\n| a | b |"
        XCTAssertEqual(ScheduledRun.notificationText(from: answer), "Today Dentist at 10:30 Lunch with Anna")
        let long = String(repeating: "word ", count: 100)
        let text = ScheduledRun.notificationText(from: long, limit: 50)
        XCTAssertEqual(text.count, 50)
        XCTAssertTrue(text.hasSuffix("…"))
    }
}

// MARK: - schedule_task

final class ScheduleTaskToolTests: XCTestCase {
    let context = ToolContext(conversationID: "test", workspace: nil)

    func arguments(_ extra: [String: JSON] = [:]) -> [String: JSON] {
        var arguments: [String: JSON] = [
            "title": .string("Morning calendar"),
            "instructions": .string("Summarize today's calendar."),
            "times": .array([.string("21:00"), .string("7:00")]),
        ]
        arguments.merge(extra) { $1 }
        return arguments
    }

    func assertInvalid(_ arguments: [String: JSON], mentions text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ScheduleTaskTool.task(from: arguments), file: file, line: line) { error in
            XCTAssertTrue("\(error)".contains(text), "\(error)", file: file, line: line)
        }
    }

    func testValidArguments() throws {
        let task = try ScheduleTaskTool.task(
            from: arguments(["days": .array([.string("friday"), .string("Monday")]), "reads": .array([.string("mail"), .string("calendar")])]))
        XCTAssertEqual(task.title, "Morning calendar")
        XCTAssertEqual(task.schedule.times.map(\.text), ["07:00", "21:00"])
        XCTAssertEqual(task.schedule.weekdays, [.monday, .friday])
        XCTAssertEqual(task.access, .personalData([.mail, .calendar]))
        XCTAssertTrue(task.enabled)
        XCTAssertTrue(task.notify)
    }

    func testWebsitesAreNormalized() throws {
        let task = try ScheduleTaskTool.task(
            from: arguments(["websites": .array([.string("https://www.smhi.se/vader"), .string("yr.no"), .string("SMHI.se")])]))
        XCTAssertEqual(task.access, .websites(["smhi.se", "yr.no"]))
    }

    func testNoAppsAndNoSitesReadsOnlyFiles() throws {
        XCTAssertEqual(try ScheduleTaskTool.task(from: arguments()).access, .personalData([]))
    }

    func testInvalidArguments() {
        assertInvalid(arguments(["title": .string("  ")]), mentions: "title")
        assertInvalid(arguments(["instructions": .string("")]), mentions: "instructions")
        assertInvalid(arguments(["times": .array([])]), mentions: "times")
        assertInvalid(arguments(["times": .array([.string("25:00")])]), mentions: "25:00")
        assertInvalid(arguments(["times": .array((0..<13).map { .string("\($0 + 6):00") })]), mentions: "1 to 12")
        assertInvalid(
            arguments(["reads": .array([.string("mail")]), "websites": .array([.string("smhi.se")])]), mentions: "not both")
        assertInvalid(arguments(["websites": .array([.string("192.168.0.1")])]), mentions: "public website")
    }

    func testPlanDescribesEverythingThatIsSaved() async throws {
        let tool = ScheduleTaskTool(scheduler: RecordingScheduler())
        let plan = try await tool.plan(arguments: arguments(["reads": .array([.string("calendar")])]), context: context)
        XCTAssertEqual(
            plan.actions,
            [
                .scheduleTask(
                    title: "Morning calendar", schedule: "every day at 07:00, 21:00",
                    access: "reads Calendar and files in the home folder", instructions: "Summarize today's calendar.")
            ])
        guard case .text(let preview) = plan.preview else { return XCTFail("expected a text preview") }
        XCTAssertTrue(preview.contains("Summarize today's calendar."))
        XCTAssertTrue(preview.contains("every day at 07:00, 21:00"))
    }

    func testExecuteSavesTheTask() async throws {
        let scheduler = RecordingScheduler()
        let tool = ScheduleTaskTool(scheduler: scheduler)
        let plan = try await tool.plan(arguments: arguments(), context: context)
        let result = try await tool.execute(plan, context: context) { _ in }
        let added = await scheduler.added
        XCTAssertEqual(added.map(\.title), ["Morning calendar"])
        XCTAssertTrue(result.content.contains("Saved"))
    }

    func testOnlyRegisteredWithAScheduler() async {
        let without = await ToolRegistry.builtIn().allTools().map(\.name)
        XCTAssertFalse(without.contains("schedule_task"))
        let with = await ToolRegistry.builtIn(scheduler: RecordingScheduler()).allTools().map(\.name)
        XCTAssertTrue(with.contains("schedule_task"))
    }
}

// MARK: - Permissions

final class ScheduleTaskPermissionTests: XCTestCase {
    let engine = PermissionEngine()
    let action = PlannedAction.scheduleTask(
        title: "Calendar", schedule: "every day at 07:00", access: "reads Calendar", instructions: "Summarize")

    func context(_ mode: PermissionMode, untrusted: Bool = false, personal: Bool = false) -> PermissionContext {
        PermissionContext(
            mode: mode, workspace: nil,
            allowRules: [AllowRule(kind: .tool, pattern: "schedule_task"), AllowRule(kind: .shell, pattern: "schedule_task")],
            untrustedContentInTurn: untrusted, personalDataInTurn: personal)
    }

    /// Asks in every mode, Auto included, never offers "Always Allow", and rules don't skip it.
    func testAlwaysAsksWithoutRule() {
        for mode in PermissionMode.allCases {
            guard case .ask(_, let dangers, let rule) = engine.evaluate(action, context: context(mode)) else {
                return XCTFail("schedule_task must ask in \(mode)")
            }
            XCTAssertTrue(dangers.isEmpty)
            XCTAssertNil(rule)
        }
    }

    func testFlaggedAfterUntrustedOrPersonalContent() {
        for (untrusted, personal) in [(true, false), (false, true)] {
            guard case .ask(_, let dangers, let rule) = engine.evaluate(action, context: context(.auto, untrusted: untrusted, personal: personal))
            else { return XCTFail("expected ask") }
            XCTAssertEqual(dangers.map(\.kind), [.scheduledAfterUntrustedContent])
            XCTAssertNil(rule)
        }
    }

    func testWebTaskContextAllowsOnlyListedSites() {
        let context = ScheduledRun.permissionContext(
            for: .websites(["smhi.se"]), searchHosts: ["html.duckduckgo.com"], protectedDirectories: [])
        XCTAssertTrue(context.unattended)
        let allowed = ["https://smhi.se/", "https://www.smhi.se/vader", "https://html.duckduckgo.com/html?q=x"]
        for url in allowed {
            guard case .allow = engine.evaluate(.network(url: url), context: context) else { return XCTFail("\(url) should be allowed") }
        }
        for url in ["https://evil.example/", "https://notsmhi.se/", "http://192.168.1.1/"] {
            guard case .ask = engine.evaluate(.network(url: url), context: context) else { return XCTFail("\(url) should ask") }
        }
    }

    func testPersonalTaskContextApprovesOnlyChosenSources() {
        let context = ScheduledRun.permissionContext(for: .personalData([.calendar]), searchHosts: [], protectedDirectories: [])
        XCTAssertTrue(context.unattended)
        XCTAssertEqual(context.approvedPersonalData, [.calendar])
        XCTAssertTrue(context.allowRules.isEmpty)
        guard case .allow = engine.evaluate(.personalData(source: .calendar, detail: "today"), context: context) else {
            return XCTFail("calendar should be allowed")
        }
        guard case .ask = engine.evaluate(.personalData(source: .mail, detail: "inbox"), context: context) else {
            return XCTFail("mail wasn't chosen")
        }
    }

    func testToolSetsNeverMix() {
        let personal = ScheduledRun.allowedToolNames(for: .personalData(PersonalDataSource.allCases))
        XCTAssertFalse(personal.contains("fetch_url"))
        XCTAssertFalse(personal.contains("web_search"))
        let web = ScheduledRun.allowedToolNames(for: .websites(["smhi.se"]))
        XCTAssertEqual(web, ["fetch_url", "web_search"])
        for names in [personal, web] {
            for forbidden in ["write_file", "edit_file", "run_shell", "schedule_task"] {
                XCTAssertFalse(names.contains(forbidden), forbidden)
            }
        }
    }
}

// MARK: - Unattended runs

final class ScheduledRunTests: XCTestCase {
    var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("scheduled-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        home = PathPolicy.canonicalize(home.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    func call(_ name: String, _ arguments: String) -> String {
        "<tool_call>{\"name\": \"\(name)\", \"arguments\": \(arguments)}</tool_call>"
    }

    func run(
        _ task: ScheduledTask, script: [String], registry fullRegistry: ToolRegistry, filtered: Bool = true,
        http: any HTTPClient = FakeHTTPClient(pages: [:])
    ) async throws -> (events: [AgentEvent], audit: [AuditEntry], engine: MockEngine, approver: RecordingApprover, tools: [String]) {
        let engine = MockEngine(script: script)
        let registry = filtered ? await ScheduledRun.registry(for: task.access, from: fullRegistry) : fullRegistry
        let audit = MemoryAuditLog()
        let approver = RecordingApprover { _ in .allowOnce }
        let loop = AgentLoop(
            engine: engine, registry: registry, executor: ToolExecutor(registry: registry, audit: audit), approver: approver)
        let request = ScheduledRun.request(
            for: task, conversationID: "task", startedAt: Date(), options: GenerationOptions(), maxIterations: 8,
            contextLength: 32_768, toolContext: ToolContext(conversationID: "task", workspace: nil, homeDirectory: home, http: http),
            permissionContext: ScheduledRun.permissionContext(
                for: task.access, searchHosts: [], homeDirectory: home, protectedDirectories: []))
        var events: [AgentEvent] = []
        for try await event in loop.run(request) { events.append(event) }
        return (events, await audit.entries, engine, approver, await registry.allTools().map(\.name).sorted())
    }

    func records(_ events: [AgentEvent]) -> [ToolCallRecord] {
        events.compactMap { if case .toolMessage(_, let record) = $0 { return record } else { return nil } }
    }

    func task(_ access: TaskAccess) -> ScheduledTask {
        ScheduledTask(
            title: "Morning", prompt: "Summarize today.", schedule: TaskSchedule(times: [TimeOfDay(hour: 7, minute: 0)].compactMap { $0 }),
            access: access)
    }

    func testCalendarTaskReadsTheCalendarWithoutAsking() async throws {
        let data = MockPersonalDataProvider()
        let now = Date()
        data.events = [
            CalendarEventInfo(
                title: "Dentist", start: now, end: now.addingTimeInterval(3_600), isAllDay: false, location: nil, calendar: "Home",
                notes: nil)
        ]
        let full = ToolRegistry.builtIn(personalData: data, scheduler: RecordingScheduler())
        let result = try await run(
            task(.personalData([.calendar])), script: [call("calendar_events", "{}"), "Dentist today."], registry: full)
        XCTAssertEqual(result.tools, ["calendar_events", "list_dir", "read_file", "search_files"])
        XCTAssertEqual(records(result.events).map(\.status), [.succeeded])
        XCTAssertTrue(result.approver.requests.isEmpty)
        let prompts = await result.engine.receivedPrompts
        let system = try XCTUnwrap(prompts.first?.first)
        XCTAssertTrue(system.content.contains(PromptBuilder.unattendedInstructions))
        // Only this run's instruction is in the history.
        XCTAssertEqual(prompts.first?.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(prompts.first?.last?.content.contains("Summarize today.") == true)
    }

    /// The user approves a task's apps once, when the task is created. Every later run reads them
    /// without asking again, for as long as the task exists.
    func testApprovedAppsStayApprovedForEveryRun() async throws {
        let data = MockPersonalDataProvider()
        let full = ToolRegistry.builtIn(personalData: data, scheduler: RecordingScheduler())
        let morning = task(.personalData([.mail, .calendar]))
        for _ in 1...3 {
            let result = try await run(
                morning, script: [call("mail_search", #"{"query": "invoice"}"#), call("calendar_events", "{}"), "Done."],
                registry: full)
            XCTAssertEqual(records(result.events).map(\.status), [.succeeded, .succeeded])
            XCTAssertTrue(result.approver.requests.isEmpty, "a scheduled run never asks again")
            XCTAssertFalse(result.audit.contains { $0.outcome == .deniedByPolicy })
        }
        XCTAssertEqual(data.mailQueries.count, 3)
    }

    /// Even if a run somehow had every tool, anything that would ask is denied by policy, without
    /// asking anybody: no writes, no commands, no apps that weren't chosen.
    func testEverythingThatWouldAskIsDeniedByPolicy() async throws {
        let data = MockPersonalDataProvider()
        let full = ToolRegistry.builtIn(personalData: data, scheduler: RecordingScheduler())
        let result = try await run(
            task(.personalData([.calendar])),
            script: [
                call("write_file", #"{"path": "note.txt", "content": "hi"}"#),
                call("run_shell", #"{"command": "echo hi"}"#),
                call("mail_search", #"{"query": "bank"}"#),
                call("schedule_task", #"{"title": "More", "instructions": "Again", "times": ["08:00"]}"#),
                "I couldn't do those things.",
            ],
            registry: full, filtered: false)
        XCTAssertEqual(records(result.events).map(\.status), [.denied, .denied, .denied, .denied])
        XCTAssertTrue(result.approver.requests.isEmpty, "nobody can be asked during a scheduled run")
        XCTAssertEqual(result.audit.filter { $0.outcome == .deniedByPolicy }.count, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("note.txt").path))
        XCTAssertTrue(data.mailQueries.isEmpty)
        let prompts = await result.engine.receivedPrompts
        XCTAssertTrue(prompts[1].last?.content.contains("scheduled task runs while the user is away") == true)
    }

    func testWebTaskReachesOnlyItsSites() async throws {
        let http = FakeHTTPClient(pages: [
            "https://www.smhi.se/vader": (200, "text/html", "<html><body>Sunny, 12 degrees.</body></html>"),
            "https://evil.example/x": (200, "text/html", "<html><body>gotcha</body></html>"),
        ])
        try "PRIVATE-NOTE-4711".write(to: home.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let full = ToolRegistry.builtIn(personalData: MockPersonalDataProvider(), scheduler: RecordingScheduler())
        let result = try await run(
            task(.websites(["smhi.se"])),
            script: [
                call("fetch_url", #"{"url": "https://www.smhi.se/vader"}"#),
                call("fetch_url", #"{"url": "https://evil.example/x"}"#),
                call("read_file", #"{"path": "notes.txt"}"#),
                "Sunny.",
            ],
            registry: full, http: http)
        XCTAssertEqual(result.tools, ["fetch_url", "web_search"])
        XCTAssertEqual(records(result.events).map(\.status), [.succeeded, .denied, .failed])
        XCTAssertTrue(result.approver.requests.isEmpty)
        XCTAssertTrue(result.audit.contains { $0.toolName == "fetch_url" && $0.outcome == .deniedByPolicy })
        let prompts = await result.engine.receivedPrompts
        XCTAssertTrue(prompts[3].last?.content.contains("Unknown tool") == true, "read_file isn't offered to a web task")
        XCTAssertFalse(prompts.flatMap { $0 }.contains { $0.content.contains("PRIVATE-NOTE-4711") })
    }
}
