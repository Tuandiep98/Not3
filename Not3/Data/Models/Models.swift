import Foundation
import SwiftData

// Local SwiftData models. Supabase is the source of truth for tasks, check-ins and chips
// (see README §7); SwiftData is the offline cache + write-ahead store.
// Every property has a default and relationships are optional so the store stays CloudKit-compatible.

enum TaskStatus: String, Codable, CaseIterable, Sendable {
    case todo, doing, done, cancelled

    var label: String {
        switch self {
        case .todo: "Chưa làm"
        case .doing: "Đang làm"
        case .done: "Xong"
        case .cancelled: "Đã huỷ"
        }
    }
}

enum TaskSource: String, Codable, Sendable {
    case manual, ai, integration
}

/// How the morning went, as a level. The user names their own feelings (`Chip` in group `.mood`,
/// each with one of these levels); the server and weekly summary count the level.
enum Mood: String, Codable, CaseIterable, Identifiable, Sendable {
    case good, ok, empty

    var id: String { rawValue }

    /// Default name of the built-in feeling for this level.
    var label: String {
        switch self {
        case .good: "Hiệu quả"
        case .ok: "Bình thường"
        case .empty: "Trống"
        }
    }

    /// Level name in the feeling editor.
    var levelLabel: String {
        switch self {
        case .good: "Tốt"
        case .ok: "Vừa"
        case .empty: "Chưa tốt"
        }
    }

    var symbol: String {
        switch self {
        case .good: "sun.max.fill"
        case .ok: "cloud.sun.fill"
        case .empty: "moon.zzz.fill"
        }
    }

    var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

enum ChipGroup: String, Codable, Sendable {
    case category, duration, time, mood, item, ai
}

enum ExternalSource: String, Codable, Sendable {
    case calendar, github, jira
    /// Apple modules read on device only (README §11): never uploaded, never pulled from the server.
    case reminders, health, journal

    /// Synced through the server (`external_items`); the rest are read on this device.
    static let server: [ExternalSource] = [.github, .jira]

    var label: String {
        switch self {
        case .calendar: "Lịch"
        case .github: "GitHub"
        case .jira: "Jira"
        case .reminders: "Lời nhắc"
        case .health: "Sức khỏe"
        case .journal: "Gợi ý nhật ký"
        }
    }

    var systemImage: String {
        switch self {
        case .calendar: "calendar"
        case .github: "arrow.triangle.branch"
        case .jira: "ticket"
        case .reminders: "checklist"
        case .health: "heart.fill"
        case .journal: "book.closed.fill"
        }
    }

    /// Source of a linked task, from its URL (github.com / *.atlassian.net).
    init?(linkURL: String?) {
        guard let host = linkURL.flatMap(URL.init(string:))?.host()?.lowercased() else { return nil }
        if host == "github.com" || host.hasSuffix(".github.com") {
            self = .github
        } else if host.hasSuffix("atlassian.net") || host.contains("jira") {
            self = .jira
        } else {
            return nil
        }
    }
}

@Model
final class Folder {
    var id: UUID = UUID()
    var name: String = ""
    var sortOrder: Int = 0
    var createdAt: Date = Date()
    @Relationship(deleteRule: .nullify, inverse: \Note.folder)
    var notes: [Note]? = []

    init(name: String, sortOrder: Int) {
        self.name = name
        self.sortOrder = sortOrder
    }
}

@Model
final class Note {
    var id: UUID = UUID()
    var title: String = ""
    var body: String = ""
    var categories: [String] = []
    /// Chips suggested by AI (`tag-note`); shown in the editor until accepted or dismissed.
    var suggestedCategories: [String] = []
    var durationMinutes: Int?
    var isPinned: Bool = false
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var needsSync: Bool = true
    var folder: Folder?
    @Relationship(deleteRule: .cascade, inverse: \ChecklistItem.note)
    var checklist: [ChecklistItem]? = []
    @Relationship(deleteRule: .cascade, inverse: \NoteAttachment.note)
    var attachments: [NoteAttachment]? = []

