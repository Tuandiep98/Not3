import SwiftUI

/// One afternoon option: a row rather than a chip, so long PR / ticket titles stay on one line
/// and the reason ("Đang làm", "Tồn 3 ngày") reads under it.
struct AfternoonRow: View {
    let candidate: AfternoonCandidate
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        let style = CategoryAppearance.style(for: candidate.suggestion.category)
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: style?.symbol ?? symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(style?.color?.color ?? .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(candidate.suggestion.title)
                        .font(.subheadline.weight(isOn ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let detail = candidate.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isOn ? Theme.accent : Color.secondary.opacity(0.5))
            }
            .frame(minHeight: Theme.minTouch)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .contextMenu {
            // The whole title, for one cut short.
            Text(candidate.suggestion.title)
        }
    }

    private var symbol: String {
        switch candidate.reason {
        case .typed: "pencil"
        case .doing: "play.circle"
        case .plannedToday, .carried, .morningLeftover: "arrow.uturn.forward"
        case .ai: "sparkles"
        case .rule: "lightbulb"
        case .backlog: "tray"
        }
    }
}

/// "Xem thêm": every afternoon option, searchable.
struct AfternoonPickerSheet: View {
    let candidates: [AfternoonCandidate]
    let selected: AfternoonSuggestion?
    let onPick: (AfternoonSuggestion) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.items) { candidate in
                            AfternoonRow(candidate: candidate, isOn: candidate.suggestion == selected) {
                                onPick(candidate.suggestion)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .overlay {
                if sections.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Tìm việc")
            .navigationTitle("Chiều nay làm gì?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }

    private var filtered: [AfternoonCandidate] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return candidates }
        return candidates.filter { $0.suggestion.title.localizedStandardContains(text) }
    }

    private struct PickerSection: Identifiable {
        let title: String
        let items: [AfternoonCandidate]
        var id: String { title }
    }

    private static let sectionOrder = ["Việc đang dở", "Gợi ý", "Tồn từ trước", "Chưa tick sáng nay", "Hộp chờ"]

    private static func sectionTitle(_ reason: AfternoonCandidate.Reason) -> String {
        switch reason {
        case .typed, .doing, .plannedToday: "Việc đang dở"
        case .ai, .rule: "Gợi ý"
        case .carried: "Tồn từ trước"
        case .morningLeftover: "Chưa tick sáng nay"
        case .backlog: "Hộp chờ"
        }
    }

    /// Already ranked: grouping keeps the order inside each section.
    private var sections: [PickerSection] {
        let bySection = Dictionary(grouping: filtered) { Self.sectionTitle($0.reason) }
        return Self.sectionOrder.compactMap { title in
            bySection[title].map { PickerSection(title: title, items: $0) }
        }
    }
}

/// "Xem từng mục": every morning item, one line each, grouped by source.
struct MorningListSheet: View {
    let entries: [MorningEntry]
    @Binding var confirmed: Set<String>
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.titles, id: \.self) { title in
                            row(title)
                        }
                    } header: {
                        Label(group.group.label, systemImage: group.group.systemImage)
                    }
                }
            }
            .navigationTitle("Sáng nay đã làm")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    let all = Set(entries.map(\.title))
                    if all.isSubset(of: confirmed) {
                        Button("Bỏ hết") { confirmed.subtract(all) }
                    } else {
                        Button("Chọn hết") { confirmed.formUnion(all) }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }

    private struct SourceGroup: Identifiable {
        let group: MorningGroup
        let titles: [String]
        var id: Int { group.rawValue }
    }

    private var groups: [SourceGroup] {
        MorningGroup.allCases.compactMap { (group: MorningGroup) -> SourceGroup? in
            var seen = Set<String>()
            let titles = entries.filter { $0.group == group && seen.insert($0.title).inserted }.map(\.title)
            return titles.isEmpty ? nil : SourceGroup(group: group, titles: titles)
        }
    }

    private func row(_ title: String) -> some View {
        let isOn = confirmed.contains(title)
        return Button {
            if isOn { confirmed.remove(title) } else { confirmed.insert(title) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isOn ? Theme.accent : Color.secondary.opacity(0.5))
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
