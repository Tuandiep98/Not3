import XCTest
@testable import Not3

/// "Lịch làm việc": noise filters, source reliability, the learned week and each day's moments.
final class WorkScheduleTests: XCTestCase {
    /// Monday 2 November 2026.
    private let monday = DayClock.calendar.date(from: DateComponents(year: 2026, month: 11, day: 2))!

    private func day(_ offset: Int) -> Date {
        DayClock.calendar.date(byAdding: .day, value: offset, to: monday)!
    }

    private func at(_ dayOffset: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        DayClock.at(hour: hour, minute: minute, on: day(dayOffset))
    }

    private func meeting(_ d: Int, _ h1: Int, _ m1: Int, _ h2: Int, _ m2: Int, calendar: String = "work") -> WorkSignal {
        WorkSignal(start: at(d, h1, m1), end: at(d, h2, m2), kind: .calendar, channel: "calendar:\(calendar)", prior: 0.9)
    }

    private func push(_ d: Int, _ h: Int, _ m: Int = 0, repo: String = "app-ios") -> WorkSignal {
        WorkSignal(start: at(d, h, m), end: at(d, h, m), kind: .github, channel: "github:\(repo)", prior: 0.7)
    }

    /// Mon–Fri: stand-up 9:00–9:15, meeting 15:00–16:00, pushes from 10:00 to 17:45, nothing at lunch.
    private func workWeeks(_ weeks: Int = 4) -> [WorkSignal] {
        var signals: [WorkSignal] = []
        for week in 0..<weeks {
            for weekday in 0..<5 {
                let d = week * 7 + weekday
                signals += [meeting(d, 9, 0, 9, 15), meeting(d, 15, 0, 16, 0)]
                signals += [push(d, 10), push(d, 11, 30), push(d, 14), push(d, 16, 30), push(d, 17, 45)]
            }
        }
        return signals
    }

    /// Monday after the four weeks, before work.
    private var learnedAt: Date { at(28, 8) }

    // MARK: Learning

    func testLearnsWeekdaysHoursAndBreak() {
        let learned = ScheduleLearner.learn(workWeeks(), now: learnedAt)
        XCTAssertTrue(learned.isReady)
        XCTAssertEqual(learned.observedWeeks, 4)
        XCTAssertEqual(learned.workedDays, 20)
        XCTAssertEqual(learned.schedule.days.map(\.isWorkday), [true, true, true, true, true, false, false])
        XCTAssertEqual(learned.schedule.days[0].start, 9 * 60)
        XCTAssertEqual(learned.schedule.days[0].end, 17 * 60 + 45)
        XCTAssertEqual(learned.schedule.lunch, 12 * 60, "11:37–13:52 is empty every day; 12:00 is the closest quiet hour")
        XCTAssertEqual(learned.schedule.summary, "T2–T6 9:00–17:45")
    }

    func testSourcesThatAgreeAreTrusted() {
        let learned = ScheduleLearner.learn(workWeeks(), now: learnedAt)
        let byId = Dictionary(uniqueKeysWithValues: learned.sources.map { ($0.id, $0) })
        XCTAssertEqual(byId["calendar:work"]?.status, .trusted)
        XCTAssertEqual(byId["github:app-ios"]?.status, .trusted)
        XCTAssertEqual(byId["calendar:work"]?.comparedDays, 20)
        XCTAssertGreaterThan(byId["github:app-ios"]?.weight ?? 0, 0.9)
    }