    init(folder: Folder?) {
        self.folder = folder
    }

    var sortedChecklist: [ChecklistItem] {
        (checklist ?? []).sorted { $0.order < $1.order }
    }

    var sortedAttachments: [NoteAttachment] {
        (attachments ?? []).sorted { ($0.order, $0.createdAt) < ($1.order, $1.createdAt) }
    }

    /// "3/5" for notes with a checklist.
    var checklistProgress: String? {
        let items = (checklist ?? []).filter { !$0.text.isEmpty }
        guard !items.isEmpty else { return nil }
        return "\(items.filter(\.isDone).count)/\(items.count)"
    }

    /// Text shown under the title in lists (first body line or checklist items).
    var preview: String {
        let lines = body.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        if let first = lines.first { return first }
        return sortedChecklist.map(\.text).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var displayTitle: String {
        title.trimmingCharacters(in: .whitespaces).isEmpty ? "Ghi chú mới" : title
    }
}

@Model
final class ChecklistItem {
    var id: UUID = UUID()
    var text: String = ""
    var isDone: Bool = false
    var order: Int = 0
    var note: Note?

    init(text: String, order: Int) {
        self.text = text
        self.order = order
    }
}

/// A photo in a note. Synced through iCloud with the note; never sent to Supabase or AI.
@Model
final class NoteAttachment {
    var id: UUID = UUID()
    /// JPEG, longest side ≤ 2048 px (`ImageStore`).
    @Attribute(.externalStorage) var data: Data?
    /// JPEG, longest side ≤ 400 px, for the grid.
    @Attribute(.externalStorage) var thumbnail: Data?
    var order: Int = 0
    var createdAt: Date = Date()
    var note: Note?

    init(data: Data, thumbnail: Data?, order: Int) {
        self.data = data
        self.thumbnail = thumbnail
        self.order = order
    }
}

@Model
final class TaskItem {
    var id: UUID = UUID()
    var title: String = ""
    var category: String?
    var plannedAt: Date?
    var durationMinutes: Int?
    var statusRaw: String = TaskStatus.todo.rawValue
    var sourceRaw: String = TaskSource.manual.rawValue
    /// "Lúc 14:00, mình sẽ … trong 25 phút."
    var ifThenSentence: String?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var completedAt: Date?
    /// When it went to "đang làm" (Bắt đầu): with completedAt, the real time spent.
    var startedAt: Date?
    var calendarEventId: String?
    var needsSync: Bool = true
    /// Linked PR / ticket (server `task_links`), shown as a badge that opens the original.
    var linkTitle: String?
    var linkURL: String?
    /// AI link suggestion waiting for one tap ("Liên kết với PR #57?").
    var linkSuggestionId: UUID?
    var linkSuggestionTitle: String?
    /// Set by the server when GitHub / Jira sent finished work back (rejected review, ticket moved
    /// back from Code Review…): the task is unticked and shows why.
    var reopenedAt: Date?
    var reopenedReason: String?
    /// "Hộp chờ": no day yet. Hidden from "Hôm nay" until scheduled; offered at check-in.
    var isSomeday: Bool = false
    /// Occurrence of a repeating task (`TaskSeries.id`).
    var seriesId: UUID?
    /// Server card (`cards`): two-line progress summary and every PR / ticket of this work.
    var cardSummary: String?
    var cardItemsJSON: String?
    /// Imported from Apple Reminders (`calendarItemExternalIdentifier`): ticking either side ticks the other.
    var reminderId: String?
    /// What to do if the planned time slips (`CopingPlan`), picked at check-in. Offered first by "Xếp lại".
    var copingRaw: String?
    /// Times moved to a later day or slot. On device only; reset when the user says "Vẫn làm".
    var postponeCount: Int = 0
    /// Last "Vẫn làm" answer to "Vẫn muốn làm?": counts carried-over days from here.
    var keptAt: Date?
    /// Planned day of a plan the app moved on by itself (a day closed automatically): not a
    /// "dời" (`postponeCount` stays), but its days still count toward "Vẫn muốn làm?".
    /// Cleared when the user reschedules it.
    var carriedSince: Date?

