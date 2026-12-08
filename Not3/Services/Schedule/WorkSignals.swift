import Foundation

// Raw activity → work signals, with the noise each source is known for filtered out first.
// What is left is weighed by how well each source agrees with the others (`ScheduleLearner`).
//
//   Lịch     all-day, cancelled, declined, 5 h+ placeholders ("WFH", "Đi làm"), leave / holiday
//            titles dropped; events with other people trusted more than solo ones (gym, errands)
//   GitHub   one point per event, per repo (a personal repo is judged on its own); events of the
//            same repo within 2 minutes count once (a burst of comments / a force-push)
//   Jira     work logs ≤ 4 h keep their times; longer ones, or logged at 00:00, only say the day
//            was worked (bulk "8h" logs at the end of the day carry no real start time)
//   Việc     work tasks only (a work category or a PR / ticket link): Bắt đầu → Xong keeps its
//            times; a tick without a timer is a weak point (often ticked after the fact)

enum SignalKind: String, Codable, Sendable {
    case calendar, github, jira, task

    var label: String {
        switch self {
        case .calendar: "Lịch"
        case .github: "GitHub"
        case .jira: "Jira"
        case .task: "Việc Not3"
        }
    }

    var systemImage: String {
        switch self {
        case .calendar: "calendar"
        case .github: "arrow.triangle.branch"
        case .jira: "ticket"
        case .task: "checkmark.circle"
        }
    }
}

struct WorkSignal: Sendable, Equatable {
    var start: Date
    /// Equal to `start` for a point event (a push, a tick).
    var end: Date
    var kind: SignalKind
    /// Where it came from, judged on its own: "calendar:<id>", "github:<repo>", "jira", "task".
    var channel: String
    /// Trust in this kind of signal before any agreement is measured (0…1).
    var prior: Double
    /// False: proves the day was worked, but its times are not trusted.
    var hasTiming = true

    var isPoint: Bool { end <= start }

    /// Minutes of work it stands for: its length, or 15 minutes for a point.
    var minutes: Double {
        isPoint ? WorkSignals.pointMinutes : max(WorkSignals.pointMinutes, end.timeIntervalSince(start) / 60)
    }
}

// MARK: Raw inputs (plain values, so the filters are testable without EventKit / SwiftData)

struct CalendarEventSample: Sendable, Equatable {
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var calendarId: String
    var calendarTitle: String
    /// Someone else is invited, or someone else organised it.
    var hasOthers: Bool
    var isDeclined: Bool
    var isCancelled: Bool
    /// A subscribed holiday calendar ("Ngày lễ ở Việt Nam").
    var isHolidayCalendar = false
}

struct ActivitySample: Sendable, Equatable {
    /// "github" / "jira".
    var source: String
    var kind: String
    /// Repository / project.
    var scope: String?
    var start: Date
    var end: Date?
}

struct TaskSample: Sendable, Equatable {
    var startedAt: Date?
    var completedAt: Date?
    var isWork: Bool
}

enum WorkSignals {
    static let pointMinutes = 15.0
    /// Longer calendar blocks are placeholders, not meetings.
    static let maxEvent: TimeInterval = 5 * 3600
    static let minEvent: TimeInterval = 5 * 60
    /// Longer work logs are bulk logs: the day counts, the times do not.
    static let maxTimedWorklog: TimeInterval = 4 * 3600
    /// A timer left running longer than this is not trusted (as in `ActivityEngine`).
    static let maxTimedTask: TimeInterval = 10 * 3600
    /// GitHub events of one repo closer than this count once.
    static let burst: TimeInterval = 2 * 60

    static func calendar(_ events: [CalendarEventSample]) -> [WorkSignal] {
        events.compactMap { event in
            let length = event.end.timeIntervalSince(event.start)
            guard !event.isAllDay, !event.isCancelled, !event.isDeclined, !event.isHolidayCalendar,
                  length >= minEvent, length <= maxEvent,
                  OffDayDetector.match(event.title) == nil else { return nil }
            return WorkSignal(start: event.start, end: event.end, kind: .calendar,
                              channel: "calendar:\(event.calendarId)", prior: event.hasOthers ? 0.9 : 0.45)
        }
    }

    static func githubPrior(_ kind: String) -> Double {
        switch kind {
        case "review": 0.85
        case "pull_request": 0.8
        case "push": 0.7
        case "comment", "issue": 0.6
        case "create", "release": 0.4
        default: 0.3
        }
    }

