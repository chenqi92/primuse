#if os(tvOS)
import PrimuseKit
import SwiftUI

// MARK: - 封面

/// 正在放的这一项的封面:电台用台标,播客单集用单集(或节目)的封面,其余(歌曲、有声书)用专辑封面。
/// 和 `TVOptionsView` 里选封面的写法一致。
struct TVNowPlayingArtwork: View {
    @Environment(TVStore.self) private var store
    let size: CGFloat
    var radius: CGFloat = 8

    var body: some View {
        let np = store.nowPlaying
        Group {
            if store.isLiveRadio, let station = store.currentRadioStation {
                TVRadioArtworkView(station: station, size: size, radius: radius, store: store)
            } else if store.currentPodcastEpisodeID != nil {
                TVPodcastArtwork(url: np.coverRef.flatMap(URL.init(string:)), side: size, radius: radius)
            } else {
                TVArtworkView(coverKey: np.albumID, artist: np.artist, album: np.album,
                              songID: np.songID, coverRef: np.coverRef,
                              tint: np.tint, tint2: np.tint2, glyph: np.glyph,
                              size: size, radius: radius)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - 进度

/// 一条细进度。只有它读播放进度:外面那一层(顶栏、侧栏)不随进度每秒重算。
struct TVMiniPlayerProgress: View {
    @Environment(TVStore.self) private var store
    var tint: Color
    var track: Color

    var body: some View {
        let duration = store.duration
        let fraction = duration > 0 ? min(1, max(0, store.currentTime / duration)) : 0
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(track)
                Capsule().fill(tint).frame(width: proxy.size.width * fraction)
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

// MARK: - 经典顶栏

/// 经典顶栏页签末尾的「正在播放」。没在放时什么都不画。
///
/// 播放停了而焦点正停在它上面时:先禁用、变透明,过一会儿再不带动画地拿掉。停着焦点的视图带着移除过渡退场,
/// 电视主线程忙时会撞上焦点更新而断言闪退(见 10-17)。
struct TVMiniPlayerSlot: View {
    let isFocused: Bool
    var focus: FocusState<TVTabBarFocusTarget?>.Binding
    /// 往下:回到当前页的内容。
    var onContentDown: () -> Void
    var action: () -> Void
    @Environment(TVStore.self) private var store
    @State private var isShown = false
    @State private var isRetiring = false

    var body: some View {
        ZStack {
            // 没在放时也留一个零尺寸的视图,下面的 onChange 才有地方挂。
            Color.clear.frame(width: 0, height: 0)
            if isShown {
                TVNowPlayingTabItem(isFocused: isFocused, action: action)
                    .focused(focus, equals: .miniPlayer)
                    .onMoveCommand { direction in
                        if direction == .down { onContentDown() }
                    }
                    .disabled(isRetiring)
                    .opacity(isRetiring ? 0 : 1)
            }
        }
        .onChange(of: store.hasNowPlaying, initial: true) { _, playing in
            update(playing)
        }
    }

    private func update(_ playing: Bool) {
        if playing {
            isRetiring = false
            isShown = true
            return
        }
        guard isShown, !isRetiring else { return }
        isRetiring = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard isRetiring, !store.hasNowPlaying else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isShown = false
                isRetiring = false
            }
        }
    }
}

/// 和页签同一种字、同样的内边距,前面一小段律动条(在放时跳、暂停时停)。焦点高亮是顶栏那块滑动的白底,不在这里画。
private struct TVNowPlayingTabItem: View {
    let isFocused: Bool
    var action: () -> Void
    @Environment(TVStore.self) private var store

    var body: some View {
        let title = store.nowPlayingItemText.title
        Button(action: action) {
            HStack(spacing: 12) {
                TVNowPlayingBars(
                    isPlaying: store.isPlaying,
                    color: isFocused ? TVColor.bg : TVColor.brand,
                    barWidth: 4,
                    height: 18
                )
                Text(verbatim: store.liveRadioTrack ?? PMString("ext.tv.nav.nowPlaying"))
                    .tvFont(.rowTitle, weight: .semibold)
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .frame(maxWidth: store.liveRadioTrack == nil ? nil : 260)
                    .foregroundStyle(isFocused ? TVColor.bg : TVColor.textMuted)
            }
            .padding(.horizontal, 24).padding(.vertical, 10)
        }
        .buttonStyle(TVBareButtonStyle())
        .focusEffectDisabled()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: PMString("ext.tv.miniPlayer.accessibility", title)))
        .accessibilityValue(Text(verbatim: store.miniPlayerSubtitle))
        .accessibilityHint(Text(verbatim: PMString("ext.tv.miniPlayer.hint")))
        .accessibilityIdentifier("tv.miniPlayer")
    }
}

// MARK: - 系统侧栏

/// 系统侧栏底部的「正在播放」卡片(tvOS 27 起的 `tabViewSidebarFooter`)。按下打开播放页;没在放时不显示。
struct TVSidebarNowPlayingCard: View {
    var action: () -> Void
    @Environment(TVStore.self) private var store

    var body: some View {
        if store.hasNowPlaying {
            let title = store.nowPlayingItemText.title
            let subtitle = store.miniPlayerSubtitle
            TVFocusButton(radius: 18, scale: 1.04, lift: 0, action: action) { focused in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Text(PMString("ext.tv.nav.nowPlaying"))
                            .tvFont(.meta, weight: .semibold)
                            .foregroundStyle(focused ? TVColor.onFocusFill.opacity(0.75) : TVColor.textFaint)
                        Spacer(minLength: 0)
                        TVNowPlayingBars(
                            isPlaying: store.isPlaying,
                            color: focused ? TVColor.onFocusFill : TVColor.brand,
                            barWidth: 4,
                            height: 16
                        )
                    }
                    HStack(alignment: .top, spacing: 14) {
                        TVNowPlayingArtwork(size: 88, radius: 10)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: title)
                                .tvFont(.caption, weight: .semibold)
                                .lineLimit(2)
                            Text(subtitle)
                                .tvFont(.meta)
                                .lineLimit(1)
                                .foregroundStyle(focused ? TVColor.onFocusFill.opacity(0.75) : TVColor.textMuted)
                        }
                        Spacer(minLength: 0)
                    }
                    if !store.isLiveRadio {
                        TVMiniPlayerProgress(
                            tint: focused ? TVColor.onFocusFill : TVColor.brand,
                            track: (focused ? TVColor.onFocusFill : TVColor.text).opacity(0.18)
                        )
                    }
                }
                .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    focused ? AnyShapeStyle(TVColor.focusFill) : AnyShapeStyle(TVColor.surface),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: PMString("ext.tv.miniPlayer.accessibility", title)))
            .accessibilityValue(Text(verbatim: subtitle))
            .accessibilityHint(Text(verbatim: PMString("ext.tv.miniPlayer.hint")))
            .accessibilityIdentifier(TVSidebarShellIdentifier.make("nowPlayingCard"))
        }
    }
}

