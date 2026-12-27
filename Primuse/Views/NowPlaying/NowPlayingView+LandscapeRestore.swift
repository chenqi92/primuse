import PrimuseKit
import SwiftUI

/// 播放控件和封面可能占用不同的列宽。按歌词实际占用的区域避让遮挡、设置渐隐和字号。
struct CompactLandscapeLyricsPaneStyle {
    typealias Policy = NowPlayingCompactLandscapeLayoutPolicy
    let insets: EdgeInsets
    let fade: Policy.LyricsViewportFade?
    let fontScale: Double

    init(
        metrics: Policy.Metrics, lyrics: Policy.LyricsMetrics,
        occlusions: [OcclusionAvoidancePolicy.Region], isRightToLeft: Bool,
        chromeOverlap: CGFloat?, isExpandedCanvas: Bool
    ) {
        let pane = Policy.lyricsPaneInsets(
            metrics: metrics, lyricsMetrics: lyrics, occlusions: occlusions, isRightToLeft: isRightToLeft
        )
        insets = EdgeInsets(top: CGFloat(pane.top), leading: CGFloat(pane.leading), bottom: 0, trailing: CGFloat(pane.trailing))
        fade = chromeOverlap.map { Policy.immersiveLyricsFade(chromeOverlap: max(0, Double($0) - pane.top)) }
        fontScale = Policy.lyricsCanvasFontScale(
            paneHeight: lyrics.lyricsPaneHeight - pane.top, isExpandedCanvas: isExpandedCanvas
        )
    }
}

/// 播放页背景最底下那层纯色。转屏的前半程，系统转的窗口还是旧方向的大小，新版面没铺到的那一大块只露出这一层
/// （色场、封面和按钮都不在那里），中性的浅灰或近黑看着像一侧黑了一会。横竖一翻就换成背景的大致颜色，转完再
/// 淡回去；平时它压在背景下面，换了看不出来。得是这一层本身换色：在它上面另盖一层同样大小的颜色，转屏时露出来的
/// 仍是它。
struct NowPlayingRotationTintedBase: View {
    let base: Color
    /// 转屏时换上的颜色：背景的大致颜色。
    let rotationFill: Color

    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLandscape: Bool?
    @State private var showsRotationFill = false
    @State private var settleTask: Task<Void, Never>?
    #endif

    var body: some View {
        #if os(iOS)
        (showsRotationFill ? rotationFill : base)
            .onGeometryChange(for: Bool.self) { proxy in
                proxy.size.width > proxy.size.height
            } action: { landscape in
                let previous = isLandscape
                isLandscape = landscape
                guard scenePhase == .active, let previous, previous != landscape else { return }
                // 尺寸是在系统转屏的动画里变的，这时换色会被一起做成整段转屏那么长的渐变，转完才换到位。
                // 放到下一轮主队列，出了那段动画，一下子换过去。
                DispatchQueue.main.async { beginRotationFill() }
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                resetRotationFill()
            }
            .onDisappear { resetRotationFill() }
        #else
        base
        #endif
    }

    #if os(iOS)
    private func resetRotationFill() {
        settleTask?.cancel()
        settleTask = nil
        if showsRotationFill { showsRotationFill = false }
    }
    private func beginRotationFill() {
        #if DEBUG
        // 取证录屏对照用：`PRIMUSE_DEBUG_ROTATION_FILL=0` 照旧露出中性底色。
        if ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_ROTATION_FILL"] == "0" { return }
        #endif
        settleTask?.cancel()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { showsRotationFill = true }
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { showsRotationFill = false }
        }
    }
    #endif
}

#if os(iOS)
struct NowPlayingLandscapeFullscreenObserver: View {
    private struct ObservedInput: Equatable {
        let isSceneActive: Bool
        let layoutMode: NowPlayingPlayerLayoutMode
    }

    let layoutMode: NowPlayingPlayerLayoutMode
    let isSceneActive: Bool
    let isPlayerDormant: Bool
    let enteredFullscreenForLandscape: Bool
    let onAction: (NowPlayingLandscapeFullscreenAction) -> Void

    @State private var tracker = NowPlayingLandscapeFullscreenTracker()
    @State private var settleTask: Task<Void, Never>?

