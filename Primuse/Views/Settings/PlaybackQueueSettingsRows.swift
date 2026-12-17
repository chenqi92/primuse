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
    }
}