    func testPersonalRepoAtNightAndWeekendIsNoise() {
        var signals = workWeeks()
        for week in 0..<4 {
            // Saturday side project, and late-evening pushes on weekdays.
            signals += [push(week * 7 + 5, 10, repo: "blog"), push(week * 7 + 5, 10, 30, repo: "blog"),
                        push(week * 7 + 5, 11, repo: "blog"), push(week * 7 + 5, 15, repo: "blog")]
            for weekday in 0..<5 {
                signals += [push(week * 7 + weekday, 22, repo: "blog"), push(week * 7 + weekday, 22, 20, repo: "blog")]
            }
        }
        let learned = ScheduleLearner.learn(signals, now: learnedAt)
        let blog = learned.sources.first { $0.id == "github:blog" }
        XCTAssertEqual(blog?.status, .noisy)
        XCTAssertEqual(blog?.weight, 0)
        XCTAssertEqual(blog?.loneDays, 4, "Saturdays: the only source, on a day the others are always off")
        XCTAssertFalse(learned.schedule.days[5].isWorkday, "Saturday side project is not work")
        XCTAssertEqual(learned.schedule.days[0].end, 17 * 60 + 45, "22:00 pushes do not stretch the day")
        XCTAssertEqual(learned.sources.first?.status, .trusted, "Trusted sources are listed first")
    }

    func testPersonalCalendarIsNoise() {
        var signals = workWeeks()
        for week in 0..<4 {
            for weekday in 0..<5 {
                signals.append(WorkSignal(start: at(week * 7 + weekday, 19), end: at(week * 7 + weekday, 20, 30),
                                          kind: .calendar, channel: "calendar:personal", prior: 0.45))
            }
            signals.append(WorkSignal(start: at(week * 7 + 6, 10), end: at(week * 7 + 6, 12),
                                      kind: .calendar, channel: "calendar:personal", prior: 0.45))
        }
        let learned = ScheduleLearner.learn(signals, labels: ["calendar:personal": "Lịch · Cá nhân"], now: learnedAt)
        let personal = learned.sources.first { $0.id == "calendar:personal" }
        XCTAssertEqual(personal?.status, .noisy)
        XCTAssertEqual(personal?.label, "Lịch · Cá nhân")
        XCTAssertFalse(learned.schedule.days[6].isWorkday)
        XCTAssertEqual(learned.schedule.days[0].end, 17 * 60 + 45, "Dinner plans do not stretch the day")
    }

    func testAQuietDayInOneSourceIsNotHeldAgainstAnother() {
        // No meetings on the first Wednesday: GitHub is alone that day, but on a weekday the
        // calendar is usually busy, so it is not counted as a "lone" day.
        let signals = workWeeks().filter { !($0.kind == .calendar && DayClock.calendar.isDate($0.start, inSameDayAs: day(2))) }
        let learned = ScheduleLearner.learn(signals, now: learnedAt)
        let github = learned.sources.first { $0.id == "github:app-ios" }
        XCTAssertEqual(github?.loneDays, 0)
        XCTAssertEqual(github?.comparedDays, 19)
        XCTAssertEqual(github?.status, .trusted)
        XCTAssertTrue(learned.schedule.days[2].isWorkday)
    }

    func testBulkWorklogsCountTheDayNotTheHours() {
        var signals = workWeeks()
        for week in 0..<4 {
            for weekday in 0..<5 {
                let d = week * 7 + weekday
                // "8h" logged at 17:30: would run until 01:30 if its times were believed.
                signals.append(WorkSignal(start: at(d, 17, 30), end: at(d, 17, 30).addingTimeInterval(8 * 3600),
                                          kind: .jira, channel: "jira", prior: 0.6, hasTiming: false))
            }
        }
        let learned = ScheduleLearner.learn(signals, now: learnedAt)
        XCTAssertEqual(learned.schedule.days[0].end, 17 * 60 + 45)
        XCTAssertNotEqual(learned.sources.first { $0.id == "jira" }?.status, .noisy)
    }

    func testOnlyBulkLogsStillMakeAWorkday() {
        var signals: [WorkSignal] = []
        for week in 0..<4 {
            for weekday in 0..<5 {
                let start = at(week * 7 + weekday, 0)
                signals.append(WorkSignal(start: start, end: start.addingTimeInterval(8 * 3600),
                                          kind: .jira, channel: "jira", prior: 0.6, hasTiming: false))
            }
        }
        let learned = ScheduleLearner.learn(signals, now: learnedAt)
        XCTAssertEqual(learned.schedule.days.map(\.isWorkday), [true, true, true, true, true, false, false])
        XCTAssertEqual(learned.schedule.days[0].start, WorkSchedule.defaultStart, "No times: the default hours")
    }