    var coping: CopingPlan? {
        get { copingRaw.flatMap(CopingPlan.init(rawValue:)) }
        set { copingRaw = newValue?.rawValue }
    }

    var cardItems: [CardItem] {
        guard let data = cardItemsJSON?.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([CardItem].self, from: data)) ?? []
    }

    init(title: String, category: String?, plannedAt: Date?, durationMinutes: Int?, source: TaskSource) {
        self.title = title
        self.category = category
        self.plannedAt = plannedAt
        self.durationMinutes = durationMinutes
        self.sourceRaw = source.rawValue
    }

    var status: TaskStatus {
        get { TaskStatus(rawValue: statusRaw) ?? .todo }
        set {
            statusRaw = newValue.rawValue
            completedAt = newValue == .done ? Date() : nil
            switch newValue {
            case .doing: if startedAt == nil { startedAt = Date() }
            case .todo, .cancelled: startedAt = nil
            case .done: break
            }
            touch()
        }
    }

    var source: TaskSource { TaskSource(rawValue: sourceRaw) ?? .manual }

    func touch() {
        updatedAt = Date()
        needsSync = true
    }
}

/// One PR / issue / ticket on a task's card (mirrors `CardItem` in supabase/functions/_shared/cards.ts).
struct CardItem: Codable, Hashable, Sendable, Identifiable {
    var provider: String
    var externalId: String
    var label: String
    var title: String
    var url: String?
    var statusText: String

    var id: String { "\(provider)|\(externalId)" }
    var source: ExternalSource? { ExternalSource(rawValue: provider) }

    enum CodingKeys: String, CodingKey {
        case provider, externalId = "external_id", label, title, url, statusText = "status_text"
    }
}

/// A repeating task: one `TaskItem` occurrence is created per matching day (`RecurrenceService`).
@Model
final class TaskSeries {
    var id: UUID = UUID()
    var title: String = ""
    var category: String?
    /// Time of day; nil = no fixed time (shows in "Hôm nay" without a reminder).
    var hour: Int?
    var minute: Int?
    var durationMinutes: Int?
    var ruleRaw: String = "daily"
    var startDay: Date = Date()
    /// Last day with an occurrence (inclusive); nil = repeats until stopped.
    var endDay: Date?
    var isActive: Bool = true
    var addToCalendar: Bool = false
    /// Last day an occurrence was created, so a deleted occurrence is not recreated.
    var lastGeneratedDay: Date?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var needsSync: Bool = true

    init(title: String, category: String?, rule: Recurrence, startDay: Date) {
        self.title = title
        self.category = category
        self.ruleRaw = rule.rawValue
        self.startDay = DayClock.startOfDay(startDay)
    }

    var rule: Recurrence {
        get { Recurrence(rawValue: ruleRaw) ?? .daily }
        set { ruleRaw = newValue.rawValue; touch() }
    }

    /// Past its end day: nothing more to create.
    func hasEnded(on day: Date) -> Bool {
        guard let endDay else { return false }
        return DayClock.startOfDay(day) > DayClock.startOfDay(endDay)
    }

    func touch() {
        updatedAt = Date()
        needsSync = true
    }
}

@Model
final class CheckIn {
    var id: UUID = UUID()
    /// Start of the local day this check-in belongs to.
    var day: Date = Date()
    var morningItems: [String] = []
    var moodRaw: String?
    /// The feeling the user picked ("Hiệu quả", "Tập trung"…); `mood` is its level.
    var moodLabel: String?
    var afternoonTaskIds: [UUID] = []
    var createdAt: Date = Date()
    var needsSync: Bool = true
    /// "Khép lại hôm nay": when the day was closed, and how the whole day felt. On device only
    /// (and Apple Health when the user allows it).
    var closedAt: Date?
    var dayMoodRaw: String?
    var dayMoodLabel: String?
    /// Closed by the app the next morning because nobody did ("Lịch làm việc"): no feeling recorded.
    var autoClosed: Bool = false

