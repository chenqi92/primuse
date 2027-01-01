#if os(tvOS) || TV_FOCUS_ROUTING_HARNESS
#if os(tvOS)
import SwiftUI
import UIKit
import PrimuseKit
#endif

// MARK: - Content focus routing

enum TVContentFocusTab: Equatable, Sendable {
    case library
    case sources
    case search
    case playlists
    case other
}

enum TVContentFocusTarget: Equatable, Sendable {
    case libraryDefault
    case sourcesPrimary
    case searchField
    case playlistsPrimary
}

struct TVContentFocusRequest: Equatable, Sendable {
    let id: Int
    let target: TVContentFocusTarget
}

/// 经典顶栏上按下键进入页面时,焦点落到这一页的哪里。
enum TVContentFocusRoutingPolicy {
    static func target(for tab: TVContentFocusTab) -> TVContentFocusTarget? {
        switch tab {
        case .library:
            return .libraryDefault
        case .sources:
            return .sourcesPrimary
        case .search:
            return .searchField
        case .playlists:
            return .playlistsPrimary
        case .other:
            return nil
        }
    }
}

struct TVContentFocusRoutingState: Equatable, Sendable {
    private(set) var latestRequest: TVContentFocusRequest?

    func requestID(for target: TVContentFocusTarget) -> Int {
        guard let latestRequest, latestRequest.target == target else { return 0 }
        return latestRequest.id
    }

    private var nextRequestID = 0
    private var keepsContentFocusActive = false

    mutating func moveDown(from tab: TVContentFocusTab) -> TVContentFocusRequest? {
        guard let target = TVContentFocusRoutingPolicy.target(for: tab) else {
            return nil
        }
        keepsContentFocusActive = true
        return issue(target)
    }

    mutating func contentDidAppear(in tab: TVContentFocusTab) -> TVContentFocusRequest? {
        guard keepsContentFocusActive else { return nil }
        guard let target = TVContentFocusRoutingPolicy.target(for: tab) else {
            latestRequest = nil
            return nil
        }
        return issue(target)
    }

    mutating func returnToTabs() {
        keepsContentFocusActive = false
        latestRequest = nil
    }

    private mutating func issue(_ target: TVContentFocusTarget) -> TVContentFocusRequest {
        nextRequestID &+= 1
        let request = TVContentFocusRequest(id: nextRequestID, target: target)
        latestRequest = request
        return request
    }
}

#if os(tvOS)
#if DEBUG
/// 模拟器截图路由。环境变量适合首次启动，`-TVScreen <name>`/UserDefaults
/// 可跨 tvOS 场景恢复稳定生效，避免连续重启时系统复用上一页。
enum TVDebugLaunch {
    static var screen: String? {
        ProcessInfo.processInfo.environment["TV_SCREEN"]
            ?? UserDefaults.standard.string(forKey: "TVScreen")
    }

    /// 选目录页(TV_SCREEN=scan)截图用的预置勾选,多条用 | 分隔;空串表示
    /// 什么都没勾。不设时照常回填源里已存的目录。
    static var scanPreset: [String]? {
        ProcessInfo.processInfo.environment["TV_SCAN_PRESET"].map {
            $0.split(separator: "|").map(String.init)
        }
    }

    /// 选目录页截图用:打开后直接进入这个子目录(看「整个文件夹」行)。
    static var scanOpenPath: String? {
        guard let path = ProcessInfo.processInfo.environment["TV_SCAN_OPEN"],
              !path.isEmpty, path != "/" else { return nil }
        return path
    }
}
#endif

/// tvOS 根布局。一级导航两套二选一(`TVNavigationStyle`):经典的自绘顶栏(Apple TV / Apple Music for tvOS 风)
/// 和 tvOS 26 起的系统侧栏。播放页不是一页,由此刻最上层的全屏页盖上来(`TVPlayerPresentationCenter`)。
/// 两套外壳共用这里的状态、各页的内容,以及外壳之外的弹层与修饰器:设置、验证码与证书确认、换样式提示、
/// 曲库进度、播放页的根宿主、遥控快捷。换样式时只换外壳这一层,这些都不拆。
struct TVRoot: View {
    /// 默认顺序与 iPhone / iPad / Mac 一致:首页、音乐、电台、有声,再是电视端自己的几页。
    /// 电台没有台、有声没有内容时这两页不出现(`isTabAvailable(_:)`);
    /// 用户还能在设置里调顺序、关掉某几页(`TVTabBarConfiguration`)。
    typealias Tab = TVTabBarItem

