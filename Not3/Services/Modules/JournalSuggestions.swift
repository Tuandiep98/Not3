import Foundation
import SwiftData
import SwiftUI
#if canImport(JournalingSuggestions)
import JournalingSuggestions
#endif

/// Apple's Journaling Suggestions (module "Gợi ý nhật ký", iPhone only). There is no permission to
/// read in the background: the system picker shows the user's moments — workouts, places,
/// photos, music, people — and the app only receives the one the user picks. That moment becomes
/// a done item of its day and a line in Nhật ký. Stays on device.
@MainActor
enum JournalSuggestions {
    static var isSupported: Bool {
        #if canImport(JournalingSuggestions) && !targetEnvironment(simulator)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    /// Title of a moment the system gave none.
    static let untitled = "Khoảnh khắc"

    /// A picked moment → an item of today and a line in today's Nhật ký. The picker mostly offers
    /// moments of the past days: one from an earlier day is added now, with its own day in the
    /// text ("Chạy bộ (30/11)"), so it lands in today's note instead of a past one nobody opens.
    /// False when it was already added.
    @discardableResult
    static func add(title: String, date: DateInterval?, in context: ModelContext, now: Date = Date()) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = trimmed.isEmpty ? untitled : trimmed
        let start = date?.start ?? now
        let at: Date
        if DayClock.calendar.isDate(start, inSameDayAs: now) {
            at = min(start, now)
        } else {
            at = now
            if start < now { text += " (\(DayClock.dayMonth(start)))" }
        }
        // Keyed by the moment's own time: picking the same moment again does not add it twice.
        let id = "\(text)@\(Int(start.timeIntervalSince1970))"
        let raw = ExternalSource.journal.rawValue
        let existing = (try? context.fetchCount(FetchDescriptor<ExternalItem>(predicate: #Predicate {
            $0.sourceRaw == raw && $0.externalId == id
        }))) ?? 0
        guard existing == 0 else { return false }
        let item = ExternalItem(source: .journal, externalId: id, title: text, url: nil, occurredAt: at)
        item.kind = "moment"
        context.insert(item)
        try? context.save()
        JournalService.updateToday(in: context, now: now)
        WidgetBridge.publishSoon()
        return true
    }
}

/// "Thêm khoảnh khắc": opens the system Journaling Suggestions picker.
struct MomentPickerButton: View {
    var title = "Thêm khoảnh khắc"

    var body: some View {
        #if canImport(JournalingSuggestions) && !targetEnvironment(simulator)
        JournalingSuggestionsPicker {
            Label(title, systemImage: "sparkles")
        } onCompletion: { suggestion in
            let title = suggestion.title
            let date = suggestion.date
            await MainActor.run {
                JournalSuggestions.add(title: title, date: date, in: Persistence.shared.mainContext)
            }
        }
        #else
        EmptyView()
        #endif
    }
}
