import PrimuseKit
import SwiftUI

struct LyricScrollMetrics: Equatable {
    var offsetY: CGFloat
    var viewportHeight: CGFloat
}

/// 滚动几何只在换句时取样。点按只认播放器实际接受的位置，避免不可跳转的流或迟到的回调拉走歌词。
final class LyricHandoffTracker {
    var metrics: LyricScrollMetrics?
    var lastAdvance = -TimeInterval.infinity
    private var tap: (time: TimeInterval, uptime: TimeInterval)?

    func requestTap(_ time: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        tap = (time, now)
    }

    func cancelTap() { tap = nil }

    func consumeTap(at time: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let tap else { return false }
        let elapsed = now - tap.uptime
        guard elapsed >= 0, elapsed < 1 else { cancelTap(); return false }
        guard time >= tap.time - 0.08, time <= tap.time + min(0.50, 0.08 + elapsed * 2) else { return false }
        cancelTap()
        return true
    }
}

/// 列表始终平滑滚到原生锚点。每行只画自己的弹簧与列表之间的差值，首尾都不移动排版框。
struct LyricLineHandoff: Equatable {
    static let scrollDuration = 0.58
    private static let scroll = Spring.smooth(duration: scrollDuration)
    private static let lead = Spring(response: 0.59, dampingRatio: 0.68)
    private static let follower = Spring(
        response: LyricCascadeMotionPolicy.springResponse,
        dampingRatio: LyricCascadeMotionPolicy.springDampingFraction
    )

    let activeRow: Int
    let distance: CGFloat
    let style: PlayerLyricsMotion
    let tapped: Bool

    init?(from previous: Int, to current: Int, distance: CGFloat, viewportHeight: CGFloat,
          elapsed: TimeInterval, style: PlayerLyricsMotion, tapped: Bool = false) {
        if tapped {
            guard current >= 0, viewportHeight.isFinite, viewportHeight > 0, distance.isFinite,
                  abs(distance) >= 1, abs(distance) <= viewportHeight else { return nil }
        } else {
            guard previous >= 0, current == previous + 1, distance > 0,
                  LyricCascadeMotionPolicy.shouldCascade(
                    scrollDistance: distance, viewportHeight: viewportHeight, sinceLastCascade: elapsed
                  ) else { return nil }
        }
        self.tapped = tapped
        activeRow = current
        // 多行译文和大字号会把行高撑大，限制相邻行的相对位移，避免回弹挤到上一句。
        self.distance = max(-80, min(distance, 80))
        self.style = style
    }

    func applies(to row: Int) -> Bool {
        if tapped { return row >= 0 && abs(row - activeRow) <= 8 }
        return row == activeRow || (style == .cascade && row > activeRow
            && row <= activeRow + LyricCascadeMotionPolicy.maximumDelayedRows + 4)
    }

    func delay(for row: Int) -> TimeInterval {
        if tapped { return Double(min(4, abs(row - activeRow))) * 0.032 }
        return LyricCascadeMotionPolicy.delay(forRow: row, activeRow: activeRow)
    }

    func offset(for row: Int, at time: TimeInterval) -> CGFloat {
        guard applies(to: row), time > 0, time.isFinite else { return 0 }
        let localTime = max(0, time - delay(for: row))
        let spring = row == activeRow ? Self.lead : Self.follower
        let delta = Self.scroll.value(target: 1.0, time: time) - spring.value(target: 1.0, time: localTime)
        // 视口边缘逐行收掉延迟，最末一行动起来时不会撞上没有参与动画的下一行。
        let tail = max(0, tapped ? abs(row - activeRow) - 4 : row - activeRow - LyricCascadeMotionPolicy.maximumDelayedRows)
        let weight = 1 - Double(tail) / 5
        let settle = min(1, max(0, (LyricPulseMotionPolicy.duration - localTime) / 0.10))
        return distance * delta * weight * settle
    }
}

struct LyricLineHandoffEffect: ViewModifier {
    let handoff: LyricLineHandoff?
    let row: Int
    let anchor: UnitPoint