    @Environment(TVStore.self) private var store
    @State private var tab: Tab
    @AppStorage(TVTabBarConfiguration.storageKey) private var tabBarConfigurationRawValue = ""
    /// 导航样式的存盘值;没存过是 nil。设置里的导航样式行、换样式提示都写它。
    @AppStorage(TVNavigationStyle.storageKey) private var storedNavigationStyle: String?
    /// 这次启动怎么定导航样式。
    private let navigation: TVNavigationLaunch
    /// 这次启动的决定;固定样式(测试、预览)时是 nil。
    @State private var launchDecision: TVNavigationStylePolicy.Decision?
    /// 此刻画的是哪一套外壳。存盘值变了由 `swapShell(to:)` 换过来。
    @State private var shellStyle: TVNavigationStyle
    /// 正在换外壳:旧外壳先禁用、交出焦点。
    @State private var isSwappingShell = false
    /// 侧栏里选中的是「设置」(它不是 `TVTabBarItem`)。
    @State private var sidebarShowsSettings = false
    @State private var stylePrompt: TVLaunchStylePrompt?
    private var showsStylePrompt: Bool { stylePrompt != nil }
    /// 被用户关掉的页也可能被带过去(设置里的「资料库 / 歌单 / 音乐源」)。停在那一页期间
    /// 顶栏临时把它放回原位,离开就收起。
    @State private var transientTab: Tab?
    /// 用户把电台 / 有声排在最前面:冷启动时它们要等内容载入才出现,先停在第一个
    /// 不看内容的页,内容一到、用户还没动过就切过去。
    @State private var pendingLaunchTab: Tab?
    @State private var libraryFilter: TVLibraryView.Filter = .albums
    /// 资料库网格上次停在哪张卡片、文件夹停在哪一层;经典顶栏换页签再回来时由它恢复。
    @State private var libraryBrowseMemory = TVLibraryBrowseMemory()
    /// 首页:关掉专辑页时焦点回到的卡片,和跨换页复用的推荐。
    @State private var homeBrowseMemory = TVHomeBrowseMemory()
    /// 搜索页的查询词、结果与焦点;换页签回来不丢。
    @State private var searchMemory = TVSearchMemory()
    /// 有声页、播客页、电台页:换页签回来时的展开状态与文件夹筛选,关掉章节页、节目页后焦点回到的卡片。
    @State private var spokenWordMemory = TVSpokenWordReturnMemory()
    @State private var podcastMemory = TVPodcastReturnMemory()
    @State private var radioMemory = TVRadioReturnMemory()
    #if DEBUG
    /// 截图路由指定的是电台 / 有声页,但曲库和电台还在载入:等内容出现后再切过去,
    /// 否则会因为「这一页暂时不该显示」被送回首页。
    @State private var debugPendingSpaceTab: Tab?
    #endif
    @State private var showSettings = false
    @State private var showQueue = false
    @State private var showOptions = false
    @State private var libraryFocusRequest = 0
    @State private var sourcesFocusRequest = 0
    @State private var searchFocusRequest: TVContentFocusRequest?
    @State private var contentFocusRouting = TVContentFocusRoutingState()
    @State private var tabFocusRequest = 0
    @State private var isTabBarFocused = true
    @State private var suppressesFocusDrivenTabSelection = false
    @State private var modalFocusRecoveryGeneration = 0
    @State private var hasChildModalPresentation = false
    @State private var isModalPresentationActive = false
    @State private var wasModalOpenedFromTabBar = false
    /// 这一次播放页是从经典顶栏的迷你播放器打开的:关掉时按「从顶栏打开的弹层」收尾,焦点留在迷你播放器上。
    @State private var isPlayerOpenedFromTabBar = false
    @State private var certificateTrustStore = TVServerCertificateTrustStore.shared