    private var observedInput: ObservedInput {
        ObservedInput(isSceneActive: isSceneActive, layoutMode: layoutMode)
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                tracker.observeInitial(isSceneActive: isSceneActive, mode: layoutMode)
            }
            .onChange(of: isPlayerDormant) { _, dormant in
                settleTask?.cancel()
                settleTask = nil
                if dormant {
                    tracker.reset()
                } else {
                    tracker.observeInitial(isSceneActive: isSceneActive, mode: layoutMode)
                }
            }
            .onChange(of: observedInput) { _, next in
                let now = ProcessInfo.processInfo.systemUptime
                let action = tracker.update(
                    isSceneActive: next.isSceneActive,
                    mode: next.layoutMode,
                    enteredFullscreenForLandscape: enteredFullscreenForLandscape,
                    now: now
                )
                if action != .none {
                    onAction(action)
                }
                rescheduleSettle(now: now)
            }
            .onDisappear {
                settleTask?.cancel()
                settleTask = nil
            }
    }

    private func rescheduleSettle(now: TimeInterval) {
        settleTask?.cancel()
        guard let delay = tracker.nextSettleDelay(now: now) else {
            settleTask = nil
            return
        }
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            let currentNow = ProcessInfo.processInfo.systemUptime
            let action = tracker.settleIfNeeded(
                currentMode: layoutMode,
                enteredFullscreenForLandscape: enteredFullscreenForLandscape,
                now: currentNow
            )
            if action != .none {
                onAction(action)
            }
            rescheduleSettle(now: currentNow)
        }
    }
}
#endif

extension NowPlayingView {
    var isStandardLyricsVisible: Bool {
        #if os(iOS)
        if carouselState.canOpenLyricsPage, usesMinimalLyricsControls, !showLyrics {
            return carouselState.settledPage == .panel(.lyrics)
        }
        #endif
        return showLyrics
    }

    func selectSidePane(_ tab: NowPlayingSidePaneTab) {
        applySidePaneTransition(collapsedPaneMemory.openSidePane(
            tab: tab, wasSidePaneHidden: sidePaneHidden, prefersMinimalLyrics: prefersMinimalLyrics,
            currentlyShowingLyrics: showLyrics, canHideSidePane: foldPosture != .book
        ))
    }

    func toggleSidePane() {
        if sidePaneVisible, foldPosture == .book { return }
        applySidePaneTransition(collapsedPaneMemory.toggleSidePane(
            isSidePaneVisible: sidePaneVisible, currentTab: sidePaneTab, prefersMinimalLyrics: prefersMinimalLyrics,
            currentlyShowingLyrics: showLyrics, offersComments: commentControlAvailable, isSpokenWord: usesSpokenWordTransport
        ))
    }

    func closeSidePane(explicitlyClosingLyrics: Bool = false) {
        guard foldPosture != .book else { return }
        applySidePaneTransition(collapsedPaneMemory.closeSidePane(
            currentTab: sidePaneTab, prefersMinimalLyrics: prefersMinimalLyrics, currentlyShowingLyrics: showLyrics,
            isSpokenWord: usesSpokenWordTransport, explicitlyClosingLyrics: explicitlyClosingLyrics
        ))
    }

    private func applySidePaneTransition(_ transition: NowPlayingCollapsedPaneLyricsMemory.Transition) {
        withAnimation(standardLyricsAnimation) {
            sidePaneHidden = transition.sidePaneHidden
            sidePaneShowsComments = transition.showsComments
            showLyrics = transition.showsLyrics
            isLyricsImmersive = false
            isLyricsChromeCollapsed = false
        }
    }

    var minimalLyricsActions: [NowPlayingMinimalLyricsSlot: NowPlayingControlAction] {
        guard !usesSpokenWordTransport else { return [:] }
        let coverHeader = NowPlayingControlLayoutCache.layout(
            for: controlLayoutStorage, hidesOrientation: !orientationControlAvailable
        ).action(in: .header)
        var actions = lyricsPageControls.minimalActions(header: coverHeader)
        if !orientationControlAvailable { actions = actions.filter { $0.value != .orientation } }
        if !commentControlAvailable { actions = actions.filter { $0.value != .comments } }
        return actions
    }

    func minimalLyricsHeaderActions(usesToolColumn: Bool) -> [NowPlayingControlAction] {
        let slots: [NowPlayingMinimalLyricsSlot] = usesToolColumn ? [.topPrimary] : [.topSecondary, .topPrimary]
        let actions = minimalLyricsActions
        return slots.compactMap { actions[$0] }
    }

    func minimalLyricsToolActions(includesTopPrimary: Bool) -> [NowPlayingControlAction] {
        let slots: [NowPlayingMinimalLyricsSlot] = includesTopPrimary
            ? [.topPrimary, .bottomPrimary, .bottomSecondary]
            : [.bottomPrimary, .bottomSecondary]
        let actions = minimalLyricsActions
        return slots.compactMap { actions[$0] }
    }

    @ViewBuilder func minimalLyricsHeaderButtons(usesToolColumn: Bool) -> some View {
        ForEach(minimalLyricsHeaderActions(usesToolColumn: usesToolColumn), id: \.self) { action in
            controlButton(action, style: .header)
        }
    }

