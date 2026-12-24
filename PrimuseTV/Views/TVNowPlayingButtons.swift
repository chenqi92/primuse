#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVRoundBtn: View {
    let icon: String
    var size: CGFloat = 68
    var primary: Bool = false
    var active: Bool = false   // 开启态(随机/循环)——图标染品牌色
    var immersiveDark: Bool = false
    var accessibilityLabel: String?
    /// 父视图要把焦点放回这颗键时用(播放页收起货架回到原来那颗)。
    var focusBinding: FocusState<String?>.Binding?
    var focusID: String?
    var onInteraction: () -> Void = {}
    var action: () -> Void = {}

    var body: some View {
        TVFocusButton(ring: false,
                      action: {
                          onInteraction()
                          action()
                      },
                      onFocusChanged: { focused in
                          if focused { onInteraction() }
                      },
                      focusBinding: focusBinding,
                      focusID: focusID) { focused in
            TVTransportKeyFace(icon: icon, size: size, primary: primary, active: active,
                               immersiveDark: immersiveDark, focused: focused)
        }
        .accessibilityLabel(Text(accessibilityLabel ?? Self.defaultAccessibilityLabel(for: icon)))
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }

    private static func defaultAccessibilityLabel(for icon: String) -> String {
        switch icon {
        case "shuffle", "list.number", "1.circle": return PMString("shuffle")
        case "repeat", "repeat.1": return PMString("repeat")
        case "list.bullet": return PMString("queue_title")
        case "ellipsis": return PMString("more")
        case "sparkles.tv": return PMString("ext.tv.settings.immersive")
        case "play.rectangle", "play.rectangle.fill": return String(localized: "music_video_badge")
        default: return icon
        }
    }
}
/// 播放页左列的封面按钮与长按菜单。
///
/// 播放页主体读着进度和歌词,每秒要重算好几次;长按菜单挂在主体里时,菜单内容也跟着
/// 每拍重建,系统菜单打开期间就一直闪。这里只比较封面展示需要的值,菜单读的几样状态
/// (喜欢、接下来、随机、睡眠定时)由 `TVNowPlayingArtworkMenu` 自己观察,显示的变了才重建。
///
/// 菜单只放五行:喜欢、前往(子菜单)、随机、睡眠定时(子菜单)、更多。原来把「前往」
/// 的四个去处和两个分段标题平铺出来,十行超出封面旁的可用高度,系统菜单只能滚动显示。
struct TVNowPlayingArtworkButton: View, @MainActor Equatable {
    @Environment(TVStore.self) private var store
    let np: TVNowPlaying
    let artworkSize: CGFloat
    let isPlaying: Bool
    let isAnimationVisible: Bool
    let isFocused: Bool
    let onOpenShelf: (TVPlayerShelfTab) -> Void
    let onShowMore: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artworkSize == rhs.artworkSize && lhs.np.songID == rhs.np.songID && lhs.np.albumID == rhs.np.albumID
            && lhs.np.artist == rhs.np.artist && lhs.np.album == rhs.np.album
            && lhs.np.coverRef == rhs.np.coverRef && lhs.np.glyph == rhs.np.glyph
            && lhs.np.tint == rhs.np.tint && lhs.np.tint2 == rhs.np.tint2
            && lhs.isPlaying == rhs.isPlaying && lhs.isAnimationVisible == rhs.isAnimationVisible
            && lhs.isFocused == rhs.isFocused
    }

    var body: some View {
        Button {
            onOpenShelf(.thisAlbum)
        } label: {
            TVArtworkView(coverKey: np.albumID, artist: np.artist, album: np.album,
                          songID: np.songID, coverRef: np.coverRef,
                          tint: np.tint, tint2: np.tint2, glyph: np.glyph,
                          size: artworkSize, radius: 20,
                          presentationRole: .animatedHero,
                          animationRequiresPlayback: true,
                          isPlaying: isPlaying,
                          isAnimationVisible: isAnimationVisible)
                .shadow(color: .black.opacity(0.5), radius: 36, y: 18)
                .tvFocusRing(isFocused, radius: 20,
                             accent: TVColor.focusRing, scale: 1.025, lift: 0)
        }
        .buttonStyle(TVBareButtonStyle())
        .contextMenu {
            TVNowPlayingArtworkMenu(store: store, onOpenShelf: onOpenShelf, onShowMore: onShowMore) {
                pendingPlaylistAdd = $0
            }
        }
        .modifier(TVAddToPlaylistDialog(request: $pendingPlaylistAdd))
    }

    @State private var pendingPlaylistAdd: TVAddToPlaylistRequest?
}