    init(navigation: TVNavigationLaunch = .fixed(.classic)) {
        self.navigation = navigation
        let defaults = UserDefaults.standard
        let configuration = TVTabBarConfiguration.decode(
            defaults.string(forKey: TVTabBarConfiguration.storageKey) ?? ""
        )
        let decision = navigation.decision(defaults: defaults)
        let style = navigation.resolvedStyle(
            stored: defaults.string(forKey: TVNavigationStyle.storageKey),
            decision: decision
        )
        _launchDecision = State(initialValue: decision)
        _shellStyle = State(initialValue: style)
        let launch = configuration.launchTabs(for: style)
        if let pending = launch.pending {
            _pendingLaunchTab = State(initialValue: pending)
        }
        let initialTab: Tab
        #if DEBUG
        // 截图预览用:SIMCTL_CHILD_TV_SCREEN=<tab> 直接进入指定页。
        // 电台三页(radioHome / radioAdd / radioLibrary)配合 TV_DEMO_RADIO=1 注入演示电台。
        switch TVDebugLaunch.screen {
        case "library", "albumDetail", "libraryIndex":
            initialTab = .library
        case "folderRescan":
            initialTab = .library
            _libraryFilter = State(initialValue: .folders)
        case "radio", "radioLibrary":
            initialTab = .home
            _debugPendingSpaceTab = State(initialValue: .radio)
        case "spokenWord":
            initialTab = .home
            _debugPendingSpaceTab = State(initialValue: .spokenWord)
        case "podcasts", "podcastShow", "podcastDiscover", "podcastPlay": initialTab = .podcasts
        case "radioHome", "radioAdd": initialTab = .home
        case "playlists": initialTab = .playlists
        case "sources", "sourcePicker", "sourceForm", "credentials", "otp", "scan", "recycleBin",
             "googleDriveAccessChange", "cloudCompanionAuth", "localRemovals", "palveniConnect",
             "signInAgain":
            initialTab = .sources
        case "search": initialTab = .search
        default: initialTab = launch.landing
        }
        #else
        initialTab = launch.landing
        #endif
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        shell
            .disabled(isSwappingShell)
            .overlay { TVCatalogProgressOverlay() }
            // 第一次有了资料库里自己下载的播客:默认收着的播客页亮出来一次。这些文件原先在有声页,
            // 归到播客以后页面还收着的话,看起来就是丢了。之后再关掉就照用户的来。
            .onChange(of: !store.hasLocalPodcastSongs, initial: true) { _, isEmpty in
                guard !isEmpty else { return }
                let key = "primuse.tv.podcastsRevealedForLocalFiles.v1"
                guard !UserDefaults.standard.bool(forKey: key) else { return }
                UserDefaults.standard.set(true, forKey: key)
                var configuration = tabBarConfiguration
                guard !configuration.isShown(.podcasts) else { return }
                configuration.setShown(true, for: .podcasts)
                tabBarConfigurationRawValue = configuration.encoded()
            }
            .onChange(of: isSearchSelected) { _, selected in
                if !selected, SearchReopenBehavior.load() == .clear { searchMemory = TVSearchMemory() }
            }
            .onChange(of: rootModalPresentationCount) { _, count in
                modalActivityChanged(count > 0 || hasChildModalPresentation)
            }
            // 电台删空 / 有声内容没了 / 在设置里关掉了:那一页从顶栏(侧栏)消失,停在上面就回到第一页。
            .onChange(of: visibleTabs) { _, tabs in visibleTabsChanged(tabs) }
            .onChange(of: tab) { _, newTab in
                pendingLaunchTab = nil
                transientTab = tabBarConfiguration.isShown(newTab) ? nil : newTab
            }
            .onAppear {
                if !tabBarConfiguration.isShown(tab) { transientTab = tab }
                applyLaunchDecision()
            }
            .onChange(of: resolvedNavigationStyle) { _, style in
                swapShell(to: style)
            }
            .tvFullScreenCover(isPresented: $showSettings) {
                TVSettingsView(onNavigate: navigate(to:)).environment(store)
            }
            .tvFullScreenCover(isPresented: $showQueue) {
                TVQueueView().environment(store)
            }
            .tvCardFullScreenCover(isPresented: $showOptions) {
                TVOptionsView().environment(store)
            }
            .tvFullScreenCover(item: $stylePrompt) { prompt in
                switch prompt {
                case .navigation: TVNavigationStylePrompt(onChoose: choosePromptStyle)
                case .home: TVHomeStylePicker(launch: true, onClose: { stylePrompt = nil }, defaults: store.defaults)
                }
            }
            .modifier(TVPlaybackPrompts(
                yieldsToPlayer: true,
                isSuppressed: showSettings || showQueue || showOptions || showsStylePrompt || hasChildModalPresentation
            ))
            .modifier(TVPlayerCoverHost())
            .modifier(TVPlayerDismissalObserver(
                isWatching: isPlayerOpenedFromTabBar,
                onDismissed: finishPlayerOpenedFromTabBar
            ))
            .modifier(TVRemoteTransportModifier(
                shortcutsEnabled: store.hasNowPlaying && rootModalPresentationCount == 0
                    && !hasChildModalPresentation && !isSearchSelected
                    && certificateTrustStore.pendingRequest == nil
                    && certificateTrustStore.pendingInsecureHTTPRequest == nil,
                playbackKeyboardShortcutsEnabled: store.hasNowPlaying && rootModalPresentationCount == 0 && !hasChildModalPresentation,
                searchKeyboardShortcutEnabled: rootModalPresentationCount == 0 && !hasChildModalPresentation
            ) { command in
                switch command {
                case .focusSearch:
                    navigate(to: .search)
                case .seek:
                    // 长按播放键:直达播放页,焦点在进度条;直播电台没有进度条,落在主按钮上。
                    guard store.hasNowPlaying else { return }
                    presentPlayer(focus: store.isLiveRadio || store.duration <= 0 ? .primary : .scrubber)
                default:
                    guard store.hasNowPlaying else { return }
                    store.performCommonTransportCommand(command)
                }
            })
            .task {
                await TVNavigationStylePromptGate.presentWhenReady(
                    defaults: store.defaults, navigation: launchDecision?.shouldPrompt,
                    ready: { canPromptForStyle }, present: { stylePrompt = $0 })
            }
            #if DEBUG
            .task { await runDebugLaunch() }
            #endif
    }

    // MARK: 两套外壳

    @ViewBuilder
    private var shell: some View {
        if shellStyle == .sidebar {
            sidebarShell
        } else {
            classicShell
        }
    }

