#if os(macOS)
import SwiftUI
import PrimuseKit

/// macOS 正在播放页非当前歌词虚化计算。
/// 演唱期间正常启用，对唱同时演唱的副声部行保持清晰，手动翻阅歌词宽限期内临时取消虚化。
enum MacNowPlayingLyricsBlurPolicy {
    static func blurRadius(
        forRow index: Int,
        currentIndex: Int,
        isActive: Bool,
        blursInactiveLyrics: Bool,
        reduceTransparency: Bool,
        isManuallyBrowsing: Bool,
        isSynchronized: Bool,
        interludeActive: Bool
    ) -> Double {
        LyricDepthEffectPolicy.blurRadius(
            forRow: index,
            activeRow: isActive ? index : currentIndex,
            isEnabled: blursInactiveLyrics && !reduceTransparency && !isManuallyBrowsing,
            isSynchronized: isSynchronized,
            interludeActive: interludeActive
        )
    }
}

enum MacVideoControlVisibility {
    static func isVisible(hovered: Bool, focused: Bool, voiceOver: Bool) -> Bool {
        hovered || focused || voiceOver
    }
}

struct MacInlineMusicVideo<Video: View, Icon: View>: View {
    let action: () -> Void
    @ViewBuilder var video: Video
    @ViewBuilder var icon: Icon
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let visible = MacVideoControlVisibility.isVisible(hovered: hovered, focused: focused, voiceOver: voiceOver)
        video.overlay(alignment: .topTrailing) {
            Button(action: action) { icon }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .focused($focused)
                .help(Text("music_video_full_screen"))
                .accessibilityLabel(Text("music_video_full_screen"))
                .accessibilityIdentifier("mac.musicVideo.fullScreen")
                .padding(12)
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: visible)
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onDisappear { hovered = false }
    }
}

/// macOS 播放页全屏、沉浸舞台与全屏 MV 舞台的状态迁移。
struct MacNowPlayingFullScreenStageState: Equatable, Sendable {
    var isWindowFullScreen: Bool
    var showsImmersiveStage: Bool
    var showsMusicVideoStage: Bool
    var musicVideoStageReturnsToFullScreenLayout: Bool
    var showsNativeFullscreenEffectPicker: Bool

    enum MusicVideoFullScreenEntryAction: Equatable, Sendable {
        case showInCurrentFullScreen
        case routeToHostFullScreen
        case fallbackToggleWindowFullScreen
    }

    /// 宿主全屏状态翻转时同步切换所有全屏舞台，保持与窗口壳层同一帧收起/展开。
    @discardableResult
    mutating func applyHostFullScreen(
        _ isFullScreen: Bool,
        effect: FullscreenPlayerEffect,
        isMusicVideoExpected: Bool
    ) -> Bool {
        guard isFullScreen != isWindowFullScreen else { return false }
        isWindowFullScreen = isFullScreen
        showsNativeFullscreenEffectPicker = false
        if isFullScreen {
            showsImmersiveStage = effect != .native
            showsMusicVideoStage = isMusicVideoExpected
        } else {
            showsImmersiveStage = false
            showsMusicVideoStage = false
        }
        musicVideoStageReturnsToFullScreenLayout = false
        return true
    }

    mutating func applyDidEnterFullScreen(
        effect: FullscreenPlayerEffect,
        isMusicVideoExpected: Bool
    ) {
        isWindowFullScreen = true
        showsImmersiveStage = effect != .native
        showsMusicVideoStage = isMusicVideoExpected
        musicVideoStageReturnsToFullScreenLayout = false
    }

    /// 退出全屏动画开始时仅收起效果面板；沉浸层与 MV 舞台随宿主翻转或 `didExitFullScreen` 一同撤下，
    /// 避免 `isWindowFullScreen` 仍为 true 时闪回原生全屏双栏。
    mutating func applyWillExitFullScreen() {
        showsNativeFullscreenEffectPicker = false
    }

    mutating func applyDidExitFullScreen() {
        showsNativeFullscreenEffectPicker = false
        isWindowFullScreen = false
        showsImmersiveStage = false
        showsMusicVideoStage = false
        musicVideoStageReturnsToFullScreenLayout = false
    }

    mutating func requestMusicVideoFullScreen(
        hasHostFullScreenHandler: Bool
    ) -> MusicVideoFullScreenEntryAction {
        showsNativeFullscreenEffectPicker = false
        if isWindowFullScreen {
            musicVideoStageReturnsToFullScreenLayout = true
            showsMusicVideoStage = true
            return .showInCurrentFullScreen
        }
        return hasHostFullScreenHandler ? .routeToHostFullScreen : .fallbackToggleWindowFullScreen
    }
}

@MainActor
struct MacNowPlayingTimeObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let isRenderingVisible: Bool
    let onTimeChange: @MainActor (TimeInterval) -> Void

    private var shouldPoll: Bool {
        player.isPlaying && player.currentSong != nil && isRenderingVisible
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .task(id: shouldPoll) {
                if isRenderingVisible {
                    onTimeChange(player.interpolatedTime())
                }
                guard shouldPoll else { return }
                await observePlaybackTime()
            }
            .onChange(of: isRenderingVisible) { _, visible in
                if visible {
                    onTimeChange(player.interpolatedTime())
                }
            }
            .onChange(of: player.currentSong?.id) { _, _ in
                if isRenderingVisible {
                    onTimeChange(player.interpolatedTime())
                }
            }
            .background {
                if !shouldPoll && isRenderingVisible {
                    MacNowPlayingPausedTimeObserver(onTimeChange: onTimeChange)
                }
            }
    }

    private func observePlaybackTime() async {
        while !Task.isCancelled {
            onTimeChange(player.interpolatedTime())
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
        }
    }
}

@MainActor
private struct MacNowPlayingPausedTimeObserver: View {
    @Environment(AudioPlayerService.self) private var player
    let onTimeChange: @MainActor (TimeInterval) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: player.currentTime) { _, _ in
                onTimeChange(player.interpolatedTime())
            }
    }
}
#endif