/// 封面长按菜单的内容。「前往」与货架、「更多」同一套名字和图标;其余(匹配信息、卡拉OK、串烧)在「更多」里。
///
/// 扫描写回别的歌、放着歌单每 15 秒记一次位置,都会让它读的东西作废;要显示的没变时停在 `StableMenuContent`,
/// 展开的菜单不闪、不重来。
struct TVNowPlayingArtworkMenu: View {
    @AppStorage(SleepTimerSchedulePolicy.finishesTrackPreferenceKey) private var sleepFinishesTrack = false
    let store: TVStore
    let onOpenShelf: (TVPlayerShelfTab) -> Void
    let onShowMore: () -> Void
    let onAddToPlaylist: (TVAddToPlaylistRequest) -> Void

    /// 菜单此刻显示的全部。
    struct Shown: Equatable {
        /// 正在放的这首在曲库里的 id;Apple Music 目录里点播的没有。
        let songID: String?
        let offersAppleMusicLike: Bool
        let isLiked: Bool
        /// 有声内容、电台不给「不喜欢」,为 nil。
        let isDisliked: Bool?
        let isMusic: Bool
        let destinations: [TVPlayerShelfTab]
        let isShuffled: Bool
        let sleepTimerMinutes: Int
        let stopsAfterItem: Bool
        let finishesTrack: Bool
        let isSleepTimerActive: Bool
    }

    static func shown(in store: TVStore, finishesTrack: Bool) -> Shown {
        let songID = store.currentSongID
        let appleMusicTarget = songID == nil ? store.appleMusicNowPlayingLikeTarget : nil
        let isMusic = !store.currentItemIsSpokenWord && !store.isLiveRadio
        return Shown(
            songID: songID,
            offersAppleMusicLike: appleMusicTarget != nil,
            isLiked: songID.map { store.isLiked($0) } ?? appleMusicTarget.map { store.isAppleMusicLiked($0) } ?? false,
            isDisliked: songID.flatMap { isMusic && store.canDislike($0) ? store.isDisliked($0) : nil },
            isMusic: isMusic,
            destinations: TVPlayerShelfTab.goToDestinations.filter { $0 != .upNext || !store.queueUpNextIDs.isEmpty },
            isShuffled: store.shuffleEnabled,
            sleepTimerMinutes: store.sleepTimerMinutes,
            stopsAfterItem: store.sleepStopAfterItemID != nil,
            finishesTrack: finishesTrack,
            isSleepTimerActive: store.isSleepTimerActive
        )
    }

    var body: some View {
        StableMenuContent(Self.shown(in: store, finishesTrack: sleepFinishesTrack)) { shown in
            if let songID = shown.songID {
                likeButton(isLiked: shown.isLiked) { store.toggleLiked(songID) }
                // 不喜欢(#193):记下来并切到下一首。有声内容与电台不给这一项。
                if let isDisliked = shown.isDisliked {
                    Button(
                        isDisliked ? String(localized: "song_undislike") : String(localized: "song_dislike"),
                        systemImage: isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown"
                    ) {
                        store.toggleDisliked(songID)
                    }
                }
                // 有声内容与电台不进音乐歌单。
                if shown.isMusic {
                    Button("add_to_playlist", systemImage: "text.badge.plus") {
                        onAddToPlaylist(TVAddToPlaylistRequest(title: store.nowPlaying.title, songIDs: [songID]))
                    }
                }
            } else if shown.offersAppleMusicLike {
                likeButton(isLiked: shown.isLiked) {
                    if let target = store.appleMusicNowPlayingLikeTarget { store.toggleAppleMusicLike(target) }
                }
            }
            Menu {
                ForEach(shown.destinations) { tab in
                    Button(tab.title, systemImage: tab.systemImage) { onOpenShelf(tab) }
                }
            } label: {
                Label(PMString("ext.tv.options.section.goTo"), systemImage: "arrow.forward.circle")
            }
            Toggle(isOn: Binding(get: { shown.isShuffled }, set: { _ in store.toggleShuffle() })) {
                Label(PMString("shuffle"), systemImage: "shuffle")
            }
            sleepTimerMenu(shown)
            Button(PMString("more"), systemImage: "ellipsis.circle", action: onShowMore)
        }
    }