    @ViewBuilder
    private var sidebarShell: some View {
        if #available(tvOS 26.0, *) {
            TVSidebarShell(
                pages: sidebarPages,
                selection: sidebarSelection,
                ownModalActive: hasChildModalPresentation || rootModalPresentationCount > 0,
                onOpenPlayer: { presentPlayer() },
                page: { content(for: $0) },
                settings: {
                    TVSettingsView(isEmbeddedInSidebar: true, onNavigate: navigate(to:))
                        .environment(store)
                }
            )
        } else {
            classicShell
        }
    }

    private var classicShell: some View {
        GeometryReader { _ in
            ZStack(alignment: .top) {
                TVColor.bg.ignoresSafeArea()

                // 顶栏叠在页面上方,各页自留顶栏高度(首页新风格让的是安全区,见 `TVTabBarClearance`)。
                TVTabContent(
                    selection: tab,
                    order: visibleTabs,
                    onDisplayed: { item in
                        guard item == tab,
                              let request = contentFocusRouting.contentDidAppear(in: focusRoutingTab(item)) else { return }
                        applyContentFocusRequest(request)
                    }
                ) { item in
                    content(for: item)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                TVTabBar(
                    active: tab,
                    tabs: visibleTabs,
                    onSelect: { selectTab($0) },
                    onContentDown: { item in
                        selectTab(item)
                        requestContentFocus(from: item)
                    },
                    focusRequest: tabFocusRequest,
                    allowsFocusDrivenSelection: !suppressesFocusDrivenTabSelection,
                    onFocusChanged: tabBarFocusChanged,
                    onSettings: { wasModalOpenedFromTabBar = true; showSettings = true },
                    showsMiniPlayer: true,
                    onOpenPlayer: openPlayerFromTabBar
                )
                .zIndex(1)
            }
        }
        // 焦点在页面里时按 Menu 先回到顶栏;已经在顶栏上时交给系统(回到主屏)。
        .modifier(TVReturnToTabsModifier(enabled: !isTabBarFocused) {
            ScreenIdleHoldController.shared.noteUserInteraction()
            returnFocusToTabs()
        })
    }

    /// 侧栏的选中项:页签之外还有「设置」;「正在播放」那一行由侧栏自己接走(只打开播放页)。
    private var sidebarSelection: Binding<TVSidebarSelection> {
        Binding(
            get: { sidebarShowsSettings ? .settings : .page(tab) },
            set: { selection in
                switch selection {
                case .page(let item):
                    sidebarShowsSettings = false
                    selectTab(item)
                case .settings:
                    pendingLaunchTab = nil
                    sidebarShowsSettings = true
                case .nowPlaying:
                    presentPlayer()
                }
            }
        )
    }

    // MARK: 导航样式

    private var resolvedNavigationStyle: TVNavigationStyle {
        navigation.resolvedStyle(stored: storedNavigationStyle, decision: launchDecision)
    }

    /// 把这次启动的决定写进存盘。第一帧已经按决定画了对的外壳,这里只落盘。
    private func applyLaunchDecision() {
        guard let decision = launchDecision else { return }
        if let style = decision.storesStyle, storedNavigationStyle == nil {
            storedNavigationStyle = style.rawValue
        }
        if decision.marksPrompted {
            UserDefaults.standard.set(true, forKey: TVNavigationStyle.promptedKey)
        }
    }

    /// 换一套外壳:旧外壳先禁用、交出焦点,下一拍不带动画地换掉(停着焦点的视图带着移除过渡退场会断言闪退,
    /// 见 10-17),换完 350ms 后请焦点引擎找回焦点。侧栏里正停在「设置」时换成经典:换完打开经典的设置封面,
    /// 人还在设置里。经典的设置封面挂在外壳之外,在里面换成侧栏时封面不关。
    private func swapShell(to style: TVNavigationStyle) {
        guard style != shellStyle, !isSwappingShell else { return }
        let reopensSettings = shellStyle == .sidebar && sidebarShowsSettings && style == .classic
        plog("TV navigation style \(shellStyle.rawValue)→\(style.rawValue)")
        isSwappingShell = true
        Task { @MainActor in
            await Task.yield()
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                shellStyle = style
                sidebarShowsSettings = false
                // 换进经典时焦点还不在顶栏上:等它真的进了顶栏,顶栏自己会报上来。
                isTabBarFocused = false
                isSwappingShell = false
            }
            if reopensSettings {
                try? await Task.sleep(for: .milliseconds(150))
                showSettings = true
            }
            try? await Task.sleep(for: .milliseconds(350))
            TVFocusRecovery.requestUpdateIfLost()
            // 换的这一会儿存盘又变了(连着切了两次):照最新的再换一次。
            if resolvedNavigationStyle != shellStyle { swapShell(to: resolvedNavigationStyle) }
        }
    }

    private var canPromptForStyle: Bool {
        UIApplication.shared.applicationState == .active
            && !TVPlayerPresentationCenter.shared.isPresented
            && rootModalPresentationCount == 0
            && !hasChildModalPresentation
            && !store.library.upgradeMigrationState.showsProgressUI
            && !TVNavigationStylePromptGate.windowHasPresentation
    }

    /// 提示里选了一种(按 Menu 等于选经典):写存盘、记成问过、关掉提示。换外壳由 `swapShell(to:)` 接着做。
    private func choosePromptStyle(_ style: TVNavigationStyle) {
        UserDefaults.standard.set(true, forKey: TVNavigationStyle.promptedKey)
        storedNavigationStyle = style.rawValue
        stylePrompt = nil
    }

    // MARK: 播放页

    /// 打开播放页:由此刻最上层的全屏页弹出(见 `TVPlayerPresentationCenter`)。各页开播后都调它。
    private func presentPlayer(focus: TVPlayerInitialFocus = .primary) {
        TVPlayerPresentationCenter.shared.present(focus: focus)
    }

    /// 经典顶栏的迷你播放器:按「从顶栏打开的弹层」处理(压住焦点换页),关掉播放页时焦点留在迷你播放器上。
    private func openPlayerFromTabBar() {
        isPlayerOpenedFromTabBar = true
        wasModalOpenedFromTabBar = true
        modalActivityChanged(true)
        presentPlayer()
    }

    /// 迷你播放器打开的播放页关掉了。等覆盖层收完、焦点回到迷你播放器上再放开「焦点即换页」:
    /// 不然焦点回来的那一下会被当成从内容进顶栏,纠正到当前页签上。焦点由系统放回,这里不动它。
    private func finishPlayerOpenedFromTabBar() {
        isPlayerOpenedFromTabBar = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            modalActivityChanged(false, restoresContentFocus: false)
        }
    }

    #if DEBUG
    private func runDebugLaunch() async {
        switch TVDebugLaunch.screen {
        case "nowPlaying", "playerShelf", "nowPlayingArtist":
            await waitForDemoContent(requireAlbum: true)
            if let album = store.albums.first { store.play(album: album) }
            presentPlayer()
        case "nowPlayingDemo":   // 截图用:注入演示播放态+歌词,不走真实播放
            await waitForDemoContent()
            await store.loadDemoNowPlaying()
            presentPlayer()
        case "lyricsTranslationDemo":
            await waitForDemoContent()
            if await store.loadLyricsTranslationDemo() {
                presentPlayer()
            }
        case "nowPlayingSongArtwork":
            await waitForDemoContent()
            if await store.loadDemoNowPlaying(preferSongArtwork: true) {
                presentPlayer()
            }
        case "queue":
            await waitForDemoContent()
            await store.loadDemoNowPlaying()
            showQueue = true
        case "options":
            await waitForDemoContent()
            await store.loadDemoNowPlaying()
            showOptions = true
        case "immersivePlayer", "immersivePicker":
            // TV_DEBUG_PLAY:真的放第一张专辑,量全屏效果和选择器在播放时的负载;
            // 不设时只注入演示播放态(不出声、舞台不动)。
            if ProcessInfo.processInfo.environment["TV_DEBUG_PLAY"] != nil {
                await waitForDemoContent(requireAlbum: true)
                if let album = store.albums.first { store.play(album: album) }
            } else {
                await waitForDemoContent()
                await store.loadDemoNowPlaying()
            }
            presentPlayer()
        case "settings", "effectPicker", "themePicker", "playerBackdrop", "diagnostics", "scrobble":
            // 侧栏里设置是一页:选中它,落到哪一类、开哪个子页由设置页自己处理。
            if shellStyle == .sidebar {
                sidebarShowsSettings = true
            } else {
                showSettings = true
            }
        case "libraryAnchor":
            // 模拟「回到资料库 → 按下键」:资料库在记住第 42 张专辑之后才建出来。
            await waitForDemoContent(requireAlbum: true)
            guard !store.albums.isEmpty else { break }
            libraryBrowseMemory.albumID = store.albums[min(41, store.albums.count - 1)].id
            navigate(to: .library)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            requestContentFocus(from: .library)
        case "radio", "radioLibrary", "spokenWord":
            if let pending = debugPendingSpaceTab, visibleTabs.contains(pending) {
                debugPendingSpaceTab = nil
                navigate(to: pending)
            }
        default: break
        }
    }

    private func waitForDemoContent(requireAlbum: Bool = false) async {
        if TVDebugLaunch.screen == "immersivePlayer",
           ProcessInfo.processInfo.environment["TV_IMMERSIVE_EFFECT"] != nil {
            return
        }
        var tries = 0
        while (requireAlbum ? store.visibleAlbumCount == 0 : store.musicSongCount == 0) && tries < 25 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            tries += 1
        }
    }
    #endif

    // MARK: 各页

    @ViewBuilder
    private func content(for item: Tab) -> some View {
        switch item {
        case .home:
            TVHomeView(
                browseMemory: homeBrowseMemory,
                onReturnToTabs: returnFocusToTabs,
                openPlayer: { presentPlayer() },
                openRadioLibrary: { navigate(to: .radio) },
                openSongsLibrary: { libraryFilter = .songs; navigate(to: .library) },
                onModalPresentationChanged: childModalPresentationChanged
            )
            .environment(\.tvHomeCanRotate, tab == .home && !sidebarShowsSettings
                         && rootModalPresentationCount == 0 && !hasChildModalPresentation)
        case .library:
            TVLibraryView(
                openPlayer: { presentPlayer() },
                onReturnToTabs: returnFocusToTabs,
                onModalActivityChanged: childModalActivityChanged,
                filter: $libraryFilter,
                focusRequest: libraryFocusRequest,
                browseMemory: libraryBrowseMemory
            )
        case .radio:
            TVRadioPageView(
                openPlayer: { presentPlayer() },
                onModalActivityChanged: childModalActivityChanged,
                onModalPresentationChanged: childModalPresentationChanged,
                memory: radioMemory
            )
        case .spokenWord:
            TVSpokenWordView(
                openPlayer: { presentPlayer() },
                onModalActivityChanged: childModalPresentationChanged,
                memory: spokenWordMemory
            )
        case .podcasts:
            TVPodcastsView(
                openPlayer: { presentPlayer() },
                onModalActivityChanged: childModalPresentationChanged,
                memory: podcastMemory
            )
        case .playlists:
            TVPlaylistsView(
                focusRequest: contentFocusRouting.requestID(for: .playlistsPrimary),
                openPlayer: { presentPlayer() },
                onModalPresentationChanged: childModalPresentationChanged
            )
        case .sources:
            TVSourcesView(focusRequest: sourcesFocusRequest, onModalActivityChanged: childModalActivityChanged)
        case .search:
            TVSearchView(
                openPlayer: { presentPlayer() },
                focusRequest: searchFocusRequest,
                onModalActivityChanged: childModalActivityChanged,
                memory: searchMemory, onReturnToTabs: returnFocusToTabs
            ).id(ObjectIdentifier(searchMemory))
        }
    }

    private var tabBarConfiguration: TVTabBarConfiguration {
        TVTabBarConfiguration.decode(tabBarConfigurationRawValue)
    }

    /// 顶栏上出现哪些页、什么顺序:按用户在设置里的排法,电台、有声只在有内容时出现;
    /// 被带到一个关掉的页时,临时把它插回用户顺序里的位置。
    private var visibleTabs: [Tab] {
        let configuration = tabBarConfiguration
        var tabs = configuration.visibleItems(isAvailable: isTabAvailable)
        if let transientTab, !tabs.contains(transientTab), isTabAvailable(transientTab) {
            let rank = { (item: Tab) in configuration.order.firstIndex(of: item) ?? 0 }
            let insertAt = tabs.firstIndex { rank($0) > rank(transientTab) } ?? tabs.endIndex
            tabs.insert(transientTab, at: insertAt)
        }
        return tabs
    }

    /// 侧栏里搜索、设置之外的页:搜索固定在最上面,不看「顶栏菜单」里的显隐。
    private var sidebarPages: [Tab] {
        visibleTabs.filter { $0 != .search }
    }

    private func isTabAvailable(_ item: Tab) -> Bool {
        switch item {
        case .radio: return !store.radioStations.isEmpty
        case .spokenWord: return store.hasSpokenWordSongs
        default: return true
        }
    }

    private var isSearchSelected: Bool {
        tab == .search && !(shellStyle == .sidebar && sidebarShowsSettings)
    }

    private func visibleTabsChanged(_ tabs: [Tab]) {
        #if DEBUG
        if let pending = debugPendingSpaceTab, tabs.contains(pending) {
            debugPendingSpaceTab = nil
            navigate(to: pending)
            return
        }
        #endif
        if let pending = pendingLaunchTab, tabs.contains(pending) {
            pendingLaunchTab = nil
            // 侧栏里用户已经去了设置:不再把人带走。
            guard !sidebarShowsSettings else { return }
            navigate(to: pending)
            // 焦点还停在顶栏原来那一项上:跟着挪过去,免得横移时又把页切回去。
            if shellStyle == .classic, isTabBarFocused { tabFocusRequest &+= 1 }
            return
        }
        if shellStyle == .sidebar {
            // 侧栏里搜索一直在。
            if tab != .search, !tabs.contains(tab) { navigate(to: sidebarPages.first ?? .search) }
        } else if !tabs.contains(tab) {
            tab = tabs.first ?? .library
        }
    }

    private func selectTab(_ item: Tab) {
        guard item != tab else { return }
        plog("TV navigation select \(tab.rawValue)→\(item.rawValue)")
        tab = item
    }

    /// 从代码换页(设置里的「资料库」、首页「全部电台」、那一页没了回第一页、冷启动内容到了、键盘搜索快捷、
    /// 调试路由)。侧栏里拿着焦点的那个视图跟着旧页没了,系统的 `TabView` 不会自己把焦点交给新页,
    /// 再按 Menu 就直接退出了 App:等新页建出来,再请焦点引擎从窗口重新找一次(Viozi `jump(to:)` 的实测)。
    private func navigate(to item: Tab) {
        sidebarShowsSettings = false
        selectTab(item)
        guard shellStyle == .sidebar else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            TVFocusRecovery.requestUpdateIfLost()
        }
    }

    private var rootModalPresentationCount: Int {
        [
            showSettings,
            showQueue,
            showOptions,
            showsStylePrompt,
            store.playbackAuthentication != nil,
            certificateTrustStore.pendingRequest != nil,
            certificateTrustStore.pendingInsecureHTTPRequest != nil,
        ].filter { $0 }.count
    }

    // MARK: 经典顶栏的焦点

    /// `restoresContentFocus` 为 false 时弹层关闭后不改焦点,只在收起期间压住顶栏的焦点换页 —— 焦点由弹出它的那一页自己放回。
    /// 侧栏里焦点由系统放回,不走这一套。
    private func modalActivityChanged(_ active: Bool, restoresContentFocus: Bool = true) {
        guard shellStyle == .classic else { return }
        if active && !isModalPresentationActive && isTabBarFocused {
            wasModalOpenedFromTabBar = true
        }
        isModalPresentationActive = active
        modalFocusRecoveryGeneration &+= 1
        let generation = modalFocusRecoveryGeneration
        suppressesFocusDrivenTabSelection = true
        guard !active else { return }
        let openedFromTabBar = wasModalOpenedFromTabBar
        wasModalOpenedFromTabBar = false

        Task { @MainActor in
            await Task.yield()
            guard generation == modalFocusRecoveryGeneration else { return }
            if restoresContentFocus {
                if openedFromTabBar {
                    contentFocusRouting.returnToTabs()
                    searchFocusRequest = nil
                    if !isTabBarFocused { returnFocusToTabs() }
                } else if TVContentFocusRoutingPolicy.target(for: focusRoutingTab(tab)) != nil {
                    requestContentFocus(from: tab)
                } else {
                    returnFocusToTabs()
                }
            }
            await Task.yield()
            guard generation == modalFocusRecoveryGeneration else { return }
            suppressesFocusDrivenTabSelection = false
        }
    }

    private func childModalActivityChanged(_ active: Bool) {
        hasChildModalPresentation = active
        modalActivityChanged(active || rootModalPresentationCount > 0)
    }

    /// 电台卡片的重命名 / 删除确认、首页的添加电台:关闭后焦点该回到原卡片或删掉那张的
    /// 邻居,这由那一页自己放。这里只登记弹层在不在(停掉播放快捷键、压住焦点换页),
    /// 关闭时不再把焦点送回顶栏或筛选行,否则会盖掉那一页放好的焦点。
    private func childModalPresentationChanged(_ active: Bool) {
        hasChildModalPresentation = active
        modalActivityChanged(
            active || rootModalPresentationCount > 0,
            restoresContentFocus: false
        )
    }

    private func requestContentFocus(from tab: Tab) {
        guard let request = contentFocusRouting.moveDown(from: focusRoutingTab(tab)) else { return }
        applyContentFocusRequest(request)
    }

    /// 回到顶栏。侧栏没有顶栏可回:只在焦点丢了的时候请系统找回。
    private func returnFocusToTabs() {
        guard shellStyle == .classic else {
            TVFocusRecovery.requestUpdateIfLost()
            return
        }
        contentFocusRouting.returnToTabs()
        searchFocusRequest = nil
        tabFocusRequest &+= 1
    }

    private func tabBarFocusChanged(_ focused: Bool) {
        isTabBarFocused = focused
        guard focused, !suppressesFocusDrivenTabSelection else { return }
        // A horizontal tab transition is still tab-bar navigation. Clear any
        // previous content route so a newly appeared page cannot reclaim focus
        // until the user explicitly moves down again.
        contentFocusRouting.returnToTabs()
        searchFocusRequest = nil
    }

    private func applyContentFocusRequest(_ request: TVContentFocusRequest) {
        switch request.target {
        case .libraryDefault:
            libraryFocusRequest = request.id
        case .sourcesPrimary:
            sourcesFocusRequest = request.id
        case .searchField:
            searchFocusRequest = request
        case .playlistsPrimary:
            // 歌单直接观察当前路由，返回顶栏时不保留可被重放的旧请求。
            break
        }
    }

    private func focusRoutingTab(_ tab: Tab) -> TVContentFocusTab {
        switch tab {
        case .library: return .library
        case .sources: return .sources
        case .search: return .search
        case .playlists: return .playlists
        default: return .other
        }
    }
}

