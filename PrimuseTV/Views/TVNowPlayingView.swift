#if os(tvOS)
import AVKit
import Combine
import SwiftUI
import PrimuseKit
import UIKit

private var tvDebugImmersiveLaunch: (show: Bool, picker: Bool) {
    #if DEBUG
    let screen = TVDebugLaunch.screen
    return (screen == "immersivePlayer" || screen == "immersivePicker", screen == "immersivePicker")
    #else
    return (false, false)
    #endif
}

/// 截图用:TV_SCREEN=playerShelf 打开播放页时直接升起货架,TV_SHELF_TAB 指定停在哪一栏。
private var tvDebugShelfLaunch: (show: Bool, tab: TVPlayerShelfTab) {
    #if DEBUG
    let tab = ProcessInfo.processInfo.environment["TV_SHELF_TAB"].flatMap(TVPlayerShelfTab.init(rawValue:))
    return (TVDebugLaunch.screen == "playerShelf", tab ?? .thisAlbum)
    #else
    return (false, .thisAlbum)
    #endif
}

/// tvOS 正在播放 — 左列封面+元数据+进度+传输键,右列巨幅逐字歌词(对应 TVNowPlayingArtboard)。
/// 按封面或往下走到底升起快切货架(`TVPlayerShelf`),在播放页里直接换专辑 / 艺术家 / 流派;
/// 长按封面是喜欢、前往、随机、睡眠定时与更多。Menu 键先收起货架,再离开播放页。
struct TVNowPlayingView: View {
    @Environment(TVStore.self) private var store
    @AppStorage(PlayerAppearancePreferences.simulatesWordLyricsKey)
    private var simulatesWordLyrics = PlayerAppearancePreferences.simulatesWordLyricsByDefault
    @State private var simulatedWordWindows: [String: KaraokeLineWindow] = [:]
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.dismiss) private var dismiss
    @Environment(\.resetFocus) private var resetFocus
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 离开播放页时这一页还要原地淡出一会儿(`TVTabContent`),这期间被禁用,不再自己进沉浸展示。
    @Environment(\.isEnabled) private var isEnabled
    /// 歌词字体(#332),和 iPhone、Mac 同一份设置。
    @Environment(\.lyricsTypeface) private var lyricsTypeface
    private var lyricsColors = PlayerLyricsColors()
    /// 进度条两端时间标签的宽度。原本写死 56pt,放得下「0:18」放不下「-3:58」,
    /// 于是「-3:5」和「8」被折成了两行;跟着系统文字大小放大只会更挤。
    /// 按 meta 字号同步缩放,并留足最长形如 -63:20 的六个等宽字符。
    @ScaledMetric(wrappedValue: 96, relativeTo: .caption) private var timeLabelWidth: CGFloat

    var isTabContent = false
    var focusRequest: TVContentFocusRequest?
    var interactionRequest = 0
    var onContentAppeared: (TVNowPlayingFocusMode) -> Void = { _ in }
    var onContentModeChanged: (TVNowPlayingFocusMode) -> Void = { _ in }
    var onProgressFocused: () -> Void = {}
    var onReturnToTabs: () -> Void = {}
    var onModalActivityChanged: (Bool) -> Void = { _ in }

    @State private var artworkDirectionalCommands = TVImmersiveDirectionalCommandState()
    @State private var showOptions = false
    @State private var showsAudioDetails = false
    @AppStorage(PlayerAppearancePreferences.showsReplayGainBadgeKey)
    private var showsReplayGainBadge = PlayerAppearancePreferences.showsReplayGainBadgeByDefault
    /// 播放控制里的「歌词翻译」键打开的面板。
    @State private var showTranslation = false
    @State private var commentServerStore = CommentAPIServerStore.shared
    @State private var showComments = false
    @AppStorage(TVLyricsFontLevel.storageKey)
    private var lyricsFontLevelRawValue = TVLyricsFontLevel.standard.rawValue
    @Environment(\.accessibilityReduceTransparency) private var reduceLyricsTransparency
    @AppStorage(PlayerAppearancePreferences.blursInactiveLyricsKey)
    private var blursInactiveLyrics = PlayerAppearancePreferences.blursInactiveLyricsByDefault
    /// 逐字波浪:和 iPhone、Mac 同一个键,经 iCloud 键值同步(启动时在 App 里登记)。
    @AppStorage(LyricSyllableWavePolicy.preferenceKey) private var lyricsSyllableWave = LyricSyllableWavePolicy.enabledByDefault
    /// 和 iPhone、Mac 同一个键(设置 › 歌词 › 间奏提示点)。
    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeKey)
    private var showsLyricsInterlude = PlayerAppearancePreferences.showsLyricsInterludeByDefault
    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeAlwaysKey)
    private var showsLyricsInterludeAlways = PlayerAppearancePreferences.showsLyricsInterludeAlwaysByDefault
    /// 和 iPhone、Mac 同一个键,经 iCloud 键值同步(启动时在 App 里登记)。
    @AppStorage(PlayerAppearancePreferences.showsAlbumInSubtitleKey)
    private var showsAlbumInSubtitle = PlayerAppearancePreferences.showsAlbumInSubtitleByDefault
    /// 展开着的那一行提示点(正在走的前奏或间奏)。跟着歌词位置变,变的时候和滚动同一次动画,
    /// 下面几句被推开、拉回也走同一条曲线。
    @State private var expandedLyricsMarker: TVLyricsAnchor?
    /// 按歌手名打开的艺人页(多位艺人时先选一位)。
    @State private var artistLink: TVArtistLinkPresentation?
    @State private var showShelf = tvDebugShelfLaunch.show
    /// 货架正在收起:先不接焦点,等焦点回到播放页再滑下去(见 `closeShelf`)。
    @State private var shelfReleasesFocus = false
    @State private var shelfTab = tvDebugShelfLaunch.tab
    /// 「更多」里点了前往专辑 / 艺术家:等选项层收起后再升起货架。
    @State private var pendingShelfTab: TVPlayerShelfTab?
    @State private var showSpokenWordRate = false
    @State private var showSpokenWordSleep = false
    @State private var spokenWordBookmarkFeedback = 0
    @State private var showImmersive = tvDebugImmersiveLaunch.show
    @State private var immersiveStartsWithEffectPicker = tvDebugImmersiveLaunch.picker
    /// 全屏效果盖上那一刻的进度与歌词行。不参与观察。
    @State private var coveredPlayback = TVCoveredPlaybackSnapshot()
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var fullscreenPlayerEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue
    /// 最近一次遥控操作的时间戳。播放中静置一段时间自动进入沉浸展示。
    /// 只有底部浏览提示订阅时间变化，播放页其余部分按需读取。
    @State private var interactionClock = TVInteractionClock()
    /// 输出路由变了(换 HDMI 口、接功放)就加一,让元信息行重读输出采样率 ——
    /// AVAudioSession 的采样率不可观察。
    @State private var outputRouteRevision = 0
    @Namespace private var playerFocus
    @FocusState private var focusedTransport: TVNowPlayingFocusTarget?
    @FocusState private var scrubberFocused: Bool
    /// 传输键这一行里喜欢、随机、循环、浏览、更多这些键(`TVPlayerRowControl.rawValue`)。
    @FocusState private var focusedRowControl: String?
    /// MV 全屏时下面的控件排藏起来了(遥控几秒不动、或按了返回)。
    @State private var musicVideoChromeHidden = false
    /// 控件排正在收起:先把焦点交给唤醒层,再淡出(见 `yieldMusicVideoChromeFocus`)。
    @State private var musicVideoChromeYieldsFocus = false
    @State private var musicVideoChromeTask: Task<Void, Never>?
    @FocusState private var musicVideoWakeFocused: Bool
    /// 升起货架前焦点在哪颗键上。不参与观察:每挪一次焦点都要记。
    @State private var shelfFocusMemory = TVPlayerShelfFocusMemory()

    /// 播放中静置多久自动进入沉浸展示(设计稿「展示屏」的待机语义)。
    private let immersiveIdleThreshold: TimeInterval = 20

    private var activePresentationCount: Int {
        [showOptions, showsAudioDetails, showTranslation, showComments, showImmersive, showSpokenWordRate, showSpokenWordSleep, artistLink != nil]
            .filter { $0 }.count
    }

    private var fullscreenPlayerEffect: FullscreenPlayerEffect {
        FullscreenPlayerEffect(rawValue: fullscreenPlayerEffectRawValue) ?? .defaultValue
    }

    private func presentImmersivePlayer(isUserInitiated: Bool) {
        // 原生模式已经显示在当前页面:空闲自动进入时什么也不做。
        // 主动按「全屏效果」键时打开效果选择器,否则选过一次原生之后这个键就再也没反应。
        guard isUserInitiated || fullscreenPlayerEffect != .native else { return }
        immersiveStartsWithEffectPicker = ImmersiveEffectEntryPolicy
            .tvLaunchPresentsEffectPicker(
                isUserInitiated: isUserInitiated,
                savedEffectIsNative: fullscreenPlayerEffect == .native
            )
        coveredPlayback.capture(
            currentTime: store.currentTime,
            lyricTime: store.interpolatedTime()
        )
        pdiag(
            // 字段别叫 user=:日志脱敏把 user/account 一类的值当账号名打码。
            "tv immersive present manual=\(isUserInitiated) effect=\(fullscreenPlayerEffectRawValue) "
                + "picker=\(immersiveStartsWithEffectPicker) idle=\(Int(interactionClock.secondsSinceLastInteraction))s "
                + "focus=\(diagnosticFocusDescription)"
        )
        showImmersive = true
    }

    /// 诊断日志里写焦点停在哪颗键上(看板 PRIM-40:焦点停在「全屏效果」键上时偶发进去又退回来)。
    private var diagnosticFocusDescription: String {
        if let focusedRowControl { return focusedRowControl }
        if let focusedTransport { return String(describing: focusedTransport) }
        return scrubberFocused ? "scrubber" : "-"
    }

    /// 全屏效果是盖在这一页上的 fullScreenCover,这一页还挂着:不停下的话进度条、歌词行、
    /// 评分键整页每 0.25 秒重算一遍,和前面的效果抢主线程。盖着时停在盖上那一刻;
    /// 收起时 `showImmersive` 先回到 false,整页按当下进度重画。
    private var isCoveredByImmersive: Bool {
        showImmersive && coveredPlayback.isCaptured
    }

    private func lyricLayoutDirection(
        for writingDirection: LyricWritingDirection
    ) -> LayoutDirection {
        switch writingDirection {
        case .natural: inheritedLayoutDirection
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        }
    }

    private func refreshSimulatedWordWindows() {
        simulatedWordWindows = TVSimulatedWordLyrics.windows(
            in: store.lyrics,
            enabled: simulatesWordLyrics,
            isSpokenWord: store.currentItemIsSpokenWord
        )
        TVSimulatedWordLyrics.alignIfNeeded(
            for: store,
            lines: store.lyrics,
            enabled: simulatesWordLyrics && !simulatedWordWindows.isEmpty
        )
    }

    private var showsSimulatedWordTiming: Bool {
        simulatesWordLyrics && !store.currentItemIsSpokenWord && !simulatedWordWindows.isEmpty
    }

    var body: some View {
        ZStack {
            if store.hasNowPlaying { player } else { emptyState }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerActivityBar(songID: store.currentSongID)
        }
        .onExitCommand {
            if showShelf {
                if !shelfReleasesFocus { closeShelf(startedPlayback: false) }
            } else if store.isMusicVideoPlaybackActive, !musicVideoChromeHidden, !musicVideoChromeYieldsFocus,
                      activePresentationCount == 0 {
                // MV 全屏时控件排还在:先收起控件排只留画面,再按一次才离开播放页。
                yieldMusicVideoChromeFocus()
            } else if isTabContent {
                onReturnToTabs()
            } else {
                dismiss()
            }
        }
        .onChange(of: store.lyricsRevision, initial: true) { _, _ in refreshSimulatedWordWindows() }
        .onChange(of: simulatesWordLyrics) { _, _ in refreshSimulatedWordWindows() }
        .onChange(of: store.currentItemIsSpokenWord) { _, _ in refreshSimulatedWordWindows() }
        .onChange(of: WordLyricsAlignmentService.shared.alignmentRevision) { _, _ in refreshSimulatedWordWindows() }
        .onChange(of: WordLyricsAlignmentService.shared.modelRevision) { _, _ in refreshSimulatedWordWindows() }
        .onAppear {
            // 播放页整页重建时全屏效果跟着被收掉,不经过 onChange(showImmersive)。
            pdiag("tv nowPlaying appear showImmersive=\(showImmersive)")
            FullscreenPlayerEffectSync.shared.install()
            onContentAppeared(focusMode)
        }
        // 路由通知在系统的后台线程上发,先切回主线程再动状态。
        .onReceive(
            NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: DispatchQueue.main)
        ) { _ in
            outputRouteRevision &+= 1
        }
        .task(id: focusRequest?.id) {
            guard let request = focusRequest else { return }
            await Task.yield()
            guard !Task.isCancelled, focusRequest == request else { return }
            applyFocusRequest(request)
        }
        .onChange(of: focusMode) { _, mode in
            onContentModeChanged(mode)
        }
        .tvFullScreenCover(isPresented: $showOptions, onDismiss: {
            guard let tab = pendingShelfTab else { return }
            pendingShelfTab = nil
            openShelf(tab)
        }) {
            TVOptionsView(onGoTo: { pendingShelfTab = $0 }).environment(store)
        }
        .tvFullScreenCover(item: $artistLink) { link in
            TVArtistLinkView(artists: link.artists).environment(store)
        }
        .tvFullScreenCover(isPresented: $showTranslation) {
            TVLyricsTranslationPanel().environment(store).environment(intelligence)
        }
        .tvFullScreenCover(isPresented: $showComments) {
            TVSongCommentsView().environment(store)
        }
        .tvFullScreenCover(isPresented: $showsAudioDetails, onDismiss: registerInteraction) {
            VStack(alignment: .leading, spacing: 28) {
                Text(store.nowPlaying.title).font(.title2).lineLimit(2)
                Text(metadataLine(store.nowPlaying)).foregroundStyle(.secondary)
                ReplayGainDetailsSection(
                    info: store.replayGainPlaybackInfo,
                    song: store.currentSongID.flatMap { store.library.song(id: $0) }
                )
                Button("close") { showsAudioDetails = false }
                    .padding(.top, 20)
            }
            .frame(width: 650)
            .padding(60)
        }
        #if DEBUG
        .task {
            // 截图用:TV_SCREEN=nowPlayingArtist 模拟在播放页按下歌手名。
            guard TVDebugLaunch.screen == "nowPlayingArtist" else { return }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let artists = linkedArtists(songID: store.nowPlaying.songID)
            if !artists.isEmpty { artistLink = TVArtistLinkPresentation(artists: artists) }
        }
        #endif
        .tvFullScreenCover(isPresented: $showSpokenWordRate) { TVSpokenWordRatePicker().environment(store) }
        .tvFullScreenCover(isPresented: $showSpokenWordSleep) { TVSpokenWordSleepPicker().environment(store) }
        // 全屏展示有自己的进出动画,不加 `tvFullScreenCover` 的落位。
        .fullScreenCover(isPresented: $showImmersive) {
            TVImmersivePlayerView(
                presentsModePickerOnAppear: immersiveStartsWithEffectPicker
            )
            .environment(store)
        }
        .onChange(of: focusedTransport) { _, target in
            // 遥控切换焦点即视为有操作,推迟自动进入沉浸展示。
            registerInteraction()
            if let target { shelfFocusMemory.lastFocused = .transport(target) }
        }
        .onChange(of: scrubberFocused) { _, focused in
            if focused { onProgressFocused() }
        }
        .onChange(of: playerHoldsFocus) { _, holds in
            if holds { finishClosingShelf() }
        }
        .onChange(of: interactionRequest) { _, _ in
            registerInteraction()
        }
        .onChange(of: activePresentationCount) { _, count in
            onModalActivityChanged(count > 0)
        }
        .onChange(of: showImmersive) { _, presented in
            pdiag("tv immersive showImmersive=\(presented)")
            if !presented {
                immersiveStartsWithEffectPicker = false
                coveredPlayback.reset()
                interactionClock.touch()
            }
        }
        .onDisappear {
            pdiag("tv nowPlaying disappear showImmersive=\(showImmersive)")
            if activePresentationCount > 0 {
                onModalActivityChanged(false)
            }
        }
        // 换页淡出期间这一页被禁用:换一个 id 停掉空闲检测(任务里读到的环境值停在开始那一刻,
        // 只能靠重启任务换成新值)。
        .task(id: store.hasNowPlaying && store.isPlaying && !showImmersive && isEnabled) {
            guard isEnabled, store.hasNowPlaying, store.isPlaying, !showImmersive else { return }
            // 仅普通歌曲播放态跑空闲检测:直播 / MV 有自己的画面,不进入沉浸展示。
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                // 听书不进沉浸展示:那是给音乐的画面,书的播放页本身就是要看的。
                guard !Task.isCancelled, store.hasNowPlaying, store.isPlaying,
                      !store.isLiveRadio, !store.isMusicVideoPlaybackActive,
                      !store.currentItemIsSpokenWord,
                      fullscreenPlayerEffect != .native,
                      !showImmersive, !showShelf, !showOptions, !showTranslation, !showComments, !showsAudioDetails,
                      !scrubberFocused else { continue }
                if interactionClock.secondsSinceLastInteraction >= immersiveIdleThreshold {
                    presentImmersivePlayer(isUserInitiated: false)
                }
            }
        }
    }

    private var emptyState: some View {
        ZStack {
            TVAmbientBackdrop(strength: 0.55)
            VStack(spacing: 18) {
                Image(systemName: "play.circle").font(.system(size: 96))
                    .foregroundStyle(TVColor.textFaint)
                Text(PMString("ext.tv.nowPlaying.notPlaying")).tvFont(size: 40, weight: .bold, relativeTo: .title2).foregroundStyle(TVColor.text)
                Text(PMString("ext.tv.nowPlaying.pickASong")).tvFont(.caption).foregroundStyle(TVColor.textMuted)
            }
            .padding(.top, isTabContent ? TVSpace.pageTop / 2 : 0)
        }
    }

    private var player: some View {
        let colors = store.nowPlayingPresentationColors
        return ZStack {
            // 封面色场;设置里选了模糊封面 / 专辑封底 / 我的图片时图铺在上面。
            TVPlayerBackdrop(
                tint: colors.primary,
                tint2: colors.secondary,
                isCovered: showImmersive || store.isMusicVideoPlaybackActive
            )
            playerContent
                // 货架升起时后面的控件不参与焦点,上键不会把焦点带回传输键。
                .disabled(showShelf && !shelfReleasesFocus)
            if showShelf, supportsShelf {
                TVPlayerShelf(initialTab: shelfTab, onClose: closeShelf, onInteraction: registerInteraction)
                    .equatable()
                    .disabled(shelfReleasesFocus)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(2)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.35, extraBounce: 0), value: showShelf)
    }

    /// 货架只给音乐:电台换台在电台页,听书的目录已经在右栏。
    private var supportsShelf: Bool {
        !store.isLiveRadio && !store.currentItemIsSpokenWord
    }

    private func openShelf(_ tab: TVPlayerShelfTab) {
        guard supportsShelf else { return }
        registerInteraction()
        // 往下走到把手升起时焦点已经在把手上,记的是把手之前的那颗键。
        shelfFocusMemory.returnAnchor = shelfFocusMemory.lastFocused
        shelfTab = tab
        shelfReleasesFocus = false
        showShelf = true
    }

    private func closeShelf(startedPlayback: Bool) {
        registerInteraction()
        releaseShelfFocus()
        // 换了歌回到封面:刚换的歌就在眼前,再按一下又能打开货架接着挑。
        // Menu 收起(没换歌)回到升起货架前的那颗键。MV 画面上 `.songPrimary` 是播放键。
        let anchor: TVPlayerShelfFocusAnchor = startedPlayback
            ? .transport(.songPrimary)
            : shelfFocusMemory.returnAnchor ?? .transport(.songPrimary)
        shelfFocusMemory.returnAnchor = nil
        Task { @MainActor in
            await Task.yield()
            scrubberFocused = false
            switch anchor {
            case let .transport(target): focusedTransport = target
            case let .control(control): focusedRowControl = control.rawValue
            }
            guard anchor != .transport(.songPrimary) else { return }
            // 那颗键这会儿不在了(这首没有 MV、已经没有下一首)焦点就落空,退回封面。
            try? await Task.sleep(for: .milliseconds(150))
            let reopened = showShelf && !shelfReleasesFocus
            guard !reopened, focusedTransport == nil, focusedRowControl == nil, !scrubberFocused else { return }
            focusedTransport = .songPrimary
        }
    }

    private var playerHoldsFocus: Bool {
        focusedTransport != nil || focusedRowControl != nil || scrubberFocused
    }

    /// 收起货架的第一步:货架不再接焦点、播放页恢复可用,焦点回到播放页后(`playerHoldsFocus`)
    /// 再由 `finishClosingShelf` 让它滑下去。弹簧滑出将近一秒才放完,放完那一下货架才真正
    /// 拿掉;焦点要是还停在货架的卡片上、又正好碰上一次焦点更新(电视主线程忙时常有),
    /// UIKit 会判定「焦点项所在的视图在焦点切换途中被移除」而断言闪退。
    /// 一直等不到焦点回来也不把货架晾在屏幕上:稍后不带动画直接拿掉。
    private func releaseShelfFocus() {
        shelfReleasesFocus = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            finishClosingShelf(animated: false)
        }
    }

    private func finishClosingShelf(animated: Bool = true) {
        guard showShelf, shelfReleasesFocus else { return }
        if animated {
            showShelf = false
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { showShelf = false }
        }
    }

    @ViewBuilder
    private var playerContent: some View {
        ZStack {
            if store.isLiveRadio {
                liveRadioPlayer
            } else if store.isMusicVideoPlaybackActive {
                musicVideoFullScreenPlayer
            } else {
                LinearGradient(colors: playerScrim,
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()

                HStack(alignment: .top, spacing: 80) {
                    if store.currentItemIsSpokenWord {
                        // 有声内容:左边是书与听书的控件,右边是这本书的目录与书签。
                        spokenWordLeftColumn.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .focusSection()
                        if store.currentItemIsPodcast, store.spokenWordChapters.isEmpty,
                           store.currentPodcastEpisodeID != nil || store.libraryPodcastShowNotes != nil || !store.queueUpNextIDs.isEmpty {
                            // 没有章节的播客单集:右栏是节目说明和接下来要放的几集。
                            TVPodcastNowPlayingColumn(onInteraction: registerInteraction)
                                .frame(width: 720)
                                .frame(maxHeight: .infinity)
                        } else {
                            TVSpokenWordContentsColumn(onInteraction: registerInteraction)
                                .frame(width: 720)
                                .frame(maxHeight: .infinity)
                        }
                    } else {
                        leftColumn.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .focusSection()
                        lyricsColumn.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .focusScope(playerFocus)
                .padding(.horizontal, 100)
                .padding(.top, isTabContent ? TVSpace.pageTop : 80)
                .padding(.bottom, isTabContent ? TVSpace.pageBottom : 70)
            }
        }
    }

    private var liveRadioPlayer: some View {
        ZStack {
            LinearGradient(colors: playerScrim, startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            HStack(spacing: 84) {
                if let station = store.currentRadioStation {
                    TVRadioArtworkView(station: station, size: 500, radius: 30, store: store)
                        .shadow(color: .black.opacity(0.55), radius: 42, y: 22)
                } else {
                    TVMusicPlaceholder(
                        tint: store.nowPlayingPresentationColors.primary,
                        tint2: store.nowPlayingPresentationColors.secondary,
                        size: 500,
                        radius: 30
                    )
                }

                VStack(alignment: .leading, spacing: 0) {
                    TVEyebrow(text: PMString("ext.tv.radio.title"))
                    Text(store.nowPlaying.title)
                        .tvFont(size: 72, weight: .bold, relativeTo: .largeTitle)
                        .tracking(-1.2)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(2)
                        .padding(.top, 18)
                    Text(store.nowPlaying.artist)
                        .tvFont(.sectionTitle, weight: .medium)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(2)
                        .padding(.top, 14)

                    HStack(spacing: 12) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 13, height: 13)
                            .shadow(color: .red.opacity(0.7), radius: 8)
                        Text(PMString("ext.tv.radio.live"))
                            .tvFont(.caption, weight: .bold)
                        if store.currentTime > 0 {
                            Text("· \(TVFmt.time(store.currentTime))")
                                .tvFont(.caption, design: .monospaced)
                        }
                    }
                    .foregroundStyle(TVColor.text)
                    .padding(.top, 26)

                    if let issue = store.playbackIssue {
                        Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                            .tvFont(.caption, weight: .medium)
                            .foregroundStyle(TVColor.warn)
                            .lineLimit(3)
                            .padding(.top, 22)
                    }

                    Spacer(minLength: 34)

                    HStack(spacing: 18) {
                        focusedRoundButton(
                            icon: "backward.fill",
                            size: 76,
                            accessibilityLabel: PMString("ext.control.previous"),
                            target: .previous
                        ) {
                            store.previous()
                        }
                        .disabled(!store.trackNavigationAvailability.canGoPrevious)

                        focusedRoundButton(
                            icon: radioConnectionIsActive ? "stop.fill" : "play.fill",
                            size: 76,
                            accessibilityLabel: PMString(
                                radioConnectionIsActive ? "ext.tv.radio.stop" : "ext.tv.radio.play"
                            ),
                            target: .liveRadioPrimary
                        ) {
                            store.togglePlayPause()
                        }

                        focusedRoundButton(
                            icon: "forward.fill",
                            size: 76,
                            accessibilityLabel: PMString("ext.control.next"),
                            target: .next
                        ) {
                            store.next()
                        }
                        .disabled(!store.trackNavigationAvailability.canGoNext)

                        Text(PMString(radioConnectionIsActive ? "ext.tv.radio.stop" : "ext.tv.radio.play"))
                            .tvFont(.eyebrow)
                            .foregroundStyle(TVColor.textMuted)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 500, alignment: .leading)
                .focusSection()
            }
            .focusScope(playerFocus)
            .padding(.horizontal, 110)
            .padding(.top, isTabContent ? TVSpace.pageTop : 110)
            .padding(.bottom, isTabContent ? TVSpace.pageBottom : 110)
        }
    }

    private var radioConnectionIsActive: Bool {
        store.engine.status == .loading || store.engine.status == .playing
    }

    @ViewBuilder
    private func loadingStatus(showsVideoPreparation: Bool = false) -> some View {
        if store.isLoading, store.playbackIssue == nil,
           !showsVideoPreparation || MusicVideoPreparationStatus.shared.songID != store.nowPlaying.songID {
            TVPlaybackLoadingBadge(progress: store.engine.downloadProgress)
                .allowsHitTesting(false)
        }
    }

    private struct TVPlaybackLoadingBadge: View {
        let progress: Double?
        @State private var isVisible = false

        var body: some View {
            HStack(spacing: 10) {
                if let progress {
                    Image(systemName: "arrow.down.circle")
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                } else {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("radio_buffering")
                }
            }
            .tvFont(.meta, weight: .semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.black.opacity(0.76), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(progress == nil ? "radio_buffering" : "offline_downloading"))
            .accessibilityValue(Text(verbatim: progress?.formatted(.percent.precision(.fractionLength(0))) ?? ""))
            .accessibilityIdentifier("tv.playback.loading")
            .accessibilityHidden(!isVisible)
            .opacity(isVisible ? 1 : 0)
            .task {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                isVisible = true
            }
        }
    }

    private var focusMode: TVNowPlayingFocusMode {
        guard store.hasNowPlaying else { return .empty }
        return store.isLiveRadio ? .liveRadio : .song
    }

    private func applyFocusRequest(_ request: TVContentFocusRequest?) {
        guard let request, case let .nowPlaying(target) = request.target else { return }
        // 货架开着时焦点归货架:弹层收起后的焦点恢复不能把它关掉;只有长按播放键
        // 跳进度才收起货架(它挡在进度条前面)。
        if showShelf, !shelfReleasesFocus {
            guard target == .scrubber else { return }
            releaseShelfFocus()
        }
        if target == .scrubber, focusMode == .song, store.duration > 0 {
            registerInteraction()
            focusedTransport = nil
            resetFocus(in: playerFocus)
            scrubberFocused = true
        } else if request.target == TVContentFocusRoutingPolicy.target(
            for: .nowPlaying, nowPlayingMode: focusMode
        ) {
            scrubberFocused = false
            focusedTransport = target
        }
    }

    private func focusedRoundButton(
        icon: String,
        size: CGFloat,
        accessibilityLabel: String,
        primary: Bool = false,
        immersiveDark: Bool = false,
        target: TVNowPlayingFocusTarget,
        action: @escaping () -> Void
    ) -> some View {
        let focused = focusedTransport == target
        return Button {
            interactionClock.touch()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(primary
                                 ? (immersiveDark ? Color(hex: "#1f1c19") : TVColor.onBrand)
                                 : (immersiveDark ? Color.white : TVColor.text))
                .frame(width: size, height: size)
                .background(primary
                            ? AnyShapeStyle(immersiveDark ? Color.white : TVColor.brand)
                            : AnyShapeStyle(immersiveDark ? Color.white.opacity(0.14) : TVColor.surfaceStrong),
                            in: Circle())
                .tvFocusRing(
                    focused,
                    radius: size / 2,
                    accent: immersiveDark ? Color.white : TVColor.focusRing,
                    scale: 1.14,
                    lift: 8
                )
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedTransport, equals: target)
        .focusEffectDisabled()
        .accessibilityLabel(Text(verbatim: accessibilityLabel))
    }

    // MARK: 左列

    private var musicVideoFullScreenPlayer: some View {
        ZStack {
            TVMusicVideoSurface(player: store.engine.displayPlayer)
                .ignoresSafeArea()
                .background(.black)

            LinearGradient(
                colors: [.black.opacity(0.62), .black.opacity(0.08), .black.opacity(0.82)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .opacity(musicVideoChromeHidden ? 0 : 1)

            musicVideoWakeLayer

            if !musicVideoChromeHidden {
                musicVideoChrome
                    .transition(.opacity)
            }
            loadingStatus(showsVideoPreparation: true)
        }
        .environment(\.colorScheme, .dark)
        .onAppear { scheduleMusicVideoChromeHide() }
        .onDisappear { resetMusicVideoChrome() }
        .onChange(of: musicVideoWakeFocused) { _, focused in
            if focused { hideMusicVideoChromeAfterFocusYielded() }
        }
        .onChange(of: store.isPlaying) { _, _ in noteMusicVideoInteraction() }
    }

    /// MV 全屏时控件排藏起来以后承接遥控的透明层:一直挂着,焦点树不在淡出时重建;
    /// 控件排显示时禁用,藏起来时按确认键或方向键都把控件排叫回来。
    private var musicVideoWakeLayer: some View {
        Button { revealMusicVideoChrome() } label: { Color.clear.contentShape(Rectangle()) }
        .buttonStyle(TVBareButtonStyle())
        .focused($musicVideoWakeFocused)
        .focusEffectDisabled()
        .disabled(!musicVideoChromeHidden && !musicVideoChromeYieldsFocus)
        .accessibilityLabel(Text("playback"))
        .accessibilityHidden(!musicVideoChromeHidden)
        .onMoveCommand { _ in revealMusicVideoChrome() }
        .ignoresSafeArea()
    }

    /// MV 全屏的控件排:标题、状态、进度和传输键。
    private var musicVideoChrome: some View {
        let np = store.nowPlaying
        return VStack(alignment: .leading, spacing: 0) {
            TVEyebrow(
                text: PMString("ext.tv.nowPlaying.eyebrow"),
                color: .white.opacity(0.62)
            )
            .padding(.bottom, 18)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(np.title)
                    .tvFont(size: 58, weight: .bold, relativeTo: .largeTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                TVContentRatingBadge(songID: store.currentSongID)
            }
            Text(np.artist)
                .tvFont(.cardTitle, weight: .regular)
                .foregroundStyle(.white.opacity(0.74))
                .padding(.top, 8)
            audioInfoButton(np, color: .white.opacity(0.52))
                .padding(.top, 5)

            Spacer(minLength: 0)

            if let issue = store.playbackIssue {
                Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                    .tvFont(.caption, weight: .medium)
                    .foregroundStyle(TVColor.warn)
                    .lineLimit(3)
                    .padding(.bottom, 18)
            } else if let preparing = MusicVideoPreparationStatus.shared.label(for: np.songID) {
                Label(preparing, systemImage: "film")
                    .tvFont(.caption, weight: .medium)
                    .foregroundStyle(.white.opacity(0.74))
                    .monospacedDigit()
                    .padding(.bottom, 18)
            }

            scrubber(immersiveDark: true)
                .padding(.bottom, 20)
            // 放画面的有声内容(#365)用有声那排:倍速、睡眠、书签和「只听声音」都在。
            if store.currentItemIsSpokenWord {
                spokenWordTransport
            } else {
                transport(immersiveDark: true)
            }
        }
        .disabled(musicVideoChromeYieldsFocus)
        .focusScope(playerFocus)
        .focusSection()
        .padding(.horizontal, 100)
        .padding(.top, isTabContent ? TVSpace.pageTop : 78)
        .padding(.bottom, isTabContent ? TVSpace.pageBottom : 70)
    }

    // MARK: MV 全屏控件排的自动收起

    /// 播放中遥控几秒不动就收起控件排,只留画面;暂停、货架或弹层开着、正在拖进度时不收。
    private func scheduleMusicVideoChromeHide() {
        musicVideoChromeTask?.cancel()
        musicVideoChromeTask = nil
        guard canAutoHideMusicVideoChrome else { return }
        musicVideoChromeTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            guard !Task.isCancelled, canAutoHideMusicVideoChrome else { return }
            yieldMusicVideoChromeFocus()
        }
    }

    private var canAutoHideMusicVideoChrome: Bool {
        store.isMusicVideoPlaybackActive && store.isPlaying && !musicVideoChromeHidden
            && !showShelf && activePresentationCount == 0 && !scrubberFocused
    }

    /// 收起的第一步:控件排不再接焦点,焦点交给唤醒层,到了(`musicVideoWakeFocused`)再淡出。
    /// 理由同 `TVImmersivePlayerView.yieldChromeFocus`:焦点还在要拿掉的控件里时碰上一次焦点更新,
    /// UIKit 会断言闪退。一直等不到焦点也不把控件排留着,稍后不带动画直接拿掉。
    private func yieldMusicVideoChromeFocus() {
        guard !musicVideoChromeHidden, !musicVideoChromeYieldsFocus else { return }
        musicVideoChromeTask?.cancel()
        musicVideoChromeTask = nil
        musicVideoChromeYieldsFocus = true
        Task { @MainActor in
            await Task.yield()
            guard musicVideoChromeYieldsFocus else { return }
            musicVideoWakeFocused = true
            try? await Task.sleep(for: .milliseconds(750))
            hideMusicVideoChromeAfterFocusYielded(animated: false)
        }
    }

    private func hideMusicVideoChromeAfterFocusYielded(animated: Bool = true) {
        guard !musicVideoChromeHidden, musicVideoChromeYieldsFocus else { return }
        let animates = animated && !reduceMotion
        var transaction = Transaction(animation: animates ? .easeInOut(duration: 0.4) : nil)
        transaction.disablesAnimations = !animates
        withTransaction(transaction) {
            musicVideoChromeHidden = true
        }
    }

    /// 叫回控件排,焦点落在播放 / 暂停上,重新计时。
    private func revealMusicVideoChrome() {
        musicVideoChromeYieldsFocus = false
        if musicVideoChromeHidden {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                musicVideoChromeHidden = false
            }
            Task { @MainActor in
                await Task.yield()
                guard store.isMusicVideoPlaybackActive, !musicVideoChromeHidden else { return }
                resetFocus(in: playerFocus)
                focusedTransport = .songPrimary
            }
        }
        scheduleMusicVideoChromeHide()
    }

    /// 遥控有操作(移动焦点、按播放键、暂停或继续):藏着就叫回来,显示着就重新计时。
    private func noteMusicVideoInteraction() {
        guard store.isMusicVideoPlaybackActive else { return }
        if musicVideoChromeHidden {
            revealMusicVideoChrome()
        } else if !musicVideoChromeYieldsFocus {
            scheduleMusicVideoChromeHide()
        }
    }

    private func resetMusicVideoChrome() {
        musicVideoChromeTask?.cancel()
        musicVideoChromeTask = nil
        musicVideoChromeYieldsFocus = false
        musicVideoChromeHidden = false
    }

    private var leftColumn: some View {
        let np = store.nowPlaying
        return VStack(alignment: .leading, spacing: 0) {
            TVEyebrow(text: PMString("ext.tv.nowPlaying.eyebrow")).padding(.bottom, 16)
            // 按封面 = 浏览这张专辑(货架);暂停交给遥控器的播放键,确认键不再重复它。
            // 封面和长按菜单是单独的视图:这里每拍都随进度、歌词重算,菜单若跟着
            // 重建,打开期间整块会一直闪。
            TVNowPlayingArtworkButton(
                np: np,
                isPlaying: store.isPlaying,
                isAnimationVisible: activePresentationCount == 0,
                isFocused: focusedTransport == .songPrimary,
                onOpenShelf: openShelf,
                onShowMore: { showOptions = true }
            )
            .equatable()
            .focused($focusedTransport, equals: .songPrimary)
            .focusEffectDisabled()
            .onMoveCommand(perform: handleArtworkMove)
            .accessibilityLabel(Text(PMString("ext.tv.player.browse")))
            .accessibilityHint(Text(PMString("ext.tv.nowPlaying.artworkHint")))
            .accessibilityIdentifier("tv.nowPlaying.artworkControls")
            .overlay(alignment: .topLeading) {
                loadingStatus(showsVideoPreparation: true).padding(14)
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(np.title).tvFont(.pageTitle).tracking(-0.8)
                    .foregroundStyle(TVColor.text).lineLimit(2)
                TVContentRatingBadge(songID: store.currentSongID)
            }
            .padding(.top, 26)
            artistLine(np).padding(.top, 8)
            if store.isMedleyActive {
                TVPillButton(title: store.medleyBadgeTitle,
                             systemImage: "shuffle") {
                    registerInteraction()
                    store.continueCurrentMedleySongInFull()
                }
                    .accessibilityLabel(Text("medley_continue_full"))
                    .accessibilityIdentifier("tv.medley.continueFull")
                    .padding(.top, 12)
            }
            audioInfoButton(np, color: TVColor.textFaint).padding(.top, 4)

            TVLibraryReviewControl(subject: .song(np.songID), onInteraction: registerInteraction)
                .padding(.top, 16)

            if let issue = store.playbackIssue {
                Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                    .tvFont(.meta, weight: .medium).foregroundStyle(TVColor.warn)
                    .lineLimit(3).frame(maxWidth: 580, alignment: .leading).padding(.top, 14)
            } else if let preparing = MusicVideoPreparationStatus.shared.label(for: np.songID) {
                Label(preparing, systemImage: "film")
                    .tvFont(.meta, weight: .medium).foregroundStyle(TVColor.textMuted)
                    .monospacedDigit().padding(.top, 14)
            }

            Spacer(minLength: 24)
            scrubber(immersiveDark: false).padding(.bottom, 18)
            transport(immersiveDark: false)
            shelfHandle.padding(.top, 14)
        }
    }

    /// 歌手名:曲库里找得到这位(几位)艺人时可以按,进艺人页看全部作品;找不到就是普通文字。
    @ViewBuilder
    private func artistLine(_ np: TVNowPlaying) -> some View {
        let artists = linkedArtists(songID: np.songID)
        if artists.isEmpty {
            Text(np.artist).tvFont(.rowTitle, weight: .regular).foregroundStyle(TVColor.textMuted)
        } else {
            TVFocusButton(radius: 12, scale: 1.0, lift: 0, ring: false, action: {
                artistLink = TVArtistLinkPresentation(artists: artists)
            }) { focused in
                HStack(spacing: 8) {
                    Text(np.artist).tvFont(.rowTitle, weight: .regular).lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 18, weight: .semibold))
                        .opacity(focused ? 1 : 0)
                }
                .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(focused ? TVColor.surfaceStrong : .clear, in: Capsule())
            }
            // 字与上面的歌名对齐,高亮底色往外长。
            .padding(.leading, -12)
            .accessibilityLabel(Text(verbatim: np.artist))
            .accessibilityIdentifier("tv.nowPlaying.artist")
        }
    }

    /// 只按 id 查,不整库扫:播放页随进度每拍都会重算这一列。
    private func linkedArtists(songID: String) -> [TVArtist] {
        guard !songID.isEmpty, let song = store.library.song(id: songID) else { return [] }
        let library = store.library
        func resolve(_ name: String) -> Artist? {
            library.visibleArtist(id: MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey(name)))
        }
        let names = ArtistLinkResolutionPolicy.linkCandidates(for: library.artistNames(for: song)) {
            resolve($0) != nil
        }
        return names.compactMap(resolve).map(TVArtistMapper().map)
    }

    /// 传输键下面的把手:焦点往下走到它就升起货架,和系统视频播放器下滑出面板一个手势。
    private var shelfHandle: some View {
        TVFocusButton(radius: 14, scale: 1.02, lift: 0, ring: false, action: {
            openShelf(defaultShelfTab)
        }, onFocusChanged: { focused in
            if focused { openShelf(defaultShelfTab) }
        }) { focused in
            HStack(spacing: 12) {
                Image(systemName: "chevron.compact.down")
                    .font(.system(size: 26, weight: .semibold))
                Text(PMString("ext.tv.player.shelf.hint"))
                    .tvFont(.caption, weight: .medium)
            }
            .foregroundStyle(focused ? TVColor.text : TVColor.textFaint)
            .padding(.horizontal, 20).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // 图标与上面的传输键对齐,聚焦的底色往外长。
        .padding(.leading, -20)
        .accessibilityLabel(Text(PMString("ext.tv.player.shelf.hint")))
        .accessibilityIdentifier("tv.nowPlaying.shelfHint")
        .modifier(TVShelfHintVisibility(
            clock: interactionClock, isActive: isEnabled && !showShelf && activePresentationCount == 0
        ))
    }

    /// 从传输键进货架:有队列先看「接下来」,单曲播放时看本专辑。
    private var defaultShelfTab: TVPlayerShelfTab {
        store.queueUpNextIDs.isEmpty ? .thisAlbum : .upNext
    }

    // MARK: 左列 — 有声内容

    /// 书封、书名、正在听的一条、演播者与「第几章」,进度(带书签刻度)、
    /// 本章还剩多久与全书进度,再下面是听书的传输键和语速 / 定时 / 书签。
    private var spokenWordLeftColumn: some View {
        let np = store.nowPlaying
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 44) {
                Button {
                    registerInteraction()
                    store.togglePlayPause()
                } label: {
                    Group {
                        if store.currentPodcastEpisodeID != nil {
                            // 播客单集的封面是方的,不放进书框;按图片地址缓存,和播客页的卡片共用一份。
                            TVPodcastArtwork(url: np.coverRef.flatMap(URL.init(string:)), side: 340, radius: 16)
                        } else if store.currentItemIsPodcast {
                            TVArtworkView(coverKey: np.albumID, artist: np.artist, album: np.album,
                                          songID: np.songID, coverRef: np.coverRef,
                                          tint: np.tint, tint2: np.tint2, glyph: np.glyph,
                                          placeholderKind: .podcast, size: 340, radius: 16)
                        } else if let book = store.currentSpokenWordBook {
                            // 和播客单集封面同一个尺寸:书封也是方的。
                            TVSpokenWordCover(book: book, size: 340, radius: 16)
                        } else {
                            TVArtworkView(coverKey: np.albumID, artist: np.artist, album: np.album,
                                          songID: np.songID, coverRef: np.coverRef,
                                          tint: np.tint, tint2: np.tint2, glyph: np.glyph,
                                          placeholderKind: .book,
                                          size: 340,
                                          height: SpokenWordCoverLayout.height(forWidth: 340),
                                          radius: 16)
                                .bookCoverLayout()
                        }
                    }
                    .shadow(color: .black.opacity(0.5), radius: 30, y: 16)
                    .tvFocusRing(focusedTransport == .songPrimary, radius: 16,
                                 accent: TVColor.focusRing, scale: 1.03, lift: 0)
                }
                .buttonStyle(TVBareButtonStyle())
                .focused($focusedTransport, equals: .songPrimary)
                .focusEffectDisabled()
                .accessibilityLabel(Text(PMString(store.isPlaying ? "ext.control.pause" : "ext.control.play")))
                .accessibilityIdentifier("tv.nowPlaying.artworkControls")
                .overlay(alignment: .topLeading) {
                    loadingStatus().padding(14)
                }

                VStack(alignment: .leading, spacing: 12) {
                    TVEyebrow(text: String(localized: store.currentItemIsPodcast
                        ? "listening_space_podcast" : "listening_space_spoken_word"))
                    Text(TVSpokenWordText.bookTitle(store))
                        .tvFont(size: 56, weight: .bold, design: .serif, relativeTo: .largeTitle)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    if let part = TVSpokenWordText.partTitle(store) {
                        Text(part).tvFont(.body).foregroundStyle(TVColor.text.opacity(0.86)).lineLimit(2)
                    }
                    HStack(spacing: 14) {
                        let author = TVSpokenWordText.author(store)
                        if let author {
                            Text(author).lineLimit(1)
                        }
                        if let position = TVSpokenWordText.partPosition(store) {
                            if author != nil { Text(verbatim: "·") }
                            // 章节位置前那一圈是全书进度;百分比与全书还剩多久在右栏目录顶上。
                            HStack(spacing: 10) {
                                if !store.currentItemIsPodcast,
                                   let summary = store.spokenWordNowPlayingSummary {
                                    TVSpokenWordBookRing(fraction: summary.bookFraction)
                                        .frame(width: 22, height: 22)
                                }
                                Text(position).monospacedDigit().foregroundStyle(TVColor.spokenWordSpace)
                            }
                        }
                    }
                    .tvFont(.caption, weight: .medium)
                    .foregroundStyle(TVColor.textMuted)
                }
                .padding(.bottom, 6)
            }

            if let issue = store.playbackIssue {
                Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                    .tvFont(.meta, weight: .medium).foregroundStyle(TVColor.warn)
                    .lineLimit(3).frame(maxWidth: 680, alignment: .leading).padding(.top, 14)
            }

            Spacer(minLength: 24)

            scrubber(immersiveDark: false)
                .overlay { TVSpokenWordBookmarkTicks().padding(.horizontal, timeLabelWidth + 16) }
            if let remaining = TVSpokenWordText.partRemaining(store) {
                Text(remaining)
                    .tvFont(.meta)
                    .monospacedDigit()
                    .foregroundStyle(TVColor.textMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
            }
            Spacer().frame(height: 22)
            spokenWordTransport
        }
    }

    /// 听书的传输键:上一章 · 后退 15 秒 · 播放 · 前进 30 秒 · 下一章,
    /// 同一行接着语速、睡眠定时、书签与更多。没有随机 / 循环 / 沉浸 / 队列:
    /// 书按顺序听,目录就在右栏。
    private var spokenWordTransport: some View {
        HStack(spacing: 18) {
            TVRoundBtn(icon: "backward.end.fill", size: 56,
                       accessibilityLabel: String(localized: "spoken_word_previous_chapter"),
                       onInteraction: registerInteraction) { store.goToPreviousSpokenWordPart() }
            focusedRoundButton(
                icon: "gobackward.15",
                size: 72,
                accessibilityLabel: String(localized: "spoken_word_skip_backward"),
                target: .previous
            ) { store.transportBackward() }
            focusedRoundButton(
                icon: store.isPlaying ? "pause.fill" : "play.fill",
                size: 84,
                accessibilityLabel: PMString(store.isPlaying ? "ext.control.pause" : "ext.control.play"),
                primary: true,
                target: .playPause
            ) { store.togglePlayPause() }
            focusedRoundButton(
                icon: "goforward.30",
                size: 72,
                accessibilityLabel: String(localized: "spoken_word_skip_forward"),
                target: .next
            ) { store.transportForward() }
            TVRoundBtn(icon: "forward.end.fill", size: 56,
                       accessibilityLabel: String(localized: "spoken_word_next_chapter"),
                       onInteraction: registerInteraction) { store.goToNextSpokenWordPart() }
                .disabled(!store.canGoToNextSpokenWordPart)
                .opacity(store.canGoToNextSpokenWordPart ? 1 : 0.4)

            Spacer(minLength: 12)

            spokenWordPill(
                title: SpokenWordPlaybackRatePolicy.label(for: store.currentSpokenWordRate),
                systemImage: "gauge.with.dots.needle.67percent",
                accessibilityLabel: String(localized: "spoken_word_book_speed")
            ) { showSpokenWordRate = true }
            spokenWordPill(
                title: spokenWordSleepTitle,
                systemImage: store.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz",
                accessibilityLabel: store.isSleepTimerActive
                    ? String(localized: "sleep_timer_active")
                    : String(localized: "sleep_timer")
            ) { showSpokenWordSleep = true }
            if store.offersSpokenWordVideoToggle {
                let videoShown = store.isSpokenWordVideoShown
                TVRoundBtn(icon: videoShown ? "play.rectangle.fill" : "play.rectangle", size: 64,
                           active: videoShown,
                           accessibilityLabel: String(
                               localized: videoShown ? "spoken_word_video_hide" : "spoken_word_video_show"
                           ),
                           onInteraction: registerInteraction) {
                    store.setShowsSpokenWordVideo(!videoShown)
                }
                .disabled(store.isLoading)
            }
            if store.isRepeatingCurrentSpokenWordChapter {
                TVRoundBtn(icon: "repeat.1", size: 64, active: true,
                           accessibilityLabel: String(localized: "spoken_word_repeat_chapter_stop"),
                           onInteraction: registerInteraction) {
                    store.setSpokenWordChapterRepeat(false)
                }
            }
            TVRoundBtn(icon: "bookmark", size: 64,
                       accessibilityLabel: String(localized: "spoken_word_add_bookmark"),
                       onInteraction: registerInteraction) {
                if store.addSpokenWordBookmark() { spokenWordBookmarkFeedback += 1 }
            }
            .symbolEffect(.bounce, value: spokenWordBookmarkFeedback)
            TVRoundBtn(icon: "ellipsis", size: 64,
                       onInteraction: registerInteraction) { showOptions = true }
        }
    }

    private var spokenWordSleepTitle: String {
        if let end = store.sleepTimerEndDate {
            let minutes = max(1, Int((end.timeIntervalSinceNow / 60).rounded(.up)))
            return "\(minutes) " + String(localized: "minutes")
        }
        return TVSpokenWordText.sleepLabel(store)
    }

    private func spokenWordPill(
        title: String,
        systemImage: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        TVFocusButton(radius: 32, scale: 1.08, lift: 6, action: {
            registerInteraction()
            action()
        }, onFocusChanged: { focused in
            if focused { registerInteraction() }
        }) { focused in
            HStack(spacing: 10) {
                Image(systemName: systemImage).font(.system(size: 24, weight: .semibold))
                Text(title).tvFont(.caption, weight: .semibold).monospacedDigit().lineLimit(1)
            }
            .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
            .padding(.horizontal, 22)
            .frame(height: 64)
            .background(focused ? AnyShapeStyle(TVColor.brand) : AnyShapeStyle(TVColor.surfaceStrong),
                        in: Capsule())
        }
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityValue(Text(title))
    }

    private var playerScrim: [Color] {
        if colorScheme == .dark {
            return [.black.opacity(0.30), .black.opacity(0.12), .black.opacity(0.42)]
        }
        return [TVColor.bg.opacity(0.28), TVColor.bg.opacity(0.08), TVColor.bg.opacity(0.48)]
    }

    private func audioInfoButton(_ np: TVNowPlaying, color: Color) -> some View {
        TVFocusButton(radius: 12, scale: 1.025, lift: 0, action: {
            registerInteraction()
            showsAudioDetails = true
        }, onFocusChanged: { focused in
            if focused { registerInteraction() }
        }) { focused in
            HStack(spacing: 12) {
                Text(metadataLine(np))
                if showsReplayGainBadge, store.replayGainPlaybackInfo.showsBadge {
                    ReplayGainBadge(
                        info: store.replayGainPlaybackInfo,
                        song: store.currentSongID.flatMap { store.library.song(id: $0) },
                        tint: focused ? TVColor.onBrand : color
                    )
                }
            }
            .tvFont(.caption)
            .foregroundStyle(focused ? TVColor.onBrand : color)
            .padding(8)
            .background(focused ? TVColor.brand : .clear, in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityIdentifier("nowPlaying.audioInfo")
        .accessibilityHint(Text("now_playing_audio_info_hint"))
    }

    private func metadataLine(_ np: TVNowPlaying) -> String {
        // 还没读出来的码率/采样率是 0,不显示,免得出现「0 kbps · 0.0 kHz」。
        var encoding: [String] = []
        if !np.format.isEmpty { encoding.append(np.format) }
        if np.bitrate > 0 { encoding.append("\(np.bitrate) kbps") }
        // 「歌名下显示专辑名」关掉时音乐不写专辑;播客这一栏是节目名,照旧。
        let album = showsAlbumInSubtitle || store.currentItemIsSpokenWord ? np.albumDisplayTitle : ""
        var parts = [album, encoding.joined(separator: " ")]
        _ = outputRouteRevision
        // 输出被重采样(电视 / 功放接口跑在别的采样率)时写成「44.1 → 48 kHz」。
        if let rate = OutputSampleRateTextPolicy.text(
            sourceSampleRate: Int((np.sampleRate * 1_000).rounded()),
            outputSampleRate: AVAudioSession.sharedInstance().sampleRate
        ) {
            parts.append(rate)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func scrubber(immersiveDark: Bool) -> some View {
        let cur = isCoveredByImmersive ? coveredPlayback.currentTime : store.currentTime
        let dur = store.duration
        let p = dur > 0 ? max(0, min(1, cur / dur)) : 0
        return HStack(spacing: 16) {
            // 左栏里时间贴着封面、歌名的左边线;沉浸展示居中排,时间靠向进度条。
            Text(TVFmt.time(cur)).tvFont(.meta, design: .monospaced)
                .foregroundStyle(immersiveDark ? Color.white.opacity(0.60) : TVColor.textMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: timeLabelWidth, alignment: immersiveDark ? .trailing : .leading)
            TVScrubber(progress: p, tint: TVColor.brand, immersiveDark: immersiveDark,
                       currentTime: cur, duration: dur,
                       onBack: { store.skipBackward() }, onForward: { store.skipForward() },
                       onInteraction: registerInteraction,
                       onFinish: { focusedTransport = immersiveDark ? .songPrimary : .playPause },
                       focused: $scrubberFocused)
                .prefersDefaultFocus(focusRequest?.target == .nowPlaying(.scrubber), in: playerFocus)
            Text("-\(TVFmt.time(max(0, dur - cur)))").tvFont(.meta, design: .monospaced)
                .foregroundStyle(immersiveDark ? Color.white.opacity(0.60) : TVColor.textMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: timeLabelWidth, alignment: .leading)
        }
    }

    private func transport(immersiveDark: Bool) -> some View {
        let availability = store.trackNavigationAvailability
        // 有声内容:上一首 / 下一首换成后退 15 秒 / 前进 30 秒(与 iPhone、Mac 一致)。
        let isSpokenWord = store.currentItemIsSpokenWord
        let likedSongID = isSpokenWord ? nil : store.currentSongID
        let liked = likedSongID.map(store.isLiked) ?? false
        return HStack(spacing: 16) {
            // 沉浸展示里居中;左栏里和上面的封面、歌名一样靠左(听书的传输键也是靠左)。
            if immersiveDark {
                Spacer()
            }
            // 喜欢是最常按的一颗,放在传输键这一行,不再藏在「更多」里。
            if let likedSongID {
                TVRoundBtn(icon: LikeSymbolStyle.current.symbol(isLiked: liked), size: 56, active: liked,
                           immersiveDark: immersiveDark,
                           accessibilityLabel: PMString(liked ? "ext.tv.options.loved" : "ext.tv.options.love"),
                           focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.like.rawValue,
                           onInteraction: rowInteraction(.like)) { store.toggleLiked(likedSongID) }
            } else if let target = store.appleMusicNowPlayingLikeTarget {
                // 搜索或 Apple Music 专辑里点播的歌:标在 iPhone 同步来的那一行上,还没有就先加进资料库。
                let amLiked = store.isAppleMusicLiked(target)
                TVRoundBtn(icon: LikeSymbolStyle.current.symbol(isLiked: amLiked), size: 56, active: amLiked,
                           immersiveDark: immersiveDark,
                           accessibilityLabel: PMString(amLiked ? "ext.tv.options.loved" : "ext.tv.options.love"),
                           focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.like.rawValue,
                           onInteraction: rowInteraction(.like)) { store.toggleAppleMusicLike(target) }
            }
            let shuffleKey = ShuffleKeyState(shuffleEnabled: store.shuffleEnabled, queueCount: store.queueSongIDs.count)
            TVRoundBtn(icon: shuffleKey.symbolName, size: 56, active: shuffleKey.isActive,
                       immersiveDark: immersiveDark, accessibilityLabel: PMString("shuffle"),
                       focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.shuffle.rawValue,
                       onInteraction: rowInteraction(.shuffle)) { store.toggleShuffle() }
                .accessibilityValue(Text(store.shuffleEnabled ? "a11y_value_on" : "a11y_value_off"))
            if store.canPlayMusicVideo {
                TVRoundBtn(icon: store.isMusicVideoModeEnabled ? "play.rectangle.fill" : "play.rectangle",
                           size: 56, active: store.isMusicVideoModeEnabled, immersiveDark: immersiveDark,
                           accessibilityLabel: String(localized: "music_video_badge"),
                           focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.musicVideo.rawValue,
                           onInteraction: rowInteraction(.musicVideo)) { store.toggleMusicVideoMode() }
            }
            focusedRoundButton(
                icon: isSpokenWord ? "gobackward.15" : "backward.fill",
                size: 64,
                accessibilityLabel: isSpokenWord
                    ? String(localized: "spoken_word_skip_backward")
                    : PMString("ext.control.previous"),
                immersiveDark: immersiveDark,
                target: .previous
            ) { store.transportBackward() }
                .disabled(!isSpokenWord && !availability.canGoPrevious)
            focusedRoundButton(
                icon: store.isPlaying ? "pause.fill" : "play.fill",
                size: 76,
                accessibilityLabel: PMString(
                    store.isPlaying ? "ext.control.pause" : "ext.control.play"
                ),
                primary: true,
                immersiveDark: immersiveDark,
                target: immersiveDark ? .songPrimary : .playPause
            ) { store.togglePlayPause() }
            focusedRoundButton(
                icon: isSpokenWord ? "goforward.30" : "forward.fill",
                size: 64,
                accessibilityLabel: isSpokenWord
                    ? String(localized: "spoken_word_skip_forward")
                    : PMString("ext.control.next"),
                immersiveDark: immersiveDark,
                target: .next
            ) { store.transportForward() }
                .disabled(!isSpokenWord && !availability.canGoNext)
            TVRoundBtn(icon: store.repeatMode == .one ? "repeat.1" : "repeat", size: 56,
                       active: store.repeatMode != .off, immersiveDark: immersiveDark,
                       focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.repeatMode.rawValue,
                       onInteraction: rowInteraction(.repeatMode)) { store.cycleRepeatMode() }
                .accessibilityValue(Text(LocalizedStringKey(
                    store.repeatMode == .one ? "play_mode_repeat_one" : (store.repeatMode == .all ? "play_mode_repeat_all" : "repeat_behavior_off")
                )))
            // 歌词翻译直接在播放页:开关、译成什么、交给谁翻,缺翻译包时就地下载。
            if likedSongID != nil {
                let translationOn = LyricsTranslationSettingsStore.shared.isEnabled
                let translation = TVLyricsTranslationController.shared
                // 缺翻译包、智能翻译没用上时键上加个小圆点:歌词上方那行字选不中,得让人知道按这里。
                let needsAttention = translation.needsAttention(forSongID: store.currentSongID)
                TVRoundBtn(icon: translationOn ? "character.bubble.fill" : "character.bubble", size: 56,
                           active: translationOn,
                           immersiveDark: immersiveDark,
                           accessibilityLabel: String(localized: "lyrics_translation_title"),
                           focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.translation.rawValue,
                           onInteraction: rowInteraction(.translation)) { showTranslation = true }
                    .overlay(alignment: .topTrailing) {
                        if needsAttention {
                            Circle()
                                .fill(TVColor.warn)
                                .frame(width: 14, height: 14)
                                .overlay(Circle().strokeBorder(.black.opacity(0.25), lineWidth: 1))
                                .offset(x: 2, y: -2)
                                .allowsHitTesting(false)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: needsAttention)
                    .accessibilityValue(Text(verbatim: needsAttention
                        ? (translation.intelligentIssue?.explanation ?? translation.activity.statusText ?? "")
                        : ""))
                    .accessibilityIdentifier("tv.nowPlaying.lyricsTranslation")
            }
            if commentServerStore.hasEnabledServers, !isSpokenWord, !store.isLiveRadio, store.currentSongID != nil {
                TVRoundBtn(icon: "bubble.left.and.text.bubble.right", size: 56,
                           immersiveDark: immersiveDark,
                           accessibilityLabel: String(localized: "comments_view_action"),
                           focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.comments.rawValue,
                           onInteraction: rowInteraction(.comments)) { showComments = true }
                    .accessibilityIdentifier("tv.nowPlaying.comments")
            }
            // 浏览 / 沉浸 / 更多在同一行——和传输键焦点左右线性可达,不再困在右上角。
            // 浏览替代原来的队列按钮:「接下来」就是货架的第一栏。
            if supportsShelf {
                TVRoundBtn(icon: "rectangle.stack", size: 56, immersiveDark: immersiveDark,
                           accessibilityLabel: PMString("ext.tv.player.browse"),
                           focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.browse.rawValue,
                           onInteraction: rowInteraction(.browse)) { openShelf(defaultShelfTab) }
            }
            TVRoundBtn(icon: "sparkles.tv", size: 56, immersiveDark: immersiveDark,
                       focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.immersive.rawValue,
                       onInteraction: rowInteraction(.immersive)) {
                presentImmersivePlayer(isUserInitiated: true)
            }
            TVRoundBtn(icon: "ellipsis", size: 56, immersiveDark: immersiveDark,
                       focusBinding: $focusedRowControl, focusID: TVPlayerRowControl.more.rawValue,
                       onInteraction: rowInteraction(.more)) { showOptions = true }
            Spacer()
        }
    }

    private func handleArtworkMove(_ direction: MoveCommandDirection) {
        guard focusedTransport == .songPrimary, activePresentationCount == 0,
              !UIAccessibility.isVoiceOverRunning,
              !UIAccessibility.isSwitchControlRunning else { return }
        let input: TVImmersiveDirectionalInput
        switch direction {
        case .left: input = .left
        case .right: input = .right
        default: return
        }
        registerInteraction()
        let action = artworkDirectionalCommands.action(
            for: input,
            at: ProcessInfo.processInfo.systemUptime,
            controlsVisible: false,
            modePickerVisible: false,
            assistiveNavigationEnabled: false
        )
        switch action {
        case .previousTrack: store.transportBackward(restartCurrentIfNeeded: false)
        case .nextTrack: store.transportForward()
        default: break
        }
    }

    private func registerInteraction() {
        interactionClock.touch()
        noteMusicVideoInteraction()
    }

    /// 传输键这一行的圆键聚焦或按下时:算一次操作,并记下焦点在它身上(货架收起时回到它)。
    private func rowInteraction(_ control: TVPlayerRowControl) -> () -> Void {
        {
            registerInteraction()
            shelfFocusMemory.lastFocused = .control(control)
        }
    }

    // MARK: 右列 — 歌词

    @ViewBuilder
    private var lyricsColumn: some View {
        if store.lyrics.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "text.quote").font(.system(size: 48)).foregroundStyle(TVColor.textGhost)
                Text(PMString("ext.tv.nowPlaying.noLyrics")).tvFont(.rowTitle, weight: .regular).foregroundStyle(TVColor.textFaint)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        } else {
            lyricsList
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        HStack(spacing: 12) {
                            if showsSimulatedWordTiming {
                                Text("lyrics_simulated_word_badge")
                                    .tvFont(.meta)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(.white.opacity(0.1), in: Capsule())
                                    .accessibilityIdentifier("simulatedWordLyricsBadge")
                            }
                            if !store.currentItemIsSpokenWord {
                                let catalog = TVLyricsTranslationController.shared.availableTrackCatalog(for: store.currentSongID)
                                LyricsCompanionTrackButtons(
                                    tracks: catalog.tracks, catalog: catalog, songID: store.currentSongID,
                                    foreground: .white, fill: .white.opacity(0.1), onInteraction: registerInteraction
                                )
                            }
                        }
                        TVLyricsTranslationStatusLine(songID: store.currentSongID)
                    }
                }
        }
    }

    private var lyricsList: some View {
        let position = lyricsPosition()
        let cur = position.current
        let followsPlayback = store.lyricsFollowPlayback
        // 跟手机端一致:整列歌词放进可滚动容器,随播放进度平滑把当前行滚到视觉中心
        //(`scrollTo(anchor:.center)` + `.smooth`),不再按 index 重算固定窗口硬跳。
        // 前奏与长间奏里滚到那一行提示点上(和 iPhone、Mac 同一套判定)。
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                let isDuet = Self.isDuetLyrics(store.lyrics)
                // 行间距由每一行自己在上面留(`lyricsRowSpacing`):收起的提示点高度为 0,不多出一份间距。
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 260)   // 顶部留白:首行也能滚到中心
                    // 提示点各占一行、和歌词行同在一个 ForEach 里,惰性堆栈里还没建出来也能按身份滚过去。
                    // 没轮到的收起,不显示也不占位置。它们只是装饰:不可聚焦,不抢遥控器焦点。
                    ForEach(lyricsListEntries()) { entry in
                        switch entry.id {
                        case .line(let i):
                            lyricLine(
                                index: i,
                                current: cur,
                                concurrent: position.concurrent,
                                isDuet: isDuet,
                                interludeActive: position.anchor?.isMarker == true
                            )
                                .id(entry.id)
                                .padding(.top, Self.lyricsRowSpacing)
                        case .intro, .interlude:
                            if let window = entry.window {
                                interludeMarker(
                                    window,
                                    isActive: expandedLyricsMarker == entry.id,
                                    voice: entry.voice,
                                    isDuet: isDuet
                                )
                                .id(entry.id)
                            }
                        }
                    }
                    Color.clear.frame(height: 360)   // 底部留白:末行也能滚到中心
                        .padding(.top, Self.lyricsRowSpacing)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDisabled(followsPlayback)
            .focusable(!followsPlayback)
            .mask(
                LinearGradient(stops: [
                    .init(color: .clear, location: 0), .init(color: .black, location: 0.16),
                    .init(color: .black, location: 0.84), .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: position.anchor) { _, new in
                // 提示点那一行展开或收起与滚动放在同一次动画里。
                let update = {
                    let marker = new?.isMarker == true ? new : nil
                    if expandedLyricsMarker != marker { expandedLyricsMarker = marker }
                    if followsPlayback, let new { proxy.scrollTo(new, anchor: .center) }
                }
                if reduceMotion {
                    update()
                } else {
                    withAnimation(.smooth(duration: 0.55, extraBounce: 0), update)
                }
            }
            .onChange(of: store.lyricsRevision) {
                let anchor = lyricsPosition().anchor
                // 换了歌词直接到位,不做展开动画。
                expandedLyricsMarker = anchor?.isMarker == true ? anchor : nil
                guard store.lyricsFollowPlayback, let anchor else { return }
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(anchor, anchor: .center)
                }
            }
            .onAppear {
                expandedLyricsMarker = position.anchor?.isMarker == true ? position.anchor : nil
                guard followsPlayback, let anchor = position.anchor else { return }
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(anchor, anchor: .center)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    /// 逐字扫光的时钟。被全屏效果盖住时停在盖上那一刻，不读 `store`:读了就随每次进度回调重算。
    private func karaokeTime(at date: Date) -> TimeInterval {
        isCoveredByImmersive ? coveredPlayback.lyricTime : store.interpolatedTime(at: date)
    }

    /// 歌词列表里的一行:一句歌词,或第一句前、某一句后的提示点。
    private enum TVLyricsAnchor: Hashable {
        case intro
        case line(Int)
        case interlude(afterLine: Int)

        var isMarker: Bool {
            if case .line = self { return false }
            return true
        }
    }

    /// 歌词行与行之间的距离。每一行(和展开的提示点)在自己上面留这么多。
    private static let lyricsRowSpacing: CGFloat = 30

    private struct TVLyricsListEntry: Identifiable {
        let id: TVLyricsAnchor
        /// 提示点的时间窗;歌词行是 nil。
        let window: LyricPlaybackPositionPolicy.InterludeWindow?
        /// 提示点跟着挨着的那一句站在同一侧(对唱时跟那一句那边)。
        let voice: LyricVoice
    }

    private struct TVLyricsPosition: Equatable {
        /// 当前或刚结束的歌词行，用于相邻行的明暗距离。对唱两人同时在唱时是最早开口的那一行。
        var current: Int?
        /// 滚到哪:当前这一句,或正在走的那一行提示点。
        var anchor: TVLyricsAnchor?
        /// 对唱两人时间重叠时同时在唱的几行;只有一行在唱时为 nil。
        var concurrent: LyricActiveRows? = nil
    }

    private func lyricsPosition() -> TVLyricsPosition {
        let time = isCoveredByImmersive ? coveredPlayback.lyricTime : store.interpolatedTime()
        switch store.lyricScrollTarget(at: time) {
        case .line(let index)?:
            // 对唱两人时间重叠时几行同时在唱:都亮着,滚动对准最早开口的那一行(和 iPhone、Mac 同一套)。
            let rows = store.lyricActiveRows(aroundFrontier: index, at: time)
            return TVLyricsPosition(
                current: rows.anchor,
                anchor: .line(rows.anchor),
                concurrent: rows.isConcurrent ? rows : nil
            )
        case .interlude(let index)?:
            // 关掉了间奏提示点就没有那一行可停,照旧停在上一句。
            return TVLyricsPosition(
                current: index,
                anchor: showsLyricsInterlude ? .interlude(afterLine: index) : .line(index)
            )
        case .intro?:
            return TVLyricsPosition(current: nil, anchor: showsLyricsInterlude ? .intro : nil)
        case nil:
            return TVLyricsPosition(current: nil, anchor: nil)
        }
    }

    private func lyricsListEntries() -> [TVLyricsListEntry] {
        let lyrics = store.lyrics
        // 纯文本歌词不滚动,也就没有提示点。
        let showsMarkers = showsLyricsInterlude && store.lyricsFollowPlayback
        var entries: [TVLyricsListEntry] = []
        entries.reserveCapacity(lyrics.count + 1)
        if showsMarkers, let first = lyrics.first, let intro = store.lyricIntroWindow {
            entries.append(TVLyricsListEntry(id: .intro, window: intro, voice: first.voice))
        }
        for (index, line) in lyrics.enumerated() {
            entries.append(TVLyricsListEntry(id: .line(index), window: nil, voice: line.voice))
            if showsMarkers, let window = store.lyricInterludeWindow(afterLine: index) {
                entries.append(TVLyricsListEntry(id: .interlude(afterLine: index), window: window, voice: line.voice))
            }
        }
        return entries
    }

    /// 前奏与长间奏里的三个点(和 iPhone、Mac 同一个 `LyricInterludeDots`),按电视歌词字号放大。
    /// 默认只在这段间奏真正开始后才展开出现,下一句开唱时收起;没轮到的不占位置也看不见。
    /// 设了「没轮到也显示」就每段都留一行,没轮到时淡淡地摆着。
    private func interludeMarker(
        _ window: LyricPlaybackPositionPolicy.InterludeWindow,
        isActive: Bool,
        voice: LyricVoice,
        isDuet: Bool
    ) -> some View {
        let side = LyricDuetLayoutPolicy.side(for: voice, preferred: .leading, isDuet: isDuet)
        let size = TVLyricsFontLevel.resolved(lyricsFontLevelRawValue).pointSize
        let markerHeight = (size * 0.92).rounded()
        let spacing = Self.lyricsRowSpacing
        return LyricInterludeDots(
            isActive: isActive,
            // 被全屏效果盖住时停住,不跟前面的效果抢主线程。
            isPlaying: store.isPlaying && !isCoveredByImmersive,
            phase: {
                LyricPlaybackPositionPolicy.phase(
                    of: window,
                    at: isCoveredByImmersive ? coveredPlayback.lyricTime : store.interpolatedTime(),
                    lookahead: TVStore.lyricsLookahead
                )
            },
            tint: TVColor.text,
            restingOpacity: showsLyricsInterludeAlways ? 0.3 : 0,
            dotSize: (size * 0.31).rounded(),
            spacing: (size * 0.27).rounded()
        )
        .frame(maxWidth: .infinity, alignment: side.frameAlignment)
        .frame(height: markerHeight)
        // 展开时自带上面那份行间距,和歌词行一样。
        .padding(.top, spacing)
        .opacity(isActive || showsLyricsInterludeAlways ? 1 : 0)
        .frame(height: isActive || showsLyricsInterludeAlways ? markerHeight + spacing : 0, alignment: .top)
        .allowsHitTesting(false)
    }

    /// 整首有两个声部时对唱分左右（与 iPhone 歌词页同一规则）。
    private static func isDuetLyrics(_ lyrics: [TVLyricLine]) -> Bool {
        lyrics.contains { $0.isSynchronized && $0.voice == .primary }
            && lyrics.contains { $0.isSynchronized && $0.voice == .secondary }
    }

    @ViewBuilder
    private func lyricLine(
        index i: Int,
        current cur: Int?,
        concurrent: LyricActiveRows?,
        isDuet: Bool,
        interludeActive: Bool
    ) -> some View {
        // 按「罗马音显示」换过正文或附属罗马音；当前行、时间仍按原来那一行。
        let source = TVLyricsRomanizationController.shared.displayLine(store.lyrics[i], songID: store.currentSongID)
        let _ = WordLyricsAlignmentService.shared.alignmentRevision
        let alignmentOverlay = showsSimulatedWordTiming
            ? TVSimulatedWordLyrics.overlay(for: store, lines: store.lyrics)
            : nil
        let ln = TVSimulatedWordLyrics.displayLine(
            source,
            window: showsSimulatedWordTiming ? simulatedWordWindows[source.id] : nil,
            overlay: alignmentOverlay
        )
        let side = LyricDuetLayoutPolicy.side(for: ln.voice, preferred: .leading, isDuet: isDuet)
        let textAlignment = side.textAlignment, flowAlignment = side.flowAlignment
        // 下一句开唱时这一行让位，唱过的字要在那之前落回原大小。对唱时另一声部开口不算接走。
        let nextLineTime = store.lyricHandoverTime(afterLine: i)
        let isCur = !interludeActive && (cur == i || concurrent?.contains(i) == true)
        let dist = cur.map { abs(i - $0) }
        let opacity = isCur ? 1 : dist.map { max(0.42, 0.72 - Double($0) * 0.08) } ?? 0.82
        // 字号固定、靠 scaleEffect 缩放——缩放能平滑动画,直接换 font size 会硬跳。
        let scale: CGFloat = reduceMotion ? 1 : (isCur ? 1.0 : (cur == nil ? 0.90 : 0.84))
        let size = TVLyricsFontLevel.resolved(lyricsFontLevelRawValue).pointSize
        // 注音、译文跟着主歌词同比例放大缩小。
        let companionSize = TVLyricsFontLevel.companionPointSize(for: size)
        VStack(alignment: side.horizontalAlignment, spacing: 6) {
            if isCur, !ln.syllables.isEmpty {
                // 逐字扫光必须按帧推进:直接读 `store.currentTime` 时一秒只有 4 个
                // 台阶(AVPlayer 周期回调的频率),扫光会四格一跳、而且平均慢半拍。
                // 这里与沉浸播放页、iPhone / Mac 用同一套做法 —— 由 TimelineView
                // 驱动重绘,时间取按墙上时钟补过的播放时钟。
                TimelineView(.animation(
                    minimumInterval: reduceMotion ? 0.10 : 1 / 30,
                    paused: !store.isPlaying || isCoveredByImmersive
                )) { context in
                    TVKaraokeLine(
                        syllables: ln.syllables,
                        currentTime: karaokeTime(at: context.date),
                        size: size,
                        tint: store.nowPlaying.tint,
                        activeStyle: lyricsColors.style(defaultColor: TVColor.text, layoutDirection: lyricLayoutDirection(for: ln.writingDirection)),
                        writingDirection: ln.writingDirection,
                        alignment: flowAlignment,
                        handoverTime: nextLineTime,
                        wavesSyllables: lyricsSyllableWave
                    )
                }
            } else {
                // 普通 .lrc 无逐字时间——整行高亮;非当前行半透明。
                lyricsTypeface.text(ln.text, size: size, weight: isCur ? .bold : .semibold)
                    .foregroundStyle(lyricsColors.style(defaultColor: TVColor.text, isActive: isCur, layoutDirection: lyricLayoutDirection(for: ln.writingDirection)))
                    .modifier(TVLyricGlow(color: isCur ? store.nowPlaying.tint.opacity(0.5) : .clear, radius: 16, y: 2))
                    .multilineTextAlignment(textAlignment)
            }
            ForEach(ln.background) { background in
                // Backing vocals sing over their own window inside this line,
                // so they follow the same clock at a smaller size.
                if isCur, !background.syllables.isEmpty {
                    TimelineView(.animation(
                        minimumInterval: reduceMotion ? 0.10 : 1 / 30,
                        paused: !store.isPlaying || isCoveredByImmersive
                    )) { context in
                        TVKaraokeLine(
                            syllables: background.syllables,
                            currentTime: karaokeTime(at: context.date),
                            size: size * 0.7,
                            tint: store.nowPlaying.tint,
                            activeStyle: lyricsColors.style(defaultColor: TVColor.text, layoutDirection: lyricLayoutDirection(for: background.writingDirection)),
                            writingDirection: background.writingDirection,
                            alignment: flowAlignment,
                            wavesSyllables: lyricsSyllableWave
                        )
                    }
                    .opacity(0.72)
                } else {
                    lyricsTypeface.text(background.text, size: size * 0.7, weight: .semibold)
                        .foregroundStyle(lyricsColors.style(defaultColor: TVColor.text, isActive: isCur, opacity: 0.62, layoutDirection: lyricLayoutDirection(for: background.writingDirection)))
                        .multilineTextAlignment(textAlignment)
                }
                lyricCompanions(
                    for: background,
                    isActive: isCur,
                    size: companionSize * 0.7,
                    alignment: textAlignment,
                    flowAlignment: flowAlignment,
                    handoverTime: background.endTime
                )
            }
            lyricCompanions(
                for: ln,
                isActive: isCur,
                size: companionSize,
                alignment: textAlignment,
                flowAlignment: flowAlignment,
                handoverTime: nextLineTime
            )
        }
        .scaleEffect(scale, anchor: side.scaleAnchor)
        .opacity(opacity)
        .blur(radius: LyricDepthEffectPolicy.blurRadius(
            forRow: i, activeRow: cur ?? -1,
            isEnabled: interludeActive && blursInactiveLyrics && !reduceLyricsTransparency && store.lyricsFollowPlayback,
            isSynchronized: store.lyricsFollowPlayback, interludeActive: interludeActive
        ))
        .animation(reduceMotion ? nil : .smooth(duration: 0.5, extraBounce: 0), value: interludeActive)
        .animation(reduceMotion ? nil : .smooth(duration: 0.5, extraBounce: 0), value: cur)
        .animation(reduceMotion ? nil : .smooth(duration: 0.5, extraBounce: 0), value: concurrent)
        .frame(maxWidth: .infinity, alignment: side.frameAlignment)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(ln.text))
        .accessibilityValue(Text(isCur ? PMString("playback") : ""))
        .accessibilityAddTraits(isCur ? [.isSelected] : [])
        .environment(\.layoutDirection, lyricLayoutDirection(for: ln.writingDirection))
    }

    @ViewBuilder
    private func lyricCompanions(
        for line: TVLyricLine,
        isActive: Bool,
        size: CGFloat,
        alignment: TextAlignment,
        flowAlignment: LyricFlowHorizontalAlignment,
        handoverTime: TimeInterval?
    ) -> some View {
        if !line.romanization.isEmpty {
            if isActive, !line.romanizationSyllables.isEmpty {
                let direction = LyricWritingDirectionPolicy.resolvePresentationDirection(
                    for: LyricLine(timestamp: line.time, text: line.romanization),
                    documentFallback: line.writingDirection
                )
                TimelineView(.animation(
                    minimumInterval: reduceMotion ? 0.10 : 1 / 30,
                    paused: !store.isPlaying || isCoveredByImmersive
                )) { context in
                    TVKaraokeLine(
                        syllables: line.romanizationSyllables,
                        currentTime: karaokeTime(at: context.date),
                        size: size,
                        tint: store.nowPlaying.tint,
                        activeStyle: AnyShapeStyle(TVColor.textMuted),
                        inactiveColor: TVColor.textGhost.opacity(0.58),
                        writingDirection: direction,
                        alignment: flowAlignment,
                        handoverTime: handoverTime,
                        weight: .medium,
                        animatesLift: false,
                        showsGlow: false
                    )
                }
            } else {
                TVLyricCompanionText(text: line.romanization, size: size)
                    .foregroundStyle(TVColor.textFaint)
                    .multilineTextAlignment(alignment)
            }
        }
        if !line.translation.isEmpty {
            if isActive, !line.translationSyllables.isEmpty {
                let direction = LyricWritingDirectionPolicy.resolvePresentationDirection(
                    for: LyricLine(timestamp: line.time, text: line.translation),
                    documentFallback: line.writingDirection
                )
                TimelineView(.animation(
                    minimumInterval: reduceMotion ? 0.10 : 1 / 30,
                    paused: !store.isPlaying || isCoveredByImmersive
                )) { context in
                    TVKaraokeLine(
                        syllables: line.translationSyllables,
                        currentTime: karaokeTime(at: context.date),
                        size: size,
                        tint: store.nowPlaying.tint,
                        activeStyle: AnyShapeStyle(TVColor.textMuted),
                        inactiveColor: TVColor.textGhost.opacity(0.58),
                        writingDirection: direction,
                        alignment: flowAlignment,
                        handoverTime: handoverTime,
                        weight: .medium,
                        italic: true,
                        animatesLift: false,
                        showsGlow: false
                    )
                }
            } else {
                TVLyricCompanionText(text: LyricCompanionTextPolicy.displayText(line.translation), size: size, italic: true)
                    .foregroundStyle(TVColor.textFaint)
                    .multilineTextAlignment(alignment)
            }
        }
    }
}

// MARK: - 逐字卡拉OK行

struct TVSyllableHighlightState: Equatable {
    let index: Int
    let progress: Double
}

enum TVSyllableHighlightPolicy {
    static func state(
        in syllables: [TVSyllable],
        at playbackTime: TimeInterval
    ) -> TVSyllableHighlightState {
        guard playbackTime.isFinite else {
            return TVSyllableHighlightState(index: 0, progress: 0)
        }

        for index in syllables.indices {
            let syllable = syllables[index]
            if playbackTime <= syllable.start {
                return TVSyllableHighlightState(index: index, progress: 0)
            }

            let nextStart = syllables.indices.contains(index + 1)
                ? syllables[index + 1].start
                : nil
            let duration = LyricSyllablePlaybackTimingPolicy.effectiveDuration(
                for: syllable.lyricSyllable,
                nextSyllableStart: nextStart
            )
            let effectiveEnd = syllable.start + duration
            if playbackTime < effectiveEnd {
                return TVSyllableHighlightState(
                    index: index,
                    progress: min(1, max(0, (playbackTime - syllable.start) / duration))
                )
            }
        }

        return TVSyllableHighlightState(index: syllables.count, progress: 0)
    }
}

struct TVKaraokeLine: View {
    let syllables: [TVSyllable]
    let currentTime: TimeInterval
    let size: CGFloat
    let tint: Color
    var activeStyle = AnyShapeStyle(TVColor.text)
    var inactiveColor: Color = TVColor.textGhost
    let writingDirection: LyricWritingDirection
    var alignment: LyricFlowHorizontalAlignment = .leading
    /// 下一句接手的时刻；唱过的字在那之前落回原大小。
    var handoverTime: TimeInterval?
    var weight: Font.Weight = .bold
    var italic: Bool = false
    var animatesLift: Bool = true
    var showsGlow: Bool = true
    /// 逐字波浪(`syllableRaise`,见 TVKaraokeLine+Wave.swift)。
    var wavesSyllables = false

    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 歌词字体(#332),和 iPhone、Mac 同一份设置。
    @Environment(\.lyricsTypeface) private var lyricsTypeface

    private var lyricLayoutDirection: LayoutDirection {
        switch writingDirection {
        case .natural: inheritedLayoutDirection
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        }
    }

    var body: some View {
        // 整句或词组只打一个时间时拆到能折行的粒度，不然比屏幕宽的那一块整句伸出去。
        let lyricSyllables = LyricSyllableLayoutPolicy.layoutSyllables(syllables.map(\.lyricSyllable))
        let units = lyricSyllables.count == syllables.count
            ? syllables
            : lyricSyllables.map { TVSyllable(w: $0.text, start: $0.start, end: $0.end, endTiming: $0.endTiming) }
        let state = TVSyllableHighlightPolicy.state(in: units, at: currentTime)
        // 唱到的字浮起后停在那里，整句唱完再一起落回（与 iPhone 同一套强调曲线）。
        let hold = (!animatesLift || reduceMotion)
            ? 0
            : LyricSyllableEmphasisPolicy.lineHold(
                syllables: lyricSyllables,
                deactivationTime: handoverTime,
                at: currentTime
            )
        let cjkLanguage = LyricsFontLanguage.cjkLanguage(in: units.map(\.w).joined())
        let overhang = animatesLift ? (size * LyricSyllableEmphasisPolicy.raisedLiftRatio).rounded(.up) + 1 : 0
        syllableLayer(units: units, lyricSyllables: lyricSyllables, state: state, hold: hold,
                      cjkLanguage: cjkLanguage, highlighted: false)
            .overlay {
                Rectangle().fill(activeStyle)
                    .mask {
                        syllableLayer(units: units, lyricSyllables: lyricSyllables, state: state, hold: hold,
                                      cjkLanguage: cjkLanguage, highlighted: true)
                            .padding(overhang)
                    }
                    .padding(-overhang)
                    .modifier(TVLyricGlow(color: showsGlow ? tint.opacity(0.8) : .clear, radius: 12))
            }
            .font(lyricsTypeface.font(size: size, weight: weight))
            .modifier(TVLyricGlow(color: showsGlow ? tint.opacity(0.4) : .clear, radius: 16, y: 2))
            .environment(\.layoutDirection, lyricLayoutDirection)
    }

    private func syllableLayer(
        units: [TVSyllable], lyricSyllables: [LyricSyllable], state: TVSyllableHighlightState,
        hold: Double, cjkLanguage: LyricsFontLanguage, highlighted: Bool
    ) -> some View {
        TVSyllableFlowLayout(layoutDirection: lyricLayoutDirection, alignment: alignment) {
            ForEach(Array(units.enumerated()), id: \.offset) { i, s in
                let fillT = i < state.index ? 1 : (i == state.index ? state.progress : 0)
                let raise = syllableRaise(lyricSyllables, at: i, hold: hold)
                let glyph = lyricsTypeface.text(s.w, size: size, weight: weight, cjkLanguage: cjkLanguage).italic(italic)
                Group {
                    if highlighted {
                        glyph.foregroundStyle(.white)
                            .mask {
                                GeometryReader { g in
                                    Rectangle()
                                        .frame(width: g.size.width * fillT)
                                        .frame(width: g.size.width,
                                               alignment: lyricLayoutDirection == .rightToLeft ? .trailing : .leading)
                                }
                                .environment(\.layoutDirection, .leftToRight)
                            }
                    } else {
                        glyph.foregroundStyle(inactiveColor)
                    }
                }
                .scaleEffect(1 + LyricSyllableEmphasisPolicy.raisedScale * raise, anchor: .bottom)
                .offset(y: -size * LyricSyllableEmphasisPolicy.raisedLiftRatio * raise)
            }
        }
    }
}

/// 注音、译文的字体:选了歌词字体时跟着换(和主歌词一样按字号定死),系统字体时照旧走电视的字号档,
/// 随系统文字尺寸缩放。
private struct TVLyricCompanionText: View {
    let text: String
    let size: CGFloat
    var italic = false
    @Environment(\.lyricsTypeface) private var lyricsTypeface

    var body: some View {
        if lyricsTypeface.languageFonts.isEmpty, lyricsTypeface.drawsSystemFont {
            Text(verbatim: text).italic(italic)
                .tvFont(size: size, weight: lyricsTypeface.weightSelection.resolve(.regular), relativeTo: .caption)
        } else {
            lyricsTypeface.text(text, size: size).italic(italic)
        }
    }
}

/// 当前句的主题色光晕，只在深色底上加。浅色底上是深色字，外面再晕一圈封面主题色只会显脏。
private struct TVLyricGlow: ViewModifier {
    let color: Color
    let radius: CGFloat
    var y: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let glows = colorScheme == .dark
        content.shadow(color: glows ? color : .clear, radius: glows ? radius : 0, y: glows ? y : 0)
    }
}

private struct TVSyllableFlowLayout: Layout {
    let layoutDirection: LayoutDirection
    var alignment: LyricFlowHorizontalAlignment = .leading

    struct Cache {
        var sizes: [CGSize]
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: measure(subviews))
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.sizes = measure(subviews)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        ensureMeasurements(in: &cache, subviews: subviews)
        let idealWidth = cache.sizes.reduce(0) { $0 + $1.width }
        let availableWidth = max(0, proposal.width ?? idealWidth)
        guard availableWidth > 0 else { return .zero }

        // 与 placeSubviews 同一套换行规则，放字时拿到的行框略窄也不会多换一行。
        let size = LyricFlowPlacementPolicy.contentSize(
            itemSizes: flowItemSizes(cache.sizes),
            containerWidth: Double(availableWidth)
        )
        return CGSize(width: size.width, height: size.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        ensureMeasurements(in: &cache, subviews: subviews)
        let placements = LyricFlowPlacementPolicy.placements(
            itemSizes: flowItemSizes(cache.sizes),
            containerWidth: Double(bounds.width),
            isRightToLeft: layoutDirection == .rightToLeft,
            alignment: alignment
        )

        for placement in placements {
            let index = subviews.index(subviews.startIndex, offsetBy: placement.itemIndex)
            subviews[index].place(
                at: CGPoint(
                    x: bounds.minX + CGFloat(placement.x),
                    y: bounds.minY + CGFloat(placement.y)
                ),
                anchor: .topLeading,
                proposal: .unspecified
            )
        }
    }

    private func ensureMeasurements(in cache: inout Cache, subviews: Subviews) {
        if cache.sizes.count != subviews.count {
            cache.sizes = measure(subviews)
        }
    }

    private func measure(_ subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func flowItemSizes(_ sizes: [CGSize]) -> [LyricFlowItemSize] {
        sizes.map { LyricFlowItemSize(width: Double($0.width), height: Double($0.height)) }
    }
}

// MARK: - MV Surface

private struct TVMusicVideoSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> TVMusicVideoLayerView {
        let view = TVMusicVideoLayerView()
        view.setPlayer(player)
        return view
    }

    func updateUIView(_ uiView: TVMusicVideoLayerView, context: Context) {
        uiView.setPlayer(player)
    }
}

private final class TVMusicVideoLayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    private var playerLayer: AVPlayerLayer? {
        layer as? AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer?.videoGravity = .resizeAspect
        backgroundColor = .black
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func setPlayer(_ player: AVPlayer) {
        playerLayer?.player = player
    }
}

// MARK: - 可聚焦进度条(Siri Remote 左右拖动 ∓10s 定位)

struct TVScrubber: View {
    @AppStorage(PlayerAppearancePreferences.progressThicknessKey)
    private var thicknessRawValue = PlayerTrackThickness.standard.rawValue
    let progress: Double
    let tint: Color
    var immersiveDark = false
    let currentTime: Double
    let duration: Double
    var onBack: () -> Void
    var onForward: () -> Void
    var onInteraction: () -> Void = {}
    var onFinish: () -> Void = {}
    @FocusState.Binding var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trackHeight: CGFloat {
        (focused ? 8 : 4) * PlayerTrackThickness.resolved(thicknessRawValue).scale
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(immersiveDark
                               ? Color.white.opacity(focused ? 0.34 : 0.18)
                               : TVColor.text.opacity(focused ? 0.30 : 0.16))
                    .frame(height: trackHeight)
                Capsule().fill(tint)
                    .frame(width: max(0, geo.size.width * progress), height: trackHeight)
                Circle().fill(immersiveDark ? Color.white : TVColor.text)
                    .frame(width: focused ? 24 : 14, height: focused ? 24 : 14)
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 2)
                    .offset(x: max(0, geo.size.width * progress) - (focused ? 12 : 7))
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 30)
        .padding(.vertical, 12).padding(.horizontal, 16)
        .contentShape(Rectangle())
        .focusable(true)
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            onInteraction()
            switch direction {
            case .left: onBack()
            case .right: onForward()
            default: break
            }
        }
        .onTapGesture(perform: onFinish)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(PMString("playback")))
        .accessibilityIdentifier("tv.playback.scrubber")
        .accessibilityValue(Text("\(TVFmt.time(currentTime)) / \(TVFmt.time(duration))"))
        .accessibilityAdjustableAction { direction in
            onInteraction()
            switch direction {
            case .increment: onForward()
            case .decrement: onBack()
            @unknown default: break
            }
        }
        .onChange(of: focused) { _, value in
            if value { onInteraction() }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
    }
}