    private func likeButton(isLiked: Bool, action: @escaping () -> Void) -> some View {
        Button(
            PMString(isLiked ? "ext.tv.options.loved" : "ext.tv.options.love"),
            systemImage: LikeSymbolStyle.current.symbol(isLiked: isLiked),
            action: action
        )
    }

    private func sleepTimerMenu(_ shown: Shown) -> some View {
        Menu {
            ForEach([15, 30, 45, 60, 90, 120], id: \.self) { minutes in
                Toggle(isOn: Binding(
                    get: { shown.sleepTimerMinutes == minutes },
                    set: { _ in store.setSleepTimer(minutes: minutes) }
                )) {
                    Text(verbatim: "\(minutes) " + String(localized: "minutes"))
                }
            }
            // 音乐:曲终停止,以及到点时让这首播完(电台没有结尾,有声内容在自己的定时面板里)。
            if shown.isMusic {
                Toggle(isOn: Binding(
                    get: { shown.stopsAfterItem },
                    set: { _ in store.scheduleSleepAtTrackEnd() }
                )) {
                    Text("sleep_at_track_end")
                }
                Toggle(isOn: $sleepFinishesTrack) {
                    Text("sleep_timer_finish_track")
                }
            }
            if shown.isSleepTimerActive {
                Button(String(localized: "cancel_timer"), systemImage: "moon.zzz") {
                    store.cancelSleepTimer()
                }
            }
        } label: {
            Label(
                shown.sleepTimerMinutes > 0
                    ? PMString("ext.tv.options.sleepActive", shown.sleepTimerMinutes)
                    : shown.stopsAfterItem
                        ? String(localized: "sleep_at_track_end")
                        : PMString("ext.tv.options.sleepTimer"),
                systemImage: shown.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz"
            )
        }
    }
}

/// 歌曲行(歌曲页、歌单、推荐)和专辑页曲目行的长按菜单。
///
/// 扫描每写回一首歌、源的歌曲数一变,这一行就重画,这几项也要重问一遍曲库。菜单里只要有一项重建,开着的整份就闪、
/// 从头来:所以全部算进一份 `Shown`,放在同一层 `StableMenuContent` 里,里面的项不再自己读曲库和音乐源。
/// 按值传入 store:菜单内容可能挪到独立宿主里求值,不读 `@Environment`。
struct TVSongRowMenu: View {
    let store: TVStore
    let song: TVSong
    /// 歌单详情页才给,能改的服务器歌单多出上移、下移、移出三项。
    var serverPlaylistID: String? = nil
    var playlistFailure: Binding<String?> = .constant(nil)
    @Binding var pendingPlaylistAdd: TVAddToPlaylistRequest?
    @Binding var pendingRemoval: TVLibraryRemovalRequest?

    struct Shown: Equatable {
        /// 按钮动的是哪一首:同一行换了歌,别的都一样也要换。
        let songID: String
        let isLiked: Bool
        /// 标没标「不喜欢」(#193);标不了的为 nil。
        let isDisliked: Bool?
        /// 随机时连播(#335):专辑里有相邻那首的方向,和它开没开。
        let shuffleLinks: [ShuffleLinkDirection: Bool]
        /// 设过的播放时间段。
        let range: SongPlaybackRange?
        let serverMember: TVSongloftMember?
    }

    static func shown(for song: TVSong, serverPlaylistID: String? = nil, in store: TVStore) -> Shown {
        let songID = song.id
        var shuffleLinks: [ShuffleLinkDirection: Bool] = [:]
        for direction in ShuffleLinkDirection.allCases where store.shuffleLinkNeighborTitle(songID, direction) != nil {
            shuffleLinks[direction] = store.isShuffleLinked(songID, direction)
        }
        var range: SongPlaybackRange?
        if let row = store.library.song(id: songID), store.supportsPlaybackRange(for: row) {
            range = SongPlaybackRangeStore.shared.range(for: row)
        }
        return Shown(
            songID: songID,
            isLiked: store.isLiked(songID),
            isDisliked: store.canDislike(songID) ? store.isDisliked(songID) : nil,
            shuffleLinks: shuffleLinks,
            range: range,
            serverMember: TVSongloftMember.find(song, inPlaylist: serverPlaylistID, store: store)
        )
    }

