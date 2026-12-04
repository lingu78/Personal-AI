import Foundation

// Scheduled tasks: instructions the agent carries out by itself at set times ("every day at 07:00
// and 21:00, summarize my calendar"). The app's scheduler decides when a task is due
// (`TaskSchedule.dueRun`) and runs it with `ScheduledRun`, which gives it only read tools or only
// web tools and no way to ask for approval.

/// A time of day in the user's time zone.
public struct TimeOfDay: Sendable, Hashable, Codable, Comparable {
    public var hour: Int
    public var minute: Int

    public init?(hour: Int, minute: Int) {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        self.hour = hour
        self.minute = minute
    }

    /// Parses "7:00", "07:00", "21.30" or "7".
    public init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(omittingEmptySubsequences: false, whereSeparator: { $0 == ":" || $0 == "." }).map(String.init)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isNumber) }),
            let hour = Int(parts[0])
        else { return nil }
        let minute = parts.count == 2 ? Int(parts[1]) ?? -1 : 0
        self.init(hour: hour, minute: minute)
    }

    /// "07:00".
    public var text: String {
        String(format: "%02d:%02d", hour, minute)
    }

    public static func < (lhs: TimeOfDay, rhs: TimeOfDay) -> Bool {
        (lhs.hour, lhs.minute) < (rhs.hour, rhs.minute)
    }
}

/// Monday first, as in Sweden and ISO 8601.
public enum Weekday: Int, Sendable, Hashable, Codable, CaseIterable, Comparable {
    case monday = 1, tuesday, wednesday, thursday, friday, saturday, sunday

    /// English name used in tool arguments: "monday".
    public var name: String {
        switch self {
        case .monday: return "monday"
        case .tuesday: return "tuesday"
        case .wednesday: return "wednesday"
        case .thursday: return "thursday"
        case .friday: return "friday"
        case .saturday: return "saturday"
        case .sunday: return "sunday"
        }
    }

    public init?(name: String) {
        guard let match = Weekday.allCases.first(where: { $0.name == name.lowercased() }) else { return nil }
        self = match
    }

    /// `Calendar`'s weekday numbering: 1 is Sunday, 7 is Saturday.
    public init(calendarWeekday: Int) {
        self = Weekday(rawValue: calendarWeekday == 1 ? 7 : calendarWeekday - 1) ?? .monday
    }

    public static func < (lhs: Weekday, rhs: Weekday) -> Bool { lhs.rawValue < rhs.rawValue }

    public static let workdays: Set<Weekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]
}

/// When a task runs: one or more times of day, on some weekdays.
public struct TaskSchedule: Sendable, Hashable, Codable {
    /// Sorted, without duplicates.
    public private(set) var times: [TimeOfDay]
    /// Never empty: an empty set means every day.
    public private(set) var weekdays: Set<Weekday>

    public static let maxTimesPerDay = 12

    public init(times: [TimeOfDay], weekdays: Set<Weekday> = Set(Weekday.allCases)) {
        self.times = Array(Set(times)).sorted()
        self.weekdays = weekdays.isEmpty ? Set(Weekday.allCases) : weekdays
    }

    public var isEveryDay: Bool { weekdays.count == Weekday.allCases.count }

    /// "every day at 07:00 and 21:00" / "on monday, friday at 08:00": for the model and the audit log.
    public var summary: String {
        let timeText = times.map(\.text).joined(separator: ", ")
        if isEveryDay { return "every day at \(timeText)" }
        if weekdays == Weekday.workdays { return "on weekdays at \(timeText)" }
        return "on \(weekdays.sorted().map(\.name).joined(separator: ", ")) at \(timeText)"
    }

    /// The scheduled moments on the day that contains `day`, in time order. A time skipped by a
    /// daylight saving change (02:30 on the spring-forward night) moves to the next valid time.
    func occurrences(onDayOf day: Date, calendar: Calendar) -> [Date] {
        let start = calendar.startOfDay(for: day)
        guard weekdays.contains(Weekday(calendarWeekday: calendar.component(.weekday, from: start))) else { return [] }
        return times.compactMap { time in
            calendar.date(
                bySettingHour: time.hour, minute: time.minute, second: 0, of: start,
                matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
        }
    }

    /// The latest scheduled moment at or before `now` (looking back at most eight days).
    public func lastOccurrence(atOrBefore now: Date, calendar: Calendar) -> Date? {
        guard !times.isEmpty else { return nil }
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            if let match = occurrences(onDayOf: day, calendar: calendar).last(where: { $0 <= now }) {
                return match
            }
        }
        return nil
    }

