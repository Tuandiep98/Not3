import Foundation
import SwiftData

/// App side of "Lịch làm việc": gathers the signals and learns the week, plans the next days
/// (`DayPlanner`), hands the times to notifications, the Today screen and the server, and closes
/// days nobody closed.
@MainActor
enum WorkScheduleService {
    /// Learn again a week after a pass that found the schedule, a day after one that did not.
    static let relearnAfter: TimeInterval = 7 * 86_400
    static let retryLearnAfter: TimeInterval = 86_400
    /// "Để sau" on the offer: asked again after this.
    static let offerSnooze: TimeInterval = 30 * 86_400
    static let planDays = 7
    /// Days before today are closed automatically from this hour.
    static let autoCloseHour = 4

    // MARK: Learning

    static func learnIfDue(in context: ModelContext, now: Date = Date()) async {
        if let last = ScheduleStore.lastLearnAt {
            let wait = ScheduleStore.learned?.isReady == true ? relearnAfter : retryLearnAfter
            guard now.timeIntervalSince(last) >= wait else { return }
        }
        await learn(in: context, now: now)
    }

    /// The last 8 weeks of Lịch, GitHub, Jira and work tasks → the week, and how far each source
    /// can be trusted. Once "Theo lịch làm việc" is on, the week follows (days edited by hand stay).
    @discardableResult
    static func learn(in context: ModelContext, now: Date = Date()) async -> LearnedSchedule {
        let today = DayClock.startOfDay(now)
        let from = DayClock.calendar.date(byAdding: .day, value: -ScheduleLearner.lookbackDays, to: today) ?? today
        let calendar = CalendarService.shared
        var signals = WorkSignals.calendar(calendar.eventSamples(from: from, to: today))
        let activity = await SupabaseService.shared.fetchActivity(from: from, to: today)
        signals += WorkSignals.activity(activity.map {
            ActivitySample(source: $0.source, kind: $0.kind, scope: $0.scope, start: $0.startedAt, end: $0.endedAt)
        })
        signals += WorkSignals.tasks(taskSamples(in: context, from: from))

        let learned = ScheduleLearner.learn(signals, labels: calendar.signalLabels(), now: now)
        // GitHub / Jira gave nothing although the last pass had them (offline, server down):
        // keep that pass and try again tomorrow rather than learn from half the data. After three
        // weeks the sources are taken as really gone (disconnected).
        if activity.isEmpty, let previous = ScheduleStore.learned,
           previous.sources.contains(where: { ($0.kind == .github || $0.kind == .jira) && $0.activeDays > 0 }),
           now.timeIntervalSince(previous.learnedAt) < 21 * 86_400 {
            ScheduleStore.lastLearnAt = now.addingTimeInterval(retryLearnAfter - relearnAfter)
            return previous
        }
        ScheduleStore.learned = learned
        ScheduleStore.lastLearnAt = now
        if ScheduleStore.mode == .auto, learned.isReady {
            let merged = ScheduleStore.schedule.merging(learned: learned.schedule)
            if merged != ScheduleStore.schedule {
                ScheduleStore.schedule = merged
                await scheduleChanged(in: context)
            }
        }
        return learned
    }

    /// Finished work tasks: a work category, a PR / ticket link, or created from GitHub / Jira.
    private static func taskSamples(in context: ModelContext, from: Date) -> [TaskSample] {
        let work = workCategories(in: context)
        let tasks = (try? context.fetch(FetchDescriptor<TaskItem>())) ?? []
        return tasks.compactMap { task in
            guard task.status == .done, let done = task.completedAt, done >= from else { return nil }
            return TaskSample(startedAt: task.startedAt, completedAt: done, isWork: isWork(task, categories: work))
        }
    }

    private static func workCategories(in context: ModelContext) -> Set<String> {
        let chips = (try? context.fetch(FetchDescriptor<Chip>())) ?? []
        return Set(chips.filter { $0.group == .category && $0.isWork }.map(\.label))
    }

