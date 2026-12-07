#if DEBUG
import Foundation
import LocalAgentCore
import SwiftUI

/// Debug builds only: `PERSONAL_AI_PREVIEW=<screen>` shows one screen in the main window instead
/// of the conversation UI, so it can be captured with `PERSONAL_AI_SNAPSHOT` (sheets can't be).
/// Screens: onboarding, onboarding-model, onboarding-access, onboarding-done, library, settings,
/// settings-access, settings-advanced, approval, approval-danger, access, tasks, tasks-other-copy,
/// tasks-empty, task-editor, approval-schedule.
struct DebugPreviewView: View {
    @Environment(AppModel.self) private var model
    let screen: String

    var body: some View {
        switch screen {
        case "onboarding": OnboardingView(initialStep: .welcome)
        case "onboarding-model": OnboardingView(initialStep: .model)
        case "onboarding-access": OnboardingView(initialStep: .access)
        case "onboarding-done": OnboardingView(initialStep: .done)
        case "library": ModelLibraryView()
        case "settings": GeneralSettings()
        case "settings-access": AccessSettings()
        case "settings-advanced": AdvancedSettings()
        case "approval": ApprovalSheet(request: Self.sampleRequest(dangerous: false))
        case "approval-danger": ApprovalSheet(request: Self.sampleRequest(dangerous: true))
        case "access":
            if let conversation = model.conversations.first, let session = model.session(for: conversation.id) {
                AccessPopover(session: session)
            }
        case "tasks":
            NavigationStack { ScheduledTasksView() }
                .onAppear { model.scheduledTasks = Self.sampleTasks() }
        case "tasks-other-copy":
            NavigationStack { ScheduledTasksView() }
                .onAppear {
                    model.scheduledTasks = Self.sampleTasks()
                    model.runsScheduledTasksHere = false
                }
        case "tasks-empty":
            NavigationStack { ScheduledTasksView() }
                .onAppear { model.scheduledTasks = [] }
        case "task-editor": ScheduledTaskEditor(task: .calendarExample(), isNew: true)
        case "approval-schedule": ApprovalSheet(request: Self.sampleScheduleRequest())
        default: Text(verbatim: "Unknown preview \(screen)")
        }
    }

    /// Sample tasks that never come due (their schedule "changed" a year from now).
    static func sampleTasks() -> [ScheduledTask] {
        let never = Date().addingTimeInterval(365 * 86_400)
        var calendar = ScheduledTask.calendarExample()
        calendar.scheduleChangedAt = never
        calendar.conversationID = "preview"
        calendar.lastRunAt = Date().addingTimeInterval(-2 * 3_600)
        calendar.lastResult =
            "Today: dentist at 10:30 and lunch with Anna at 12:00. Tomorrow: team meeting at 09:00, bring the budget."
        let weather = ScheduledTask(
            title: "Weather", prompt: "Check the forecast for Stockholm today and tell me if I need an umbrella.",
            schedule: TaskSchedule(times: [TimeOfDay(hour: 6, minute: 30)].compactMap { $0 }, weekdays: Weekday.workdays),
            access: .websites(["smhi.se"]), scheduleChangedAt: never, lastRunAt: Date().addingTimeInterval(-26 * 3_600),
            lastResult: "smhi.se didn't answer in time.", lastRunFailed: true)
        let mail = ScheduledTask(
            title: "Unanswered email", prompt: "List email from this week that I haven't answered.",
            schedule: TaskSchedule(times: [TimeOfDay(hour: 16, minute: 0)].compactMap { $0 }, weekdays: [.friday]),
            access: .personalData([.mail]), enabled: false, scheduleChangedAt: never)
        return [calendar, weather, mail]
    }

    static func sampleScheduleRequest() -> ApprovalRequest {
        let arguments: [String: JSON] = [
            "title": .string("My calendar"),
            "instructions": .string("Look at my calendar for today and tomorrow. Tell me briefly what's coming up."),
            "times": .array([.string("07:00"), .string("21:00")]),
            "reads": .array([.string("calendar")]),
        ]
        let task = (try? ScheduleTaskTool.task(from: arguments)) ?? ScheduledTask.calendarExample()
        return ApprovalRequest(
            conversationID: "preview", toolCallID: "3", toolName: "schedule_task", arguments: arguments,
            summary: "Schedule “\(task.title)”: \(task.schedule.summary)",
            actions: [
                .scheduleTask(
                    title: task.title, schedule: task.schedule.summary, access: task.access.summary, instructions: task.prompt)
            ],
            preview: .text(task.prompt), reason: "Scheduled tasks always need approval", dangers: [], suggestedRule: nil)
    }

    static func sampleRequest(dangerous: Bool) -> ApprovalRequest {
        if dangerous {
            return ApprovalRequest(
                conversationID: "preview", toolCallID: "1", toolName: "run_shell",
                arguments: ["command": .string("rm -rf ~/Documents/Old\\ Projects")],
                summary: "Run `rm -rf ~/Documents/Old\\ Projects`",
                actions: [.shell(command: "rm -rf ~/Documents/Old\\ Projects", workingDirectory: "/Users/example")],
                preview: .command(command: "rm -rf ~/Documents/Old\\ Projects", workingDirectory: "/Users/example"),
                reason: "Deletes need approval in every mode", dangers: [DangerFlag(.delete, "rm -rf")], suggestedRule: nil)
        }
        return ApprovalRequest(
            conversationID: "preview", toolCallID: "2", toolName: "write_file",
            arguments: ["path": .string("/Users/example/Documents/Shopping list.txt"), "content": .string("Milk\nBread\nCoffee\n")],
            summary: "Create /Users/example/Documents/Shopping list.txt",
            actions: [.write(path: "/Users/example/Documents/Shopping list.txt", existingSize: nil)],
            preview: .fileWrite(path: "/Users/example/Documents/Shopping list.txt", content: "Milk\nBread\nCoffee\n", isNew: true),
            reason: "Writes need approval in Ask mode", dangers: [], suggestedRule: nil)
    }
}
#endif
