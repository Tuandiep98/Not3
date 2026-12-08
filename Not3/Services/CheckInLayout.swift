import Foundation

/// Where a "Sáng nay đã làm" item came from. The sheet shows one chip per busy source
/// ("GitHub · 9") instead of one chip per commit.
enum MorningGroup: Int, CaseIterable, Hashable, Sendable {
    /// Server chips (already a summary of the morning).
    case suggestion
    /// Typed in with "Thêm".
    case manual
    /// Finished in Not3 this morning.
    case tasks
    case github, jira, calendar, reminders, health, journal

    init(source: ExternalSource) {
        switch source {
        case .calendar: self = .calendar
        case .github: self = .github
        case .jira: self = .jira
        case .reminders: self = .reminders
        case .health: self = .health
        case .journal: self = .journal
        }
    }

    var label: String {
        switch self {
        case .suggestion: "Gợi ý"
        case .manual: "Tự thêm"
        case .tasks: "Việc xong"
        case .github: ExternalSource.github.label
        case .jira: ExternalSource.jira.label
        case .calendar: ExternalSource.calendar.label
        case .reminders: ExternalSource.reminders.label
        case .health: ExternalSource.health.label
        case .journal: ExternalSource.journal.label
        }
    }

    var systemImage: String {
        switch self {
        case .suggestion: "sparkles"
        case .manual: "pencil"
        case .tasks: "checkmark.circle"
        case .github: ExternalSource.github.systemImage
        case .jira: ExternalSource.jira.systemImage
        case .calendar: ExternalSource.calendar.systemImage
        case .reminders: ExternalSource.reminders.systemImage
        case .health: ExternalSource.health.systemImage
        case .journal: ExternalSource.journal.systemImage
        }
    }

    /// More items than this become one chip for the whole source. What the user typed always
    /// stays as it is; the server's summary chips are few and already short.
    var collapsesAbove: Int {
        switch self {
        case .manual: .max
        case .suggestion: 4
        default: 2
        }
    }
}

struct MorningEntry: Hashable, Sendable {
    let title: String
    let group: MorningGroup
}

/// One chip in "Sáng nay đã làm": a single item, or a whole source.
struct MorningChip: Identifiable, Hashable, Sendable {
    let group: MorningGroup
    /// One title for an item chip, all of the source's titles for a group chip.
    let titles: [String]
    let isGroup: Bool

    var id: String { isGroup ? "group-\(group.rawValue)" : "item-\(titles.first ?? "")" }
}

/// An afternoon option with why it is offered; the order of `Reason` is the order on screen.
struct AfternoonCandidate: Identifiable, Hashable, Sendable {
    enum Reason: Int, Comparable, Sendable {
        /// Typed in or said just now.
        case typed
        /// Already started ("Đang làm").
        case doing
        /// Planned for earlier today and not done.
        case plannedToday
        /// From the server (AI).
        case ai
        /// Category rules (a category not used this week).
        case rule
        /// Open from an earlier day.
        case carried
        /// A morning item left unticked above.
        case morningLeftover
        /// "Hộp chờ".
        case backlog

        static func < (lhs: Reason, rhs: Reason) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let suggestion: AfternoonSuggestion
    let reason: Reason
    /// Second line: "Đang làm", "Hẹn 9:30", "Tồn 3 ngày", "Gợi ý AI · 25′"…
    let detail: String?

    var id: String { suggestion.id }
}

/// What the check-in sheet shows when there is a lot: pure, so it is tested.
enum CheckInLayout {
    /// Afternoon options shown before "Xem thêm".
    static let visibleAfternoon = 5
    /// Time chips shown before "Giờ khác".
    static let visibleTimes = 4

    // MARK: Morning

    /// Chips in source order (summaries, typed, Not3, GitHub, Jira, Lịch, …); sources with more
    /// than `collapsesAbove` items become one chip. Order inside a source is kept.
    static func morningChips(_ entries: [MorningEntry]) -> [MorningChip] {
        var byGroup: [MorningGroup: [String]] = [:]
        for entry in entries where !(byGroup[entry.group]?.contains(entry.title) ?? false) {
            byGroup[entry.group, default: []].append(entry.title)
        }
        return MorningGroup.allCases.flatMap { group -> [MorningChip] in
            guard let titles = byGroup[group], !titles.isEmpty else { return [] }
            if titles.count > group.collapsesAbove {
                return [MorningChip(group: group, titles: titles, isGroup: true)]
            }
            return titles.map { MorningChip(group: group, titles: [$0], isGroup: false) }
        }
    }

    /// "GitHub · 9" when all are kept, "GitHub · 5/9" when some were taken off.
    static func groupTitle(_ chip: MorningChip, confirmed: Set<String>) -> String {
        let kept = chip.titles.filter(confirmed.contains).count
        let count = kept == chip.titles.count || kept == 0 ? "\(chip.titles.count)" : "\(kept)/\(chip.titles.count)"
        return "\(chip.group.label) · \(count)"
    }

    /// A group chip: all on → all off; otherwise all on.
    static func toggling(_ chip: MorningChip, in confirmed: Set<String>) -> Set<String> {
        if chip.titles.allSatisfy(confirmed.contains) {
            return confirmed.subtracting(chip.titles)
        }
        return confirmed.union(chip.titles)
    }

    // MARK: Afternoon

    /// By reason, then as given; one option per title (the best reason wins).
    static func ranked(_ candidates: [AfternoonCandidate]) -> [AfternoonCandidate] {
        var seen = Set<String>()
        return candidates.enumerated()
            .sorted { lhs, rhs in
                lhs.element.reason == rhs.element.reason ? lhs.offset < rhs.offset : lhs.element.reason < rhs.element.reason
            }
            .map(\.element)
            .filter { seen.insert($0.suggestion.title.lowercased()).inserted }
    }

    /// The first `limit`, with the picked one always among them (it takes the last place when it
    /// ranks lower), and how many are left for "Xem thêm".
    static func visible(_ ranked: [AfternoonCandidate], selected: AfternoonSuggestion?,
                        limit: Int = visibleAfternoon) -> (shown: [AfternoonCandidate], hidden: Int) {
        var shown = Array(ranked.prefix(limit))
        if let selected, !shown.contains(where: { $0.suggestion == selected }),
           let picked = ranked.first(where: { $0.suggestion == selected }) {
            if shown.count == limit { shown.removeLast() }
            shown.append(picked)
        }
        return (shown, ranked.count - shown.count)
    }

    // MARK: Time

    /// At most `limit` time chips: the picked one, "Tối nay", then the earliest free ones (busy
    /// ones only when nothing else is left). In time order.
    static func visibleTimes(_ options: [TimeOption], selected: TimeOption?, free: Set<String>,
                             limit: Int = visibleTimes) -> [TimeOption] {
        guard options.count > limit else { return options }
        var keep: [TimeOption] = []
        func add(_ option: TimeOption?) {
            guard let option, keep.count < limit, !keep.contains(option) else { return }
            keep.append(option)
        }
        add(selected)
        add(options.first { $0.id == "evening" })
        for option in options where free.contains(option.id) { add(option) }
        for option in options { add(option) }
        return keep.sorted { $0.date < $1.date }
    }

    // MARK: Text

    /// "Tồn 3 ngày" / "Từ hôm qua" for work open since `since`.
    static func carriedDetail(since: Date, now: Date) -> String {
        let cal = DayClock.calendar
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: since), to: cal.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return "Còn mở"
        case 1: return "Từ hôm qua"
        default: return "Tồn \(days) ngày"
        }
    }
}
