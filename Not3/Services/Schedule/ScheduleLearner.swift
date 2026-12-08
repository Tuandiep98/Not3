import Foundation

// Learns the working week from the last 8 weeks of work signals (`WorkSignals`).
//
// 1. Which source to believe. Every source ("channel": one calendar, one GitHub repo, Jira, việc
//    Not3) is checked against all the others, leave-one-out: on each day it was active, how much
//    of it falls inside the working window the *other* sources show (± 30′)? Days it is active
//    while every other source is quiet, on a weekday they are usually off (a personal repo at the
//    weekend), count as poor agreement. The average is pulled toward a neutral 0.6 while there
//    are few days to compare. Below 0.45 → "nhiễu", ignored; the best source gets full weight and
//    the others weight in proportion. Two passes: the second judges every source against the
//    others with the noisy ones already left out.
// 2. Each day's working window. Timed signals ≤ 3 h apart form clusters; clusters lighter than a
//    quarter of the heaviest are dropped (a lone push at 23:00, an early errand). The window runs
//    from the first to the last cluster kept. (Step 1 uses a looser 10% for its reference window.)
// 3. The week. A day is worked when its weighted minutes reach 60, or when its window spans 3 h
//    with at least 3 signals (pushes spread over a day are short each). A weekday is a workday when it
//    was worked in ≥ 60% of the observed weeks (weeks with no signal at all — holidays, before a
//    source was connected — are not counted). Start / end are the medians of that weekday's
//    windows (rounded to 15′); with fewer than 3 samples the weekday borrows from T2–T6 or the
//    weekend as a group. The midday break is the quietest hour between 11:00 and 14:30.

struct SourceReliability: Codable, Equatable, Hashable, Sendable, Identifiable {
    enum Status: String, Codable, Sendable {
        case trusted, fair, noisy, unknown

        var label: String {
            switch self {
            case .trusted: "Tin cậy"
            case .fair: "Trung bình"
            case .noisy: "Nhiễu · bỏ qua"
            case .unknown: "Chưa đủ dữ liệu"
            }
        }
    }

    /// The channel ("calendar:<id>", "github:<repo>", "jira", "task").
    var id: String
    var kind: SignalKind
    var label: String
    /// Agreement with the other sources, 0…1.
    var score: Double
    /// Days its times could be checked against the other sources.
    var comparedDays: Int
    /// Days it was the only source, on a weekday the others are usually off.
    var loneDays: Int
    var activeDays: Int
    var status: Status
    /// Its weight in the schedule relative to the best source (0 = ignored).
    var weight: Double
}

struct LearnedSchedule: Codable, Equatable, Sendable {
    var schedule: WorkSchedule
    /// Share of observed weeks each weekday was worked, Monday first.
    var workedShare: [Double]
    /// Observed weeks per weekday.
    var samples: [Int]
    var observedWeeks: Int
    var workedDays: Int
    /// Best first.
    var sources: [SourceReliability]
    var learnedAt: Date

    /// Enough history to offer the schedule.
    var isReady: Bool {
        observedWeeks >= ScheduleLearner.minWeeks && workedDays >= ScheduleLearner.minWorkedDays
    }
}

enum ScheduleLearner {
    static let lookbackDays = 56
    static let minWeeks = 3
    static let minWorkedDays = 8
    /// Weighted minutes for a day to count as worked…
    static let workedMinutes = 60.0
    /// …or a window this long, with this many signals in it.
    static let workedSpan: TimeInterval = 3 * 3600
    static let workedSignals = 3
    /// Presence-only signals count at most a full day.
    static let maxSignalMinutes = 8.0 * 60
    static let clusterGap: TimeInterval = 3 * 3600
    static let clusterShare = 0.25
    /// Looser when the window is only a reference for judging another source: dropping a real
    /// morning stand-up there would make a good source look noisy.
    static let referenceShare = 0.1
    /// A window needs more than one lone weak signal.
    static let minCoreMass = 20.0
    static let slack: TimeInterval = 30 * 60
    static let neutralScore = 0.6
    static let shrinkDays = 3.0
    static let loneAgreement = 0.25
    /// The others are "usually off" on a weekday they are active on less often than this.
    static let othersUsuallyOff = 0.3
    /// The others need this many active days before a lone day counts against a source.
    static let minReferenceDays = 10
    static let noisyBelow = 0.45
    static let trustedFrom = 0.75
    static let minJudgedDays = 3
    static let minNoisyDays = 5
    static let workdayShare = 0.6
    static let minSamples = 3

