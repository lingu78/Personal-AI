import Foundation
import LocalAgentCore
import SwiftUI

// Plain-language texts for the UI. The core keeps English, technical wording (it goes into the
// audit log and to the model); everything a person reads in the app comes from here and is
// translated through the app's String Catalog (`String(localized:)` looks in the main bundle).

/// `@AppStorage` key: show token speed, memory, tool names and raw arguments.
let showTechnicalDetailsKey = "showTechnicalDetails"

// MARK: - Permission levels

extension PermissionMode {
    /// What the level is called in the app.
    var friendlyTitle: String {
        switch self {
        case .ask: return String(localized: "Ask First")
        case .workspace: return String(localized: "Free in Chosen Folder")
        case .auto: return String(localized: "Ask Only When Risky")
        }
    }

    var friendlyExplanation: String {
        switch self {
        case .ask:
            return String(localized: "Personal AI asks before it changes a file, runs a command or uses the internet.")
        case .workspace:
            return String(localized: "Personal AI may change files in the folder you choose without asking. Everything else still asks.")
        case .auto:
            return String(localized: "Personal AI works without asking, except for risky things like deleting files, passwords or unknown websites.")
        }
    }

    var symbol: String {
        switch self {
        case .ask: return "hand.raised"
        case .workspace: return "folder.badge.person.crop"
        case .auto: return "bolt.shield"
        }
    }
}

// MARK: - Warnings

extension DangerKind {
    var friendlyText: String {
        switch self {
        case .delete: return String(localized: "This deletes files.")
        case .privilegeEscalation: return String(localized: "This asks for administrator rights.")
        case .permissionChange: return String(localized: "This changes who may open or change files.")
        case .sensitivePath: return String(localized: "This touches passwords, keys or other private data.")
        case .pipeToInterpreter: return String(localized: "This runs code straight from the internet.")
        case .diskFormat: return String(localized: "This can erase a disk.")
        case .unapprovedHost: return String(localized: "This contacts a website you haven't approved in this conversation.")
        case .privateNetwork: return String(localized: "This contacts a device on your local network.")
        case .overwriteOutsideWorkspace: return String(localized: "This replaces a file outside the chosen folder.")
        case .obfuscatedCommand: return String(localized: "The command is hidden or built while it runs, so it can't be checked.")
        case .unparseableCommand: return String(localized: "The command is too complicated to check automatically.")
        case .untrustedContext:
            return String(localized: "Content from the internet was read just before this. It may be trying to trick the assistant.")
        case .personalDataInTurn:
            return String(localized: "Personal AI just read your email, calendar, contacts, reminders or notes. This could send some of it off your Mac.")
        case .scheduledAfterUntrustedContent:
            return String(
                localized: "This task was proposed right after Personal AI read email, web pages or other content from outside. Only allow it if you asked for it yourself.")
        }
    }
}

// MARK: - Personal data

extension PersonalDataSource {
    var friendlyName: String {
        switch self {
        case .mail: return String(localized: "Mail")
        case .calendar: return String(localized: "Calendar")
        case .contacts: return String(localized: "Contacts")
        case .reminders: return String(localized: "Reminders")
        case .notes: return String(localized: "Notes")
        }
    }

    /// What Personal AI uses the source for, in one line.
    var friendlyPurpose: String {
        switch self {
        case .mail: return String(localized: "Find and summarize email in the Mail app.")
        case .calendar: return String(localized: "Tell you what's coming up.")
        case .contacts: return String(localized: "Look up phone numbers, addresses and birthdays.")
        case .reminders: return String(localized: "Tell you what's left to do.")
        case .notes: return String(localized: "Find what you wrote in the Notes app.")
        }
    }

    var symbol: String {
        switch self {
        case .mail: return "envelope.fill"
        case .calendar: return "calendar"
        case .contacts: return "person.crop.circle.fill"
        case .reminders: return "checklist"
        case .notes: return "note.text"
        }
    }

    static func forTool(_ name: String) -> PersonalDataSource? {
        PersonalDataTools.source(forTool: name)
    }
}