/// 一级页之间的换页(经典顶栏):顶栏上横着换时新页从换过去的那一侧滑进来。
///
/// 旧页在换页那一刻就 `.disabled` 交出焦点、退出交互,只是在原地淡出,放完以后不带动画地拿掉。
/// 不能让停着焦点的页带着移除过渡退场:电视主线程忙时,异步渲染线程放完移出动画、等主线程拆视图,
/// 焦点更新量位置时顺手执行了这次移除,UIKit 会断言闪退(见 10-17 那次焦点断言)。
struct TVTabContent<Content: View>: View {
    let selection: TVRoot.Tab
    /// 顶栏上此刻的顺序,决定往哪边滑。
    let order: [TVRoot.Tab]
    var onDisplayed: (TVRoot.Tab) -> Void
    @ViewBuilder var content: (TVRoot.Tab) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var displayed: TVRoot.Tab
    @State private var retiring: TVRoot.Tab?
    @State private var transition: TVPageTransition = .none

    init(
        selection: TVRoot.Tab,
        order: [TVRoot.Tab],
        onDisplayed: @escaping (TVRoot.Tab) -> Void = { _ in },
        @ViewBuilder content: @escaping (TVRoot.Tab) -> Content
    ) {
        self.selection = selection
        self.order = order
        self.onDisplayed = onDisplayed
        self.content = content
        _displayed = State(initialValue: selection)
    }