    private static func isWork(_ task: TaskItem, categories: Set<String>) -> Bool {
        task.linkURL != nil || task.source == .integration || task.category.map { categories.contains($0) } == true
    }

    // MARK: Offer ("Not3 nhận ra lịch làm việc của bạn")

    static func shouldOffer(now: Date = Date()) -> Bool {
        guard ScheduleStore.mode == .fixed, ScheduleStore.learned?.isReady == true else { return false }
        guard let dismissed = ScheduleStore.offerDismissedAt else { return true }
        return now.timeIntervalSince(dismissed) >= offerSnooze
    }

    /// "Áp dụng": the learned week (days already edited by hand stay) and the automatic mode.
    static func applyLearned(in context: ModelContext) async {
        if let learned = ScheduleStore.learned {
            ScheduleStore.schedule = ScheduleStore.hasSchedule
                ? ScheduleStore.schedule.merging(learned: learned.schedule) : learned.schedule
        }
        ScheduleStore.mode = .auto
        ScheduleStore.offerDismissedAt = nil
        await scheduleChanged(in: context)
    }

    static func dismissOffer(now: Date = Date()) {
        ScheduleStore.offerDismissedAt = now
    }

    /// Mode, week or a day changed: notifications, server and widgets follow.
    static func scheduleChanged(in context: ModelContext) async {
        invalidate()
        let supabase = SupabaseService.shared
        await NotificationService.rescheduleCheckIns(in: context, serverPushActive: supabase.hasServerPush)
        await NotificationService.rescheduleShutdown(in: context)
        await supabase.upsertProfile()
        await uploadPlans(in: context)
        WidgetBridge.publish()
    }

    // MARK: Days

    /// "Hôm nay nghỉ" / "Hôm nay vẫn làm" / back to what the week and the calendar say (nil).
    static func setOverride(_ value: DayOverride?, on day: Date = Date(), in context: ModelContext) async {
        ScheduleStore.setOverride(value, on: day)
        await scheduleChanged(in: context)
    }

    static func plan(on day: Date, in context: ModelContext, tasks: [TaskItem]? = nil) -> DayPlan {
        let all = tasks ?? ((try? context.fetch(FetchDescriptor<TaskItem>())) ?? [])
        let start = DayClock.startOfDay(day)
        let end = DayClock.endOfDay(day)
        let plannedEnds = all.compactMap { task -> Date? in
            guard task.status == .todo || task.status == .doing, !task.isSomeday,
                  let at = task.plannedAt, at >= start, at < end else { return nil }
            return at.addingTimeInterval(Double(task.durationMinutes ?? 0) * 60)
        }
        let calendar = CalendarService.shared
        let inputs = DayInputs(
            day: start,
            meetings: calendar.meetingIntervals(on: start),
            longEvents: calendar.longEvents(on: start),
            override: ScheduleStore.override(on: start),
            plannedEnds: plannedEnds
        )
        return DayPlanner.plan(inputs, settings: ScheduleStore.plannerSettings)
    }

    /// Today and the days after it.
    static func plans(from now: Date = Date(), days: Int = planDays, in context: ModelContext) -> [DayPlan] {
        let tasks = (try? context.fetch(FetchDescriptor<TaskItem>())) ?? []
        let today = DayClock.startOfDay(now)
        let result = (0..<days).compactMap { offset in
            DayClock.calendar.date(byAdding: .day, value: offset, to: today).map { plan(on: $0, in: context, tasks: tasks) }
        }
        if let first = result.first { cache = (DayClock.isoDay(now), first, now) }
        return result
    }

    private static var cache: (key: String, plan: DayPlan, at: Date)?

    /// Today's plan; the Today screen asks every minute, so it is kept for 2 minutes.
    static func today(in context: ModelContext, now: Date = Date()) -> DayPlan {
        let key = DayClock.isoDay(now)
        if let cache, cache.key == key, now.timeIntervalSince(cache.at) < 120, now >= cache.at { return cache.plan }
        let result = plan(on: now, in: context)
        cache = (key, result, now)
        return result
    }