    func minimalLyricsFooter(usesToolColumn: Bool, bottom: CGFloat) -> some View {
        NowPlayingMinimalLyricsFooter(bottom: bottom, usesToolColumn: usesToolColumn) {
            transportPlayButton(diameter: 44).buttonStyle(.plain)
        } tools: {
            minimalLyricsTools(size: 44)
        }
    }

    @ViewBuilder func minimalLyricsTools(
        size: CGFloat, includesPlay: Bool = false, includesTopPrimary: Bool = false
    ) -> some View {
        if includesPlay {
            NowPlayingBarColumnPlayButton(appearance: appearance, size: size)
        }
        ForEach(minimalLyricsToolActions(includesTopPrimary: includesTopPrimary), id: \.self) { action in
            controlButton(action, style: .column(size))
        }
        NowPlayingLazyMenu {
            buildMoreMenu(columnOverflow: .init(), controlSurface: nil, offersImmersiveArtworkToggle: false, lyricsOnly: true)
        } label: {
            NowPlayingBarColumnIcon(symbol: "text.bubble", appearance: appearance, size: size)
        }
        .accessibilityLabel(Text("lyrics_settings_title"))
        .accessibilityIdentifier("nowPlaying.lyrics.display")
    }

    func updateFoldPosture(_ posture: NowPlayingFoldPosture) {
        let wasHostingTabletop = hostsTabletopPane
        foldPosture = posture
        if posture != .tabletop { tabletopPaneOpensEmpty = false }
        if !wasHostingTabletop, hostsTabletopPane {
            handoffSheetsToInlinePane(.tabletop)
        }
    }

    func updateTabletopPaneOffered(_ offered: Bool) {
        let wasHostingTabletop = hostsTabletopPane
        tabletopPaneOffered = offered
        if !wasHostingTabletop, hostsTabletopPane {
            handoffSheetsToInlinePane(.tabletop)
        }
    }