    var body: some View {
        let mirrored = layoutDirection == .rightToLeft
        ZStack {
            ForEach(retiring.map { [$0, displayed] } ?? [displayed], id: \.self) { item in
                content(item)
                    // 过渡只作用于页面外壳，不把首次布局与内部内容更新一起插值。
                    .transaction { $0.animation = nil }
                    .modifier(TVTabBarClearance(item: item))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(TVPageMotion(
                        phase: item == displayed ? .shown : .leaving,
                        transition: transition,
                        mirrored: mirrored
                    ))
                    .disabled(item != displayed)
                    .allowsHitTesting(item == displayed)
                    .accessibilityHidden(item != displayed)
                    .zIndex(item == displayed ? 1 : 0)
                    .transition(.asymmetric(
                        insertion: .modifier(
                            active: TVPageMotion(phase: .arriving, transition: transition, mirrored: mirrored),
                            identity: TVPageMotion(phase: .shown, transition: transition, mirrored: mirrored)
                        ),
                        // 退场的页已经在原地淡没了,拿掉时不再放过渡(见上面的焦点断言)。
                        removal: .identity
                    ))
                    // 反向切回仍在淡出的页不会再触发 onAppear；恢复交互时也必须重发焦点。
                    .onChange(of: item == displayed, initial: true) { _, isDisplayed in
                        if isDisplayed { onDisplayed(item) }
                    }
            }
        }
        .onChange(of: selection) { _, next in
            guard next != displayed else { return }
            let kind = TVPageTransitionPolicy.transition(
                from: displayed,
                to: next,
                order: order,
                reduceMotion: reduceMotion
            )
            let animates = kind != .none
            var transaction = Transaction(animation: animates ? TVPageMotion.animation : nil)
            transaction.disablesAnimations = !animates
            withTransaction(transaction) {
                transition = kind
                retiring = animates ? displayed : nil
                displayed = next
            }
        }
        .task(id: displayed) {
            guard retiring != nil else { return }
            do { try await Task.sleep(for: TVPageMotion.retireAfter) } catch { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { retiring = nil }
        }
    }
}

/// 一页在换页过渡里的位置。
struct TVPageMotion: ViewModifier {
    enum Phase {
        /// 新页刚插进来时的起点。
        case arriving
        case shown
        /// 旧页退到的终点。
        case leaving
    }