    /// The first scheduled moment after `now` (looking ahead at most eight days).
    public func nextOccurrence(after now: Date, calendar: Calendar) -> Date? {
        guard !times.isEmpty else { return nil }
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: now) else { continue }
            if let match = occurrences(onDayOf: day, calendar: calendar).first(where: { $0 > now }) {
                return match
            }
        }
        return nil
    }

    /// The scheduled moment that should run now, if any: the latest one at or before `now` that
    /// is later than `since` (the last run, or when the task was created or changed) and at most
    /// `catchUp` old. Older moments are skipped, so a Mac that slept through the morning doesn't
    /// deliver the morning summary at dinner time.
    public func dueRun(now: Date, since: Date, calendar: Calendar, catchUp: TimeInterval = 3 * 3600) -> Date? {
        guard let last = lastOccurrence(atOrBefore: now, calendar: calendar), last > since,
            now.timeIntervalSince(last) <= catchUp
        else { return nil }
        return last
    }
}

/// What a scheduled task may use while it runs without the user. Never both: a task that reads
/// private information has no way to send it anywhere, and a task that uses websites can't read
/// anything private.
public enum TaskAccess: Sendable, Hashable, Codable {
    /// Read these apps (and files in the home folder). No network, commands or changes.
    case personalData([PersonalDataSource])
    /// Fetch pages from these sites (and search with the configured search provider). No files
    /// and no personal data.
    case websites([String])

    public var sources: [PersonalDataSource] {
        if case .personalData(let sources) = self { return sources }
        return []
    }

    public var websites: [String] {
        if case .websites(let sites) = self { return sites }
        return []
    }

    /// "reads Calendar, Mail and files" / "uses smhi.se, yr.no": for the model and the audit log.
    public var summary: String {
        switch self {
        case .personalData(let sources):
            let names = sources.map(\.title)
            return names.isEmpty ? "reads files in the home folder" : "reads \(names.joined(separator: ", ")) and files in the home folder"
        case .websites(let sites):
            return sites.isEmpty ? "uses web search" : "uses web search and \(sites.joined(separator: ", "))"
        }
    }

    /// Normalizes what a user or the model typed as a website ("https://www.smhi.se/vader",
    /// "SMHI.se") to a host ("smhi.se"). Nil for anything that isn't a public host name.
    public static func normalizedSite(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let range = value.range(of: "://") { value = String(value[range.upperBound...]) }
        value = String(value.prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        if let at = value.lastIndex(of: "@") { value = String(value[value.index(after: at)...]) }
        if let colon = value.firstIndex(of: ":") { value = String(value[..<colon]) }
        if value.hasPrefix("*.") { value = String(value.dropFirst(2)) }
        if value.hasPrefix("www.") { value = String(value.dropFirst(4)) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard value.contains("."), !value.hasPrefix("."), !value.hasSuffix("."),
            value.unicodeScalars.allSatisfy(allowed.contains), !PermissionEngine.isPrivateHost(value),
            value.split(separator: ".").allSatisfy({ !$0.isEmpty }), value.count <= 253
        else { return nil }
        return value
    }
}

/// A task the agent runs by itself on a schedule.
public struct ScheduledTask: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    /// Short name shown in the list and as the notification title.
    public var title: String
    /// What the agent should do, in the user's words.
    public var prompt: String
    public var schedule: TaskSchedule
    public var access: TaskAccess
    /// Send a notification with the answer.
    public var notify: Bool
    public var enabled: Bool
    /// The conversation the runs are written to; created on the first run.
    public var conversationID: String?
    public var createdAt: Date
    /// When the task was created or its schedule last changed: earlier moments are never run.
    public var scheduleChangedAt: Date
    public var lastRunAt: Date?
    /// The start of the last answer, or why the last run failed.
    public var lastResult: String?
    public var lastRunFailed: Bool

    public init(
        id: String = UUID().uuidString, title: String, prompt: String, schedule: TaskSchedule, access: TaskAccess,
        notify: Bool = true, enabled: Bool = true, conversationID: String? = nil, createdAt: Date = Date(),
        scheduleChangedAt: Date? = nil, lastRunAt: Date? = nil, lastResult: String? = nil, lastRunFailed: Bool = false
    ) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.schedule = schedule
        self.access = access
        self.notify = notify
        self.enabled = enabled
        self.conversationID = conversationID
        self.createdAt = createdAt
        self.scheduleChangedAt = scheduleChangedAt ?? createdAt
        self.lastRunAt = lastRunAt
        self.lastResult = lastResult
        self.lastRunFailed = lastRunFailed
    }

    /// The moment that should run now, if any (see `TaskSchedule.dueRun`).
    public func dueRun(now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        let since = max(lastRunAt ?? .distantPast, scheduleChangedAt)
        return schedule.dueRun(now: now, since: since, calendar: calendar)
    }

    public func nextRun(after now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        return schedule.nextOccurrence(after: now, calendar: calendar)
    }
}

/// Saves tasks the user approved in a conversation (`schedule_task`). The app implements it.
public protocol TaskScheduling: Sendable {
    func add(_ task: ScheduledTask) async throws
}