    init(day: Date) {
        self.day = day
    }

    /// Checked in: a feeling, or an afternoon plan ("Dùng gợi ý" on the notification saves the
    /// plan without asking how the morning felt).
    var isDone: Bool { mood != nil || !afternoonTaskIds.isEmpty }

    var mood: Mood? {
        get { moodRaw.flatMap(Mood.init(rawValue:)) }
        set { moodRaw = newValue?.rawValue; needsSync = true }
    }

    /// What to show: the picked feeling, else the level's default name.
    var moodText: String? { moodLabel ?? mood?.label }

    var dayMood: Mood? {
        get { dayMoodRaw.flatMap(Mood.init(rawValue:)) }
        set { dayMoodRaw = newValue?.rawValue }
    }
}

@Model
final class Chip {
    var id: UUID = UUID()
    var groupRaw: String = ChipGroup.category.rawValue
    var label: String = ""
    var useCount: Int = 0
    var lastUsedAt: Date?
    var isBuiltIn: Bool = false
    /// The category for job work (afternoon suggestions put self-development first). Kept on the
    /// chip, not the name, so "Công việc" can be renamed.
    var isWork: Bool = false
    /// Feelings (group `.mood`): the level counted by the server. Nil = a usage-only chip.
    var levelRaw: String?
    /// SF Symbol shown on the chip.
    var symbol: String?
    /// `ChipColor` raw value (categories).
    var colorName: String?

    init(group: ChipGroup, label: String, isBuiltIn: Bool) {
        self.groupRaw = group.rawValue
        self.label = label
        self.isBuiltIn = isBuiltIn
        self.isWork = group == .category && label == ChipCatalog.workCategory
    }

    var group: ChipGroup { ChipGroup(rawValue: groupRaw) ?? .category }

    var level: Mood? {
        get { levelRaw.flatMap(Mood.init(rawValue:)) }
        set { levelRaw = newValue?.rawValue }
    }
}

/// Items pulled from GitHub / Jira / Calendar, and read on device from Reminders / Health / Journaling Suggestions.
@Model
final class ExternalItem {
    var id: UUID = UUID()
    var sourceRaw: String = ExternalSource.calendar.rawValue
    var externalId: String = ""
    var title: String = ""
    var url: String?
    var occurredAt: Date = Date()
    /// Provider state: merged / review_requested / done / in_progress… (nil for calendar).
    var status: String?
    var kind: String?
    /// Server classification: nil = "chưa phân loại" (warning row); task / note / ignored / journal.
    var decision: String?
    /// The user's part: author / assignee / reviewer / reporter / involved.
    var role: String?
    /// owner/repo or Jira project key.
    var scope: String?
    /// Jira work log: time spent.
    var durationSeconds: Int?

    init(source: ExternalSource, externalId: String, title: String, url: String?, occurredAt: Date) {
        self.sourceRaw = source.rawValue
        self.externalId = externalId
        self.title = title
        self.url = url
        self.occurredAt = occurredAt
    }

    var source: ExternalSource { ExternalSource(rawValue: sourceRaw) ?? .calendar }

    /// Why the server could not classify it (mirrors supabase/functions/_shared/classify.ts).
    var unclassifiedReason: String {
        switch (source, kind, role) {
        case (.jira, _, "reporter"): "Bạn tạo ticket, người khác làm"
        case (.jira, _, "watcher"): "Bạn đang theo dõi ticket"
        case (.github, "issue", "author"): "Issue bạn tạo, chưa giao cho ai"
        case (_, _, "involved"): "Bạn chỉ được nhắc đến"
        default: "Chưa rõ việc của bạn trong mục này"
        }
    }

    /// Repo / project name for "Luôn bỏ qua từ …".
    var scopeLabel: String? {
        guard let scope, !scope.isEmpty else { return nil }
        return scope.split(separator: "/").last.map(String.init)
    }
}
