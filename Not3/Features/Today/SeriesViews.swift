import SwiftData
import SwiftUI

// Repeating tasks: cancel one occurrence or the whole series, and the sheet that manages a series
// (end day, stop / resume). Used by "Hôm nay", "Việc của tôi", the task editor and Settings.

extension TaskActions {
    /// The active series this task is an occurrence of (nil for a one-off task or a stopped series).
    static func activeSeries(of task: TaskItem, in context: ModelContext) -> TaskSeries? {
        guard let series = RecurrenceService.series(id: task.seriesId, in: context), series.isActive else { return nil }
        return series
    }
}

private struct SeriesCancelDialog: ViewModifier {
    @Binding var task: TaskItem?
    var onDone: () -> Void = {}
    @Environment(\.modelContext) private var context

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Huỷ \"\(task?.title ?? "")\"",
            isPresented: Binding(get: { task != nil }, set: { if !$0 { task = nil } }),
            titleVisibility: .visible,
            presenting: task
        ) { task in
            Button("Chỉ lần này") {
                TaskActions.cancel(task)
                finish()
            }
            Button("Huỷ cả chuỗi lặp lại", role: .destructive) {
                if let series = RecurrenceService.series(id: task.seriesId, in: context) {
                    RecurrenceService.stopAndCancelOpen(series, in: context)
                } else {
                    TaskActions.cancel(task)
                }
                finish()
            }
            Button("Không huỷ", role: .cancel) {}
        } message: { _ in
            Text("Việc này lặp lại mỗi kỳ. Huỷ cả chuỗi sẽ không tạo việc và thông báo mới nữa.")
        }
    }

    private func finish() {
        try? context.save()
        WidgetBridge.publishSoon()
        onDone()
    }
}

extension View {
    /// Asks "Chỉ lần này" / "Huỷ cả chuỗi lặp lại" for the occurrence set in `task`.
    func seriesCancelDialog(_ task: Binding<TaskItem?>, onDone: @escaping () -> Void = {}) -> some View {
        modifier(SeriesCancelDialog(task: task, onDone: onDone))
    }
}

/// One series: title and "Hằng ngày · 07:00 · đến 31/12" (or "Đã dừng").
struct SeriesRow: View {
    let series: TaskSeries

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: series.isActive ? "repeat" : "pause.circle")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(series.isActive ? Theme.accentInk : .secondary)
                .frame(width: 30, height: 30)
                .background(Theme.groupedBackground, in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(series.title)
                    .foregroundStyle(series.isActive ? .primary : .secondary)
                Text(series.isActive ? RecurrenceService.detail(series) : "Đã dừng · \(RecurrenceService.detail(series))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// Manage a series: rename, end day, stop (cancelling what is still open) or resume.
struct SeriesSheet: View {
    let series: TaskSeries

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var hasEnd = false
    @State private var endDay = Date()
    @State private var didLoad = false
    @State private var isConfirmingStop = false

    private var firstAllowedEnd: Date {
        max(DayClock.startOfDay(series.startDay), DayClock.startOfDay(Date()))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Tên việc", text: $title, axis: .vertical)
                        .font(.title3)
                    LabeledContent("Lặp lại", value: series.rule.label)
                    if let hour = series.hour {
                        LabeledContent("Lúc", value: String(format: "%02d:%02d", hour, series.minute ?? 0))
                    }
                    LabeledContent("Bắt đầu", value: DayClock.dayMonth(series.startDay))
                } footer: {
                    Text("Đổi tên áp dụng cho các lần sau. Muốn đổi giờ hoặc lịch lặp, mở việc của hôm nay trong \"Hôm nay\".")
                }

                Section {
                    Toggle("Ngày kết thúc", isOn: $hasEnd.animation())
                    if hasEnd {
                        DatePicker("Lặp đến hết ngày", selection: $endDay, in: firstAllowedEnd..., displayedComponents: .date)
                    }
                } footer: {
                    Text(hasEnd ? "Sau ngày này không tạo việc và thông báo mới." : "Lặp mãi cho đến khi bạn dừng.")
                }

                Section {
                    if series.isActive {
                        Button("Dừng lặp và huỷ việc còn mở", role: .destructive) { isConfirmingStop = true }
                    } else {
                        Button("Bật lại") {
                            series.isActive = true
                            // An end day already passed would stop it again at once.
                            if series.hasEnded(on: Date()) { series.endDay = nil; hasEnd = false }
                            series.touch()
                            save()
                        }
                    }
                }
            }
            .navigationTitle("Việc lặp lại")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Huỷ") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") { save() }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmationDialog("Dừng \"\(series.title)\"?", isPresented: $isConfirmingStop, titleVisibility: .visible) {
                Button("Dừng lặp lại", role: .destructive) {
                    RecurrenceService.stopAndCancelOpen(series, in: context)
                    save()
                }
                Button("Không", role: .cancel) {}
            } message: {
                Text("Không tạo việc và thông báo mới nữa. Lần hôm nay nếu chưa xong cũng được huỷ; việc đã xong vẫn giữ.")
            }
            .onAppear(perform: load)
        }
        .presentationDetents([.medium, .large])
    }

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        title = series.title
        hasEnd = series.endDay != nil
        endDay = max(series.endDay ?? DayClock.calendar.date(byAdding: .month, value: 1, to: Date()) ?? Date(), firstAllowedEnd)
    }

    private func save() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != series.title { series.title = trimmed }
        let newEnd = hasEnd ? DayClock.startOfDay(endDay) : nil
        if newEnd != series.endDay { series.endDay = newEnd }
        series.touch()
        try? context.save()
        WidgetBridge.publishSoon()
        dismiss()
    }
}