    func handoffSheetsToInlinePane(_ destination: NowPlayingInlinePaneDestination) {
        guard let handoff = NowPlayingInlinePaneHandoff.resolve(
            destination: destination,
            isQueueSheetPresented: showQueue,
            isChapterSheetPresented: showChapterList,
            isSpokenWord: usesSpokenWordTransport,
            isMusicVideo: player.isMusicVideoPlaybackActive,
            isFullscreenPlayerPresented: isFullscreenPlayerPresented
        ) else { return }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if handoff.dismissesQueueSheet {
                showQueue = false
                rackSheet.size = .zero
            }
            if handoff.dismissesChapterSheet {
                showChapterList = false
            }
            if handoff.opensSplitPane {
                collapsedPaneMemory.clearCollapsedOrigin()
                sidePaneHidden = false
            }
            if handoff.opensTabletopPane {
                tabletopPaneHidden = false
                if handoff.opensEmptyTabletopPane {
                    tabletopPaneOpensEmpty = true
                }
            }
            if let showsLyrics = handoff.showsLyrics {
                showLyrics = showsLyrics
            }
            if let showsComments = handoff.showsComments {
                sidePaneShowsComments = showsComments
            }
            if handoff.resetsLyricsPresentation {
                isLyricsImmersive = false
                isLyricsChromeCollapsed = false
            }
        }
    }

    func applyLandscapeFullscreenAction(_ action: NowPlayingLandscapeFullscreenAction) {
        guard isPhoneCanvas else { return }
        switch action {
        case .none:
            return
        case .enterFullscreen:
            guard entersFullscreenInLandscape,
                  !isFullscreenPlayerPresented, !isLyricsImmersive, !showKaraoke,
                  player.currentSong != nil,
                  !player.isMusicVideoPlaybackActive, !player.isLiveRadio, !usesSpokenWordTransport,
                  isPresentationSettled, isPresentationActive, !surfaceMotion.isDismissing,
                  !hasBlockingNowPlayingPresentation
            else { return }
            lyricsVisibleBeforeLandscapeFullscreen = showLyrics
            #if os(iOS)
            if !presentCarouselLandscapeFullscreen() { presentImmersiveLyrics() }
            #else
            presentImmersiveLyrics()
            #endif
            enteredFullscreenForLandscape = true
        case .exitLandscapeFullscreen:
            guard enteredFullscreenForLandscape else { return }
            enteredFullscreenForLandscape = false
            #if os(iOS)
            dismissCarouselLandscapeFullscreen()
            #endif
            if isFullscreenPlayerPresented {
                dismissFullscreenPlayer()
            } else if isLyricsImmersive {
                dismissImmersiveLyrics()
                if !lyricsVisibleBeforeLandscapeFullscreen { setStandardLyricsVisible(false) }
            }
        }
    }

    #if os(iOS)
    /// 打开了「转横屏自动进全屏」、停在转轮某一面上时,转横屏去那一面的全屏。停在播放器上返回 false,照原来的走。
    func presentCarouselLandscapeFullscreen() -> Bool {
        guard usesPlayerCarousel else { return false }
        let page = carouselState.currentOrSuspendedPage
        guard page != .player,
              let destination = NowPlayingCarouselFullscreenPolicy.landscapeDestination(
                for: page,
                entersFullscreenInLandscape: entersFullscreenInLandscape,
                karaokeAvailable: carouselCardSettings.visibleCards(on: .stage, in: carouselCardContext).contains(.karaoke),
                hasAlbum: currentAlbum != nil,
                hasArtist: currentArtist != nil && onOpenArtist != nil
              ) else { return false }
        carouselState.landscapeDestination = destination
        presentCarouselFullscreen(from: page)
        carouselState.restoresFaceAfterImmersiveLyrics = false
        return true
    }

    /// 转回竖屏:收起转横屏时开的卡拉 OK 全屏或专辑页。全屏效果与全屏歌词由原来那段收;转轮能转了就回到那一面。
    func dismissCarouselLandscapeFullscreen() {
        guard let destination = carouselState.landscapeDestination else { return }
        carouselState.landscapeDestination = nil
        switch destination {
        case .karaokeStage:
            showKaraoke = false
            cancelPendingKaraokePresentation()
        case .albumPage: presentedAlbum = nil
        default: break
        }
    }

    /// 从某一面进的原生全屏歌词退出了:收起歌词,转轮就能转回那一面。
    func restoreCarouselAfterImmersiveLyrics() {
        guard carouselState.restoresFaceAfterImmersiveLyrics else { return }
        carouselState.restoresFaceAfterImmersiveLyrics = false
        if showLyrics { setStandardLyricsVisible(false) }
    }
    #endif

    /// iPad 横屏的音乐:平时(左栏封面与控件、右栏歌词)和打开歌词(歌词铺满整页)是 `wideLandscapeLayout` 同一棵树,
    /// 打开、收起时歌词列表不拆掉重建,只换位置。有声内容的右栏是目录,打开文字稿照旧换成 `standardLandscapeLyricsLayout`。
    static func retainsWideLyricsTree(_ landscapeMode: NowPlayingLandscapeMode, layout: NowPlayingPlayerLayoutMode, spokenWord: Bool) -> Bool {
        layout == .wideLandscape && !spokenWord
            && (landscapeMode == .none || landscapeMode == .standardLyrics)
    }

    /// iPad 横屏歌词栏的位置。平时在右栏:左栏半宽再加 1 点分隔线之后,顶端跟左栏 grabber 对齐;铺满时左右各留一成宽
    /// (至少 72,且躲开安全区),顶上给胶囊、下面给浮着的控制条让出位置。
    static func wideLyricsInsets(width: CGFloat, safeInsets: EdgeInsets, topSafeArea: CGFloat, expanded: Bool) -> EdgeInsets {
        guard expanded else {
            return EdgeInsets(
                top: topSafeArea + 21,
                leading: width / 2 + 1,
                bottom: max(24, safeInsets.bottom),
                trailing: safeInsets.trailing
            )
        }
        let side = max(72, width * 0.10)
        return EdgeInsets(
            top: topSafeArea + 56,
            leading: max(side, safeInsets.leading + 18),
            bottom: safeInsets.bottom + 88,
            trailing: max(side, safeInsets.trailing + 18)
        )
    }
}

/// iPad 横屏打开、收起歌词时那一份歌词列表的交接:栏的位置一下子到位,列表不随弹簧逐帧重排(同常驻歌词的做法);
/// 只在合成器上按常驻歌词的节奏从透明淡进来,和左栏、胶囊的淡入淡出搭成一次交叉淡化。只在开关那一下跑,平时不动。
struct NowPlayingWideLyricsHandoff: ViewModifier {
    let expanded: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .transaction { $0.animation = nil }
            .keyframeAnimator(initialValue: 1.0, trigger: expanded) { view, opacity in
                view.opacity(opacity)
            } keyframes: { _ in
                MoveKeyframe(0.0)
                LinearKeyframe(0.0, duration: reduceMotion ? 0 : NowPlayingLyricsHandoffAnimation.fadeInDelay)
                CubicKeyframe(1.0, duration: reduceMotion ? 0.16 : NowPlayingLyricsHandoffAnimation.fadeInDuration)
            }
    }
}
