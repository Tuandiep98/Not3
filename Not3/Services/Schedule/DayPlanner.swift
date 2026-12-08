import Foundation

// One day's moments, from the schedule, that day's calendar and plans (pure, unit-tested).
//
//   Theo lịch làm việc
//     Day off      the week says so, a holiday / leave event, or "Hôm nay nghỉ" — no midday
//                  check-in; "Khép lại hôm nay" only when something was planned that day
//     Check-in     the midday break, kept ≥ 1 h inside working hours; on a meeting it moves to
//                  the first free moment up to 90′ later, else up to 30′ earlier
//     Nhắc lại     once, 45′ after check-in, at the first moment out of meetings (≤ +2 h)
//     Khép ngày    the latest of: end of work, end of the last meeting, end of the last plan;
//                  + 15′, at the latest 23:30
//   Cố định        the times in Cài đặt, every day ("Hôm nay nghỉ" still skips the check-in)

enum OffReason: String, Codable, Sendable {
    case weekly, holiday, leave, manual

    var label: String {
        switch self {
        case .weekly: "Ngày nghỉ trong tuần"
        case .holiday: "Ngày lễ"
        case .leave: "Nghỉ phép"
        case .manual: "Bạn đã chọn nghỉ"
        }
    }
}

struct DayPlan: Equatable, Sendable {
    var day: Date
    var isWorkday: Bool
    var offReason: OffReason?
    /// The event that made it a day off ("Quốc khánh", "Nghỉ phép").
    var offTitle: String?
    /// Nil: no midday check-in that day.
    var checkIn: Date?
    var checkInRetry: Date?
    /// Nil: no "Khép lại hôm nay" that day.
    var checkout: Date?
    var workStart: Date?
    var workEnd: Date?
}

/// What the day already holds.
struct DayInputs: Sendable {
    var day: Date
    /// Timed calendar events that day.
    var meetings: [BusyInterval] = []
    /// All-day events and events of 4 hours or more.
    var longEvents: [DayEventSample] = []
    var override: DayOverride? = nil
    /// When the open tasks planned that day end.
    var plannedEnds: [Date] = []
}

struct PlannerSettings: Sendable, Equatable {
    var mode: ScheduleMode
    var schedule: WorkSchedule
    /// Minutes after midnight ("Giờ check-in").
    var fixedCheckIn: Int
    var shutdownEnabled: Bool
    /// Minutes after midnight ("Giờ khép lại ngày").
    var shutdownTime: Int
}

enum DayPlanner {
    static let latestClose = 23 * 60 + 30
    static let closeAfter: TimeInterval = 15 * 60
    static let checkInLater: TimeInterval = 90 * 60
    static let checkInEarlier: TimeInterval = 30 * 60
    /// Time a check-in takes: it should not run into a meeting.
    static let checkInLength: TimeInterval = 15 * 60
    static let retryAfter: TimeInterval = 45 * 60
    /// The retry slides past meetings up to this much later.
    static let retrySlide: TimeInterval = 75 * 60
    static let step: TimeInterval = 5 * 60

