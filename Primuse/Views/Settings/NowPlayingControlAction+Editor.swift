import PrimuseKit
import SwiftUI

#if os(iOS)
/// 播放页按钮在「播放页样式与按钮」编辑页和样式预览里的图标与名字。
extension NowPlayingControlAction {
    /// 编辑页里的图标,不随播放状态变。
    var editorSymbol: String {
        switch self {
        case .like: LikeSymbolStyle.current.outline
        case .dislike: "hand.thumbsdown"
        // 合成的那一颗:和喜欢键区分开,画同一种图形套个圈。
        case .likeDislike: LikeSymbolStyle.current.circle
        case .lyrics: "quote.bubble"
        case .airPlay: "airplayaudio"
        case .queue: "list.bullet"
        case .shuffle: "shuffle"
        case .repeatMode: "repeat"
        case .sleepTimer: "moon.zzz"
        case .equalizer: "slider.vertical.3"
        case .playbackSpeed: "speedometer"
        case .karaoke: "music.mic"
        case .fullScreen: "viewfinder.rectangular"
        case .addToPlaylist: "text.badge.plus"
        case .share: "square.and.arrow.up"
        case .cast: "hifispeaker"
        case .playMode: "list.number"
        case .abRepeat: "selection.pin.in.out"
        case .queueBookmark: "bookmark"
        case .orientation: "rectangle.landscape.rotate"
        case .comments: "bubble.left.and.text.bubble.right"
        case .songRadio: "dot.radiowaves.left.and.right"
        case .singAlong: KaraokeSingAlongText.symbol
        }
    }

    var editorTitleKey: LocalizedStringKey {
        switch self {
        case .like: "player_controls_action_like"
        case .dislike: "song_dislike"
        case .likeDislike: "player_controls_action_like_dislike"
        case .lyrics: "player_controls_action_lyrics"
        case .airPlay: "player_controls_action_airplay"
        case .queue: "a11y_queue"
        case .shuffle: "shuffle"
        case .repeatMode: "repeat"
        case .sleepTimer: "sleep_timer"
        case .equalizer: "equalizer"
        case .playbackSpeed: "playback_rate"
        case .karaoke: "karaoke_title"
        case .fullScreen: "full_screen_player"
        case .addToPlaylist: "add_to_playlist"
        case .share: "share"
        case .cast: "cast_to_device"
        case .playMode: "queue_play_mode"
        case .abRepeat: "ab_repeat"
        case .queueBookmark: "queue_bookmark_save"
        case .orientation: "player_controls_action_orientation"
        case .comments: "comments_view_action"
        case .songRadio: "start_song_radio"
        case .singAlong: "sing_along_title"
        }
    }
}
#endif

private extension PlaybackOrderMode {
    var editorTitleKey: LocalizedStringKey {
        switch self {
        case .sequential: "play_mode_sequential"
        case .repeatAll: "play_mode_repeat_all"
        case .repeatOne: "play_mode_repeat_one"
        case .shuffle: "play_mode_shuffle"
        }
    }
}

struct PlaybackModeCycleEditor: View {
    @Binding var cycle: PlaybackModeCycle

    var body: some View {
        Menu {
            ForEach(PlaybackOrderMode.allCases, id: \.self) { mode in
                Toggle(isOn: Binding(
                    get: { cycle.modes.contains(mode) },
                    set: { cycle.setEnabled($0, for: mode) }
                )) {
                    Label(mode.editorTitleKey, systemImage: mode.symbolName)
                }
                .disabled(!cycle.canToggle(mode))
                #if os(iOS)
                .menuActionDismissBehavior(.disabled)
                #endif
            }
        } label: {
            Label("Custom", systemImage: "checklist")
        }
    }
}

struct PlaybackModeCyclePicker: View {
    let cycle: PlaybackModeCycle
    let player: AudioPlayerService

    var body: some View {
        Picker("queue_play_mode", selection: Binding(
            snapshot: PlaybackOrderMode(shuffleEnabled: player.shuffleEnabled, repeatMode: player.repeatMode),
            set: { mode in
                PMHaptics.playbackModeToggled()
                player.applyPlaybackOrderMode(mode)
            }
        )) {
            ForEach(cycle.modes, id: \.self) { mode in
                if mode != .shuffle || player.queueCount >= 2 {
                    Label(mode.editorTitleKey, systemImage: mode.symbolName).tag(mode)
                }
            }
        }
        .pickerStyle(.inline)
    }
}

extension PlaybackModeCycle.Menu {
    var accessibilityHint: LocalizedStringKey {
        switch self {
        case .shufflePreferences: "shuffle_preference_long_press_hint"
        case .selectedModes: "queue_play_mode_hint"
        case .allModes: "play_mode_long_press_hint"
        }
    }
}
