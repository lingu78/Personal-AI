import Foundation

/// `schedule_task`: proposes a task the agent will run by itself at set times. Saving it always
/// needs the user's approval (`PermissionEngine.evaluateScheduleTask`), in every mode, and the
/// approval shows everything that is saved. Runs of the task never have this tool.
public struct ScheduleTaskTool: AgentTool {
    let scheduler: any TaskScheduling
    let now: @Sendable () -> Date

    public init(scheduler: any TaskScheduling, now: @escaping @Sendable () -> Date = { Date() }) {
        self.scheduler = scheduler
        self.now = now
    }

    public let definition = ToolDefinition(
        name: "schedule_task",
        description: "Set up a task you will do by yourself at fixed times, for example every morning at 07:00, "
            + "and send the user a notification with the answer. Use it only when the user asks for something to happen "
            + "regularly or automatically. The user must approve it. A task either reads the user's apps (`reads`) or "
            + "uses websites (`websites`), never both. While it runs it can only read, search and fetch; it cannot change "
            + "files, run commands or ask the user anything.",
        parameters: Schema.object(
            [
                "title": Schema.string("Short name, e.g. “Morning calendar”. Same language as the user."),
                "instructions": Schema.string(
                    "What to do on each run, written as a request to yourself, in the user's language. "
                        + "Example: “Summarize today's calendar events and anything I need to prepare.”"),
                "times": [
                    "type": "array", "items": ["type": "string"],
                    "description": "Times of day in 24-hour HH:mm, e.g. [\"07:00\", \"21:00\"]. 1 to 12 times.",
                ],
                "days": [
                    "type": "array",
                    "items": ["type": "string", "enum": .array(Weekday.allCases.map { .string($0.name) })],
                    "description": "Weekdays to run on. Leave out for every day.",
                ],
                "reads": [
                    "type": "array",
                    "items": ["type": "string", "enum": .array(PersonalDataSource.allCases.map { .string($0.rawValue) })],
                    "description": "Apps the task may read: mail, calendar, contacts, reminders, notes. Files in the home folder can always be read.",
                ],
                "websites": [
                    "type": "array", "items": ["type": "string"],
                    "description": "Websites the task may fetch pages from, e.g. [\"smhi.se\"]. Web search is always allowed in a website task. Can't be combined with `reads`.",
                ],
            ], required: ["title", "instructions", "times"]))

    /// The task the arguments describe, or an error the model can act on. Public so the approval
    /// prompt can show exactly what will be saved.
    public static func task(from arguments: [String: JSON], now: Date = Date()) throws -> ScheduledTask {
        guard let title = PersonalDataTools.trimmed(arguments.string("title")) else {
            throw ToolError.invalidArguments("`title` must not be empty")
        }
        guard let instructions = PersonalDataTools.trimmed(arguments.string("instructions")) else {
            throw ToolError.invalidArguments("`instructions` must say what to do on each run")
        }
        let timeTexts = arguments["times"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var times: [TimeOfDay] = []
        for text in timeTexts {
            guard let time = TimeOfDay(parsing: text) else {
                throw ToolError.invalidArguments("`times` must be 24-hour times like \"07:00\"; “\(text)” is not")
            }
            times.append(time)
        }
        let schedule = TaskSchedule(times: times, weekdays: Set((arguments["days"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(Weekday.init(name:)) }))
        guard (1...TaskSchedule.maxTimesPerDay).contains(schedule.times.count) else {
            throw ToolError.invalidArguments("`times` must have 1 to \(TaskSchedule.maxTimesPerDay) different times")
        }
        let sources = (arguments["reads"]?.arrayValue ?? []).compactMap { $0.stringValue.flatMap(PersonalDataSource.init(rawValue:)) }
        let siteTexts = (arguments["websites"]?.arrayValue ?? []).compactMap(\.stringValue)
        if !sources.isEmpty && !siteTexts.isEmpty {
            throw ToolError.invalidArguments(
                "a task can read the user's apps (`reads`) or use websites (`websites`), not both. Make two tasks if both are needed")
        }
        let access: TaskAccess
        if siteTexts.isEmpty {
            access = .personalData(PersonalDataSource.allCases.filter(Set(sources).contains))
        } else {
            var sites: [String] = []
            for text in siteTexts {
                guard let site = TaskAccess.normalizedSite(text) else {
                    throw ToolError.invalidArguments("“\(text)” is not a public website name like \"smhi.se\"")
                }
                if !sites.contains(site) { sites.append(site) }
            }
            access = .websites(sites)
        }
        return ScheduledTask(
            title: String(title.prefix(80)), prompt: instructions, schedule: schedule, access: access, createdAt: now)
    }

    public func plan(arguments: [String: JSON], context: ToolContext) async throws -> ToolPlan {
        let task = try Self.task(from: arguments, now: now())
        let preview = """
            \(task.title)
            When: \(task.schedule.summary)
            May use: \(task.access.summary)
            Instructions: \(task.prompt)
            """
        return ToolPlan(
            toolName: definition.name, arguments: arguments,
            actions: [
                .scheduleTask(
                    title: task.title, schedule: task.schedule.summary, access: task.access.summary, instructions: task.prompt)
            ],
            summary: "Schedule “\(task.title)”: \(task.schedule.summary)", preview: .text(preview))
    }

    public func execute(_ plan: ToolPlan, context: ToolContext, output: @escaping @Sendable (String) -> Void) async throws -> ToolResult {
        let task = try Self.task(from: plan.arguments, now: now())
        try await scheduler.add(task)
        return ToolResult(
            content: "Saved the scheduled task “\(task.title)”: it runs \(task.schedule.summary) and \(task.access.summary). "
                + "The user can change, pause or delete it under Scheduled Tasks in the sidebar.")
    }
}
