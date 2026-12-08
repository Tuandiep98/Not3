import XCTest
@testable import Not3

final class CheckInLayoutTests: XCTestCase {
    private let now = DayClock.at(hour: 12, minute: 0, on: DayClock.calendar.date(from: DateComponents(year: 2026, month: 11, day: 2))!)

    // MARK: Morning

    func testBusySourcesBecomeOneChip() {
        let commits = (1...9).map { MorningEntry(title: "Commit \($0)", group: .github) }
        let entries = commits + [
            MorningEntry(title: "Standup", group: .calendar),
            MorningEntry(title: "1:1 với lead", group: .calendar),
            MorningEntry(title: "Gọi khách hàng", group: .manual),
            MorningEntry(title: "Review PR #42", group: .suggestion),
        ]
        let chips = CheckInLayout.morningChips(entries)
        XCTAssertEqual(chips.map(\.id), ["item-Review PR #42", "item-Gọi khách hàng", "group-\(MorningGroup.github.rawValue)",
                                         "item-Standup", "item-1:1 với lead"])
        XCTAssertEqual(chips[2].titles.count, 9)
    }

    func testTypedItemsNeverCollapse() {
        let entries = (1...6).map { MorningEntry(title: "Việc \($0)", group: .manual) }
        XCTAssertEqual(CheckInLayout.morningChips(entries).filter(\.isGroup).count, 0)
    }

    func testGroupChipCountsAndToggles() {
        let chip = MorningChip(group: .github, titles: ["a", "b", "c"], isGroup: true)
        XCTAssertEqual(CheckInLayout.groupTitle(chip, confirmed: ["a", "b", "c"]), "GitHub · 3")
        XCTAssertEqual(CheckInLayout.groupTitle(chip, confirmed: ["a"]), "GitHub · 1/3")
        XCTAssertEqual(CheckInLayout.toggling(chip, in: ["a", "b", "c", "x"]), ["x"], "all on → all off")
        XCTAssertEqual(CheckInLayout.toggling(chip, in: ["a"]), ["a", "b", "c"], "some on → all on")
    }

    // MARK: Afternoon

    private func candidate(_ title: String, _ reason: AfternoonCandidate.Reason) -> AfternoonCandidate {
        AfternoonCandidate(suggestion: AfternoonSuggestion(title: title, category: nil, source: .manual), reason: reason, detail: nil)
    }

    func testAfternoonIsRankedAndDeduplicated() {
        let ranked = CheckInLayout.ranked([
            candidate("Hộp chờ 1", .backlog),
            candidate("Viết test", .ai),
            candidate("Fix login", .carried),
            candidate("Viết test", .doing),
            candidate("Học Anki", .rule),
            candidate("Gọi Lan", .typed),
        ])
        XCTAssertEqual(ranked.map(\.suggestion.title), ["Gọi Lan", "Viết test", "Học Anki", "Fix login", "Hộp chờ 1"])
        XCTAssertEqual(ranked[1].reason, .doing, "the better reason wins")
    }

    func testOnlyAFewAreShownAndThePickedOneStays() {
        let ranked = (1...9).map { candidate("Việc \($0)", .carried) }
        let first = CheckInLayout.visible(ranked, selected: nil)
        XCTAssertEqual(first.shown.count, 5)
        XCTAssertEqual(first.hidden, 4)

        let picked = ranked[7].suggestion
        let second = CheckInLayout.visible(ranked, selected: picked)
        XCTAssertEqual(second.shown.count, 5)
        XCTAssertEqual(second.shown.last?.suggestion, picked)
        XCTAssertEqual(second.hidden, 4)
    }

    // MARK: Time

    private func option(_ hour: Int, _ minute: Int = 0) -> TimeOption {
        let label = String(format: "%02d:%02d", hour, minute)
        return TimeOption(id: label, label: label, date: DayClock.at(hour: hour, minute: minute, on: now))
    }

    func testTimesKeepThePickedEveningAndFreeOnes() {
        let evening = TimeOption(id: "evening", label: "Tối nay", date: DayClock.at(hour: 20, minute: 0, on: now))
        let options = [option(13), option(14), option(15, 30), option(16), option(17), evening]
        let shown = CheckInLayout.visibleTimes(options, selected: option(17), free: ["15:30", "16:00", "17:00"])
        XCTAssertEqual(shown.map(\.id), ["15:30", "16:00", "17:00", "evening"], "busy 13:00 / 14:00 go behind \"Giờ khác\"")
    }

    func testFewTimesAreAllShown() {
        let options = [option(14), option(16)]
        XCTAssertEqual(CheckInLayout.visibleTimes(options, selected: nil, free: []), options)
    }

    func testCarriedDetail() {
        let cal = DayClock.calendar
        XCTAssertEqual(CheckInLayout.carriedDetail(since: cal.date(byAdding: .day, value: -1, to: now)!, now: now), "Từ hôm qua")
        XCTAssertEqual(CheckInLayout.carriedDetail(since: cal.date(byAdding: .day, value: -4, to: now)!, now: now), "Tồn 4 ngày")
    }
}
