import AppIntents
import Foundation

/// "Hôm nay nghỉ" from Siri / Phím tắt / the Action button: no midday check-in today, and
/// "Khép lại hôm nay" only if something was planned. Off = back to what the week says.
struct TakeDayOffIntent: AppIntent {
    static let title: LocalizedStringResource = "Hôm nay nghỉ"
    static let description = IntentDescription("Bỏ check-in trưa hôm nay; buổi tối chỉ nhắc khép ngày nếu có việc đã hẹn.")

    @Parameter(title: "Nghỉ", default: true)
    var off: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Hôm nay nghỉ: \(\.$off)")
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        await WorkScheduleService.setOverride(off ? .off : nil, in: Persistence.shared.mainContext)
        return .result(dialog: off ? "Đã ghi hôm nay nghỉ: không check-in trưa." : "Hôm nay làm việc như thường.")
    }
}