extension AllowRule {
    /// The rule as listed in Settings → Access and in the "Always Allow" help.
    var friendlyText: String {
        switch kind {
        case .shell: return String(localized: "Commands starting with “\(pattern)”")
        case .host: return String(localized: "The website \(pattern)")
        case .tool: return String(localized: "The extension tool \(pattern)")
        case .personalData:
            let name = PersonalDataSource(rawValue: pattern)?.friendlyName ?? pattern
            return String(localized: "Reading \(name)")
        }
    }
}

// MARK: - Tool activity

/// How a tool call is shown in the conversation and in approval prompts.
struct ToolPresentation {
    let toolName: String
    let arguments: [String: JSON]

    init(toolName: String, arguments: [String: JSON]) {
        self.toolName = toolName
        self.arguments = arguments
    }

    init(_ record: ToolCallRecord) {
        self.init(toolName: record.toolName, arguments: record.arguments)
    }

    private func string(_ key: String) -> String? {
        guard let value = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Last path component of the `path` argument, or a generic word.
    private var fileName: String {
        guard let path = string("path") else { return String(localized: "a file") }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private var folderName: String {
        guard let path = string("path"), path != "." else { return String(localized: "the chosen folder") }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private var host: String {
        guard let url = string("url") else { return String(localized: "a web page") }
        return URL(string: url)?.host ?? url
    }

    private func quoted(_ key: String) -> String {
        let text = string(key) ?? "…"
        return text.count > 60 ? String(text.prefix(59)) + "…" : text
    }

    var symbol: String {
        switch toolName {
        case "list_dir": return "folder"
        case "read_file": return "doc.text"
        case "write_file": return "square.and.pencil"
        case "edit_file": return "pencil.line"
        case "search_files": return "doc.text.magnifyingglass"
        case "run_shell": return "terminal"
        case "fetch_url": return "globe"
        case "web_search": return "magnifyingglass"
        case "mail_search": return "envelope"
        case "mail_read": return "envelope.open"
        case "calendar_events": return "calendar"
        case "reminders_list": return "checklist"
        case "contacts_search": return "person.crop.circle"
        case "notes_search", "notes_read": return "note.text"
        case "schedule_task": return "clock.badge.checkmark"
        default: return "puzzlepiece.extension"
        }
    }

    /// Past tense, shown when the call has finished ("Read Budget.xlsx").
    var doneTitle: String {
        switch toolName {
        case "list_dir": return String(localized: "Looked in \(folderName)")
        case "read_file": return String(localized: "Read \(fileName)")
        case "write_file": return String(localized: "Saved \(fileName)")
        case "edit_file": return String(localized: "Changed \(fileName)")
        case "search_files": return String(localized: "Searched files for “\(quoted("pattern"))”")
        case "run_shell": return String(localized: "Ran a command")
        case "fetch_url": return String(localized: "Opened \(host)")
        case "web_search": return String(localized: "Searched the web for “\(quoted("query"))”")
        case "mail_search" where string("query") == nil: return String(localized: "Checked your email")
        case "mail_search": return String(localized: "Searched Mail for “\(quoted("query"))”")
        case "mail_read": return String(localized: "Read an email")
        case "calendar_events": return String(localized: "Checked your calendar")
        case "reminders_list": return String(localized: "Checked your reminders")
        case "contacts_search": return String(localized: "Searched contacts for “\(quoted("query"))”")
        case "notes_search" where string("query") == nil: return String(localized: "Looked through your notes")
        case "notes_search": return String(localized: "Searched Notes for “\(quoted("query"))”")
        case "notes_read": return String(localized: "Read a note")
        case "schedule_task": return String(localized: "Scheduled “\(quoted("title"))”")
        default: return String(localized: "Used \(externalToolName)")
        }
    }

    /// Present tense, shown while the call runs ("Reading Budget.xlsx…").
    var runningTitle: String {
        switch toolName {
        case "list_dir": return String(localized: "Looking in \(folderName)…")
        case "read_file": return String(localized: "Reading \(fileName)…")
        case "write_file": return String(localized: "Saving \(fileName)…")
        case "edit_file": return String(localized: "Changing \(fileName)…")
        case "search_files": return String(localized: "Searching files for “\(quoted("pattern"))”…")
        case "run_shell": return String(localized: "Running a command…")
        case "fetch_url": return String(localized: "Opening \(host)…")
        case "web_search": return String(localized: "Searching the web for “\(quoted("query"))”…")
        case "mail_search" where string("query") == nil: return String(localized: "Checking your email…")
        case "mail_search": return String(localized: "Searching Mail for “\(quoted("query"))”…")
        case "mail_read": return String(localized: "Reading an email…")
        case "calendar_events": return String(localized: "Checking your calendar…")
        case "reminders_list": return String(localized: "Checking your reminders…")
        case "contacts_search": return String(localized: "Searching contacts for “\(quoted("query"))”…")
        case "notes_search" where string("query") == nil: return String(localized: "Looking through your notes…")
        case "notes_search": return String(localized: "Searching Notes for “\(quoted("query"))”…")
        case "notes_read": return String(localized: "Reading a note…")
        case "schedule_task": return String(localized: "Scheduling “\(quoted("title"))”…")
        default: return String(localized: "Using \(externalToolName)…")
        }
    }

    /// The question in an approval prompt ("Save the file “Budget.txt”?").
    func requestTitle(isNewFile: Bool?) -> String {
        switch toolName {
        case "list_dir": return String(localized: "Look in the folder “\(folderName)”?")
        case "read_file": return String(localized: "Read “\(fileName)”?")
        case "write_file":
            if isNewFile == false { return String(localized: "Replace the contents of “\(fileName)”?") }
            return String(localized: "Create the file “\(fileName)”?")
        case "edit_file": return String(localized: "Change the file “\(fileName)”?")
        case "search_files": return String(localized: "Search files for “\(quoted("pattern"))”?")
        case "run_shell": return String(localized: "Run a command on your Mac?")
        case "fetch_url": return String(localized: "Open a page on \(host)?")
        case "web_search": return String(localized: "Search the web for “\(quoted("query"))”?")
        case "mail_search", "mail_read": return String(localized: "Read your email?")
        case "calendar_events": return String(localized: "Read your calendar?")
        case "reminders_list": return String(localized: "Read your reminders?")
        case "contacts_search": return String(localized: "Read your contacts?")
        case "notes_search", "notes_read": return String(localized: "Read your notes?")
        case "schedule_task": return String(localized: "Let Personal AI do this by itself?")
        default: return String(localized: "Use “\(externalToolName)”?")
        }
    }

    /// One sentence under the question, saying what the action means.
    var requestExplanation: String {
        switch toolName {
        case "list_dir", "read_file", "search_files":
            return String(localized: "Personal AI wants to look at this to answer you. Nothing is changed.")
        case "write_file", "edit_file":
            return String(localized: "Personal AI wants to save changes. You can see exactly what changes under Details.")
        case "run_shell":
            return String(localized: "Commands can change files and settings. Check the command under Details if you are unsure.")
        case "fetch_url", "web_search":
            return String(localized: "This sends a request over the internet. The answer is treated as untrusted.")
        case "mail_search", "mail_read", "calendar_events", "reminders_list", "contacts_search", "notes_search", "notes_read":
            let name = PersonalDataSource.forTool(toolName)?.friendlyName ?? toolName
            return String(
                localized: "Personal AI only reads, and the information stays on this Mac. If you allow it, Personal AI won't ask again about \(name) in this conversation.")
        case "schedule_task":
            return String(
                localized: "Personal AI will run this at the times below, also when its window is closed, and send you a notification. You can pause or delete it under Scheduled Tasks.")
        default:
            return String(localized: "This tool comes from an extension you added. Personal AI can't see what it does.")
        }
    }

    /// MCP tools are registered as `mcp_<server>_<tool>` (`MCPServerConfig.toolPrefix`).
    private var externalToolName: String {
        toolName.hasPrefix("mcp_") ? String(toolName.dropFirst(4)) : toolName
    }
}

// MARK: - Scheduled tasks

extension Weekday {
    var friendlyName: String {
        switch self {
        case .monday: return String(localized: "Monday")
        case .tuesday: return String(localized: "Tuesday")
        case .wednesday: return String(localized: "Wednesday")
        case .thursday: return String(localized: "Thursday")
        case .friday: return String(localized: "Friday")
        case .saturday: return String(localized: "Saturday")
        case .sunday: return String(localized: "Sunday")
        }
    }

    var shortName: String {
        switch self {
        case .monday: return String(localized: "Mon", comment: "Short for Monday")
        case .tuesday: return String(localized: "Tue", comment: "Short for Tuesday")
        case .wednesday: return String(localized: "Wed", comment: "Short for Wednesday")
        case .thursday: return String(localized: "Thu", comment: "Short for Thursday")
        case .friday: return String(localized: "Fri", comment: "Short for Friday")
        case .saturday: return String(localized: "Sat", comment: "Short for Saturday")
        case .sunday: return String(localized: "Sun", comment: "Short for Sunday")
        }
    }
}

extension TimeOfDay {
    /// Today's date at this time (for pickers and formatting).
    func date(on day: Date = Date(), calendar: Calendar = .current) -> Date {
        calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }

    /// The hour and minute of `date`.
    static func of(_ date: Date, calendar: Calendar = .current) -> TimeOfDay? {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return TimeOfDay(hour: parts.hour ?? -1, minute: parts.minute ?? -1)
    }

    /// "07:00" or "7:00 AM", as the Mac is set up.
    var friendlyText: String {
        date().formatted(date: .omitted, time: .shortened)
    }
}

extension TaskSchedule {
    /// "Every day at 07:00 and 21:00", "Weekdays at 08:00", "Mon, Wed at 08:00".
    var friendlyText: String {
        let timeText = times.map(\.friendlyText).formatted(.list(type: .and))
        if isEveryDay { return String(localized: "Every day at \(timeText)") }
        if weekdays == Weekday.workdays { return String(localized: "Weekdays at \(timeText)") }
        if weekdays == [.saturday, .sunday] { return String(localized: "Weekends at \(timeText)") }
        let days = weekdays.sorted().map(\.shortName).joined(separator: ", ")
        return String(localized: "\(days) at \(timeText)", comment: "Days, then times: “Mon, Wed at 08:00”")
    }
}

extension TaskAccess {
    /// What a task may use while it runs, in plain words.
    var friendlyText: String {
        switch self {
        case .personalData(let sources):
            if sources.isEmpty { return String(localized: "Reads files in your home folder") }
            let names = sources.map(\.friendlyName).formatted(.list(type: .and))
            return String(localized: "Reads \(names) and files in your home folder")
        case .websites(let sites):
            if sites.isEmpty { return String(localized: "Searches the web") }
            return String(localized: "Searches the web and opens \(sites.formatted(.list(type: .and)))")
        }
    }

    var symbol: String {
        switch self {
        case .personalData: return "person.text.rectangle"
        case .websites: return "globe"
        }
    }
}

extension Formatting {
    /// "Today at 21:00", "Tomorrow at 07:00", "Monday at 07:00".
    static func scheduledDate(_ date: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return String(localized: "Today at \(time)") }
        if calendar.isDateInTomorrow(date) { return String(localized: "Tomorrow at \(time)") }
        let day = Weekday(calendarWeekday: calendar.component(.weekday, from: date)).friendlyName
        return String(localized: "\(day) at \(time)", comment: "Weekday, then time: “Monday at 07:00”")
    }
}

// MARK: - Formatting

enum Formatting {
    static func gigabytes(_ bytes: Int) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }

    /// "About 10 minutes" for a download of `gigabytes` at a typical home connection (100 Mbit/s).
    static func downloadEstimate(gigabytes: Double) -> String {
        let seconds = gigabytes * 1_073_741_824 / 12_500_000
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3_600 ? [.hour, .minute] : [.minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        let text = formatter.string(from: max(seconds, 60)) ?? ""
        return String(localized: "About \(text) on a fast connection")
    }
}
