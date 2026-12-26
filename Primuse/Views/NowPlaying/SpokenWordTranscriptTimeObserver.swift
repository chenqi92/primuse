import SwiftUI

/// 文稿阅读器轮询与暂停跳转观察门控策略。
enum SpokenWordTranscriptObservationPolicy {
    static func shouldPoll(isPlaying: Bool, isRenderingVisible: Bool) -> Bool {
        isPlaying && isRenderingVisible
    }

    static func observesPausedSeek(isPlaying: Bool, isRenderingVisible: Bool) -> Bool {
        !isPlaying && isRenderingVisible
    }
}

/// 零尺寸文稿播放位置观察器：将 100ms 轮询与暂停态 `player.currentTime` 监听从
/// `SpokenWordTranscriptReader.body` 中隔离出去，并接入 `onRenderingVisibilityChange` 门控。
@MainActor
struct SpokenWordTranscriptTimeObserver: View {
    let player: AudioPlayerService
    let onTick: @MainActor () -> Void

    @State private var isRenderingVisible = true

    private var shouldPoll: Bool {
        SpokenWordTranscriptObservationPolicy.shouldPoll(
            isPlaying: player.isPlaying,
            isRenderingVisible: isRenderingVisible
        )
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onRenderingVisibilityChange { isRenderingVisible = $0 }
            .task(id: shouldPoll) {
                if isRenderingVisible, !AppBackgroundFlag.flag.isSet {
                    onTick()
                }
                guard shouldPoll else { return }
                // 和歌词页、普通文稿页同一个节奏:每 100 毫秒看一次,锁了屏、切到别处就停着。只有下标变了才写状态,不会多重画。
                while await AppBackgroundFlag.flag.waitUntilCleared() {
                    onTick()
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        return
                    }
                }
            }
            .onChange(of: isRenderingVisible) { _, visible in
                if visible, !AppBackgroundFlag.flag.isSet {
                    onTick()
                }
            }
            .background {
                if SpokenWordTranscriptObservationPolicy.observesPausedSeek(
                    isPlaying: player.isPlaying,
                    isRenderingVisible: isRenderingVisible
                ) {
                    SpokenWordTranscriptPausedTimeObserver(player: player, onTick: onTick)
                }
            }
    }
}

@MainActor
private struct SpokenWordTranscriptPausedTimeObserver: View {
    let player: AudioPlayerService
    let onTick: @MainActor () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, _ in
                guard !AppBackgroundFlag.flag.isSet else { return }
                onTick()
            }
    }
}