    static func invalidate() {
        cache = nil
    }

    /// Each day's check-in times go up, so the server pushes at the same moments.
    static func uploadPlans(in context: ModelContext, now: Date = Date()) async {
        guard SupabaseService.shared.isSignedIn else { return }
        await SupabaseService.shared.uploadDayPlans(plans(from: now, in: context))
    }

    // MARK: Days nobody closed

    /// The next morning, every recent day left open is closed without a feeling. Plans still open
    /// from it move on without counting as "dời": personal ones to today, work to the next working
    /// day (no Saturday reminder for Friday's work), same time of day.
    static func autoCloseIfNeeded(in context: ModelContext, serverPushActive: Bool, now: Date = Date()) async {
        guard AppSettings.shutdownEnabled, DayClock.calendar.component(.hour, from: now) >= autoCloseHour else { return }
        let cal = DayClock.calendar
        let today = DayClock.startOfDay(now)
        let tasks = (try? context.fetch(FetchDescriptor<TaskItem>())) ?? []
        let checkIns = (try? context.fetch(FetchDescriptor<CheckIn>())) ?? []
        let work = workCategories(in: context)
        var nextWorkday: Date?
        var changed = false

        for offset in stride(from: 7, through: 1, by: -1) {
            guard let day = cal.date(byAdding: .day, value: -offset, to: today) else { continue }
            let dayEnd = DayClock.endOfDay(day)
            let checkIn = checkIns.first { $0.day == day }
            if checkIn?.closedAt != nil { continue }
            let open = tasks.filter { task in
                task.status == .todo && !task.isSomeday && TodayList.needsShutdownDecision(task)
                    && (task.plannedAt.map { $0 >= day && $0 < dayEnd } ?? false)
            }
            guard checkIn != nil || !open.isEmpty else { continue }

            for task in open {
                let target: Date
                if isWork(task, categories: work) {
                    if nextWorkday == nil { nextWorkday = firstWorkday(from: today, in: context, tasks: tasks) }
                    target = nextWorkday ?? today
                } else {
                    target = today
                }
                await carryOver(task, to: target, now: now, serverPushActive: serverPushActive)
            }
            let closing: CheckIn
            if let checkIn {
                closing = checkIn
            } else {
                closing = CheckIn(day: day)
                // Closing is on device only; an empty check-in row is not worth uploading.
                closing.needsSync = false
                context.insert(closing)
            }
            closing.closedAt = now
            closing.autoClosed = true
            changed = true
        }
        if changed { try? context.save() }
    }

    private static func firstWorkday(from today: Date, in context: ModelContext, tasks: [TaskItem]) -> Date? {
        for offset in 0..<14 {
            guard let day = DayClock.calendar.date(byAdding: .day, value: offset, to: today) else { break }
            if plan(on: day, in: context, tasks: tasks).isWorkday { return day }
        }
        return nil
    }

    private static func carryOver(_ task: TaskItem, to day: Date, now: Date, serverPushActive: Bool) async {
        guard let planned = task.plannedAt else { return }
        let time = DayClock.calendar.dateComponents([.hour, .minute], from: planned)
        task.carriedSince = task.carriedSince ?? DayClock.startOfDay(planned)
        task.plannedAt = DayClock.at(hour: time.hour ?? 14, minute: time.minute ?? 0, on: day)
        if task.ifThenSentence != nil {
            task.ifThenSentence = CheckInPlanner.sentence(task: task.title, at: task.plannedAt,
                                                          duration: task.durationMinutes, coping: task.coping, now: now)
        }
        task.touch()
        if task.calendarEventId != nil { CalendarService.shared.writePlan(task) }
        await NotificationService.scheduleTaskNotifications(for: task, serverPushActive: serverPushActive)
    }
}
