#if os(macOS)
import SwiftUI

/// 设置 › 播放「过渡与无缝」一组里「上一首先回到开头」和「播放列表保持」两行。
/// 「播放列表保持」在队列面板右上角「⋯」里也有,是同一个开关(`PlaybackSettings.queueKeepsOrder`)。
struct MacPlaybackQueueSettingsRows: View {
    @Bindable var settings: PlaybackSettingsStore

    var body: some View {
        MacSTRow(
            String(localized: "previous_restarts_current_song"),
            hint: String(localized: "previous_restarts_current_song_footer"),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $settings.previousRestartsCurrentSong)
        }
        .settingsAnchor("playback.previousRestarts")
        MacSTRow(
            String(localized: "queue_keep_order"),
            hint: String(localized: "queue_keep_order_footer"),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $settings.queueKeepsOrder)
        }
        .settingsAnchor("playback.queueKeepsOrder")
    }
}
#endif
