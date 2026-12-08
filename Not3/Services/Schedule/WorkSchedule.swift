import Foundation

// "Lịch làm việc": which days are worked, from when to when, and when the midday break starts
// (the check-in anchor). Learned from GitHub / Jira / Lịch / việc Not3 (`ScheduleLearner`),
// editable per day; `DayPlanner` turns it into each day's check-in and "Khép lại hôm nay" times.

/// One weekday. Times are minutes after midnight.
struct WeekdayHours: Codable, Equatable, Hashable, Sendable {
    var isWorkday: Bool
    var start: Int
    var end: Int

    enum CodingKeys: String, CodingKey {
        case isWorkday = "work", start, end
    }
}

/// The working week, Monday first (index 0 = Thứ Hai … 6 = Chủ nhật, like `DayClock`).
/// Same JSON as `profiles.work_schedule` on the server.
struct WorkSchedule: Codable, Equatable, Hashable, Sendable {
    var days: [WeekdayHours]
    /// Start of the usual midday break, minutes after midnight: the check-in anchor.
    var lunch: Int
    /// Weekdays (0…6) the user edited by hand: a new learning pass leaves them alone.
    var manualDays: Set<Int> = []
    /// The user set the break by hand.
    var manualLunch = false

    enum CodingKeys: String, CodingKey {
        case days, lunch, manualDays = "manual", manualLunch = "manual_lunch"
    }

    init(days: [WeekdayHours], lunch: Int, manualDays: Set<Int> = [], manualLunch: Bool = false) {
        self.days = days
        self.lunch = lunch
        self.manualDays = manualDays
        self.manualLunch = manualLunch
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try c.decode([WeekdayHours].self, forKey: .days)
        days = decoded.count == 7 ? decoded : Self.standard.days
        lunch = try c.decode(Int.self, forKey: .lunch)
        manualDays = try c.decodeIfPresent(Set<Int>.self, forKey: .manualDays) ?? []
        manualLunch = try c.decodeIfPresent(Bool.self, forKey: .manualLunch) ?? false
    }

    static let defaultStart = 9 * 60
    static let defaultEnd = 18 * 60
    static let defaultLunch = 12 * 60

    /// T2–T6, 9:00–18:00, break at 12:00.
    static let standard = WorkSchedule(
        days: (0..<7).map { WeekdayHours(isWorkday: $0 < 5, start: defaultStart, end: defaultEnd) },
        lunch: defaultLunch
    )

    /// 0 = Monday … 6 = Sunday.
    static func weekdayIndex(_ date: Date, calendar: Calendar = DayClock.calendar) -> Int {
        (calendar.component(.weekday, from: date) + 5) % 7
    }

    func hours(on date: Date, calendar: Calendar = DayClock.calendar) -> WeekdayHours {
        days[Self.weekdayIndex(date, calendar: calendar)]
    }

    /// Hours for a day worked although the week says it is off ("Hôm nay vẫn làm"): the most
    /// common working hours of the week, else 9:00–18:00.
    var typicalHours: WeekdayHours {
        var counts: [WeekdayHours: Int] = [:]
        for day in days where day.isWorkday { counts[day, default: 0] += 1 }
        // Ties: the earliest day of the week wins, so the answer does not depend on hashing.
        let best = counts.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value
                : (days.firstIndex(of: lhs.key) ?? 0) > (days.firstIndex(of: rhs.key) ?? 0)
        }?.key
        return best ?? WeekdayHours(isWorkday: true, start: Self.defaultStart, end: Self.defaultEnd)
    }

    /// The learned values for every day (and the break) the user has not edited by hand.
    func merging(learned: WorkSchedule) -> WorkSchedule {
        var result = self
        for index in days.indices where !manualDays.contains(index) {
            result.days[index] = learned.days[index]
        }
        if !manualLunch { result.lunch = learned.lunch }
        return result
    }

    /// Same days, hours and break (the manual flags aside).
    func sameHours(as other: WorkSchedule) -> Bool {
        days == other.days && lunch == other.lunch
    }

    // MARK: Wording

    /// "T2–T6 8:45–18:15 · T7 9:00–12:00": runs of consecutive days with the same hours.
    var summary: String {
        var parts: [String] = []
        var index = 0
        while index < 7 {
            let day = days[index]
            guard day.isWorkday else { index += 1; continue }
            var last = index
            while last + 1 < 7, days[last + 1] == day { last += 1 }
            let names = last == index
                ? DayClock.shortWeekdays[index]
                : "\(DayClock.shortWeekdays[index])–\(DayClock.shortWeekdays[last])"
            parts.append("\(names) \(Self.clock(day.start))–\(Self.clock(day.end))")
            index = last + 1
        }
        return parts.isEmpty ? "Không có ngày làm việc" : parts.joined(separator: " · ")
    }

    /// 525 → "8:45".
    static func clock(_ minutes: Int) -> String {
        let m = ((minutes % 1440) + 1440) % 1440
        return String(format: "%d:%02d", m / 60, m % 60)
    }
}

/// How check-in and "Khép lại hôm nay" times are chosen.
enum ScheduleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The times set in Cài đặt, every day (the behaviour before "Lịch làm việc").
    case fixed
    /// From the working week: midday check-in around meetings, close after work, days off skipped.
    case auto

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fixed: "Cố định"
        case .auto: "Theo lịch làm việc"
        }
    }
}

/// One day set by hand, overriding the week and the calendar.
enum DayOverride: String, Codable, Sendable {
    /// "Hôm nay nghỉ".
    case off
    /// "Hôm nay vẫn làm": a detected holiday / leave, or a day off in the week, worked anyway.
    case work
}
