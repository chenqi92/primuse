#if os(macOS)
import PrimuseKit
import SwiftUI

/// macOS 空间音频头部跟踪开关，仅在开启空间音频后出现（与 iOS 对等）。
struct MacSpatialHeadTrackingRow: View {
    @Bindable var store: PlaybackSettingsStore
    let isHighFidelity: Bool

    var body: some View {
        if store.spatialAudioEnabled {
            MacSTRow(
                String(localized: "spatial_head_tracking"),
                help: String(localized: "spatial_head_tracking_desc")
            ) {
                MacSTToggle(isOn: $store.spatialHeadTrackingEnabled)
                    .accessibilityLabel(Text("spatial_head_tracking"))
                    .accessibilityHint(Text("spatial_head_tracking_desc"))
            }
            .settingsAnchor("playback.headTracking")
            .disabled(isHighFidelity)
            .pmSlideTransition(edge: .top)
        }
    }
}

/// macOS 底部播放栏停靠/浮动/隐藏位置选择器（与视图菜单和底栏拖动手柄共用 `MacPlaybackBarPlacement`）。
struct MacPlaybackBarPlacementRow: View {
    private var placement: MacPlaybackBarPlacement { .shared }

    private var options: [(MacPlaybackBarMode, String)] {
        var modes: [MacPlaybackBarMode] = [.docked, .floating, .hidden]
        if placement.mode == .desktopLyrics {
            modes.append(.desktopLyrics)
        }
        return modes.map { ($0, $0.menuTitle) }
    }

    var body: some View {
        MacSTRow(String(localized: "playback_bar_position")) {
            MacSTPicker(
                selection: Binding(
                    get: { placement.mode },
                    set: { mode in
                        let previous = placement.mode
                        if mode.isInWindow {
                            UserDefaults.standard.set(mode.rawValue, forKey: "primuse.mac.playbackBar.lastInWindowMode")
                        } else if previous.isInWindow {
                            UserDefaults.standard.set(previous.rawValue, forKey: "primuse.mac.playbackBar.lastInWindowMode")
                        }
                        placement.set(mode)
                    }
                ),
                options: options,
                width: 180
            )
            .accessibilityLabel(Text("playback_bar_position"))
        }
        .settingsAnchor("appearance.playbackBarPosition")
    }
}

/// macOS 歌词设置补齐项：非当前歌词模糊 + 沉浸歌词动效。
struct MacLyricsParityRows: View {
    @AppStorage(PlayerAppearancePreferences.blursInactiveLyricsKey)
    private var blursInactiveLyrics = PlayerAppearancePreferences.blursInactiveLyricsByDefault
    @AppStorage(ImmersiveLyricsMotionSettings.storageKey)
    private var lyricsMotionEnabled = ImmersiveLyricsMotionSettings.defaultValue
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var fullscreenEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue

    private var isNativeFullscreenEffect: Bool {
        (FullscreenPlayerEffect(rawValue: fullscreenEffectRawValue) ?? .defaultValue).isNative
    }

    var body: some View {
        MacSTRow(
            String(localized: "player_blur_inactive_lyrics"),
            help: String(localized: "player_blur_inactive_lyrics_description")
        ) {
            MacSTToggle(isOn: $blursInactiveLyrics)
                .accessibilityLabel(Text("player_blur_inactive_lyrics"))
                .accessibilityHint(Text("player_blur_inactive_lyrics_description"))
        }
        .onChange(of: blursInactiveLyrics) { _, _ in
            CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.blursInactiveLyricsKey)
        }
        .settingsAnchor("lyrics.blurInactive")

        MacSTRow(
            String(localized: "immersive_lyrics_motion_title"),
            hint: isNativeFullscreenEffect ? String(localized: "immersive_lyrics_motion_native_note") : nil,
            help: String(localized: "immersive_lyrics_motion_subtitle")
        ) {
            MacSTToggle(isOn: $lyricsMotionEnabled)
                .accessibilityLabel(Text("immersive_lyrics_motion_title"))
                .accessibilityHint(Text("immersive_lyrics_motion_subtitle"))
        }
        .settingsAnchor("appearance.lyricsMotion")
    }
}
#endif
