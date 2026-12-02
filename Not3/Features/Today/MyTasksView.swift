import SwiftData
import SwiftUI

/// "Việc của tôi" (pinned on "Thư mục"): everything the user set up themselves, in one place —
/// repeating tasks (end day, stop) and one-off tasks still open, today's and later days'.
/// GitHub / Jira work is left out: it follows its source.
struct MyTasksView: View {
    @Environment(\.modelContext) private var context
    @Environment(Router.self) private var router
    @Query(sort: \TaskSeries.createdAt) private var series: [TaskSeries]
    @Query(sort: \TaskItem.createdAt) private var tasks: [TaskItem]

    @State private var editingSeries: TaskSeries?
    @State private var cancellingOccurrence: TaskItem?
    @AppStorage("myTasks.showsStopped") private var showsStopped = false

    var body: some View {
        List {
            Section {
                if visibleSeries.isEmpty {
                    Text("Chưa có việc lặp lại. Khi tạo việc, chọn \"Lặp lại\" để nó tự có mỗi ngày.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(visibleSeries) { item in
                        Button { editingSeries = item } label: { SeriesRow(series: item) }
                            .foregroundStyle(.primary)
                            .swipeActions {
                                if item.isActive {
                                    Button("Dừng", systemImage: "stop.circle", role: .destructive) {
                                        RecurrenceService.stopAndCancelOpen(item, in: context)
                                        save()
                                    }
                                }
                            }
                    }
                }
                if stoppedCount > 0 {
                    Button(showsStopped ? "Ẩn \(stoppedCount) việc đã dừng" : "Hiện \(stoppedCount) việc đã dừng") {
                        withAnimation { showsStopped.toggle() }
                    }
                    .font(.subheadline)
                }
            } header: {
                Text("Việc lặp lại")
            } footer: {
                Text("Chạm để đặt ngày kết thúc hoặc dừng hẳn. Vuốt trái để dừng nhanh.")
            }
            .headerProminence(.increased)

            Section {
                if openTasks.isEmpty {
                    Text("Không còn việc nào đang mở.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(openTasks) { task in
                        Button { router.taskEditor = .edit(task.id) } label: { MyTaskRow(task: task) }
                            .foregroundStyle(.primary)
                            .swipeActions {
                                Button("Huỷ", systemImage: "xmark", role: .destructive) { cancel(task) }
                            }
                    }
                }
            } header: {
                Text("Đang mở · \(openTasks.count)")
            }
            .headerProminence(.increased)
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Việc của tôi")
        .toolbarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Việc mới", systemImage: "plus") { router.taskEditor = .new(someday: false) }
            }
        }
        .sheet(item: $editingSeries) { SeriesSheet(series: $0) }
        .seriesCancelDialog($cancellingOccurrence)
    }

    private var visibleSeries: [TaskSeries] {
        RecurrenceService.sorted(series).filter { $0.isActive || showsStopped }
    }

    private var stoppedCount: Int { series.filter { !$0.isActive }.count }

    /// Open one-off and repeating occurrences the user created (not GitHub / Jira, not "Hộp chờ"),
    /// by day: carried-over first, then today, then later days.
    private var openTasks: [TaskItem] {
        MyTasks.open(tasks)
    }

    private func cancel(_ task: TaskItem) {
        if TaskActions.activeSeries(of: task, in: context) != nil {
            cancellingOccurrence = task
        } else {
            TaskActions.cancel(task)
            save()
        }
    }

    private func save() {
        try? context.save()
        WidgetBridge.publishSoon()
    }
}

enum MyTasks {
    /// What the user set up: tasks they typed (or picked at check-in), not linked GitHub / Jira work.
    static func isUserTask(_ task: TaskItem) -> Bool {
        task.source != .integration && task.linkURL == nil
    }

    static func open(_ all: [TaskItem]) -> [TaskItem] {
        all.filter { isUserTask($0) && !$0.isSomeday && ($0.status == .todo || $0.status == .doing) }
            .sorted { ($0.plannedAt ?? $0.createdAt, $0.createdAt) < ($1.plannedAt ?? $1.createdAt, $1.createdAt) }
    }

    /// Count on the "Thư mục" row: active series + open tasks.
    static func count(series: [TaskSeries], tasks: [TaskItem]) -> Int {
        series.filter(\.isActive).count + open(tasks).count
    }
}

private struct MyTaskRow: View {
    let task: TaskItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: task.seriesId != nil ? "repeat" : (task.status == .doing ? "timer" : "circle"))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(task.status == .doing ? Theme.accentInk : .secondary)
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// "Hôm nay 14:00 · 25 phút · Sức khoẻ", "Mai 09:00", "05/12", "Từ 30/11".
    private var detail: String {
        var when: String?
        if let planned = task.plannedAt {
            let cal = DayClock.calendar
            let day = cal.isDateInToday(planned) ? "Hôm nay" : cal.isDateInTomorrow(planned) ? "Mai" : DayClock.dayMonth(planned)
            when = "\(day) \(DayClock.time(planned))"
        } else if TodayList.isCarriedOver(task) {
            when = "Từ \(DayClock.dayMonth(task.createdAt))"
        } else {
            when = "Hôm nay"
        }
        let doing = task.status == .doing ? TaskStatus.doing.label : nil
        return [when, doing, task.durationMinutes.map { "\($0) phút" }, task.category].compactMap { $0 }.joined(separator: " · ")
    }
}