    func testASingleSourceIsNeverThrownAway() {
        let signals = workWeeks().filter { $0.kind == .github }
        let learned = ScheduleLearner.learn(signals, now: learnedAt)
        XCTAssertEqual(learned.sources.count, 1)
        XCTAssertNotEqual(learned.sources[0].status, .noisy)
        XCTAssertEqual(learned.sources[0].weight, 1)
        XCTAssertEqual(learned.schedule.days[0].start, 10 * 60)
    }

    func testTwoWeeksAreNotEnough() {
        let learned = ScheduleLearner.learn(workWeeks(2).map {
            var shifted = $0
            shifted.start = shifted.start.addingTimeInterval(14 * 86_400)
            shifted.end = shifted.end.addingTimeInterval(14 * 86_400)
            return shifted
        }, now: learnedAt)
        XCTAssertEqual(learned.observedWeeks, 2)
        XCTAssertFalse(learned.isReady)
    }

    func testTodayIsNotLearnedFrom() {
        let signals = workWeeks() + [push(28, 7), push(28, 7, 30)]
        let learned = ScheduleLearner.learn(signals, now: at(28, 23))
        XCTAssertEqual(learned.schedule.days[0].start, 9 * 60, "This morning's early pushes are not a full day yet")
    }

    // MARK: Noise filters

    func testCalendarFilterDropsNoise() {
        func event(_ title: String, _ h1: Int, _ h2: Int, allDay: Bool = false, others: Bool = true,
                   declined: Bool = false) -> CalendarEventSample {
            CalendarEventSample(title: title, start: at(0, h1), end: at(0, h2), isAllDay: allDay, calendarId: "c",
                                calendarTitle: "Công việc", hasOthers: others, isDeclined: declined, isCancelled: false)
        }
        let signals = WorkSignals.calendar([
            event("Sprint planning", 10, 11),
            event("Đi gym", 18, 19, others: false),
            event("WFH", 9, 18),
            event("Sinh nhật", 0, 0, allDay: true),
            event("Họp bị từ chối", 14, 15, declined: true),
            event("Nghỉ phép buổi chiều", 13, 17),
        ])
        XCTAssertEqual(signals.count, 2)
        XCTAssertEqual(signals.first?.prior, 0.9, "A meeting with others")
        XCTAssertEqual(signals.last?.prior, 0.45, "A solo event is weaker evidence")
        XCTAssertEqual(signals.first?.channel, "calendar:c")
    }

    func testGitHubBurstsCountOnceAndReposAreSeparate() {
        let samples = [
            ActivitySample(source: "github", kind: "comment", scope: "app-ios", start: at(0, 10), end: nil),
            ActivitySample(source: "github", kind: "comment", scope: "app-ios", start: at(0, 10, 1), end: nil),
            ActivitySample(source: "github", kind: "push", scope: "blog", start: at(0, 10, 1), end: nil),
            ActivitySample(source: "github", kind: "review", scope: "app-ios", start: at(0, 10, 5), end: nil),
        ]
        let signals = WorkSignals.activity(samples)
        XCTAssertEqual(signals.map(\.channel), ["github:app-ios", "github:blog", "github:app-ios"])
        XCTAssertEqual(signals.last?.prior, 0.85)
    }

    func testJiraBulkLogsLoseTheirTimes() {
        let signals = WorkSignals.activity([
            ActivitySample(source: "jira", kind: "worklog", scope: "NOT", start: at(0, 9), end: at(0, 10, 30)),
            ActivitySample(source: "jira", kind: "worklog", scope: "NOT", start: at(0, 17, 30), end: at(0, 17, 30).addingTimeInterval(8 * 3600)),
            ActivitySample(source: "jira", kind: "worklog", scope: "NOT", start: at(1, 0), end: at(1, 2)),
        ])
        XCTAssertEqual(signals.map(\.hasTiming), [true, false, false])
    }

