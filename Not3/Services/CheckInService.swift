import Foundation
import HealthKit
import SwiftData

/// Writes check-ins and plans. Used by the sheet and by notification actions.
@MainActor
enum CheckInService {
    static func todaysCheckIn(_ context: ModelContext, now: Date = Date()) -> CheckIn? {
        let day = DayClock.startOfDay(now)
        var descriptor = FetchDescriptor<CheckIn>(predicate: #Predicate { $0.day == day })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    @discardableResult
    static func checkIn(for now: Date = Date(), in context: ModelContext) -> CheckIn {
        if let existing = todaysCheckIn(context, now: now) { return existing }
        let checkIn = CheckIn(day: DayClock.startOfDay(now))
        context.insert(checkIn)
        return checkIn
    }

    /// Quick answer from the notification / widget / Watch buttons: they only know the level,
    /// so the first feeling of that level is recorded.
    static func recordMood(_ mood: Mood, in context: ModelContext) {
        let checkIn = checkIn(in: context)
        let changed = checkIn.mood != mood
        let label = ChipStore.moodLabel(for: mood, in: context)
        checkIn.moodLabel = label
        checkIn.mood = mood
        bumpChip(group: .mood, label: label, in: context)
        try? context.save()
        if changed { recordInHealth(mood, kind: .momentaryEmotion) }
    }

    /// Apple Health → Tâm trạng, when the user turned it on (Settings → Sức khỏe).
    static func recordInHealth(_ mood: Mood, kind: HKStateOfMind.Kind) {
        Task { await HealthService.shared.recordStateOfMind(mood, kind: kind) }
    }

    struct Plan {
        var morningItems: [String]
        var mood: Mood?
        /// The picked feeling's name; nil = the level's default name.
        var moodLabel: String? = nil
        var task: AfternoonSuggestion?
        var time: TimeOption?
        var durationMinutes: Int?
        /// "Nếu lỡ giờ thì…"
        var coping: CopingPlan? = nil
    }

    @discardableResult
    static func save(_ plan: Plan, in context: ModelContext) -> TaskItem? {
        let checkIn = checkIn(in: context)
        let moodChanged = plan.mood != checkIn.mood
        checkIn.morningItems = plan.morningItems
        checkIn.moodLabel = plan.mood == nil ? nil : plan.moodLabel
        checkIn.mood = plan.mood
        if let text = checkIn.moodText { bumpChip(group: .mood, label: text, in: context) }
        if moodChanged, let mood = plan.mood { recordInHealth(mood, kind: .momentaryEmotion) }

        var created: TaskItem?
        if let suggestion = plan.task {
            let sentence = CheckInPlanner.sentence(task: suggestion.title, time: plan.time,
                                                   duration: plan.durationMinutes, coping: plan.coping)
            let task: TaskItem
            if let id = suggestion.taskId, let existing = TaskActions.task(id: id, in: context) {
                // Unfinished morning work (or a "Hộp chờ" item) moved to the afternoon: same task, new time.
                task = existing
                task.isSomeday = false
                task.plannedAt = plan.time?.date
                task.carriedSince = nil
                task.durationMinutes = plan.durationMinutes ?? task.durationMinutes
                if task.status == .done || task.status == .cancelled { task.status = .todo }
                task.ifThenSentence = sentence
                task.coping = plan.coping
                task.touch()
            } else {
                task = TaskItem(
                    title: suggestion.title,
                    category: suggestion.category,
                    plannedAt: plan.time?.date,
                    durationMinutes: plan.durationMinutes,
                    source: suggestion.source
                )
                task.ifThenSentence = sentence
                task.coping = plan.coping
                context.insert(task)
            }
            if !checkIn.afternoonTaskIds.contains(task.id) { checkIn.afternoonTaskIds.append(task.id) }
            created = task

            if let category = suggestion.category { bumpChip(group: .category, label: category, in: context) }
            if let duration = plan.durationMinutes { bumpChip(group: .duration, label: "\(duration)p", in: context) }
            if let time = plan.time { bumpChip(group: .time, label: time.label, in: context) }
        }
        checkIn.needsSync = true
        try? context.save()
        return created
    }

    /// "Dùng gợi ý" on the check-in notification, without opening the app: what the morning
    /// brought is confirmed as is, and the first afternoon idea (the server's, else unfinished
    /// work, else the rules) is planned at the first time that fits, with the last backup plan.
    /// No feeling is recorded: it can still be added in the app. Nil when there is nothing to plan.
    @discardableResult
    static func quickCheckIn(in context: ModelContext, now: Date = Date()) async -> TaskItem? {
        if todaysCheckIn(context, now: now)?.isDone == true { return nil }
        let supabase = SupabaseService.shared
        let records = await supabase.fetchSuggestions(day: now)
        let start = DayClock.startOfDay(now)

        let items = (try? context.fetch(FetchDescriptor<ExternalItem>(
            predicate: #Predicate { $0.occurredAt >= start },
            sortBy: [SortDescriptor(\.occurredAt)]
        ))) ?? []
        var morning = items
            .filter { $0.occurredAt <= now && $0.kind != "sleep" && $0.decision != "ignored" && $0.source != .journal }
            .map(\.title)
        var pickedIds: [UUID] = []
        for record in records where record.kind == "morning_chip" {
            guard let label = record.payload.label else { continue }
            pickedIds.append(record.id)
            if !morning.contains(label) { morning.append(label) }
        }

        let tasks = (try? context.fetch(FetchDescriptor<TaskItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)]))) ?? []
        let chips = (try? context.fetch(FetchDescriptor<Chip>())) ?? []
        var suggestion: AfternoonSuggestion?
        if let record = records.first(where: { $0.kind == "afternoon_task" && $0.payload.title != nil }),
           let title = record.payload.title {
            suggestion = AfternoonSuggestion(title: title, category: record.payload.category, source: .ai,
                                             durationMinutes: record.payload.durationMinutes, serverId: record.id)
        } else if let leftover = TodayList.tasks(tasks, now: now).first(where: { task in
            (task.status == .todo || task.status == .doing) && (task.plannedAt.map { $0 <= now } ?? true)
        }) {
            suggestion = AfternoonSuggestion(title: leftover.title, category: leftover.category, source: leftover.source,
                                             durationMinutes: leftover.durationMinutes, taskId: leftover.id)
        } else {
            suggestion = CheckInPlanner.suggestions(categories: chips, recentTasks: tasks, now: now).first
        }
        guard let suggestion else { return nil }

