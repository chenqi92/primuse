import SwiftUI
import WidgetKit
import PrimuseKit

// MARK: - 进度推进模型
//
// 写入侧只在离散事件(play/pause/seek/切歌/变速)时把 currentTime 与 playbackRate 写进 App Group,
// 连续播放时不会逐秒回写。这里把"采样时刻(referenceDate)+ 当时的 currentTime + duration + playbackRate"
// 还原成一段墙钟时间区间, 交给 SwiftUI 的 timerInterval 视图自动推进, 倍速播放时也能与歌词和实际播放对齐。
struct PlaybackProgress {
    /// 播放中且 duration 有效时, 用于驱动 timerInterval 视图的绝对墙钟区间。
    let timerRange: ClosedRange<Date>?
    /// 静态(暂停 / 无时长)渲染用的已播秒数。
    let elapsed: TimeInterval
    /// 总时长(<=0 表示未知)。
    let duration: TimeInterval
    /// 规范化后的播放倍速(默认 1.0)。
    let playbackRate: Double

    init(state: PlaybackState, elapsed: TimeInterval, referenceDate: Date) {
        let elapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let duration = state.duration
        let rate = state.effectivePlaybackRate
        self.elapsed = elapsed
        self.duration = duration
        self.playbackRate = rate
        self.timerRange = WidgetPlaybackTimingPolicy.timerRange(
            isPlaying: state.isPlaying,
            isLiveStream: state.isLiveStream,
            elapsed: elapsed,
            duration: duration,
            playbackRate: rate,
            referenceDate: referenceDate
        )
    }

    var isRateAdjusted: Bool {
        WidgetPlaybackTimingPolicy.isRateAdjusted(playbackRate)
    }

    /// 静态进度比例(0...1), 暂停 / 无时长时用。
    var staticFraction: CGFloat {
        guard duration.isFinite, duration > 0 else { return 0 }
        return CGFloat(max(0, min(1, elapsed / duration)))
    }
}

/// 已播时长标签 ── 播放中用 `Text(timerInterval:)` 让系统逐秒推进, 暂停 / 无时长时
/// 落回静态 `formatTime`。系统的计时文字只会一秒走一秒, 倍速播放中跟不上真实的播放位置,
/// 这时改写倍速; 还要多久放完看右边按倍速走的倒计时。
struct ElapsedTimeText: View {
    let progress: PlaybackProgress

    var body: some View {
        if progress.timerRange != nil, progress.isRateAdjusted {
            Text(verbatim: WidgetPlaybackTimingPolicy.rateLabel(progress.playbackRate))
                .monospacedDigit()
        } else if let range = progress.timerRange {
            // showsHours=false → m:ss; 从区间起点正向计时。
            Text(timerInterval: range, countsDown: false, showsHours: false)
                .monospacedDigit()
        } else {
            Text(formatTime(progress.elapsed))
        }
    }
}

/// 右侧时长 / 剩余时长标签 ── 正常倍速显示曲目总时长; 倍速播放中按实际倍速倒计时剩余墙钟时长,
/// 避免与按 1× 推进的静态总时长脱节。
struct DurationTimeText: View {
    let progress: PlaybackProgress

    var body: some View {
        if let range = progress.timerRange, progress.isRateAdjusted {
            HStack(spacing: 0) {
                Text(verbatim: "-")
                Text(timerInterval: range, countsDown: true, showsHours: false)
                    .monospacedDigit()
            }
        } else {
            Text(formatTime(progress.duration))
        }
    }
}

/// Date-relative progress must retain the system style so WidgetKit can
/// advance it without running the extension. Custom styles receive no fraction.
struct ProgressLine: View {
    let progress: PlaybackProgress
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let fill = colorScheme == .dark ? Color.white : WidgetDesign.brandTint
        Group {
            if let range = progress.timerRange {
                // 默认会在进度条下面带一行走动的时间,两个标签都显式给空。
                ProgressView(timerInterval: range, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .labelsHidden()
            } else {
                ProgressView(value: progress.staticFraction)
            }
        }
        .progressViewStyle(.linear)
        .tint(fill)
        .frame(height: 2.5)
        .invalidatableContent()
    }
}