    let phase: Phase
    let transition: TVPageTransition
    /// 从右往左排的语言里顶栏也是反的,滑动方向跟着反过来。
    let mirrored: Bool

    /// 先快后慢,新页很快就到位、最后轻轻停住。
    static let animation = Animation.timingCurve(0.22, 0.61, 0.36, 1, duration: 0.42)
    /// 旧页淡没以后再拿掉。
    static let retireAfter: Duration = .milliseconds(460)
    /// 顶栏上横着换页时新页滑进来的距离、旧页退开的距离。
    static let arrivingSlide: CGFloat = 72
    static let leavingSlide: CGFloat = 40
    /// 弹出的整页落回原位、播放页盖上来时的远近。
    static let depthScale: CGFloat = 0.045

    /// 页面里后到的整块内容(后台排好的专辑墙)出现时淡入、轻轻升起,不是一帧之内从空白跳出来。
    /// 动画跟着过渡走:内容由数据到位触发,不在任何动画事务里。拿掉时不放过渡。
    static var contentReveal: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 18)).animation(.easeOut(duration: 0.32)),
            removal: .identity
        )
    }

    func body(content: Content) -> some View {
        content
            .offset(x: offsetX)
            .opacity(phase == .shown ? 1 : 0)
    }

    private var offsetX: CGFloat {
        guard case let .slide(forward) = transition else { return 0 }
        let sign: CGFloat = (forward ? 1 : -1) * (mirrored ? -1 : 1)
        switch phase {
        case .arriving: return Self.arrivingSlide * sign
        case .shown: return 0
        case .leaving: return -Self.leavingSlide * sign
        }
    }
}

