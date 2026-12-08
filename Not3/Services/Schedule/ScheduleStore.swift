import Foundation

/// "Lịch làm việc" settings, on device (UserDefaults). The server gets the mode and the week
/// through `profiles` and each day's times through `day_plans` (`SupabaseService`).
enum ScheduleStore {
    private static var defaults: UserDefaults { .standard }

    static var mode: ScheduleMode {
        get { defaults.string(forKey: SettingsKey.scheduleMode).flatMap(ScheduleMode.init(rawValue:)) ?? .fixed }
        set { defaults.set(newValue.rawValue, forKey: SettingsKey.scheduleMode) }
    }

    /// The week in use (T2–T6 9:00–18:00 until learned or edited).
    static var schedule: WorkSchedule {
        get { decode(WorkSchedule.self, SettingsKey.workSchedule) ?? .standard }
        set { encode(newValue, SettingsKey.workSchedule) }
    }

    /// Whether the week was ever applied or edited (else it is the T2–T6 default).
    static var hasSchedule: Bool { defaults.data(forKey: SettingsKey.workSchedule) != nil }

    /// The last learning pass, with how much each source was trusted.
    static var learned: LearnedSchedule? {
        get { decode(LearnedSchedule.self, SettingsKey.learnedSchedule) }
        set {
            if let newValue { encode(newValue, SettingsKey.learnedSchedule) } else { defaults.removeObject(forKey: SettingsKey.learnedSchedule) }
        }
    }

    static var lastLearnAt: Date? {
        get { defaults.object(forKey: SettingsKey.lastScheduleLearn) as? Date }
        set { defaults.set(newValue, forKey: SettingsKey.lastScheduleLearn) }
    }

    static var offerDismissedAt: Date? {
        get { defaults.object(forKey: SettingsKey.scheduleOfferDismissedAt) as? Date }
        set { defaults.set(newValue, forKey: SettingsKey.scheduleOfferDismissedAt) }
    }

    // MARK: Days set by hand

    /// "2026-12-08" → "off" / "work".
    private static var overrides: [String: String] {
        get { defaults.dictionary(forKey: SettingsKey.dayOverrides) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: SettingsKey.dayOverrides) }
    }

    static func override(on day: Date) -> DayOverride? {
        overrides[DayClock.isoDay(day)].flatMap(DayOverride.init(rawValue:))
    }

    /// Nil clears it. Days more than two weeks old are dropped along the way.
    static func setOverride(_ value: DayOverride?, on day: Date, now: Date = Date()) {
        let oldest = DayClock.isoDay(DayClock.calendar.date(byAdding: .day, value: -14, to: now) ?? now)
        var all = overrides.filter { $0.key >= oldest }
        all[DayClock.isoDay(day)] = value?.rawValue
        overrides = all
    }

    // MARK: Planner input

    static var plannerSettings: PlannerSettings {
        let d = defaults
        return PlannerSettings(
            mode: mode,
            schedule: schedule,
            fixedCheckIn: d.integer(forKey: SettingsKey.checkInHour) * 60 + d.integer(forKey: SettingsKey.checkInMinute),
            shutdownEnabled: d.bool(forKey: SettingsKey.shutdown),
            shutdownTime: d.integer(forKey: SettingsKey.shutdownHour) * 60 + d.integer(forKey: SettingsKey.shutdownMinute)
        )
    }

    // MARK: JSON

    private static func decode<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func encode<T: Encodable>(_ value: T, _ key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