// MARK: - 圆形传输按钮

/// 当前歌曲的翻译提示短暂显示，详细状态可在播放控制的「歌词翻译」面板中查看。
private struct TVLyricsTranslationStatusLine: View {
    let songID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dismissedKey: NoticeKey?
    private var controller: TVLyricsTranslationController { .shared }

    private struct NoticeKey: Equatable {
        let songID: String?
        let text: String
    }

    private struct Line {
        let text: String
        let systemImage: String
        let tint: Color
        let hint: String?
    }

    private var line: Line? {
        guard LyricsTranslationSettingsStore.shared.isEnabled,
              let songID, controller.activitySongID == songID else { return nil }
        let activity = controller.activity
        if case .needsModel = activity, let text = activity.statusText {
            return Line(text: text, systemImage: activity.systemImage,
                        tint: activity.tint, hint: String(localized: "lyrics_translation_tv_open_panel_hint"))
        }
        if let issue = controller.intelligentIssue {
            if case .translating = activity { return nil }
            return Line(text: issue.fellBackText,
                        systemImage: issue.systemImage, tint: TVColor.warn,
                        hint: String(localized: "lyrics_translation_tv_open_panel_hint"))
        }
        guard let text = activity.statusText else { return nil }
        if case .notNeeded = activity { return nil }
        return Line(text: text, systemImage: activity.systemImage,
                    tint: activity.tint, hint: nil)
    }

