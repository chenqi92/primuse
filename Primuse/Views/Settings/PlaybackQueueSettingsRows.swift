import PrimuseKit
import SwiftUI

/// 播放设置中的切歌和队列操作。
/// 「播放列表保持」在队列页右上角「⋯」里也有,是同一个开关(`PlaybackSettings.queueKeepsOrder`)。
struct PlaybackQueueSettingsRows: View {
    @Bindable var settings: PlaybackSettingsStore
    @AppStorage(MusicHoldSeek.acceleratesKey) private var accelerates = false

    var body: some View {
        Toggle(isOn: $settings.previousRestartsCurrentSong) {
            SettingsInfoLabel("previous_restarts_current_song") {
                Text("previous_restarts_current_song_footer")
            }
        }
        .settingsAnchor("playback.previousRestarts")

        #if os(iOS)
        Picker("music_hold_seek", selection: $accelerates) {
            Text("music_hold_seek_smooth").tag(false)
            Text("music_hold_seek_accelerate").tag(true)
        }
        .settingsAnchor("playback.musicHoldSeek")
        .accessibilityIdentifier("playback.musicHoldSeek")
        #endif

        Toggle(isOn: $settings.queueKeepsOrder) {
            SettingsInfoLabel("queue_keep_order") {
                Text("queue_keep_order_footer")
            }
        }
        .settingsAnchor("playback.queueKeepsOrder")

        SongRadioSettingsRows()
    }
}

struct SongRadioSettingsRows: View {
    @AppStorage(SongRadioSource.defaultsKey) private var source: SongRadioSource = .automatic
    @AppStorage(SongRadioSource.lastFmEnabledKey) private var usesLastFm = true

    var body: some View {
        sourcePicker
            .settingsAnchor("playback.songRadioSource")
            .accessibilityIdentifier("playback.songRadioSource")
        if source != .serverOnly {
            lastFmToggle
                .accessibilityIdentifier("playback.songRadioLastFm")
        }
    }

    private var sourcePicker: some View {
        #if os(macOS)
        MacSTRow(String(localized: "song_radio_source")) {
            MacSTPicker(
                selection: $source,
                options: SongRadioSource.allCases.map { ($0, $0.settingsTitle) }
            )
        }
        #else
        Picker("song_radio_source", selection: $source) {
            ForEach(SongRadioSource.allCases, id: \.self) { option in
                Text(verbatim: option.settingsTitle).tag(option)
            }
        }
        #endif
    }

    private var lastFmToggle: some View {
        #if os(macOS)
        MacSTRow(String(localized: "song_radio_use_lastfm")) {
            MacSTToggle(isOn: $usesLastFm)
        }
        #else
        Toggle("song_radio_use_lastfm", isOn: $usesLastFm)
        #endif
    }
}

private extension SongRadioSource {
    var settingsTitle: String {
        switch self {
        case .automatic: String(localized: "song_radio_source_automatic")
        case .serverOnly: String(localized: "song_radio_source_server_only")
        case .serverFirst: String(localized: "song_radio_source_server_first")
        }
    }
}