    func testOnlyWorkTasksCount() {
        let signals = WorkSignals.tasks([
            TaskSample(startedAt: at(0, 14), completedAt: at(0, 14, 50), isWork: true),
            TaskSample(startedAt: nil, completedAt: at(0, 21), isWork: false),
            TaskSample(startedAt: nil, completedAt: at(0, 16), isWork: true),
        ])
        XCTAssertEqual(signals.count, 2)
        XCTAssertFalse(signals[0].isPoint)
        XCTAssertTrue(signals[1].isPoint)
        XCTAssertLessThan(signals[1].prior, signals[0].prior, "A tick without a timer is weak evidence")
    }

    // MARK: Days off

    func testOffDayDetection() {
        XCTAssertEqual(OffDayDetector.detect([DayEventSample(title: "Nghỉ phép", isHolidayCalendar: false)])?.kind, .leave)
        XCTAssertEqual(OffDayDetector.detect([DayEventSample(title: "OOO - family trip", isHolidayCalendar: false)])?.kind, .leave)
        XCTAssertEqual(OffDayDetector.detect([DayEventSample(title: "Quốc khánh", isHolidayCalendar: true)])?.kind, .holiday)
        XCTAssertEqual(OffDayDetector.detect([DayEventSample(title: "Mùng 2 Tết", isHolidayCalendar: true)])?.kind, .holiday)
        XCTAssertNil(OffDayDetector.detect([DayEventSample(title: "Tết Trung thu", isHolidayCalendar: true)]))
        XCTAssertNil(OffDayDetector.detect([DayEventSample(title: "Ngày Nhà giáo Việt Nam", isHolidayCalendar: true)]))
        XCTAssertNil(OffDayDetector.detect([DayEventSample(title: "Workshop cả ngày", isHolidayCalendar: false)]))
        XCTAssertNil(OffDayDetector.match("Họp thống nhất API"))
        XCTAssertNil(OffDayDetector.match("Cooool demo"), "\"ooo\" only as a word")
        XCTAssertNil(OffDayDetector.match("Laptop setup"), "\"pto\" only as a word")
    }

    // MARK: Day planner

    private func settings(_ mode: ScheduleMode = .auto, schedule: WorkSchedule = .standard) -> PlannerSettings {
        PlannerSettings(mode: mode, schedule: schedule, fixedCheckIn: 12 * 60, shutdownEnabled: true, shutdownTime: 21 * 60 + 30)
    }

    private func busy(_ d: Int, _ h1: Int, _ m1: Int, _ h2: Int, _ m2: Int) -> BusyInterval {
        BusyInterval(start: at(d, h1, m1), end: at(d, h2, m2), title: "Họp")
    }

    func testWorkdayMoments() {
        let plan = DayPlanner.plan(DayInputs(day: day(0)), settings: settings())
        XCTAssertTrue(plan.isWorkday)
        XCTAssertEqual(plan.checkIn, at(0, 12))
        XCTAssertEqual(plan.checkInRetry, at(0, 12, 45))
        XCTAssertEqual(plan.checkout, at(0, 18, 15), "15′ after work ends")
    }

    func testCheckInMovesOffMeetings() {
        let inputs = DayInputs(day: day(0), meetings: [busy(0, 11, 30, 12, 30), busy(0, 13, 10, 14, 0)])
        let plan = DayPlanner.plan(inputs, settings: settings())
        XCTAssertEqual(plan.checkIn, at(0, 12, 30))
        XCTAssertEqual(plan.checkInRetry, at(0, 14), "The reminder waits for the meeting to end")
    }

    func testCheckInGoesEarlierWhenLaterIsFull() {
        let plan = DayPlanner.plan(DayInputs(day: day(0), meetings: [busy(0, 12, 0, 14, 0)]), settings: settings())
        XCTAssertEqual(plan.checkIn, at(0, 11, 45))
    }

    func testCloseWaitsForTheLastMeetingAndPlan() {
        let inputs = DayInputs(day: day(0), meetings: [busy(0, 17, 0, 19, 0)], plannedEnds: [at(0, 20, 30)])
        XCTAssertEqual(DayPlanner.plan(inputs, settings: settings()).checkout, at(0, 20, 45))
        let late = DayInputs(day: day(0), plannedEnds: [at(0, 23, 50)])
        XCTAssertEqual(DayPlanner.plan(late, settings: settings()).checkout, at(0, 23, 30), "At the latest 23:30")
    }