    var body: some View {
        let line = self.line
        let key = line.map { NoticeKey(songID: songID, text: $0.text) }
        let isVisible = key != nil && key != dismissedKey
        ZStack {
            if isVisible, let line {
                HStack(spacing: 12) {
                    Image(systemName: line.systemImage)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(line.tint)
                    Text(verbatim: line.text)
                        .tvFont(.caption, weight: .medium)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(1)
                    if let hint = line.hint {
                        Text(verbatim: hint)
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                .background(TVColor.surfaceStrong.opacity(0.9), in: Capsule())
                .transition(.opacity)
            }
        }
        .task(id: key) {
            dismissedKey = nil
            guard let key else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            dismissedKey = key
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isVisible)
        .padding(.top, 8)
        .allowsHitTesting(false)
        .accessibilityHidden(!isVisible)
    }
}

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
        TVFocusButton(radius: size / 2,
                      accent: immersiveDark ? Color.white : TVColor.focusRing,
                      scale: 1.14,
                      lift: 8,
                      action: {
                          onInteraction()
                          action()
                      },
                      onFocusChanged: { focused in
                          if focused { onInteraction() }
                      },
                      focusBinding: focusBinding,
                      focusID: focusID) { _ in
            Image(systemName: icon)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(primary
                                 ? (immersiveDark ? Color(hex: "#1f1c19") : TVColor.onBrand)
                                 : (active ? TVColor.brand : (immersiveDark ? Color.white : TVColor.text)))
                .frame(width: size, height: size)
                .background(primary
                            ? AnyShapeStyle(immersiveDark ? Color.white : TVColor.brand)
                            : AnyShapeStyle(immersiveDark ? Color.white.opacity(0.14) : TVColor.surfaceStrong),
                            in: Circle())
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
private struct TVNowPlayingArtworkButton: View, @MainActor Equatable {
    @Environment(TVStore.self) private var store
    @AppStorage(SleepTimerSchedulePolicy.finishesTrackPreferenceKey) private var sleepFinishesTrack = false
    let np: TVNowPlaying
    let isPlaying: Bool
    let isAnimationVisible: Bool
    let isFocused: Bool
    let onOpenShelf: (TVPlayerShelfTab) -> Void
    let onShowMore: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.np.songID == rhs.np.songID && lhs.np.albumID == rhs.np.albumID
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
                          size: 420, radius: 20,
                          presentationRole: .animatedHero,
                          animationRequiresPlayback: true,
                          isPlaying: isPlaying,
                          isAnimationVisible: isAnimationVisible)
                .shadow(color: .black.opacity(0.5), radius: 36, y: 18)
                .tvFocusRing(isFocused, radius: 20,
                             accent: TVColor.focusRing, scale: 1.025, lift: 0)
                .overlay(alignment: .bottomLeading) {
                    if isFocused {
                        Text(PMString("ext.tv.nowPlaying.artworkHint"))
                            .tvFont(.caption, weight: .medium)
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

/// 播放页最近一次遥控操作的时刻。
@Observable
final class TVInteractionClock {
    private(set) var lastInteraction = ProcessInfo.processInfo.systemUptime

    func touch() { lastInteraction = ProcessInfo.processInfo.systemUptime }

    var secondsSinceLastInteraction: TimeInterval {
        ProcessInfo.processInfo.systemUptime - lastInteraction
    }
}

struct TVShelfHintVisibility: ViewModifier {
    let clock: TVInteractionClock
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    @State private var dismissedInteraction: TimeInterval?

    func body(content: Content) -> some View {
        let interaction = clock.lastInteraction
        let visible = voiceOver || switchControl || interaction != dismissedInteraction
        return content
            .opacity(visible ? 1 : 0)
            .disabled(!visible)
            .accessibilityHidden(!visible)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: visible)
            .onChange(of: isActive, initial: true) { _, active in
                if active { clock.touch() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
                guard isActive, let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
                        as? UIFocusUpdateContext, !context.focusHeading.isEmpty else { return }
                clock.touch()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification)) { _ in
                if isActive { clock.touch() }
            }
            .task(id: isActive && !voiceOver && !switchControl ? interaction : nil) {
                guard isActive, !voiceOver, !switchControl else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                dismissedInteraction = interaction
            }
    }
}

/// 全屏效果盖住播放页时，页面停在的进度与歌词时刻。
/// 盖上前记一次，盖着时读它而不读 `store`,播放页就不再跟着进度回调重算。
final class TVCoveredPlaybackSnapshot {
    private(set) var isCaptured = false
    private(set) var currentTime: Double = 0
    /// 按墙上时钟补过的播放时间，逐字扫光用。
    private(set) var lyricTime: TimeInterval = 0

    /// 歌词行与间奏提示点都按 `lyricTime` 重新判定,和没盖上时同一条路。
    func capture(currentTime: Double, lyricTime: TimeInterval) {
        self.currentTime = currentTime
        self.lyricTime = lyricTime
        isCaptured = true
    }

    func reset() {
        isCaptured = false
    }
}

/// 播放页传输键这一行里没有接进 `TVNowPlayingFocusTarget` 的圆键。
enum TVPlayerRowControl: String {
    case like, shuffle, musicVideo, repeatMode, translation, comments, browse, immersive, more
}

/// 货架收起后焦点回到哪颗键。
enum TVPlayerShelfFocusAnchor: Equatable {
    case transport(TVNowPlayingFocusTarget)
    case control(TVPlayerRowControl)
}

/// 焦点恢复记录不参与观察，每次移动焦点只需记住最近的控件。
final class TVPlayerShelfFocusMemory {
    /// 播放页上最近拿到焦点的那颗键(把手、进度条不算)。
    var lastFocused: TVPlayerShelfFocusAnchor?
    /// 这次货架升起时记下的 `lastFocused`。
    var returnAnchor: TVPlayerShelfFocusAnchor?
}
/// 播放页按歌手名打开的那几位艺人。
struct TVArtistLinkPresentation: Identifiable {
    let id = UUID()
    let artists: [TVArtist]
}

/// 一位就直接是艺人页;几位(合唱、feat.)先列出来选一位。
struct TVArtistLinkView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let artists: [TVArtist]
    @State private var chosen: TVArtist?

    var body: some View {
        if let artist = chosen ?? (artists.count == 1 ? artists.first : nil) {
            TVArtistDetailView(artist: artist)
        } else {
            ZStack {
                TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.4)
                TVColor.bg.opacity(0.5).ignoresSafeArea()
                VStack(alignment: .leading, spacing: 26) {
                    Text(String(localized: "tab_artists"))
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                    HStack(spacing: 36) {
                        ForEach(artists) { artist in
                            TVArtistCard(artist: artist, size: 200, action: { chosen = artist })
                                .frame(width: 240)
                        }
                    }
                    .focusSection()
                }
                .padding(.horizontal, 60).padding(.vertical, 46)
                .tvPanel(radius: 26)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
            .onExitCommand { dismiss() }
        }
    }
}
/// 电视歌词字号四档。「标准」就是原来写死的 48pt。电视单独存一份,不跟手机 / Mac 的
/// 歌词缩放走:观看距离完全不同,手机上调大不该把电视也一起放大。
enum TVLyricsFontLevel: String, CaseIterable {
    case small, standard, large, extraLarge

    static let storageKey = "primuse.tv.lyricsFontLevel.v1"

    static func resolved(_ rawValue: String) -> TVLyricsFontLevel {
        TVLyricsFontLevel(rawValue: rawValue) ?? .standard
    }

    var pointSize: CGFloat {
        switch self {
        case .small: 40
        case .standard: 48
        case .large: 56
        case .extraLarge: 64
        }
    }

    /// 注音、译文:标准档下是 23pt(原来的 caption 档),随主歌词同比例缩放。
    static func companionPointSize(for lyricSize: CGFloat) -> CGFloat {
        (23 * lyricSize / TVLyricsFontLevel.standard.pointSize).rounded()
    }

    var title: String {
        switch self {
        case .small: String(localized: "tv_lyrics_font_small")
        case .standard: String(localized: "tv_lyrics_font_standard")
        case .large: String(localized: "tv_lyrics_font_large")
        case .extraLarge: String(localized: "tv_lyrics_font_extra_large")
        }
    }

    var next: TVLyricsFontLevel {
        let all = TVLyricsFontLevel.allCases
        return all[(all.firstIndex(of: self).map { $0 + 1 } ?? 0) % all.count]
    }
}
#endif
