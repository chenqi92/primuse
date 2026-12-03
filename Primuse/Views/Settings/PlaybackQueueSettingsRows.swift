import SwiftUI

/// 设置 › 播放里「上一首先回到开头」和「播放列表保持」两行:管的都是一首接一首往下放时队列怎么走、怎么排。
/// 「播放列表保持」在队列页右上角「⋯」里也有,是同一个开关(`PlaybackSettings.queueKeepsOrder`)。
struct PlaybackQueueSettingsRows: View {
    @Bindable var settings: PlaybackSettingsStore

    var body: some View {
        Toggle(isOn: $settings.previousRestartsCurrentSong) {
            SettingsInfoLabel("previous_restarts_current_song") {
                Text("previous_restarts_current_song_footer")
            }
        }
        .settingsAnchor("playback.previousRestarts")

        Toggle(isOn: $settings.queueKeepsOrder) {
            SettingsInfoLabel("queue_keep_order") {
                Text("queue_keep_order_footer")
            }
        }
        .settingsAnchor("playback.queueKeepsOrder")
    }
}