/// 系统侧栏收起时,每一页右上角的「正在播放」:和左上角系统那枚标签对称,样子同经典顶栏页签末尾那一项
/// (律动条 + 字)。挂在页面内容里,对焦点和返回键来说就是页面的一部分(返回照旧展开侧栏);侧栏拿到焦点
/// (展开)时藏起来,那时底部有卡片。没在放时不画;停播时的退场同 `TVMiniPlayerSlot`。
struct TVSidebarNowPlayingPillOverlay: ViewModifier {
    var action: () -> Void
    /// 胶囊正下方没有可选的东西时(首页:主视觉右边是封面),按上原本只会进侧栏。打开后胶囊左边多一条看不见的
    /// 焦点区,从页面中间、右边按上就到胶囊;最左边那一截留给系统侧栏的标签。只给首页开:别的页面顶上有一排键,
    /// 从下面按上该先到那排键。
    var reachesFromBelow = false

    /// 留给左上角系统侧栏标签的那一截(标签约 230 点宽)。
    private static let sidebarLabelColumn: CGFloat = 400

    func body(content: Content) -> some View {
        content.overlay {
            Color.clear
                .overlay(alignment: .topTrailing) {
                    if reachesFromBelow {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            pill
                        }
                        // 先划焦点区再让出左边那一截:让出的那截不算在焦点区里,最左边按上照旧进侧栏。
                        .focusSection()
                        .padding(.leading, Self.sidebarLabelColumn)
                    } else {
                        pill
                    }
                }
                .ignoresSafeArea()
        }
    }

    private var pill: some View {
        TVSidebarNowPlayingPill(action: action)
            .padding(.top, 44)
            .padding(.trailing, 56)
    }
}

private struct TVSidebarNowPlayingPill: View {
    var action: () -> Void
    @Environment(TVStore.self) private var store
    @FocusState private var focused: Bool
    @State private var isShown = false
    @State private var isRetiring = false

    var body: some View {
        let hidden = isRetiring || TVSidebarFocusState.shared.isSidebarFocused
        ZStack {
            // 没在放时也留一个零尺寸的视图,下面的 onChange 才有地方挂。
            Color.clear.frame(width: 0, height: 0)
            if isShown {
                Button(action: action) {
                    HStack(spacing: 12) {
                        TVNowPlayingBars(
                            isPlaying: store.isPlaying,
                            color: focused ? TVColor.onFocusFill : TVColor.brand,
                            barWidth: 4,
                            height: 18
                        )
                        Text(verbatim: store.liveRadioTrack ?? PMString("ext.tv.nav.nowPlaying"))
                            .tvFont(.rowTitle, weight: .semibold)
                            .lineLimit(1)
                            .frame(maxWidth: store.liveRadioTrack == nil ? nil : 340)
                    }
                    .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                    .padding(.horizontal, 26).padding(.vertical, 12)
                    .background(focused ? AnyShapeStyle(TVColor.focusFill) : AnyShapeStyle(TVColor.surfaceStrong), in: Capsule())
                    .tvFocusRing(focused, capsule: true, scale: 1.06, lift: 0)
                }
                .buttonStyle(TVBareButtonStyle())
                .focusEffectDisabled()
                .focused($focused)
                .disabled(hidden)
                .opacity(hidden ? 0 : 1)
                .animation(.easeInOut(duration: 0.2), value: hidden)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: PMString("ext.tv.miniPlayer.accessibility", store.nowPlayingItemText.title)))
                .accessibilityValue(Text(verbatim: store.miniPlayerSubtitle))
                .accessibilityHint(Text(verbatim: PMString("ext.tv.miniPlayer.hint")))
                .accessibilityIdentifier("tv.sidebarNowPlayingPill")
            }
        }
        .onChange(of: store.hasNowPlaying, initial: true) { _, playing in
            update(playing)
        }
    }

    private func update(_ playing: Bool) {
        if playing {
            isRetiring = false
            isShown = true
            return
        }
        guard isShown, !isRetiring else { return }
        isRetiring = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard isRetiring, !store.hasNowPlaying else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isShown = false
                isRetiring = false
            }
        }
    }
}

/// tvOS 27 起把「正在播放」卡片放进侧栏底部;tvOS 26 由侧栏里的一行代替(见 `TVSidebarShell`)。
struct TVSidebarNowPlayingFooter: ViewModifier {
    var action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(tvOS 27.0, *) {
            content.tabViewSidebarFooter {
                TVSidebarNowPlayingCard(action: action)
            }
        } else {
            content
        }
    }
}
#endif
