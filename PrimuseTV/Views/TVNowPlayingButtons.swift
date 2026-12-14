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
/// (喜欢、接下来、随机、睡眠定时)由本视图自己观察,变了才重建。
///
/// 菜单只放五行:喜欢、前往(子菜单)、随机、睡眠定时(子菜单)、更多。原来把「前往」
/// 的四个去处和两个分段标题平铺出来,十行超出封面旁的可用高度,系统菜单只能滚动显示。
struct TVNowPlayingArtworkButton: View, @MainActor Equatable {
    @Environment(TVStore.self) private var store
    @AppStorage(SleepTimerSchedulePolicy.finishesTrackPreferenceKey) private var sleepFinishesTrack = false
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
                .overlay(alignment: .bottomLeading) {
                    if isFocused {
                        artworkHint
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                            .padding(12)
                            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
                            .padding(14)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(TVBareButtonStyle())
        .contextMenu { menu }
        .modifier(TVAddToPlaylistDialog(request: $pendingPlaylistAdd))
    }

    private var artworkHint: some View {
        let hint = PMString("ext.tv.nowPlaying.artworkHint")
        let actions = hint.components(separatedBy: " · ")
        return ViewThatFits(in: .horizontal) {
            Text(verbatim: hint).fixedSize()
            if actions.count == 3 {
                Text(verbatim: actions[0] + "\n" + actions.dropFirst().joined(separator: " · ")).fixedSize()
            }
            Text(verbatim: actions.joined(separator: "\n"))
                .lineLimit(5).minimumScaleFactor(0.85)
        }
        .tvFont(.meta, weight: .medium)
    }

    @State private var pendingPlaylistAdd: TVAddToPlaylistRequest?

    /// 「前往」与货架、「更多」同一套名字和图标;其余(匹配信息、卡拉OK、串烧)在「更多」里。
    @ViewBuilder
    private var menu: some View {
        if let songID = store.currentSongID {
            let liked = store.isLiked(songID)
            Button(
                PMString(liked ? "ext.tv.options.loved" : "ext.tv.options.love"),
                systemImage: LikeSymbolStyle.current.symbol(isLiked: liked)
            ) {
                store.toggleLiked(songID)
            }
            // 不喜欢(#193):记下来并切到下一首。有声内容与电台不给这一项。
            if !store.currentItemIsSpokenWord, !store.isLiveRadio, store.canDislike(songID) {
                let disliked = store.isDisliked(songID)
                Button(
                    disliked ? String(localized: "song_undislike") : String(localized: "song_dislike"),
                    systemImage: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown"
                ) {
                    store.toggleDisliked(songID)
                }
            }
            // 有声内容与电台不进音乐歌单。
            if !store.currentItemIsSpokenWord, !store.isLiveRadio {
                Button("add_to_playlist", systemImage: "text.badge.plus") {
                    pendingPlaylistAdd = TVAddToPlaylistRequest(
                        title: store.nowPlaying.title, songIDs: [songID])
                }
            }
        } else if let target = store.appleMusicNowPlayingLikeTarget {
            let liked = store.isAppleMusicLiked(target)
            Button(
                PMString(liked ? "ext.tv.options.loved" : "ext.tv.options.love"),
                systemImage: LikeSymbolStyle.current.symbol(isLiked: liked)
            ) {
                store.toggleAppleMusicLike(target)
            }
        }
        Menu {
            ForEach(TVPlayerShelfTab.goToDestinations.filter { $0 != .upNext || !store.queueUpNextIDs.isEmpty }) { tab in
                Button(tab.title, systemImage: tab.systemImage) { onOpenShelf(tab) }
            }
        } label: {
            Label(PMString("ext.tv.options.section.goTo"), systemImage: "arrow.forward.circle")
        }
        Toggle(isOn: Binding(get: { store.shuffleEnabled }, set: { _ in store.toggleShuffle() })) {
            Label(PMString("shuffle"), systemImage: "shuffle")
        }
        Menu {
            ForEach([15, 30, 45, 60, 90, 120], id: \.self) { minutes in
                Toggle(isOn: Binding(
                    get: { store.sleepTimerMinutes == minutes },
                    set: { _ in store.setSleepTimer(minutes: minutes) }
                )) {
                    Text(verbatim: "\(minutes) " + String(localized: "minutes"))
                }
            }
            // 音乐:曲终停止,以及到点时让这首播完(电台没有结尾,有声内容在自己的定时面板里)。
            if !store.currentItemIsSpokenWord, !store.isLiveRadio {
                Toggle(isOn: Binding(
                    get: { store.sleepStopAfterItemID != nil },
                    set: { _ in store.scheduleSleepAtTrackEnd() }
                )) {
                    Text("sleep_at_track_end")
                }
                Toggle(isOn: $sleepFinishesTrack) {
                    Text("sleep_timer_finish_track")
                }
            }
            if store.isSleepTimerActive {
                Button(String(localized: "cancel_timer"), systemImage: "moon.zzz") {
                    store.cancelSleepTimer()
                }
            }
        } label: {
            Label(
                store.sleepTimerMinutes > 0
                    ? PMString("ext.tv.options.sleepActive", store.sleepTimerMinutes)
                    : store.sleepStopAfterItemID != nil
                        ? String(localized: "sleep_at_track_end")
                        : PMString("ext.tv.options.sleepTimer"),
                systemImage: store.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz"
            )
        }
        Button(PMString("more"), systemImage: "ellipsis.circle", action: onShowMore)
    }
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