    func testWeekendIsOff() {
        let plan = DayPlanner.plan(DayInputs(day: day(5)), settings: settings())
        XCTAssertFalse(plan.isWorkday)
        XCTAssertEqual(plan.offReason, .weekly)
        XCTAssertNil(plan.checkIn)
        XCTAssertNil(plan.checkout, "Nothing planned: no evening notification")
        let planned = DayPlanner.plan(DayInputs(day: day(5), plannedEnds: [at(5, 15)]), settings: settings())
        XCTAssertEqual(planned.checkout, at(5, 21, 30), "Something planned: closed at the evening time")
    }

    func testHolidayAndLeaveAreOffUnlessWorkedAnyway() {
        let holiday = DayInputs(day: day(0), longEvents: [DayEventSample(title: "Quốc khánh", isHolidayCalendar: true)])
        let plan = DayPlanner.plan(holiday, settings: settings())
        XCTAssertEqual(plan.offReason, .holiday)
        XCTAssertEqual(plan.offTitle, "Quốc khánh")
        var worked = holiday
        worked.override = .work
        XCTAssertTrue(DayPlanner.plan(worked, settings: settings()).isWorkday)
        let saturday = DayInputs(day: day(5), override: .work)
        XCTAssertEqual(DayPlanner.plan(saturday, settings: settings()).checkIn, at(5, 12), "The week's usual hours")
    }

    func testFixedModeKeepsTheOldTimes() {
        let saturday = DayPlanner.plan(DayInputs(day: day(5)), settings: settings(.fixed))
        XCTAssertTrue(saturday.isWorkday, "Every day, as before")
        XCTAssertEqual(saturday.checkIn, at(5, 12))
        XCTAssertEqual(saturday.checkout, at(5, 21, 30))
        let holiday = DayInputs(day: day(0), longEvents: [DayEventSample(title: "Quốc khánh", isHolidayCalendar: true)])
        XCTAssertTrue(DayPlanner.plan(holiday, settings: settings(.fixed)).isWorkday, "Holidays only in the automatic mode")
        let off = DayPlanner.plan(DayInputs(day: day(0), override: .off), settings: settings(.fixed))
        XCTAssertEqual(off.offReason, .manual)
        XCTAssertNil(off.checkIn)
    }

    func testBreakStaysInsideWorkingHours() {
        var schedule = WorkSchedule.standard
        schedule.days[0] = WeekdayHours(isWorkday: true, start: 13 * 60, end: 17 * 60)
        let plan = DayPlanner.plan(DayInputs(day: day(0)), settings: settings(schedule: schedule))
        XCTAssertEqual(plan.checkIn, at(0, 14), "An hour after an afternoon start, not before work")
    }

    // MARK: Week

    func testManualDaysSurviveRelearning() {
        var mine = WorkSchedule.standard
        mine.days[4] = WeekdayHours(isWorkday: true, start: 8 * 60, end: 12 * 60)
        mine.manualDays = [4]
        var learned = WorkSchedule.standard
        learned.days = learned.days.map { WeekdayHours(isWorkday: $0.isWorkday, start: 9 * 60 + 30, end: 18 * 60 + 30) }
        learned.lunch = 12 * 60 + 30
        let merged = mine.merging(learned: learned)
        XCTAssertEqual(merged.days[4].end, 12 * 60, "Friday was edited by hand")
        XCTAssertEqual(merged.days[0].start, 9 * 60 + 30)
        XCTAssertEqual(merged.lunch, 12 * 60 + 30)
        XCTAssertEqual(merged.summary, "T2–T5 9:30–18:30 · T6 8:00–12:00")
    }

    func testScheduleJSONMatchesTheServer() throws {
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(WorkSchedule.standard), encoding: .utf8))
        XCTAssertTrue(json.contains("\"work\":true"))
        XCTAssertTrue(json.contains("\"lunch\":720"))
        let back = try JSONDecoder().decode(WorkSchedule.self, from: Data(json.utf8))
        XCTAssertEqual(back, .standard)
    }
}