    static func activity(_ samples: [ActivitySample], calendar: Calendar = DayClock.calendar) -> [WorkSignal] {
        var signals: [WorkSignal] = []
        var lastByChannel: [String: Date] = [:]
        for sample in samples.sorted(by: { $0.start < $1.start }) {
            switch sample.source {
            case "github":
                let channel = "github:\(sample.scope ?? "")"
                if let last = lastByChannel[channel], sample.start.timeIntervalSince(last) < burst { continue }
                lastByChannel[channel] = sample.start
                signals.append(WorkSignal(start: sample.start, end: sample.start, kind: .github,
                                          channel: channel, prior: githubPrior(sample.kind)))
            case "jira":
                guard let end = sample.end, end > sample.start else {
                    signals.append(WorkSignal(start: sample.start, end: sample.start, kind: .jira,
                                              channel: "jira", prior: 0.5))
                    continue
                }
                let comps = calendar.dateComponents([.hour, .minute], from: sample.start)
                let atMidnight = comps.hour == 0 && comps.minute == 0
                let bulk = end.timeIntervalSince(sample.start) > maxTimedWorklog || atMidnight
                signals.append(WorkSignal(start: sample.start, end: end, kind: .jira, channel: "jira",
                                          prior: bulk ? 0.6 : 0.85, hasTiming: !bulk))
            default:
                continue
            }
        }
        return signals
    }

    static func tasks(_ tasks: [TaskSample]) -> [WorkSignal] {
        tasks.compactMap { task in
            guard task.isWork, let done = task.completedAt else { return nil }
            if let started = task.startedAt {
                let span = done.timeIntervalSince(started)
                if span >= 60, span <= maxTimedTask {
                    return WorkSignal(start: started, end: done, kind: .task, channel: "task", prior: 0.8)
                }
            }
            return WorkSignal(start: done, end: done, kind: .task, channel: "task", prior: 0.35)
        }
    }
}

// MARK: Days off from the calendar

/// What an all-day (or half-day and longer) event says about the day.
enum OffDayKind: String, Codable, Sendable {
    /// Public holiday ("Quốc khánh", "Tết Nguyên Đán", "Nghỉ bù").
    case holiday
    /// The user's own leave ("Nghỉ phép", "OOO", "Vacation").
    case leave
}

/// An event that may make the day off: all-day, or 4 hours and longer.
struct DayEventSample: Sendable, Equatable {
    var title: String
    var isHolidayCalendar: Bool
}

enum OffDayDetector {
    /// The user's own leave. Matched on lower-cased text, Vietnamese accents kept.
    static let leavePhrases = [
        "nghỉ phép", "nghỉ ốm", "nghỉ việc riêng", "xin nghỉ", "nghỉ làm", "ngày nghỉ", "nghỉ cả ngày",
        "day off", "out of office", "ooo", "on leave", "annual leave", "sick leave", "vacation", "pto",
    ]
    /// Public holidays and the days given in lieu.
    static let holidayPhrases = [
        "nghỉ lễ", "nghỉ bù", "nghỉ tết", "tết nguyên đán", "tết dương lịch", "tết âm lịch", "giao thừa",
        "giỗ tổ", "hùng vương", "giải phóng miền nam", "ngày thống nhất", "quốc tế lao động", "quốc khánh",
        "new year", "lunar new year", "tet holiday", "hung kings", "reunification", "labour day",
        "labor day", "national day", "public holiday", "bank holiday",
    ]
    /// Days on holiday calendars that are not days off.
    static let notOff = [
        "trung thu", "đoan ngọ", "hàn thực", "thanh minh", "ông táo", "nguyên tiêu", "vu lan",
        "valentine", "tình nhân", "phụ nữ", "nhà giáo", "thiếu nhi", "giáng sinh", "christmas",
        "halloween", "cá tháng tư",
    ]

    /// Leave first: "Nghỉ phép" on a holiday calendar is still the user's leave.
    static func match(_ title: String) -> OffDayKind? {
        let text = " " + title.lowercased().replacingOccurrences(of: "\u{00A0}", with: " ") + " "
        if contains(text, leavePhrases) { return .leave }
        if contains(text, holidayPhrases) { return .holiday }
        return nil
    }

    /// The reason a day is off, from its long events: leave on any calendar; holidays by name, or
    /// any event of a holiday calendar that is not a known observance.
    static func detect(_ events: [DayEventSample]) -> (kind: OffDayKind, title: String)? {
        var holiday: (OffDayKind, String)?
        for event in events {
            let title = event.title.trimmingCharacters(in: .whitespaces)
            switch match(title) {
            case .leave:
                return (.leave, title)
            case .holiday:
                holiday = holiday ?? (.holiday, title)
            case nil:
                let lower = title.lowercased()
                if event.isHolidayCalendar, lower.contains("tết") || lower.contains("nghỉ"),
                   !notOff.contains(where: { lower.contains($0) }) {
                    holiday = holiday ?? (.holiday, title)
                }
            }
        }
        return holiday
    }

    /// Short phrases ("ooo", "pto") only as whole words, longer ones anywhere.
    private static func contains(_ text: String, _ phrases: [String]) -> Bool {
        phrases.contains { phrase in
            if phrase.count <= 3 {
                return text.range(of: "(^|[^\\p{L}])\(phrase)([^\\p{L}]|$)", options: .regularExpression) != nil
            }
            guard text.contains(phrase) else { return false }
            return !notOff.contains(where: { text.contains($0) })
        }
    }
}