    static func plan(_ inputs: DayInputs, settings: PlannerSettings, calendar: Calendar = DayClock.calendar) -> DayPlan {
        let day = calendar.startOfDay(for: inputs.day)
        func at(_ minutes: Int) -> Date { calendar.date(byAdding: .minute, value: minutes, to: day) ?? day }
        let latest = at(latestClose)
        let lastPlanned = inputs.plannedEnds.max()

        if let off = offReason(inputs, settings: settings, day: day, calendar: calendar) {
            var checkout: Date?
            if settings.shutdownEnabled, let lastPlanned {
                checkout = min(max(at(settings.shutdownTime), lastPlanned.addingTimeInterval(closeAfter)), latest)
            }
            return DayPlan(day: day, isWorkday: false, offReason: off.reason, offTitle: off.title,
                           checkIn: nil, checkInRetry: nil, checkout: checkout, workStart: nil, workEnd: nil)
        }

        switch settings.mode {
        case .fixed:
            let checkIn = at(settings.fixedCheckIn)
            let set = at(settings.shutdownTime)
            let checkout = settings.shutdownEnabled
                ? min(max(set, lastPlanned?.addingTimeInterval(closeAfter) ?? set), latest) : nil
            let retry = retryTime(after: checkIn, meetings: inputs.meetings,
                                  before: checkout ?? at(21 * 60))
            return DayPlan(day: day, isWorkday: true, offReason: nil, offTitle: nil, checkIn: checkIn,
                           checkInRetry: retry, checkout: checkout, workStart: nil, workEnd: nil)
        case .auto:
            let week = settings.schedule
            let own = week.hours(on: day, calendar: calendar)
            let hours = own.isWorkday ? own : week.typicalHours
            let start = at(hours.start)
            let end = at(hours.end)
            let anchorMinute = hours.end - hours.start >= 150
                ? min(max(week.lunch, hours.start + 60), hours.end - 60)
                : (hours.start + hours.end) / 2
            let checkIn = checkInTime(anchor: at(anchorMinute), meetings: inputs.meetings)
            let retry = retryTime(after: checkIn, meetings: inputs.meetings, before: end)
            var checkout: Date?
            if settings.shutdownEnabled {
                let lastMeeting = inputs.meetings.filter { $0.end <= latest && $0.end > start }.map(\.end).max()
                let lastWork = [end, lastMeeting, lastPlanned].compactMap { $0 }.max() ?? end
                checkout = min(lastWork.addingTimeInterval(closeAfter), latest)
            }
            return DayPlan(day: day, isWorkday: true, offReason: nil, offTitle: nil, checkIn: checkIn,
                           checkInRetry: retry, checkout: checkout, workStart: start, workEnd: end)
        }
    }

    /// Why the day is off, nil when it is worked. Holidays, leave and the week count only in
    /// "Theo lịch làm việc"; "Hôm nay nghỉ" counts in both modes.
    static func offReason(_ inputs: DayInputs, settings: PlannerSettings, day: Date,
                          calendar: Calendar) -> (reason: OffReason, title: String?)? {
        if inputs.override == .off { return (.manual, nil) }
        guard settings.mode == .auto, inputs.override != .work else { return nil }
        if let detected = OffDayDetector.detect(inputs.longEvents) {
            return (detected.kind == .leave ? .leave : .holiday, detected.title)
        }
        if !settings.schedule.hours(on: day, calendar: calendar).isWorkday { return (.weekly, nil) }
        return nil
    }

    /// The anchor when it is free; else the first free moment up to 90′ later, else up to 30′
    /// earlier; else the anchor anyway.
    static func checkInTime(anchor: Date, meetings: [BusyInterval]) -> Date {
        if isFree(anchor, length: checkInLength, meetings) { return anchor }
        var time = anchor.addingTimeInterval(step)
        while time <= anchor.addingTimeInterval(checkInLater) {
            if isFree(time, length: checkInLength, meetings) { return time }
            time = time.addingTimeInterval(step)
        }
        time = anchor.addingTimeInterval(-step)
        while time >= anchor.addingTimeInterval(-checkInEarlier) {
            if isFree(time, length: checkInLength, meetings) { return time }
            time = time.addingTimeInterval(-step)
        }
        return anchor
    }

    /// 45′ after the check-in, slid past meetings; nil when there is no free moment before `limit`.
    static func retryTime(after checkIn: Date, meetings: [BusyInterval], before limit: Date) -> Date? {
        var time = checkIn.addingTimeInterval(retryAfter)
        let last = time.addingTimeInterval(retrySlide)
        while time <= last, time < limit {
            if isFree(time, length: step, meetings) { return time }
            time = time.addingTimeInterval(step)
        }
        return nil
    }

    static func isFree(_ time: Date, length: TimeInterval, _ meetings: [BusyInterval]) -> Bool {
        let end = time.addingTimeInterval(length)
        return !meetings.contains { $0.start < end && $0.end > time }
    }
}
