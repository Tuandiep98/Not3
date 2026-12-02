import SwiftData
import SwiftUI

/// "Việc lặp lại" in Settings: every series; tap to set an end day, stop or resume it.
struct RecurringTasksView: View {
    @Query(sort: \TaskSeries.createdAt) private var series: [TaskSeries]
    @State private var editing: TaskSeries?

    var body: some View {
        List {
            if series.isEmpty {
                ContentUnavailableView(
                    "Chưa có việc lặp lại",
                    systemImage: "repeat",
                    description: Text("Mở một việc trong Hôm nay và chọn \"Lặp lại\".")
                )
            } else {
                Section {
                    ForEach(RecurrenceService.sorted(series)) { item in
                        Button { editing = item } label: { SeriesRow(series: item) }
                            .foregroundStyle(.primary)
                    }
                } footer: {
                    Text("Dừng một việc để không tạo việc và thông báo mới. Việc đã xong vẫn giữ nguyên.")
                }
            }
        }
        .navigationTitle("Việc lặp lại")
        .sheet(item: $editing) { SeriesSheet(series: $0) }
    }
}