    // MARK: Learn

    static func learn(_ signals: [WorkSignal], labels: [String: String] = [:], now: Date,
                      calendar: Calendar = DayClock.calendar) -> LearnedSchedule {
        let today = calendar.startOfDay(for: now)
        let from = calendar.date(byAdding: .day, value: -lookbackDays, to: today) ?? today
        var byDay: [Date: [WorkSignal]] = [:]
        for signal in signals where signal.start >= from && signal.start < today {
            byDay[calendar.startOfDay(for: signal.start), default: []].append(signal)
        }
        let channels = Set(byDay.values.flatMap { $0.map(\.channel) })

        // Pass 1 judges with the priors; pass 2 with the noisy sources already left out.
        var factors = Dictionary(uniqueKeysWithValues: channels.map { ($0, 1.0) })
        var sources: [SourceReliability] = []
        for _ in 0..<2 {
            sources = assess(byDay: byDay, channels: channels, factors: factors, labels: labels, calendar: calendar)
            factors = weights(sources)
        }
        sources = sources.map { (source: SourceReliability) -> SourceReliability in
            var weighted = source
            weighted.weight = factors[source.id] ?? 0
            return weighted
        }
            .sorted { ($0.weight, $0.activeDays, $1.id) > ($1.weight, $1.activeDays, $0.id) }

        // Each past day: worked or not, and its window.
        var worked: [Date: DateInterval?] = [:]
        var observedWeeks = Set<Date>()
        for (day, daySignals) in byDay {
            let mass = daySignals.reduce(0.0) { $0 + weight($1, factors) * min($1.minutes, maxSignalMinutes) }
            guard mass > 0 else { continue }
            observedWeeks.insert(weekStart(day, calendar))
            let window = core(daySignals, factors: factors)
            let spread = (window?.duration ?? 0) >= workedSpan
                && daySignals.filter({ $0.hasTiming && weight($0, factors) > 0 }).count >= workedSignals
            // updateValue: a worked day without a usable window still counts as worked.
            if mass >= workedMinutes || spread { worked.updateValue(window, forKey: day) }
        }

        // Every day of an observed week, per weekday.
        var observed = [Int](repeating: 0, count: 7)
        var workedCount = [Int](repeating: 0, count: 7)
        var windows = [[(start: Int, end: Int)]](repeating: [], count: 7)
        var day = from
        while day < today {
            if observedWeeks.contains(weekStart(day, calendar)) {
                let w = WorkSchedule.weekdayIndex(day, calendar: calendar)
                observed[w] += 1
                if let window = worked[day] {
                    workedCount[w] += 1
                    if let window { windows[w].append(minutes(of: window, on: day)) }
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        var share = [Double](repeating: 0, count: 7)
        var days = WorkSchedule.standard.days
        for w in 0..<7 {
            let group = w < 5 ? Array(0..<5) : [5, 6]
            if observed[w] >= minSamples {
                share[w] = Double(workedCount[w]) / Double(observed[w])
            } else {
                let n = group.reduce(0) { $0 + observed[$1] }
                let k = group.reduce(0) { $0 + workedCount[$1] }
                share[w] = n > 0 ? Double(k) / Double(n) : (w < 5 ? 1 : 0)
            }
            let own = windows[w]
            let pooled = group.flatMap { windows[$0] }
            let all = windows.flatMap { $0 }
            let source = own.count >= minSamples ? own : pooled.count >= minSamples ? pooled : all
            var start = WorkSchedule.defaultStart
            var end = WorkSchedule.defaultEnd
            if !source.isEmpty {
                start = rounded(median(source.map { $0.start }))
                end = rounded(median(source.map { $0.end }))
            }
            if end < start + 120 { end = min(start + 8 * 60, 1425) }
            days[w] = WeekdayHours(isWorkday: share[w] >= workdayShare, start: start, end: min(end, 1425))
        }

        let workedDays = worked.count
        let lunch = middayBreak(byDay: byDay, worked: worked, factors: factors, calendar: calendar)
        return LearnedSchedule(
            schedule: WorkSchedule(days: days, lunch: lunch),
            workedShare: share,
            samples: observed,
            observedWeeks: observedWeeks.count,
            workedDays: workedDays,
            sources: sources,
            learnedAt: now
        )
    }

    // MARK: Source reliability

    static func weight(_ signal: WorkSignal, _ factors: [String: Double]) -> Double {
        signal.prior * (factors[signal.channel] ?? 1)
    }

    /// Relative to the best source; noisy ones get 0.
    static func weights(_ sources: [SourceReliability]) -> [String: Double] {
        let best = sources.filter { $0.status != .noisy }.map(\.score).max() ?? 1
        return Dictionary(uniqueKeysWithValues: sources.map { source in
            (source.id, source.status == .noisy ? 0 : (best > 0 ? min(1, source.score / best) : 1))
        })
    }

    static func assess(byDay: [Date: [WorkSignal]], channels: Set<String>, factors: [String: Double],
                       labels: [String: String], calendar: Calendar) -> [SourceReliability] {
        var results: [SourceReliability] = []
        for channel in channels.sorted() {
            var agreementSum = 0.0
            var compared = 0
            var active = 0
            var loneWeekdays: [Int] = []
            var othersActive = [Int](repeating: 0, count: 7)
            var anyActive = [Int](repeating: 0, count: 7)
            var othersDays = 0

            for (day, daySignals) in byDay {
                let w = WorkSchedule.weekdayIndex(day, calendar: calendar)
                let own = daySignals.filter { $0.channel == channel }
                let others = daySignals.filter { $0.channel != channel && weight($0, factors) > 0 }
                anyActive[w] += 1
                if !others.isEmpty {
                    othersActive[w] += 1
                    othersDays += 1
                }
                guard !own.isEmpty else { continue }
                active += 1
                let timed = own.filter(\.hasTiming)
                if !timed.isEmpty, let window = core(others, factors: factors, share: referenceShare) {
                    compared += 1
                    let widened = DateInterval(start: window.start.addingTimeInterval(-slack),
                                               end: window.end.addingTimeInterval(slack))
                    agreementSum += agreement(timed, within: widened)
                } else if others.isEmpty {
                    loneWeekdays.append(w)
                }
            }

            // Active alone on a weekday the other sources are usually off: probably not work.
            let lone = othersDays < minReferenceDays ? 0 : loneWeekdays.filter { w in
                anyActive[w] > 0 && Double(othersActive[w]) / Double(anyActive[w]) < othersUsuallyOff
            }.count
            agreementSum += Double(lone) * loneAgreement
            let judged = compared + lone
            let score = (agreementSum + neutralScore * shrinkDays) / (Double(judged) + shrinkDays)
            let status: SourceReliability.Status = judged < minJudgedDays ? .unknown
                : score < noisyBelow ? (judged >= minNoisyDays ? .noisy : .fair)
                : score >= trustedFrom ? .trusted : .fair
            results.append(SourceReliability(
                id: channel, kind: kind(of: channel), label: label(for: channel, labels: labels),
                score: score, comparedDays: compared, loneDays: lone, activeDays: active,
                status: status, weight: 1
            ))
        }

        // "Nhiễu" needs a source to disagree with: one that is itself judged and not noisy.
        // Without one, nothing is thrown away.
        let references = results.filter { $0.status == .trusted || $0.status == .fair }
        return results.map { (source: SourceReliability) -> SourceReliability in
            guard source.status == .noisy else { return source }
            let hasReference = references.contains { $0.id != source.id && $0.comparedDays >= minJudgedDays }
            var kept = source
            if !hasReference { kept.status = .fair }
            return kept
        }
    }

    /// Share of the signals' weight inside `window` (points: in or out; spans: by overlap).
    static func agreement(_ signals: [WorkSignal], within window: DateInterval) -> Double {
        var inside = 0.0
        var total = 0.0
        for signal in signals {
            let w = signal.prior * signal.minutes
            total += w
            if signal.isPoint {
                if window.contains(signal.start) { inside += w }
            } else {
                let overlap = min(signal.end, window.end).timeIntervalSince(max(signal.start, window.start))
                inside += w * max(0, overlap) / signal.end.timeIntervalSince(signal.start)
            }
        }
        return total > 0 ? inside / total : 0
    }

    // MARK: Day window

    /// The day's working window: clusters of timed signals ≤ 3 h apart, the light ones dropped.
    static func core(_ signals: [WorkSignal], factors: [String: Double], share: Double = clusterShare) -> DateInterval? {
        let timed = signals.filter { $0.hasTiming && weight($0, factors) > 0 }.sorted { $0.start < $1.start }
        var clusters: [(start: Date, end: Date, mass: Double)] = []
        for signal in timed {
            let mass = weight(signal, factors) * signal.minutes
            if var last = clusters.last, signal.start.timeIntervalSince(last.end) <= clusterGap {
                last.end = max(last.end, signal.end)
                last.mass += mass
                clusters[clusters.count - 1] = last
            } else {
                clusters.append((signal.start, signal.end, mass))
            }
        }
        guard let heaviest = clusters.map({ $0.mass }).max(), heaviest > 0 else { return nil }
        let kept = clusters.filter { $0.mass >= heaviest * share }
        guard kept.reduce(0.0, { $0 + $1.mass }) >= minCoreMass,
              let start = kept.map({ $0.start }).min(), let end = kept.map({ $0.end }).max() else { return nil }
        return DateInterval(start: start, end: max(start, end))
    }

    // MARK: Midday break

    static let breakSearch = (from: 10 * 60 + 30, to: 14 * 60 + 30)
    static let breakStarts = (from: 11 * 60, to: 13 * 60 + 30)

    /// Start of the quietest hour around midday on worked days, when it is clearly quieter than
    /// the rest of that stretch; else 12:00.
    static func middayBreak(byDay: [Date: [WorkSignal]], worked: [Date: DateInterval?], factors: [String: Double],
                            calendar: Calendar) -> Int {
        let bucket = 15
        let count = (breakSearch.to - breakSearch.from) / bucket
        var load = [Double](repeating: 0, count: count)
        for (day, window) in worked where window != nil {
            for signal in byDay[day] ?? [] where signal.hasTiming {
                let w = weight(signal, factors)
                guard w > 0 else { continue }
                let half = signal.isPoint ? WorkSignals.pointMinutes * 30 : 0
                let start = signal.start.addingTimeInterval(-half).timeIntervalSince(day) / 60
                let end = signal.end.addingTimeInterval(half).timeIntervalSince(day) / 60
                for i in 0..<count {
                    let b0 = Double(breakSearch.from + i * bucket)
                    let overlap = min(end, b0 + Double(bucket)) - max(start, b0)
                    if overlap > 0 { load[i] += w * overlap }
                }
            }
        }
        let total = load.reduce(0, +)
        guard total > 0 else { return WorkSchedule.defaultLunch }
        let typical = total / Double(count) * 4
        var best: (start: Int, load: Double)?
        for startMinute in stride(from: breakStarts.from, through: breakStarts.to, by: bucket) {
            let i = (startMinute - breakSearch.from) / bucket
            guard i + 4 <= count else { break }
            let sum = load[i..<(i + 4)].reduce(0, +)
            if let current = best {
                let closer = abs(startMinute - WorkSchedule.defaultLunch) < abs(current.start - WorkSchedule.defaultLunch)
                if sum < current.load - 0.0001 || (abs(sum - current.load) < 0.0001 && closer) {
                    best = (startMinute, sum)
                }
            } else {
                best = (startMinute, sum)
            }
        }
        guard let best, best.load <= typical * 0.6 else { return WorkSchedule.defaultLunch }
        return best.start
    }

    // MARK: Helpers

    static func kind(of channel: String) -> SignalKind {
        SignalKind(rawValue: String(channel.split(separator: ":", maxSplits: 1).first ?? "")) ?? .task
    }

    /// "GitHub · app-ios", "Lịch · Công việc", "Jira".
    static func label(for channel: String, labels: [String: String]) -> String {
        if let label = labels[channel] { return label }
        let parts = channel.split(separator: ":", maxSplits: 1).map(String.init)
        let kind = kind(of: channel)
        guard parts.count > 1, !parts[1].isEmpty, kind == .github else { return kind.label }
        return "\(kind.label) · \(parts[1])"
    }

    private static func weekStart(_ day: Date, _ calendar: Calendar) -> Date {
        calendar.dateInterval(of: .weekOfYear, for: day)?.start ?? calendar.startOfDay(for: day)
    }

    /// Window as minutes after that day's midnight (an end past midnight stops at 23:45).
    private static func minutes(of window: DateInterval, on day: Date) -> (start: Int, end: Int) {
        let start = Int(window.start.timeIntervalSince(day) / 60)
        let end = Int(window.end.timeIntervalSince(day) / 60)
        return (max(0, min(start, 1425)), max(0, min(end, 1425)))
    }

    static func median(_ values: [Int]) -> Int {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    static func rounded(_ minutes: Int, to step: Int = 15) -> Int {
        Int((Double(minutes) / Double(step)).rounded()) * step
    }
}
