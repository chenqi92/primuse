#if os(macOS)
import SwiftUI

/// 设置 › 播放「过渡与无缝」里的切歌、队列与歌曲电台选项。
/// 「播放列表保持」在队列面板右上角「⋯」里也有,是同一个开关(`PlaybackSettings.queueKeepsOrder`)。
struct MacPlaybackQueueSettingsRows: View {
    @Bindable var settings: PlaybackSettingsStore

    var body: some View {
        MacSTRow(
            String(localized: "previous_restarts_current_song"),
            help: String(localized: "previous_restarts_current_song_footer")
        ) {
            MacSTToggle(isOn: $settings.previousRestartsCurrentSong)
        }
        .settingsAnchor("playback.previousRestarts")
        MacSTRow(
            String(localized: "queue_keep_order"),
            help: String(localized: "queue_keep_order_footer")
        ) {
            MacSTToggle(isOn: $settings.queueKeepsOrder)
        }
        .settingsAnchor("playback.queueKeepsOrder")
        SongRadioSettingsRows()
    }
}
#endif