    func body(content: Content) -> some View {
        let step = handoff.flatMap { $0.applies(to: row) ? $0 : nil }
        let duration = LyricPulseMotionPolicy.duration + (step?.delay(for: row) ?? 0)
        content.keyframeAnimator(initialValue: 0.0, trigger: step) { view, time in
            let pulses = step?.style == .pulse && step?.activeRow == row
            view.scaleEffect(LyricPulseMotionPolicy.scale(at: time / duration, isEnabled: pulses), anchor: anchor)
                .offset(y: step?.offset(for: row, at: time) ?? 0)
        } keyframes: { _ in
            MoveKeyframe(0)
            LinearKeyframe(duration, duration: step == nil ? 0 : duration)
        }
    }
}

/// 歌词切歌过渡修饰符：仅在切歌或解析落地时提供轻柔淡出 / 淡入，
/// 正常播放期间的逐行滚动、逐字高亮和手动浏览不触发额外重绘或闪烁。
struct NowPlayingLyricsTransition: ViewModifier {
    let songID: String?
    let loadedSongID: String?
    let hasLyrics: Bool
    let isResolving: Bool
    let isSceneActive: Bool
    let presentation: NowPlayingLyricsPresentation?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opacity: Double = 1
    @State private var isRevealed = true
    @State private var transitionTask: Task<Void, Never>?

    private var snapshot: TrackSwitchTransitionPolicy.LyricsTransitionSnapshot {
        TrackSwitchTransitionPolicy.LyricsTransitionSnapshot(
            songID: songID,
            loadedSongID: loadedSongID,
            hasLyrics: hasLyrics,
            isResolving: isResolving
        )
    }

    func body(content: Content) -> some View {
        let isVisible = isSceneActive && (presentation?.isVisible ?? true)
        content
            .opacity(opacity)
            .offset(
                y: CGFloat(TrackSwitchTransitionPolicy.lyricsEntranceOffset(
                    isRevealed: isRevealed,
                    reduceMotion: reduceMotion
                ))
            )
            .onChange(of: snapshot) { previous, current in
                handleTransition(from: previous, to: current, isVisible: isVisible)
            }
            .onChange(of: isVisible) { _, visible in
                if !visible {
                    cancelAndRestoreImmediately()
                }
            }
            .onDisappear {
                transitionTask?.cancel()
                transitionTask = nil
            }
    }

    private func handleTransition(
        from previous: TrackSwitchTransitionPolicy.LyricsTransitionSnapshot,
        to current: TrackSwitchTransitionPolicy.LyricsTransitionSnapshot,
        isVisible: Bool
    ) {
        let action = TrackSwitchTransitionPolicy.lyricsTransitionAction(
            from: previous,
            to: current,
            isVisible: isVisible
        )
        switch action {
        case .none:
            return
        case .fadeOutPendingTrack:
            transitionTask?.cancel()
            withAnimation(.easeOut(duration: TrackSwitchTransitionPolicy.lyricsFadeOutDuration)) {
                opacity = 0
                isRevealed = false
            }
            // 兜底恢复，防止异常状态下歌词长期停在透明态。
            transitionTask = Task { @MainActor in
                do {
                    try await Task.sleep(for: .milliseconds(900))
                } catch {
                    return
                }
                guard !Task.isCancelled, opacity < 1 else { return }
                let duration = TrackSwitchTransitionPolicy.lyricsFadeInDuration(reduceMotion: reduceMotion)
                withAnimation(.easeInOut(duration: duration)) {
                    opacity = 1
                    isRevealed = true
                }
            }
        case .fadeInTrack, .fadeInResolvedContent:
            transitionTask?.cancel()
            if opacity > 0.05 {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    opacity = 0
                    isRevealed = false
                }
            }
            let duration = TrackSwitchTransitionPolicy.lyricsFadeInDuration(reduceMotion: reduceMotion)
            transitionTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: duration)) {
                    opacity = 1
                    isRevealed = true
                }
            }
        }
    }

    private func cancelAndRestoreImmediately() {
        transitionTask?.cancel()
        transitionTask = nil
        guard opacity != 1 || !isRevealed else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            opacity = 1
            isRevealed = true
        }
    }
}

extension View {
    func nowPlayingLyricsTransition(
        songID: String?,
        loadedSongID: String?,
        hasLyrics: Bool,
        isResolving: Bool,
        isSceneActive: Bool,
        presentation: NowPlayingLyricsPresentation? = nil
    ) -> some View {
        modifier(NowPlayingLyricsTransition(
            songID: songID,
            loadedSongID: loadedSongID,
            hasLyrics: hasLyrics,
            isResolving: isResolving,
            isSceneActive: isSceneActive,
            presentation: presentation
        ))
    }
}
