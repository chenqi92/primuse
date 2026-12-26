import SwiftUI

/// 卡拉 OK 舞台时间线与暂停跳转观察门控策略。
enum KaraokeStageVisibilityPolicy {
    static func isTimelinePaused(isPlaying: Bool, isRenderingVisible: Bool) -> Bool {
        !isPlaying || !isRenderingVisible
    }

    static func observesPausedSeek(isPlaying: Bool, isRenderingVisible: Bool) -> Bool {
        !isPlaying && isRenderingVisible
    }
}

/// 卡拉 OK 歌词舞台容器：按窗口可见性门控 60Hz/30Hz `TimelineView`，
/// 并在暂停可见态挂载零尺寸 `currentTime` 观察器，使拖动进度条时立即刷新歌词。
@MainActor
struct KaraokeLyricsTimelineHost: View {
    @Bindable var session: KaraokeSession
    let isRenderingVisible: Bool

    @State private var pausedSeekTime: TimeInterval?

    private var player: AudioPlayerService { session.player }

    /// 舞台上整行扫光。Mac 的屏幕多是 120Hz,每秒 30 帧时看得出一顿一顿的。
    private static var stageFrameInterval: TimeInterval {
        #if os(macOS)
        1.0 / 60.0
        #else
        1.0 / 30.0
        #endif
    }

    var body: some View {
        let isPaused = KaraokeStageVisibilityPolicy.isTimelinePaused(
            isPlaying: player.isPlaying,
            isRenderingVisible: isRenderingVisible
        )
        TimelineView(.animation(minimumInterval: Self.stageFrameInterval, paused: isPaused)) { context in
            KaraokeLyricsStage(
                snapshot: session.stageLyrics,
                part: session.part,
                time: player.isPlaying
                    ? player.interpolatedTime(at: context.date)
                    : (pausedSeekTime ?? player.interpolatedTime(at: context.date)),
                isPlaying: player.isPlaying && isRenderingVisible
            )
        }
        .background {
            if KaraokeStageVisibilityPolicy.observesPausedSeek(
                isPlaying: player.isPlaying,
                isRenderingVisible: isRenderingVisible
            ) {
                KaraokePausedTimeObserver(player: player) { time in
                    pausedSeekTime = time
                }
            }
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing {
                pausedSeekTime = nil
            } else if isRenderingVisible {
                pausedSeekTime = player.interpolatedTime()
            }
        }
        .onChange(of: isRenderingVisible) { _, visible in
            if visible, !player.isPlaying {
                pausedSeekTime = player.interpolatedTime()
            }
        }
    }
}

@MainActor
private struct KaraokePausedTimeObserver: View {
    let player: AudioPlayerService
    let onSeekTime: @MainActor (TimeInterval) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                onSeekTime(player.interpolatedTime())
            }
            .onChange(of: player.currentTime) { _, _ in
                onSeekTime(player.interpolatedTime())
            }
    }
}
