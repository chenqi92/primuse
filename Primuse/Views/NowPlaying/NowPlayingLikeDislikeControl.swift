import PrimuseKit
import SwiftUI

/// 播放页「喜欢 / 不喜欢」合成的那一颗(`NowPlayingControlAction.likeDislike`)读什么、写什么。
///
/// 和分开的「不喜欢」键不同:这里标不喜欢不切歌。点着轮换时三种状态都落在正在放的这一首上,
/// 不会一点就换到下一首;要标完就跳过,用分开的那颗键或「更多」里的「不喜欢」。
@MainActor
enum NowPlayingLikeDislike {
    /// 正在放的这一首此刻是哪一档。喜欢的读法和心形键一样(Apple Music 目录歌认它在资料库里的那一行,
    /// 正等着同步的喜欢也算);播客单集只有喜欢。
    static func state(player: AudioPlayerService, library: MusicLibrary) -> SongLikeState {
        guard let song = player.currentSong else { return .neither }
        if PodcastPlaybackSong.isEpisode(song) {
            return PodcastStore.shared.isLiked(episodeID: song.id) ? .liked : .neither
        }
        return SongLikeState(
            isLiked: NowPlayingLibraryActions.isLiked(song, library: library),
            isDisliked: library.isDisliked(songID: song.id)
        )
    }

    /// 画键时用:不读曲库就能断定标不了不喜欢的几种(电台、有声内容、播客单集)。
    /// 点下去时再按 `canDislikeCurrentSong` 确认这首在资料库里。
    static func mayDislike(player: AudioPlayerService) -> Bool {
        !player.isLiveRadio && !player.currentItemIsSpokenWord && !PodcastPlaybackSong.isEpisode(player.currentSong)
    }

    static func face(player: AudioPlayerService, library: MusicLibrary, likedTint: Color) -> NowPlayingControlFace {
        let state = Self.state(player: player, library: library)
        return NowPlayingControlFace(
            symbol: state.symbol(style: LikeSymbolStyle.current),
            label: String(localized: "player_controls_action_like_dislike"),
            isActive: state != .neither,
            activeTint: state == .liked ? likedTint : nil,
            requiresSong: true
        )
    }

    /// 点一下:都不选 → 喜欢 → 不喜欢 → 都不选;这首标不了不喜欢时在都不选与喜欢之间来回。
    static func cycle(player: AudioPlayerService, library: MusicLibrary, libraryActions: NowPlayingLibraryActions) {
        let current = Self.state(player: player, library: library)
        let target = current.next(dislikeAvailable: player.canDislikeCurrentSong)
        select(target, player: player, library: library, libraryActions: libraryActions, onDislikeUnavailable: {})
    }

    /// 改到 `target`。先撤后加(`SongLikeState.writes(to:)`),喜欢那一步没做成(Apple Music 没收下、
    /// 正忙着)就停下,不接着标不喜欢,任何时候都不会既喜欢又不喜欢。
    static func select(
        _ target: SongLikeState,
        player: AudioPlayerService,
        library: MusicLibrary,
        libraryActions: NowPlayingLibraryActions,
        onDislikeUnavailable: () -> Void
    ) {
        guard let song = player.currentSong, !libraryActions.isBusy else { return }
        if target == .disliked, !player.canDislikeCurrentSong {
            onDislikeUnavailable()
            return
        }
        if PodcastPlaybackSong.isEpisode(song) {
            guard PodcastStore.shared.isLiked(episodeID: song.id) != (target == .liked) else { return }
            PMHaptics.likeToggled(isLiked: target == .liked)
            player.toggleLikeForCurrentPodcastEpisode()
            return
        }
        let writes = Self.state(player: player, library: library).writes(to: target)
        guard !writes.isEmpty else { return }
        Task {
            for write in writes {
                switch write {
                case .setLiked(let desired):
                    guard await libraryActions.perform(.like(desired), song: song, library: library) else { return }
                case .setDisliked(let desired):
                    library.setDisliked(songID: song.id, isDisliked: desired)
                }
            }
            PMHaptics.likeToggled(isLiked: target == .liked)
        }
    }

    /// 读屏读出来的现状和点一下会变成什么,例如「喜欢,轻点改为不喜欢」。
    static func accessibilityValue(player: AudioPlayerService, library: MusicLibrary) -> String {
        let state = Self.state(player: player, library: library)
        let next = state.next(dislikeAvailable: mayDislike(player: player))
        return String(
            format: String(localized: "like_dislike_a11y_value_format"),
            String(localized: String.LocalizationValue(state.titleKey)),
            String(localized: String.LocalizationValue(next.titleKey))
        )
    }
}

/// 那一颗本身:点一下轮换,长按列出三种、勾着现在这一种。和「播放方式」键一样是带 primaryAction 的 `Menu`:
/// 点按只轮换、不弹菜单,长按只弹菜单、不轮换。
struct NowPlayingLikeDislikeControl<Face: View>: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    let libraryActions: NowPlayingLibraryActions
    let style: NowPlayingControlStyle
    /// 喜欢时的颜色,和心形键一样(有声书那两套设计用它自己的强调色,其余是红色)。
    let likedTint: Color
    /// 这首标不了不喜欢时在菜单里选了「不喜欢」:播放页弹出和分开的不喜欢键同一句说明。
    let onDislikeUnavailable: () -> Void
    @ViewBuilder let face: () -> Face

    var body: some View {
        let state = NowPlayingLikeDislike.state(player: player, library: library)
        Menu {
            Picker(selection: Binding(get: { state }, set: { select($0) })) {
                ForEach(SongLikeState.menuChoices, id: \.self) { choice in
                    Label(LocalizedStringKey(choice.titleKey), systemImage: choice.symbol(style: LikeSymbolStyle.current))
                        .tag(choice)
                }
            } label: {
                Text("player_controls_action_like_dislike")
            }
        } label: {
            face()
                .pmLikeBurst(isLiked: state == .liked, identity: player.currentSong?.id, tint: likedTint)
        } primaryAction: {
            NowPlayingLikeDislike.cycle(player: player, library: library, libraryActions: libraryActions)
        }
        .frame(width: style.fixedFrame, height: style.fixedFrame)
        .disabled(player.currentSong == nil || libraryActions.isBusy)
        .accessibilityLabel(Text("player_controls_action_like_dislike"))
        .accessibilityValue(Text(verbatim: NowPlayingLikeDislike.accessibilityValue(player: player, library: library)))
        .accessibilityHint(Text("like_dislike_long_press_hint"))
    }

    private func select(_ target: SongLikeState) {
        NowPlayingLikeDislike.select(
            target,
            player: player,
            library: library,
            libraryActions: libraryActions,
            onDislikeUnavailable: onDislikeUnavailable
        )
    }
}
