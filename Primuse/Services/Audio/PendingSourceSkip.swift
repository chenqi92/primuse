import Foundation

/// 跳过整个来源之前的倒计时(见 `AudioPlayerService.handleUnavailableSourceFailure`)。
struct PendingSourceSkip: Equatable {
    static let countdownSeconds = 5

    let sourceID: String
    let songID: String
    /// 来源为什么放不了,倒计时作废后留在提示上。
    let reason: String
    var secondsRemaining: Int

    var message: String {
        String(
            format: String(localized: "source_skip_countdown %@ %lld"),
            reason,
            Int64(secondsRemaining)
        )
    }
}
