import SwiftUI
import PrimuseKit

/// 整首歌的时间轴,两个把手框出播放时间段;正在播这首时画出播放头。
/// 拖动按整秒吸附,松手才存;读屏可以用上下滑逐秒调整。
struct SongPlaybackRangeTrack: View {
    @Binding var range: SongPlaybackRange
    let songDuration: TimeInterval
    /// 允许拖动的有效起止边界；nil 时按 `0...songDuration` 映射。
    var playableBounds: ClosedRange<TimeInterval>? = nil
    let playhead: TimeInterval?
    let onCommit: () -> Void

    private let handleSize: CGFloat = 22
    private let hitSize: CGFloat = 44

    private var effectiveBounds: ClosedRange<TimeInterval> {
        Self.resolvedBounds(songDuration: songDuration, playableBounds: playableBounds)
    }

    static func resolvedBounds(
        songDuration: TimeInterval,
        playableBounds: ClosedRange<TimeInterval>?
    ) -> ClosedRange<TimeInterval> {
        if let playableBounds {
            let lower = playableBounds.lowerBound.isFinite ? max(0, playableBounds.lowerBound) : 0
            let upper = playableBounds.upperBound.isFinite ? max(lower, playableBounds.upperBound) : lower
            return lower...upper
        }
        let upper = songDuration.isFinite ? max(0, songDuration) : 0
        return 0...upper
    }

    static func normalizedFraction(for time: TimeInterval, in bounds: ClosedRange<TimeInterval>) -> Double {
        let span = bounds.upperBound - bounds.lowerBound
        guard span > 0, time.isFinite else { return 0 }
        return min(1, max(0, (time - bounds.lowerBound) / span))
    }

    static func time(forFraction fraction: Double, in bounds: ClosedRange<TimeInterval>) -> TimeInterval {
        let span = bounds.upperBound - bounds.lowerBound
        guard span > 0, fraction.isFinite else { return bounds.lowerBound }
        return bounds.lowerBound + min(1, max(0, fraction)) * span
    }

    var body: some View {
        let bounds = effectiveBounds
        GeometryReader { geometry in
            let usable = max(1, geometry.size.width - handleSize)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: usable, height: 6)
                    .offset(x: handleSize / 2)
                Capsule()
                    .fill(range.isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(0.6)))
                    .frame(width: max(0, position(range.end, usable, bounds: bounds) - position(range.start, usable, bounds: bounds)), height: 6)
                    .offset(x: position(range.start, usable, bounds: bounds))
                if let playhead, playhead.isFinite {
                    Capsule()
                        .fill(Color.primary.opacity(0.75))
                        .frame(width: 2, height: 18)
                        .offset(x: position(min(max(bounds.lowerBound, playhead), bounds.upperBound), usable, bounds: bounds) - 1)
                        .accessibilityHidden(true)
                }
                handle(.start, usable: usable, bounds: bounds)
                handle(.end, usable: usable, bounds: bounds)
            }
            .frame(height: hitSize)
            .coordinateSpace(name: Self.coordinateSpace)
        }
        .frame(height: hitSize)
        .environment(\.layoutDirection, .leftToRight)
    }

    private static let coordinateSpace = "playbackRangeTrack"

    private func position(_ time: TimeInterval, _ usable: CGFloat, bounds: ClosedRange<TimeInterval>) -> CGFloat {
        handleSize / 2 + CGFloat(Self.normalizedFraction(for: time, in: bounds)) * usable
    }

    private func handle(_ edge: SongPlaybackRangePolicy.Edge, usable: CGFloat, bounds: ClosedRange<TimeInterval>) -> some View {
        let value = edge == .start ? range.start : range.end
        let title = edge == .start
            ? String(localized: "playback_range_start")
            : String(localized: "playback_range_end")
        return Circle()
            .fill(Color.white)
            .overlay(Circle().strokeBorder(range.isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary), lineWidth: 2))
            .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            .frame(width: handleSize, height: handleSize)
            .frame(width: hitSize, height: hitSize)
            .contentShape(Rectangle())
            .offset(x: position(value, usable, bounds: bounds) - hitSize / 2)
            .pmGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateSpace))
                    .onChanged { drag in
                        let fraction = Double((drag.location.x - handleSize / 2) / usable)
                        let raw = Self.time(forFraction: fraction, in: bounds)
                        let step = SongPlaybackRangePolicy.dragStep
                        range = SongPlaybackRangePolicy.moving(
                            edge,
                            of: range,
                            to: (raw / step).rounded() * step,
                            in: bounds
                        )
                    }
                    .onEnded { _ in onCommit() },
                // 被系统接走时没有结束回调:界面上已经挪到的位置照松手存下来,免得看到的和存的不一样。
                onCancel: { onCommit() }
            )
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: SongPlaybackRangePolicy.timeLabel(value, showsTenths: true)))
            .accessibilityAdjustableAction { direction in
                let step = SongPlaybackRangePolicy.nudgeStep
                switch direction {
                case .increment:
                    range = SongPlaybackRangePolicy.moving(edge, of: range, to: value + step, in: bounds)
                case .decrement:
                    range = SongPlaybackRangePolicy.moving(edge, of: range, to: value - step, in: bounds)
                @unknown default:
                    return
                }
                onCommit()
            }
    }
}

/// 播放页进度条上的一道刻度:这首歌开着播放时间段时,标出时间段从哪里开始。
/// 进度条仍是整首歌的时间,开头那一截不会播到。画法与有声书书签刻度一致。
struct SongPlaybackRangeStartTick: View {
    let color: Color
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if let applied = player.currentSong?.appliedPlaybackRange,
           applied.start > 0, player.duration > 0 {
            let fraction = min(1, applied.start / player.duration)
            GeometryReader { proxy in
                Capsule()
                    .fill(color)
                    .frame(width: 2, height: 9)
                    .position(x: proxy.size.width * fraction, y: proxy.size.height / 2 - 5)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// 播放页进度条上的 A-B 循环:设了 A 时一道刻度;循环中把 A 到 B 那一段铺亮,两头各一道刻度。
struct ABRepeatProgressMarks: View {
    let color: Color
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let state = player.abRepeat
        let total = player.duration
        if state.isActive, total.isFinite, total > 0 {
            GeometryReader { proxy in
                let width = proxy.size.width
                let midY = proxy.size.height / 2
                switch state {
                case .pointA(let start):
                    tick(at: position(start, width: width, total: total), midY: midY)
                case .looping(let loop):
                    let startX = position(loop.start, width: width, total: total)
                    let endX = position(loop.end, width: width, total: total)
                    Capsule()
                        .fill(color.opacity(0.22))
                        .frame(width: max(2, endX - startX), height: 12)
                        .position(x: (startX + endX) / 2, y: midY)
                    tick(at: startX, midY: midY)
                    tick(at: endX, midY: midY)
                case .off:
                    EmptyView()
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func position(_ time: TimeInterval, width: CGFloat, total: TimeInterval) -> CGFloat {
        width * CGFloat(min(1, max(0, time / total)))
    }

    private func tick(at x: CGFloat, midY: CGFloat) -> some View {
        Capsule()
            .fill(color)
            .frame(width: 2, height: 14)
            .position(x: x, y: midY)
    }
}
