import PrimuseKit
import SwiftUI

/// 设置 › 刮削 ›「选项」那一组：找不到歌词时自动在线获取、播放时补上缺失的封面、歌手资料、恢复默认。
struct ScraperOptionsSection: View {
    @Bindable var settings: ScraperSettingsStore

    var body: some View {
        Section {
            Toggle(isOn: $settings.autoFetchOnlineLyrics) {
                SettingsInfoLabel("auto_online_lyrics") { Text("auto_online_lyrics_footer") }
            }
            .settingsAnchor("scraping.autoOnlineLyrics")
            PlaybackArtworkAutoFillRow()
            ArtistDiscoverySettingsRows(settings: settings)
            Button("reset_scraper_defaults") { settings.resetToDefaults() }
            .settingsAnchor("scraping.reset")
            .foregroundStyle(.red)
        } header: {
            Text("scraper_options")
        }
    }
}

#if os(iOS)
/// 设置 › 歌词设置 ›「歌词对不上时」（`NowPlayingLyricsCheck`）。播放页顶上的提示里点「不再提示」
/// 就是把这一项改成「不检查」。目前只有 iPhone、iPad 的播放页会查。
struct LyricsPlaybackCheckModeRow: View {
    @AppStorage(LyricsPlaybackCheckPolicy.modeKey)
    private var modeRawValue = LyricsPlaybackCheckPolicy.defaultMode.rawValue

    var body: some View {
        Picker(selection: Binding(
            get: { LyricsPlaybackCheckPolicy.mode(rawValue: modeRawValue) },
            set: { modeRawValue = $0.rawValue }
        )) {
            ForEach(LyricsPlaybackCheckPolicy.Mode.allCases, id: \.self) { mode in
                Text(mode.settingsTitle).tag(mode)
            }
        } label: {
            SettingsInfoLabel("lyrics_check_mode") { Text("lyrics_check_mode_footer") }
        }
        .settingsAnchor("lyrics.playbackCheck")
    }
}

extension LyricsPlaybackCheckPolicy.Mode {
    var settingsTitle: String {
        switch self {
        case .ask: String(localized: "lyrics_check_mode_ask")
        case .apply: String(localized: "lyrics_check_mode_apply")
        case .off: String(localized: "lyrics_check_mode_off")
        }
    }
}
#endif

/// 「播放时补上缺失的封面」（`PlaybackArtworkAutoFill`），默认关。
struct PlaybackArtworkAutoFillRow: View {
    @AppStorage(PlaybackArtworkAutoFill.enabledKey)
    private var isEnabled = PlaybackArtworkAutoFill.enabledByDefault

    var body: some View {
        #if os(macOS)
        MacSTRow(
            String(localized: "playback_artwork_autofill"),
            hint: String(localized: "playback_artwork_autofill_footer"),
            hintLineLimit: 4
        ) {
            MacSTToggle(isOn: $isEnabled)
        }
        .settingsAnchor("scraping.playbackArtworkAutoFill")
        #else
        Toggle(isOn: $isEnabled) {
            SettingsInfoLabel("playback_artwork_autofill") { Text("playback_artwork_autofill_footer") }
        }
        .settingsAnchor("scraping.playbackArtworkAutoFill")
        #endif
    }
}
