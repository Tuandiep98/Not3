import SwiftData
import SwiftUI

/// Cài đặt → "Lịch làm việc": how check-in times are chosen, the working week, the midday break,
/// today's moments, and how far each data source is trusted when the week is learned.
struct WorkScheduleView: View {
    @Environment(\.modelContext) private var context
    @AppStorage(SettingsKey.scheduleMode) private var modeRaw = ScheduleMode.fixed.rawValue
    @AppStorage(SettingsKey.checkInHour) private var checkInHour = 12
    @AppStorage(SettingsKey.checkInMinute) private var checkInMinute = 0

    @State private var schedule = ScheduleStore.schedule
    @State private var learned = ScheduleStore.learned
    @State private var today: DayPlan?
    @State private var isLearning = false
    /// Edits settle before notifications and the server follow (a time wheel sends many).
    @State private var pending: Task<Void, Never>?

    private static let weekdayNames = ["Thứ Hai", "Thứ Ba", "Thứ Tư", "Thứ Năm", "Thứ Sáu", "Thứ Bảy", "Chủ nhật"]

    private var mode: ScheduleMode { ScheduleMode(rawValue: modeRaw) ?? .fixed }

    var body: some View {
        Form {
            modeSection
            if let today { todaySection(today) }
            if mode == .auto {
                weekSection
                breakSection
            }
            learningSection
            if let learned, !learned.sources.isEmpty {
                sourcesSection(learned)
            }
        }
        .navigationTitle("Lịch làm việc")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: modeRaw) { changed() }
        .onChange(of: checkInHour) { changed() }
        .onChange(of: checkInMinute) { changed() }
        .task { refreshToday() }
    }

    // MARK: Sections

    private var modeSection: some View {
        Section {
            Picker("Đặt giờ check-in", selection: $modeRaw) {
                ForEach(ScheduleMode.allCases) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
            if mode == .fixed {
                DatePicker("Giờ check-in", selection: fixedCheckIn, displayedComponents: .hourAndMinute)
            }
        } footer: {
            Text(mode == .auto
                ? "Check-in vào giờ nghỉ trưa, dời khỏi giờ họp, nhắc lại một lần nếu chưa check-in. \"Khép lại hôm nay\" sau giờ làm (muộn hơn nếu còn họp hay việc đã hẹn). Ngày nghỉ, ngày lễ và nghỉ phép trong Lịch không check-in."
                : "Check-in và khép ngày đúng giờ đã đặt, mọi ngày. \"Hôm nay nghỉ\" vẫn bỏ qua check-in của ngày đó.")
        }
    }

    private func todaySection(_ plan: DayPlan) -> some View {
        Section("Hôm nay") {
            if plan.isWorkday {
                LabeledContent("Check-in", value: plan.checkIn.map { DayClock.time($0) } ?? "—")
                if let retry = plan.checkInRetry {
                    LabeledContent("Nhắc lại nếu chưa check-in", value: DayClock.time(retry))
                }
            } else {
                LabeledContent("Ngày nghỉ", value: plan.offTitle ?? plan.offReason?.label ?? "")
            }
            LabeledContent("Khép lại hôm nay", value: plan.checkout.map { DayClock.time($0) } ?? "Không nhắc")
            if plan.isWorkday || plan.offReason == .manual {
                Toggle("Hôm nay nghỉ", isOn: Binding {
                    ScheduleStore.override(on: Date()) == .off
                } set: { value in
                    setToday(value ? .off : nil)
                })
            } else {
                Toggle("Hôm nay vẫn làm", isOn: Binding {
                    ScheduleStore.override(on: Date()) == .work
                } set: { value in
                    setToday(value ? .work : nil)
                })
            }
        }
    }

    private var weekSection: some View {
        Section {
            ForEach(0..<7, id: \.self) { index in
                dayRow(index)
            }
        } header: {
            Text("Ngày làm việc")
        } footer: {
            Text("Ngày có dấu tay là ngày bạn đã sửa: Not3 giữ nguyên khi học lại.")
        }
    }

    @ViewBuilder
    private func dayRow(_ index: Int) -> some View {
        Toggle(isOn: Binding {
            schedule.days[index].isWorkday
        } set: { value in
            edit(index) { $0.isWorkday = value }
        }) {
            HStack(spacing: 6) {
                Text(Self.weekdayNames[index])
                if schedule.manualDays.contains(index) {
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Đã sửa tay")
                }
            }
        }
        if schedule.days[index].isWorkday {
            HStack {
                DatePicker("Bắt đầu", selection: hours(index, start: true), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                Text("–").foregroundStyle(.secondary)
                DatePicker("Kết thúc", selection: hours(index, start: false), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Giờ làm \(Self.weekdayNames[index])")
        }
    }

    private var breakSection: some View {
        Section {
            DatePicker("Nghỉ trưa từ", selection: lunch, displayedComponents: .hourAndMinute)
        } footer: {
            Text("Mốc check-in buổi trưa. Ngày có họp đúng lúc này, check-in dời sang lúc trống gần nhất.")
        }
    }

    private var learningSection: some View {
        Section {
            if let learned {
                LabeledContent("Not3 thấy", value: learned.isReady ? learned.schedule.summary : "Chưa đủ dữ liệu")
                if learned.isReady {
                    LabeledContent("Nghỉ trưa", value: WorkSchedule.clock(learned.schedule.lunch))
                }
                LabeledContent("Dữ liệu", value: "\(learned.observedWeeks) tuần · \(learned.workedDays) ngày làm")
                if learned.isReady, mode == .fixed {
                    Button("Dùng lịch này") {
                        Task {
                            await WorkScheduleService.applyLearned(in: context)
                            schedule = ScheduleStore.schedule
                            refreshToday()
                        }
                    }
                }
            }
            if mode == .auto, !schedule.manualDays.isEmpty || schedule.manualLunch, let learned, learned.isReady {
                Button("Bỏ các chỉnh tay") {
                    schedule = learned.schedule
                    save()
                }
            }
            Button(isLearning ? "Đang học…" : "Học lại ngay", action: learnNow)
                .disabled(isLearning)
        } header: {
            Text("Tự học từ dữ liệu")
        } footer: {
            Text(learningFooter)
        }
    }

    private var learningFooter: String {
        var text = "Học từ 8 tuần gần nhất: Lịch, GitHub, Jira và việc công việc đã xong trong Not3. Cần ít nhất \(ScheduleLearner.minWeeks) tuần có dữ liệu. Tự cập nhật mỗi tuần."
        if let at = learned?.learnedAt {
            text += " Lần cuối: \(DayClock.dayMonth(at)) \(DayClock.time(at))."
        }
        return text
    }

    private func sourcesSection(_ learned: LearnedSchedule) -> some View {
        Section {
            ForEach(learned.sources) { source in
                HStack(spacing: 12) {
                    Image(systemName: source.kind.systemImage)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.label).lineLimit(1)
                        Text(detail(source))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(source.status.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(color(source.status))
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Độ tin cậy của nguồn")
        } footer: {
            Text("Mỗi nguồn được đối chiếu với các nguồn còn lại: giờ hoạt động của nó có nằm trong khung giờ làm mà các nguồn khác cho thấy không. Nguồn khớp nhất được tin nhiều nhất; nguồn lệch (repo cá nhân cuối tuần, lịch riêng…) bị bỏ qua. Trước đó, nhiễu đã được lọc: Lịch bỏ sự kiện cả ngày, đã từ chối, khối dài hơn 5 giờ; Jira chỉ lấy giờ của log ngắn hơn 4 giờ; GitHub xét từng repo riêng; việc Not3 chỉ tính việc công việc.")
        }
    }

    private func detail(_ source: SourceReliability) -> String {
        var parts = ["\(source.activeDays) ngày"]
        if source.comparedDays > 0 {
            parts.append("khớp \(Int((source.score * 100).rounded()))% / \(source.comparedDays) ngày đối chiếu")
        }
        if source.loneDays > 0 {
            parts.append("\(source.loneDays) ngày chỉ có nguồn này")
        }
        if source.weight > 0, source.weight < 0.995 {
            parts.append("trọng số \(Int((source.weight * 100).rounded()))%")
        }
        return parts.joined(separator: " · ")
    }

    private func color(_ status: SourceReliability.Status) -> Color {
        switch status {
        case .trusted: .green
        case .fair: .orange
        case .noisy: .red
        case .unknown: .secondary
        }
    }

    // MARK: Bindings

    private var fixedCheckIn: Binding<Date> {
        Binding {
            DayClock.at(hour: checkInHour, minute: checkInMinute)
        } set: { date in
            let comps = DayClock.calendar.dateComponents([.hour, .minute], from: date)
            checkInHour = comps.hour ?? 12
            checkInMinute = comps.minute ?? 0
        }
    }

    private func hours(_ index: Int, start: Bool) -> Binding<Date> {
        Binding {
            let minutes = start ? schedule.days[index].start : schedule.days[index].end
            return DayClock.at(hour: minutes / 60, minute: minutes % 60)
        } set: { date in
            let comps = DayClock.calendar.dateComponents([.hour, .minute], from: date)
            let minutes = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            edit(index) { day in
                if start { day.start = minutes } else { day.end = minutes }
                // Keep at least an hour of work.
                if day.end < day.start + 60 { day.end = min(day.start + 60, 1439) }
            }
        }
    }

    private var lunch: Binding<Date> {
        Binding {
            DayClock.at(hour: schedule.lunch / 60, minute: schedule.lunch % 60)
        } set: { date in
            let comps = DayClock.calendar.dateComponents([.hour, .minute], from: date)
            schedule.lunch = (comps.hour ?? 12) * 60 + (comps.minute ?? 0)
            schedule.manualLunch = true
            save()
        }
    }

    // MARK: Actions

    private func edit(_ index: Int, _ change: (inout WeekdayHours) -> Void) {
        change(&schedule.days[index])
        schedule.manualDays.insert(index)
        save()
    }

    private func save() {
        ScheduleStore.schedule = schedule
        changed()
    }

    private func changed() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await WorkScheduleService.scheduleChanged(in: context)
            refreshToday()
        }
    }

    private func setToday(_ value: DayOverride?) {
        Task {
            await WorkScheduleService.setOverride(value, in: context)
            refreshToday()
        }
    }

    private func learnNow() {
        isLearning = true
        Task {
            learned = await WorkScheduleService.learn(in: context)
            schedule = ScheduleStore.schedule
            isLearning = false
            refreshToday()
        }
    }

    private func refreshToday() {
        WorkScheduleService.invalidate()
        today = WorkScheduleService.today(in: context)
    }
}
