import SwiftData
import SwiftUI

/// "Check-in buổi trưa" sheet (artboard `CheckIn`). Everything is chips — typing only via "Khác…",
/// voice via the mic chip.
struct CheckInSheet: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(SupabaseService.self) private var supabase
    @Environment(CalendarService.self) private var calendar
    @AppStorage(SettingsKey.addToCalendar) private var addToCalendar = true
    @AppStorage(SettingsKey.checkInDurations) private var durationsRaw = IntList.encode(ChipCatalog.defaultDurations)
    @AppStorage(SettingsKey.checkInTimeSlots) private var timeSlotsRaw = IntList.encode(ChipCatalog.defaultTimeSlots)
    @AppStorage(SettingsKey.lastCopingPlan) private var lastCopingRaw = CopingPlan.nextGap.rawValue
    @Query private var chips: [Chip]
    @Query(sort: \TaskItem.createdAt, order: .reverse) private var tasks: [TaskItem]
    @Query(sort: \ExternalItem.occurredAt) private var externalItems: [ExternalItem]

    @State private var morningOptions: [String] = []
    @State private var confirmedMorning: Set<String> = []
    /// Morning chips that came from the server, label → suggestion id.
    @State private var morningServerIds: [String: UUID] = [:]
    @State private var mood: Mood?
    /// Name of the picked feeling (several feelings can share a level).
    @State private var moodLabel: String?
    @State private var editingChip: ChipEdit?
    @State private var suggestions: [AfternoonSuggestion] = []
    @State private var selectedTask: AfternoonSuggestion?
    @State private var timeOptions: [TimeOption] = []
    @State private var selectedTime: TimeOption?
    /// The user chose a time: later calendar reads stop moving the selection.
    @State private var didPickTime = false
    /// Meetings and other plans for the rest of today (`CalendarService.busyIntervals`).
    @State private var busy: [BusyInterval] = []
    @State private var coping: CopingPlan?
    @State private var duration: Int?
    @State private var addingMode: AddMode?
    @State private var draftText = ""
    @State private var isShowingVoice = false
    @State private var didLoad = false
    /// Morning items typed in with "Thêm".
    @State private var typedMorning: Set<String> = []
    @State private var isShowingMorningList = false
    @State private var isShowingAfternoonPicker = false
    /// "Giờ khác": every time chip instead of the best few.
    @State private var showsAllTimes = false

    private enum AddMode { case morning, afternoon }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    morningSection
                    moodSection
                    afternoonSection
                    if selectedTask != nil {
                        timeSection
                        copingSection
                    }
                }
                .animation(.snappy, value: selectedTask)
                .padding(.horizontal, 20)
                .padding(.top, 6)
                .padding(.bottom, 24)
                // Readable width in landscape / on iPad.
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.groupedBackground)
            .safeAreaInset(edge: .bottom) {
                // The plan stays in sight while scrolling, right above the button that saves it.
                VStack(spacing: 10) {
                    planCard
                    Button(action: save) {
                        Text("Lưu kế hoạch").font(.headline).frame(maxWidth: .infinity)
                    }
                    .appPrimaryButton()
                    .disabled(mood == nil && selectedTask == nil && confirmedMorning.isEmpty)
                }
                .frame(maxWidth: 600)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 8)
                .background(Theme.groupedBackground)
            }
            .navigationTitle("Check-in buổi trưa")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Text(DayClock.time(Date())).foregroundStyle(.secondary).fixedSize()
                }
            }
            .alert(addingMode == .morning ? "Sáng nay đã làm" : "Chiều nay làm gì?",
                   isPresented: Binding(get: { addingMode != nil }, set: { if !$0 { addingMode = nil } })) {
                TextField("Khác…", text: $draftText)
                Button("Huỷ", role: .cancel) { draftText = "" }
                Button("Thêm") { addDraft() }
            }
            .sheet(isPresented: $isShowingVoice) {
                VoiceCaptureSheet(onDone: applyVoice)
            }
            .sheet(isPresented: $isShowingMorningList) {
                MorningListSheet(entries: morningEntries, confirmed: $confirmedMorning)
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $isShowingAfternoonPicker) {
                AfternoonPickerSheet(candidates: afternoonCandidates, selected: selectedTask) { picked in
                    if selectedTask != picked { select(picked) }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .onAppear(perform: load)
        .task {
            // Background refresh is not guaranteed on time: read Calendar again when the sheet opens.
            await calendar.refresh(in: context)
            mergeMorning(todaysExternalTitles())
            refreshBusy()
            await loadServerSuggestions()
        }
        .onChange(of: duration) { refreshBusy() }
        .onChange(of: selectedTask) { refreshBusy() }
    }

    // MARK: Sections

    /// One chip per busy source ("GitHub · 9"), single chips for the rest; the full list is one
    /// tap away. All start ticked: untick what was not really this morning.
    private var morningSection: some View {
        let entries = morningEntries
        let sourceChips = CheckInLayout.morningChips(entries)
        let kept = entries.filter { confirmedMorning.contains($0.title) }.count
        return VStack(alignment: .leading, spacing: 8) {
            SheetSectionHeader(
                title: "Sáng nay đã làm",
                subtitle: entries.isEmpty
                    ? "Chạm \"Thêm\" để ghi lại việc buổi sáng"
                    : "Đã ghi nhận \(kept)/\(entries.count) mục · chạm để bỏ"
            )
            ChipGroupContainer {
                ForEach(sourceChips) { chip in
                    if chip.isGroup {
                        ChipButton(title: CheckInLayout.groupTitle(chip, confirmed: confirmedMorning),
                                   isOn: chip.titles.contains { confirmedMorning.contains($0) },
                                   systemImage: chip.group.systemImage) {
                            confirmedMorning = CheckInLayout.toggling(chip, in: confirmedMorning)
                        }
                        .accessibilityHint("Chọn hoặc bỏ cả \(chip.titles.count) mục")
                    } else if let title = chip.titles.first {
                        ChipButton(title: title, isOn: confirmedMorning.contains(title),
                                   systemImage: chip.group.systemImage, maxTitleWidth: 240) {
                            toggle(title, in: &confirmedMorning)
                        }
                    }
                }
                ChipButton(title: "Thêm", systemImage: "plus") { addingMode = .morning }
            }
            if sourceChips.contains(where: \.isGroup) {
                Button("Xem từng mục", systemImage: "list.bullet") { isShowingMorningList = true }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.accentInk)
            }
        }
    }

    /// Morning items with where they came from.
    private var morningEntries: [MorningEntry] {
        let start = DayClock.startOfDay(Date())
        var sources: [String: ExternalSource] = [:]
        for item in externalItems where item.occurredAt >= start && sources[item.title] == nil {
            sources[item.title] = item.source
        }
        let done = Set(tasks.filter { ($0.completedAt ?? .distantPast) >= start }.map(\.title))
        return morningOptions.map { (title: String) -> MorningEntry in
            let group: MorningGroup
            if typedMorning.contains(title) {
                group = .manual
            } else if let source = sources[title] {
                group = MorningGroup(source: source)
            } else if done.contains(title) {
                group = .tasks
            } else if morningServerIds[title] != nil {
                group = .suggestion
            } else {
                group = .manual
            }
            return MorningEntry(title: title, group: group)
        }
    }

    private var moodSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetSectionHeader(title: "Cảm nhận buổi sáng")
            let options = ChipStore.moodOptions(chips)
            ChipGroupContainer {
                ForEach(options) { chip in
                    let isOn = moodLabel == chip.label
                    ChipButton(title: chip.label, isOn: isOn, systemImage: chip.symbol ?? chip.level?.symbol) {
                        pickMood(isOn ? nil : chip)
                    }
                    .chipMenu(chip, edit: $editingChip, canDelete: options.count > 1) {
                        if isOn { pickMood(nil) }
                        ChipStore.delete(chip, in: context)
                    }
                }
                ChipButton(title: "Thêm", systemImage: "plus") { editingChip = .new(.mood) }
                    .accessibilityLabel("Thêm cảm nhận")
            }
            .chipEditor($editingChip) { old, new in
                // New one is picked; a rename of the picked one follows it.
                if old == nil || moodLabel == old { pickMood(new) }
            }
        }
    }

    /// One ranked list (work in progress, AI, rules, older work, "Hộp chờ"): the best few as rows,
    /// the rest behind "Xem thêm".
    private var afternoonSection: some View {
        let all = afternoonCandidates
        let (shown, hidden) = CheckInLayout.visible(all, selected: selectedTask)
        return VStack(alignment: .leading, spacing: 8) {
            SheetSectionHeader(title: "Chiều nay làm gì?", subtitle: "Chọn một việc")
            if !shown.isEmpty {
                VStack(spacing: 0) {
                    ForEach(shown) { candidate in
                        AfternoonRow(candidate: candidate, isOn: selectedTask == candidate.suggestion) {
                            select(candidate.suggestion)
                        }
                        .padding(.horizontal, 14)
                        if candidate.id != shown.last?.id {
                            Divider().padding(.leading, 50)
                        }
                    }
                    if hidden > 0 {
                        Divider().padding(.leading, 14)
                        Button {
                            isShowingAfternoonPicker = true
                        } label: {
                            HStack {
                                Text("Xem thêm \(hidden) việc")
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            }
                            .font(.subheadline.weight(.semibold))
                            .frame(minHeight: Theme.minTouch)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accentInk)
                        .padding(.horizontal, 14)
                    }
                }
                .background(Theme.cardBackground, in: .rect(cornerRadius: 18))
            }
            ChipGroupContainer {
                ChipButton(title: "Khác…", systemImage: "plus") { addingMode = .afternoon }
                ChipButton(title: "Nói", systemImage: "mic") { isShowingVoice = true }
                    .accessibilityLabel("Nhập bằng giọng nói")
            }
        }
    }

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetSectionHeader(title: "Lúc mấy giờ, bao lâu?",
                               subtitle: busy.isEmpty ? nil : "Theo Lịch và việc đã hẹn hôm nay")
            ChipGroupContainer {
                ForEach(visibleTimeOptions) { option in
                    let chip = timeChip(option)
                    ChipButton(title: chip.title, isOn: selectedTime == option, systemImage: chip.symbol, tint: chip.tint) {
                        didPickTime = true
                        selectedTime = selectedTime == option ? nil : option
                    }
                    .contextMenu {
                        // Only the user's own slots: "Tối nay" and voice times are not in the list.
                        let slot = ChipStore.slot(of: option.date)
                        if option.id != "evening", IntList.decode(timeSlotsRaw).contains(slot) {
                            Button("Bỏ mốc \(option.label)", systemImage: "trash", role: .destructive) {
                                removeTime(option, slot: slot)
                            }
                        }
                    }
                }
                if visibleTimeOptions.count < timeOptions.count {
                    ChipButton(title: "Giờ khác", systemImage: "ellipsis") {
                        withAnimation(.snappy) { showsAllTimes = true }
                    }
                } else {
                    AddTimeChip(onAdded: addTime)
                }
            }
            ChipGroupContainer {
                ForEach(durationOptions, id: \.self) { minutes in
                    ChipButton(title: "\(minutes) phút", isOn: duration == minutes) {
                        duration = duration == minutes ? nil : minutes
                    }
                    .contextMenu {
                        let list = IntList.decode(durationsRaw)
                        if list.contains(minutes), list.count > 1 {
                            Button("Bỏ \(minutes) phút", systemImage: "trash", role: .destructive) {
                                durationsRaw = ChipStore.removing(minutes, from: durationsRaw)
                            }
                        }
                    }
                }
                AddDurationChip { duration = $0 }
            }
        }
    }

    /// The picked time, "Tối nay" and the earliest free ones; "Giờ khác" shows them all.
    private var visibleTimeOptions: [TimeOption] {
        if showsAllTimes { return timeOptions }
        let minutes = duration ?? ChipCatalog.preferredDuration
        let free = Set(timeOptions.filter { option in
            if case .free = CheckInPlanner.availability(at: option.date, duration: minutes, busy: busy,
                                                        dayEnd: CheckInPlanner.dayEnd(option.date)) { return true }
            return false
        }.map(\.id))
        return CheckInLayout.visibleTimes(timeOptions, selected: selectedTime, free: free)
    }

    /// "15:10 · trống 50′" / "14:00 · bận": whether the chip fits around meetings and other plans.
    private func timeChip(_ option: TimeOption) -> (title: String, symbol: String?, tint: Color?) {
        switch CheckInPlanner.availability(at: option.date, duration: duration ?? ChipCatalog.preferredDuration,
                                           busy: busy, dayEnd: CheckInPlanner.dayEnd(option.date)) {
        case .busy:
            return ("\(option.label) · bận", "exclamationmark.circle", .orange)
        case .free(let minutes?):
            return ("\(option.label) · trống \(minutes)′", option.isGap ? "calendar.badge.checkmark" : nil, nil)
        case .free(nil):
            return (option.isGap ? "\(option.label) · trống" : option.label, option.isGap ? "calendar.badge.checkmark" : nil, nil)
        }
    }

    /// "Nếu lỡ giờ thì sao?" — one backup, picked now, carried out by "Xếp lại" later.
    @ViewBuilder
    private var copingSection: some View {
        if selectedTask != nil {
            VStack(alignment: .leading, spacing: 8) {
                SheetSectionHeader(title: "Nếu lỡ giờ thì sao?",
                                   subtitle: "Chọn sẵn một cách xoay xở, lúc lỡ giờ chỉ cần một chạm")
                ChipGroupContainer {
                    ForEach(CopingPlan.allCases) { plan in
                        ChipButton(title: plan.chipLabel, isOn: coping == plan, systemImage: plan.systemImage) {
                            coping = coping == plan ? nil : plan
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var planCard: some View {
        if let task = selectedTask {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Kế hoạch nếu – thì").font(.footnote).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button {
                        addToCalendar.toggle()
                    } label: {
                        Label(addToCalendar ? "Thêm vào Lịch" : "Không thêm vào Lịch",
                              systemImage: addToCalendar ? "calendar.badge.checkmark" : "calendar")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(addToCalendar ? Theme.accentInk : Color.secondary)
                    .accessibilityLabel("Thêm vào Lịch")
                    .accessibilityValue(addToCalendar ? "Bật" : "Tắt")
                }
                Text(CheckInPlanner.sentence(task: task.title, time: selectedTime, duration: duration, coping: coping))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.cardBackground, in: .rect(cornerRadius: 18))
            .transition(.opacity)
        }
    }

    // MARK: Loading

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        let now = Date()
        let start = DayClock.startOfDay(now)

        var items = todaysExternalTitles(now: now)
        items += tasks.filter { task in
            guard task.status == .done, let done = task.completedAt else { return false }
            return done >= start
        }.map(\.title)

        if let existing = CheckInService.todaysCheckIn(context, now: now) {
            items += existing.morningItems.filter { !items.contains($0) }
            confirmedMorning = Set(existing.morningItems)
            mood = existing.mood
            moodLabel = existing.mood == nil ? nil : existing.moodText
        } else {
            confirmedMorning = Set(items)
        }
        morningOptions = items

        suggestions = CheckInPlanner.suggestions(categories: chips, recentTasks: tasks, now: now)
            + CheckInPlanner.backlogSuggestions(tasks)
        timeOptions = CheckInPlanner.timeOptions(now: now)
        selectedTime = timeOptions.first
        let durations = IntList.decode(durationsRaw)
        duration = durations.contains(ChipCatalog.preferredDuration) ? ChipCatalog.preferredDuration : durations.first
        coping = CopingPlan(rawValue: lastCopingRaw)
        refreshBusy()
    }

    /// Re-reads what fills the rest of today, adds chips for free stretches the user's slots miss,
    /// and (until the user picks one) selects the first time that fits.
    private func refreshBusy() {
        let now = Date()
        busy = calendar.busyIntervals(on: now, tasks: tasks, excluding: selectedTask?.taskId)
        let minutes = duration ?? ChipCatalog.preferredDuration
        let own = timeOptions.filter { !$0.isGap }
        let gaps = CheckInPlanner.gapOptions(now: now, duration: minutes, busy: busy, existing: own)
        timeOptions = (own + gaps).sorted { $0.date < $1.date }
        if !didPickTime {
            selectedTime = CheckInPlanner.preferredTime(timeOptions, duration: minutes, busy: busy, now: now)
        }
    }

    /// The user's durations, plus one a suggestion / voice brought in that is not in the list.
    private var durationOptions: [Int] {
        let list = IntList.decode(durationsRaw)
        guard let duration, !list.contains(duration) else { return list }
        return (list + [duration]).sorted()
    }

    private func todaysExternalTitles(now: Date = Date()) -> [String] {
        let start = DayClock.startOfDay(now)
        // Sleep is context for the journal, not something "done this morning".
        return externalItems.filter { $0.occurredAt >= start && $0.occurredAt <= now && $0.kind != "sleep" }.map(\.title)
    }

    /// New morning items (Calendar just re-read, server sync) appear unconfirmed: tap to confirm.
    private func mergeMorning(_ titles: [String]) {
        for title in titles where !morningOptions.contains(title) {
            morningOptions.append(title)
        }
    }

    /// Server chips (built at check-in − 15 min) go first; local rules fill the rest.
    private func loadServerSuggestions() async {
        let records = await supabase.fetchSuggestions(day: Date())
        guard !records.isEmpty else { return }
        var serverTasks: [AfternoonSuggestion] = []
        for record in records {
            switch record.kind {
            case "morning_chip":
                guard let label = record.payload.label else { continue }
                morningServerIds[label] = record.id
                if !morningOptions.contains(label) { morningOptions.append(label) }
            case "afternoon_task":
                guard let title = record.payload.title else { continue }
                serverTasks.append(AfternoonSuggestion(
                    title: title,
                    category: record.payload.category,
                    source: .ai,
                    durationMinutes: record.payload.durationMinutes,
                    serverId: record.id
                ))
            default:
                continue
            }
        }
        let serverTitles = Set(serverTasks.map(\.title))
        // Typed-in chips first; rule chips and "Hộp chờ" items (they carry a taskId) after the server's.
        let isCustom: (AfternoonSuggestion) -> Bool = { $0.category == nil && $0.taskId == nil }
        let custom = suggestions.filter(isCustom)
        suggestions = custom + serverTasks + suggestions.filter { !isCustom($0) && !serverTitles.contains($0.title) }
    }

    // MARK: Actions

    /// Every afternoon option, ranked (`CheckInLayout.ranked`):
    /// - open work: started, planned earlier today, or carried from an earlier day;
    /// - morning items left unticked above (updates live as you tick / untick);
    /// - typed / said, server (AI), category rules, "Hộp chờ".
    private var afternoonCandidates: [AfternoonCandidate] {
        let now = Date()
        let start = DayClock.startOfDay(now)
        var result: [AfternoonCandidate] = []
        for task in TodayList.tasks(tasks, now: now)
        where (task.status == .todo || task.status == .doing) && (task.plannedAt.map { $0 <= now } ?? true) {
            let suggestion = AfternoonSuggestion(title: task.title, category: task.category, source: task.source,
                                                 durationMinutes: task.durationMinutes, taskId: task.id)
            if task.status == .doing {
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .doing, detail: "Đang làm"))
            } else if let planned = task.plannedAt, planned >= start {
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .plannedToday,
                                                 detail: "Hẹn \(DayClock.time(planned)) · chưa xong"))
            } else {
                let since = task.carriedSince ?? task.plannedAt ?? task.createdAt
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .carried,
                                                 detail: CheckInLayout.carriedDetail(since: since, now: now)))
            }
        }
        for title in morningOptions where !confirmedMorning.contains(title) {
            let suggestion: AfternoonSuggestion
            if let task = tasks.first(where: { $0.title == title }) {
                suggestion = AfternoonSuggestion(title: title, category: task.category, source: task.source,
                                                 durationMinutes: task.durationMinutes, taskId: task.id)
            } else if let item = externalItems.first(where: { $0.title == title && $0.occurredAt >= start }),
                      ExternalSource.server.contains(item.source) {
                suggestion = AfternoonSuggestion(title: title, category: ChipStore.workCategoryName(chips), source: .integration,
                                                 externalKey: "\(item.sourceRaw)|\(item.externalId)")
            } else {
                suggestion = AfternoonSuggestion(title: title, category: nil, source: .manual)
            }
            result.append(AfternoonCandidate(suggestion: suggestion, reason: .morningLeftover, detail: "Chưa tick sáng nay"))
        }
        for suggestion in suggestions {
            let minutes = suggestion.durationMinutes.map { " · \($0)′" } ?? ""
            if suggestion.serverId != nil {
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .ai, detail: "Gợi ý AI" + minutes))
            } else if suggestion.taskId != nil {
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .backlog, detail: "Hộp chờ"))
            } else if suggestion.category == nil {
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .typed, detail: nil))
            } else {
                result.append(AfternoonCandidate(suggestion: suggestion, reason: .rule, detail: suggestion.category))
            }
        }
        return CheckInLayout.ranked(result)
    }

    private func select(_ suggestion: AfternoonSuggestion) {
        if selectedTask == suggestion {
            selectedTask = nil
            return
        }
        selectedTask = suggestion
        if let minutes = suggestion.durationMinutes { duration = minutes }
    }

    private func addDraft() {
        let text = draftText.trimmingCharacters(in: .whitespaces)
        draftText = ""
        guard !text.isEmpty, let mode = addingMode else { return }
        switch mode {
        case .morning:
            if !morningOptions.contains(text) { morningOptions.append(text) }
            typedMorning.insert(text)
            confirmedMorning.insert(text)
        case .afternoon:
            addCustomTask(text)
        }
        addingMode = nil
    }

    private func addCustomTask(_ title: String) {
        let custom = AfternoonSuggestion(title: title, category: nil, source: .manual)
        suggestions.insert(custom, at: 0)
        selectedTask = custom
    }

    /// Voice → chips: task title, duration and time are pulled out of the sentence.
    private func applyVoice(_ text: String) {
        let parsed = VoiceChipParser.parse(text)
        if !parsed.title.isEmpty { addCustomTask(parsed.title) }
        if let minutes = parsed.durationMinutes { duration = minutes }
        if let hour = parsed.hour {
            didPickTime = true
            let date = DayClock.at(hour: hour, minute: parsed.minute ?? 0)
            if let match = timeOptions.first(where: { abs($0.date.timeIntervalSince(date)) < 60 }) {
                selectedTime = match
            } else if date > Date() {
                let label = String(format: "%02d:%02d", hour, parsed.minute ?? 0)
                let option = TimeOption(id: label, label: label, date: date)
                timeOptions.append(option)
                timeOptions.sort { $0.date < $1.date }
                selectedTime = option
            }
        }
    }

    /// "+" in the time row: the new slot is saved to the list and picked for today if still ahead.
    private func addTime(_ slot: Int) {
        let date = DayClock.at(hour: slot / 60, minute: slot % 60)
        guard date > Date() else { return }
        let label = ChipStore.slotLabel(slot)
        let option = timeOptions.first { $0.id == label } ?? TimeOption(id: label, label: label, date: date)
        if !timeOptions.contains(option) {
            timeOptions.append(option)
            timeOptions.sort { $0.date < $1.date }
        }
        didPickTime = true
        selectedTime = option
    }

    private func removeTime(_ option: TimeOption, slot: Int) {
        showsAllTimes = true
        timeSlotsRaw = ChipStore.removing(slot, from: timeSlotsRaw)
        timeOptions.removeAll { $0 == option }
        if selectedTime == option { selectedTime = timeOptions.first }
    }

    private func pickMood(_ chip: Chip?) {
        mood = chip?.level
        moodLabel = chip?.level == nil ? nil : chip?.label
    }

    private func toggle(_ item: String, in set: inout Set<String>) {
        if set.contains(item) { set.remove(item) } else { set.insert(item) }
    }

    private func save() {
        let plan = CheckInService.Plan(
            morningItems: morningOptions.filter(confirmedMorning.contains),
            mood: mood,
            moodLabel: moodLabel,
            task: selectedTask,
            time: selectedTask == nil ? nil : selectedTime,
            durationMinutes: selectedTask == nil ? nil : duration,
            coping: selectedTask == nil ? nil : coping
        )
        if selectedTask != nil { lastCopingRaw = coping?.rawValue ?? "" }
        let task = CheckInService.save(plan, in: context)
        let wantsCalendar = addToCalendar && task?.plannedAt != nil
        let linkedItem = selectedTask?.externalKey.flatMap { key in
            externalItems.first { "\($0.sourceRaw)|\($0.externalId)" == key }
        }

        let serverAfternoon = suggestions.compactMap(\.serverId)
        let pickedAfternoon = selectedTask?.serverId.map { [$0] } ?? []
        let pickedMorning = morningServerIds.filter { confirmedMorning.contains($0.key) }.map(\.value)
        let picked = pickedAfternoon + pickedMorning
        let dismissed = (serverAfternoon + Array(morningServerIds.values)).filter { !picked.contains($0) }

        Task {
            await NotificationService.requestAuthorization()
            if let task, wantsCalendar, await calendar.requestAccess() {
                calendar.writePlan(task)
                try? context.save()
            }
            if let task {
                await NotificationService.scheduleTaskNotifications(for: task, serverPushActive: supabase.hasServerPush)
            }
            if let task, let linkedItem {
                await supabase.attach(task, to: linkedItem, context: context)
            }
            await NotificationService.rescheduleCheckIns(in: context, serverPushActive: supabase.hasServerPush)
            await supabase.syncPending(context)
            await supabase.markSuggestions(picked: picked, dismissed: dismissed)
        }
        dismiss()
    }
}