/// 弹出的整页(专辑页、艺人页、设置的下一层、弹框……)出现时从稍近处轻轻落回原位。
///
/// tvOS 给全屏覆盖层的只是四五帧的平直溶解,页面看着像直接闪出来。这里只缩放、不动透明度:
/// 淡入仍交给系统那一下溶解,页面里的焦点落点不受影响;从大往小落,四周也不会露出底下的边。
private struct TVModalPageEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(settled || reduceMotion ? 1 : 1 + TVPageMotion.depthScale)
            .onAppear {
                guard !settled else { return }
                withAnimation(reduceMotion ? nil : TVPageMotion.animation) { settled = true }
            }
    }
}

extension View {
    /// 和 `fullScreenCover` 一样,弹出的那一页带上 `TVModalPageEntrance`,并且是一层能弹出播放页的宿主
    /// (`TVPlayerCoverHost`):在这一页里开播,播放页盖在这一页上,按 Menu 回到这一页。
    /// 弹出的页不在系统侧栏里,侧栏的页面边距不往里传。
    /// 全屏展示(沉浸播放页、播放页本身)自己有进出动画、底是透明的,照旧用 `fullScreenCover`。
    func tvFullScreenCover<Content: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
            content()
                .modifier(TVModalPageEntrance())
                .modifier(TVPlayerCoverHost())
                .environment(\.tvUsesSystemSidebar, false)
        }
    }

    func tvFullScreenCover<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        fullScreenCover(item: item, onDismiss: onDismiss) { value in
            content(value)
                .modifier(TVModalPageEntrance())
                .modifier(TVPlayerCoverHost())
                .environment(\.tvUsesSystemSidebar, false)
        }
    }
}

// MARK: - 顶部 tab bar

extension TVTabBarItem {
    /// 顶栏、侧栏和设置里「顶栏菜单」共用的名字。
    var tvTitle: String {
        switch self {
        case .home: return PMString("ext.tv.nav.home")
        case .library: return String(localized: "listening_space_music")
        case .radio: return PMString("ext.tv.radio.title")
        case .spokenWord: return String(localized: "listening_space_spoken_word")
        case .podcasts: return String(localized: "listening_space_podcast")
        case .playlists: return PMString("ext.tv.nav.playlists")
        case .sources: return PMString("ext.tv.nav.sources")
        case .search: return PMString("ext.tv.nav.search")
        }
    }

    var tvIcon: String {
        switch self {
        case .home: return "house.fill"
        case .library: return "music.note"
        case .radio: return "radio.fill"
        case .spokenWord: return "books.vertical.fill"
        case .podcasts: return "antenna.radiowaves.left.and.right"
        case .playlists: return "music.note.list"
        case .sources: return "server.rack"
        case .search: return "magnifyingglass"
        }
    }
}

private struct TVReturnToTabsModifier: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        content.onExitCommand(perform: enabled ? action : nil)
    }
}

// MARK: - 页面内容内边距(让出 tab bar / 底部条)

extension View {
    /// 一级页的内边距:顶部在经典顶栏下留 `pageTop`,在系统侧栏里只留 `sidebarPageTop`(见 `TVPageInsets`)。
    func tvPage() -> some View {
        modifier(TVPageInsets())
    }
}

// MARK: - 区块小标题(eyebrow)

struct TVEyebrow: View {
    let text: String
    var color: Color = TVColor.textFaint

    var body: some View {
        Text(text.uppercased())
            .tvFont(.eyebrow).tracking(1.4)
            .foregroundStyle(color)
    }
}
#endif
#endif