    /// 类型写明整份就这一层:在旁边另摆一项编译不过。
    var body: StableMenuContent<Shown, some View> {
        StableMenuContent(Self.shown(for: song, serverPlaylistID: serverPlaylistID, in: store)) { shown in
            let songID = shown.songID
            Button(
                PMString(shown.isLiked ? "ext.tv.options.loved" : "ext.tv.options.love"),
                systemImage: LikeSymbolStyle.current.symbol(isLiked: shown.isLiked)
            ) {
                store.toggleLiked(songID)
            }
            if let isDisliked = shown.isDisliked {
                Button(
                    isDisliked ? String(localized: "song_undislike") : String(localized: "song_dislike"),
                    systemImage: isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown"
                ) {
                    store.toggleDisliked(songID)
                }
            }
            // 和专辑里相邻的那首连着放,开着的打勾。
            ForEach(ShuffleLinkDirection.allCases, id: \.self) { direction in
                if let isLinked = shown.shuffleLinks[direction] {
                    Button(
                        direction == .next
                            ? String(localized: "shuffle_link_next_long")
                            : String(localized: "shuffle_link_previous_long"),
                        systemImage: isLinked ? "checkmark" : (direction == .next ? "forward.end" : "backward.end")
                    ) {
                        store.toggleShuffleLink(songID, direction)
                    }
                }
            }
            // 设过播放时间段的歌,长按就能开关它;时间段本身在播放页「更多」里编辑。
            if let range = shown.range {
                let format = range.isEnabled
                    ? String(localized: "playback_range_turn_off %@")
                    : String(localized: "playback_range_turn_on %@")
                Button(
                    String(format: format, SongPlaybackRangePolicy.rangeLabel(range)),
                    systemImage: "selection.pin.in.out"
                ) {
                    guard let row = store.library.song(id: songID) else { return }
                    SongPlaybackRangeStore.shared.setEnabled(!range.isEnabled, for: row)
                }
            }
            Button("add_to_playlist", systemImage: "text.badge.plus") {
                pendingPlaylistAdd = TVAddToPlaylistRequest(title: currentTitle, songIDs: [songID])
            }
            if let member = shown.serverMember {
                TVSongloftMemberButtons(store: store, member: member, failure: playlistFailure)
            }
            Button("song_remove_from_device", systemImage: "minus.circle", role: .destructive) {
                pendingRemoval = TVLibraryRemovalRequest(title: currentTitle, songIDs: [songID])
            }
        }
    }

    /// 确认框里写的歌名。菜单开着时后台可能给这首换了标签,点下去那一刻再取。
    private var currentTitle: String { store.song(song.id)?.title ?? song.title }
}

struct TVPlayerOptionButton: View {
    let action: TVOptionsView.Action
    let focusBinding: FocusState<String?>.Binding

    var body: some View {
        // 不 dismiss:执行后菜单保留,用户能看到状态变化(喜欢/睡眠定时切换);按返回键关闭。
        TVFocusButton(radius: 16, scale: 1.05, lift: 4, action: { action.run() },
                      focusBinding: focusBinding, focusID: action.id) { focused in
            VStack(spacing: 14) {
                Image(systemName: action.icon).font(.system(size: 40, weight: .regular))
                    .foregroundStyle(focused ? TVColor.onBrand : (action.on ? TVColor.brand : TVColor.text))
                Text(action.label).tvFont(.caption, weight: focused ? .bold : .medium)
                    .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
                    .lineLimit(3).multilineTextAlignment(.center)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 10)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 164)
            .background(focused ? AnyShapeStyle(TVColor.brand) : AnyShapeStyle(TVColor.surfaceStrong))
        }
        .accessibilityIdentifier("tv.options.\(action.id)")
        .accessibilityAddTraits(action.on ? [.isButton, .isSelected] : .isButton)
    }
}
#endif