        let durations = AppSettings.checkInDurations
        let duration = suggestion.durationMinutes
            ?? (durations.contains(ChipCatalog.preferredDuration) ? ChipCatalog.preferredDuration : durations.first)
        let length = duration ?? ChipCatalog.preferredDuration
        let busy = CalendarService.shared.busyIntervals(on: now, tasks: tasks, excluding: suggestion.taskId)
        let own = CheckInPlanner.timeOptions(now: now)
        let options = (own + CheckInPlanner.gapOptions(now: now, duration: length, busy: busy, existing: own))
            .sorted { $0.date < $1.date }
        let time = CheckInPlanner.preferredTime(options, duration: length, busy: busy, now: now)
        let coping = CopingPlan(rawValue: UserDefaults.standard.string(forKey: SettingsKey.lastCopingPlan) ?? "")

        let plan = Plan(morningItems: morning, mood: nil, task: suggestion, time: time,
                        durationMinutes: duration, coping: coping)
        let task = save(plan, in: context)
        if let task, task.plannedAt != nil, UserDefaults.standard.bool(forKey: SettingsKey.addToCalendar),
           CalendarService.shared.isAuthorized {
            CalendarService.shared.writePlan(task)
            try? context.save()
        }
        if let task {
            await NotificationService.scheduleTaskNotifications(for: task, serverPushActive: supabase.hasServerPush)
        }
        await NotificationService.rescheduleCheckIns(in: context, serverPushActive: supabase.hasServerPush)
        await supabase.syncPending(context)
        if let id = suggestion.serverId { pickedIds.append(id) }
        let dismissed = records.map(\.id).filter { !pickedIds.contains($0) }
        await supabase.markSuggestions(picked: pickedIds, dismissed: dismissed)
        return task
    }

    /// "Khép lại hôm nay": marks the day closed with how the whole day felt (on device + Health).
    static func closeDay(mood: Mood?, moodLabel: String?, in context: ModelContext, now: Date = Date()) {
        let checkIn = checkIn(for: now, in: context)
        let changed = mood != checkIn.dayMood
        checkIn.closedAt = now
        checkIn.dayMood = mood
        checkIn.dayMoodLabel = mood == nil ? nil : moodLabel
        try? context.save()
        if changed, let mood { recordInHealth(mood, kind: .dailyMood) }
    }

    static func bumpChip(group: ChipGroup, label: String, in context: ModelContext) {
        let raw = group.rawValue
        let descriptor = FetchDescriptor<Chip>(predicate: #Predicate { $0.groupRaw == raw && $0.label == label })
        let chip = (try? context.fetch(descriptor).first) ?? {
            let chip = Chip(group: group, label: label, isBuiltIn: false)
            context.insert(chip)
            return chip
        }()
        chip.useCount += 1
        chip.lastUsedAt = Date()
    }
}
