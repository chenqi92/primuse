#if os(tvOS)
import CloudKit
import Intents
import PrimuseKit
import SwiftUI
import UIKit

/// Apple TV 外观偏好。`.system` 不覆盖系统设置，浅色和深色则只覆盖本应用。
enum TVAppearancePreference: String, CaseIterable {
    static let storageKey = "tvAppearance"

    case system
    case light
    case dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

@MainActor
@Observable
final class TVAppearanceState {
    private(set) var preference: TVAppearancePreference
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preference = TVAppearancePreference(
            rawValue: defaults.string(forKey: TVAppearancePreference.storageKey) ?? ""
        ) ?? .system
    }

    func select(_ preference: TVAppearancePreference) {
        self.preference = preference
        defaults.set(preference.rawValue, forKey: TVAppearancePreference.storageKey)
    }
}

@MainActor
final class PrimuseTVAppDelegate: NSObject, UIApplicationDelegate {
    let store = TVStore()
    private lazy var playMediaHandler = TVPlayMediaIntentHandler(store: store)
    private var radioCatalogObserver: NSObjectProtocol?
    /// 电台目录变更的通知一次播放就会连发好几条,合并成停下来约 400ms 后刷新一次词表。
    private var radioVocabularyRefreshTask: Task<Void, Never>?
    /// 内存告警。电视上以前没人发 `.primuseMemoryPressure`,曲库的派生数据告警时也一直留着。
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var memoryWarningObserver: NSObjectProtocol?
    private var lastMemoryPressureHandledAt: Date?
    /// 退到后台放内存的那一轮(见 `BackgroundMemoryTrimPolicy`)。每排一次、取消一次都前进,
    /// 旧的那一轮收尾时不会把新一轮的断言放掉。
    private var memoryTrimTask: Task<Void, Never>?
    private var memoryTrimAssertion: UIBackgroundTaskIdentifier = .invalid
    private var memoryTrimGeneration = 0
    private var cacheRewarmTask: Task<Void, Never>?
    /// 已解码图片缓存的上限现在是后台那一档(`DecodedImageCacheBudget`)。
    private var isDecodedImageBudgetLowered = false

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 冷启动停在启动画面时区分「后台拉起(推送等)」与「前台启动后被冻结」。
        let launchKeys = (launchOptions?.keys.map(\.rawValue) ?? []).sorted()
        plog("🎬 TV launch state=\(application.applicationState.rawValue) options=\(launchKeys)")
        // CKSyncEngine 靠 CloudKit 的静默推送才知道该去拉取。不注册就只剩启动时
        // 那一次和设置页的手动同步 —— 与 iOS / macOS 端注册的理由完全相同。
        application.registerForRemoteNotifications()
        // 播放时屏幕常亮(各设备各自存):播放状态一变就重算要不要挡住屏保。非全屏也一直常亮时,
        // 静止页面停够了把播放页盖上来(动态画面);窗口上已经弹着别的页面、弹窗就不硬盖,到点交给系统屏保。
        let store = self.store
        ScreenIdleHoldController.shared.start(isPlaying: { store.isPlaying }) {
            guard store.hasNowPlaying, !TVNavigationStylePromptGate.windowHasPresentation else { return }
            TVPlayerPresentationCenter.shared.present()
        }
        startMemoryPressureMonitoring()
        TVHitchLogMonitor.shared.startIfRequested()
        TVPlaylistVisibilityWarmer.shared.start(store: store)
        radioCatalogObserver = NotificationCenter.default.addObserver(
            forName: .primuseTVSiriRadioCatalogDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleRadioVocabularyRefresh()
            }
        }
        playMediaHandler.refreshRadioVocabulary()
        // Book titles come with the library and podcast shows from disk, both
        // after launch.
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.store.library.whenReady()
            Task.detached(priority: .background) {
                let removed = SourceFileCacheLayout.removeAbandonedNamespaces(
                    caches: FileManager.default.primuseDirectoryURL(for: .cachesDirectory),
                    temporary: FileManager.default.temporaryDirectory,
                    currentNamespace: MusicSourceSecurityRevision.unavailableNamespace
                )
                if removed > 0 { plog("🧹 TV removed \(removed) source cache folders left by earlier launches") }
            }
            for _ in 0..<150 where !PodcastStore.shared.isLoaded {
                try? await Task.sleep(for: .milliseconds(200))
            }
            self.playMediaHandler.refreshRadioVocabulary()
        }
        return true
    }

    private func scheduleRadioVocabularyRefresh() {
        radioVocabularyRefreshTask?.cancel()
        radioVocabularyRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            guard let self else { return }
            self.radioVocabularyRefreshTask = nil
            self.playMediaHandler.refreshRadioVocabulary()
        }
    }

    func sceneDidBecomeActive() {
        PalveniConnectService.shared.sceneDidBecomeActive()
        playMediaHandler.refreshRadioVocabulary()
        store.applicationDidBecomeActive()
        PodcastStore.shared.refreshAllIfDue()
        cancelBackgroundMemoryTrim()
        if isDecodedImageBudgetLowered { applyDecodedImageBudget(inBackground: false, purge: false) }
        // 后台放掉过的整库数据,等头几帧画完在主线程外补回来(没放过时什么都不做)。
        cacheRewarmTask?.cancel()
        cacheRewarmTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
            self.store.library.rewarmReleasedCaches()
            self.cacheRewarmTask = nil
        }
    }

    func sceneDidEnterBackground() {
        PalveniConnectService.shared.sceneDidEnterBackground { [store] in store.isPlaying || store.isLoading }
        Task { await store.persistForLifecycle() }
        PodcastStore.shared.flush()
        scheduleBackgroundMemoryTrim()
    }

    // MARK: 内存

    private func startMemoryPressureMonitoring() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleMemoryPressure()
            }
        }
        memoryPressureSource = source
        source.activate()
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMemoryPressure()
            }
        }
    }

    private func handleMemoryPressure() {
        // 告警会连着来好几次,第一次就已经放干净了。
        let now = Date()
        if let last = lastMemoryPressureHandledAt, now.timeIntervalSince(last) < 5 { return }
        lastMemoryPressureHandledAt = now
        plog("TV memory pressure: dropping rebuildable caches")
        store.library.releaseRebuildableCaches()
        store.releaseSearchCache()
        store.clearArtworkPalettes()
        store.releaseRebuildableCachesForMemoryPressure(keepingActivePlayback: store.isPlaying || store.isLoading)
        TVDecodedArtworkCache.shared.clear()
        // 上限不变(前台仍是前台那一档),只清空。
        applyDecodedImageBudget(inBackground: isDecodedImageBudgetLowered, purge: true)
        URLCache.shared.removeAllCachedResponses()
        if !store.isPlaying {
            TVPlaybackPrefetchStore.shared.clearSeeds()
        }
        NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
        Task {
            await TVMetadataInspectionStore.shared.releaseMemoryCaches()
            await TVArtworkLoader.shared.clearMemoryCaches()
            await TVArtworkPaletteLoader.shared.clearMemoryCache()
            // 搜索 actor 可能正忙着同步索引:先把已经放掉的还给系统,它那份放完再还一次。
            await MusicLibrary.returnFreedMemoryToSystem()
            await MemoryResidencyLog.note("relieved after memory pressure", library: store.library, includesHeap: !store.isPlaying)
            await LibrarySearchIndex.shared.releaseReadCaches()
            await MusicLibrary.returnFreedMemoryToSystem()
        }
    }

    /// 已解码的图片(播放页背景、动态封面帧、刮削候选图)后台用不上:退到后台时清空、上限压低,
    /// 回到前台恢复上限(`DecodedImageCacheBudget`)。
    private func applyDecodedImageBudget(inBackground: Bool, purge: Bool) {
        isDecodedImageBudgetLowered = inBackground
        func limit(_ cache: DecodedImageCacheBudget.Cache) -> Int {
            DecodedImageCacheBudget.limit(for: cache, inBackground: inBackground, carPlayActive: false, isTV: true)
        }
        PlayerBackdropMemoryCache.shared.applyBudget(limit(.playerBackdrop), purge: purge)
        AnimatedArtworkFrameCache.applyBudget(limit(.animatedArtwork), purge: purge)
        ScrapeReviewImageCache.applyBudgetToAll(limit(.scrapeReview), purge: purge)
    }

    /// 场景切换做完以后:已解码的图片不论在不在放歌都收缩;不放歌、后台也没有要接着用曲库的活儿时
    /// 再把能重建的派生数据放掉:挂起时占得少,不总是被系统先回收。用一条很短的后台断言撑到页还给系统,
    /// 到期回调当场放掉它。
    private func scheduleBackgroundMemoryTrim() {
        cancelBackgroundMemoryTrim()
        cacheRewarmTask?.cancel()
        cacheRewarmTask = nil
        memoryTrimGeneration &+= 1
        let generation = memoryTrimGeneration
        // 应用委托活到进程结束, 这里强引用它: 到期回调无论如何都要放掉断言。
        let assertion = UIApplication.shared.beginBackgroundTask(withName: "primuse.memory-trim") { [self] in
            MainActor.assumeIsolated {
                self.cancelBackgroundMemoryTrim()
            }
        }
        guard memoryTrimGeneration == generation else {
            // 后台时间已经用完,到期回调在 begin 返回之前就来过了:这条断言当场放掉,这一轮不做。
            if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
            return
        }
        memoryTrimAssertion = assertion
        memoryTrimTask = Task { @MainActor in
            defer {
                if self.memoryTrimGeneration == generation { self.endMemoryTrimAssertion() }
            }
            try? await Task.sleep(for: .seconds(BackgroundMemoryTrimPolicy.settleDelay))
            guard !Task.isCancelled, self.memoryTrimGeneration == generation,
                  UIApplication.shared.applicationState == .background else { return }
            MemoryResidencyLog.noteNow("entered background", library: self.store.library)
            self.applyDecodedImageBudget(inBackground: true, purge: true)
            TVDecodedArtworkCache.shared.clear()
            URLCache.shared.removeAllCachedResponses()
            self.store.releaseRebuildableCachesForMemoryPressure(
                keepingActivePlayback: self.store.backgroundMemoryTrimActivity.isPlaybackActive
            )
            await TVMetadataInspectionStore.shared.releaseMemoryCaches()
            await TVArtworkLoader.shared.clearMemoryCaches()
            await TVArtworkPaletteLoader.shared.clearMemoryCache()
            guard !Task.isCancelled, self.memoryTrimGeneration == generation,
                  UIApplication.shared.applicationState == .background else { return }
            guard BackgroundMemoryTrimPolicy.shouldTrim(
                phase: .background,
                activity: self.store.backgroundMemoryTrimActivity
            ) else {
                // 放歌时不把空页还给系统:整理大堆时会长时间拿着 malloc 的锁,可能断音。
                if !self.store.backgroundMemoryTrimActivity.isPlaybackActive {
                    await MusicLibrary.returnFreedMemoryToSystem()
                }
                await MemoryResidencyLog.note("shrank decoded image caches; library caches kept for playback",
                                              library: self.store.library, includesHeap: !self.store.isPlaying)
                return
            }
            self.store.library.releaseRebuildableCachesForBackground()
            self.store.releaseSearchCache()
            self.store.clearArtworkPalettes()
            TVPlaybackPrefetchStore.shared.clearSeeds()
            NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
            await MusicLibrary.returnFreedMemoryToSystem()
            // 搜索 actor 可能正忙着同步索引;先把主线程这边放掉的还了,它那份放完再还一次。
            await LibrarySearchIndex.shared.releaseReadCaches()
            await MusicLibrary.returnFreedMemoryToSystem()
            await MemoryResidencyLog.note("released rebuildable caches before suspension", library: self.store.library)
        }
    }

    private func cancelBackgroundMemoryTrim() {
        memoryTrimGeneration &+= 1
        memoryTrimTask?.cancel()
        memoryTrimTask = nil
        endMemoryTrimAssertion()
    }

    private func endMemoryTrimAssertion() {
        guard memoryTrimAssertion != .invalid else { return }
        let identifier = memoryTrimAssertion
        memoryTrimAssertion = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    /// CloudKit 的私有库变更推送。转发是必须的:引擎不会自己截获这条通知,
    /// iOS 端同一个回调(`PrimuseAppDelegate.application(_:didReceiveRemoteNotification:
    /// fetchCompletionHandler:)`)也是自己判完 `CKDatabaseNotification` 再调
    /// `syncNow()`。非 CloudKit 的推送原样放行,报 `.noData`。
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard CKDatabaseNotification(fromRemoteNotificationDictionary: userInfo) != nil else {
            completionHandler(.noData)
            return
        }
        Task { @MainActor in
            await store.handleCloudKitPush()
            completionHandler(.newData)
        }
    }

    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        // First sign that a Siri request reached the app at all.
        plog("🎙️ TV SiriKit handler requested intent=\(type(of: intent)) state=\(application.applicationState.rawValue)")
        return intent is INPlayMediaIntent || intent is INSearchForMediaIntent
            ? playMediaHandler
            : nil
    }
}

/// tvOS app 入口。
///
/// 界面按 design/猿音/scenes/tvos.jsx 还原,由 TVStore 读取经 iCloud 同步下来的
/// 真实曲库快照(library-cache.json / sources.json)驱动。启动时按「自动同步」
/// 偏好决定联网拉取还是仅本地重载。
@main
struct PrimuseTVApp: App {
    /// 只在这台电视第一次跑 Primuse 时为 true(这一次播了种);导航样式的启动决定拿它判断新装还是升级。
    /// 必须是第一个存储属性:它要在任何代码写偏好之前运行,代理也是在它之后才建出来。
    private let listeningDefaultsInitialized = ListeningDiscoveryDefaults.initializeIfNeeded(platform: .tvOS)
    @UIApplicationDelegateAdaptor(PrimuseTVAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var themeState = TVThemeState.shared
    @State private var appearanceState = TVAppearanceState()
    @State private var musicIntelligence = MusicIntelligenceService()
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.colorModeKey)
    private var themeColorModeRawValue = AppThemePreferences.colorMode().rawValue

    private var store: TVStore { appDelegate.store }

    init() {
        // libsmb2 往套接字写用的是 writev,没设 SO_NOSIGPIPE。电视睡过一阵醒来,
        // 睡前那条 SMB 连接已经失效,切歌时给上一首的会话登出就会写进去,默认的
        // SIGPIPE 会直接结束进程。忽略它之后写入只返回 EPIPE,按断线处理。
        signal(SIGPIPE, SIG_IGN)
        DeveloperTipStore.shared.start()
    }

    private var appearance: TVAppearancePreference {
        appearanceState.preference
    }

    var body: some Scene {
        WindowGroup {
            TVRoot(navigation: .launch(isFreshInstall: listeningDefaultsInitialized))
                .transportTrustAlerts()
                .environment(store)
                .environment(themeState)
                .environment(appearanceState)
                .environment(musicIntelligence)
                .modifier(TVWindowAppearanceModifier(preference: appearance))
                // 歌词字体(#332):播放页、卡拉OK、全屏效果的歌词都从这里取。
                .modifier(LyricsTypefaceProvider())
                .modifier(TVLyricsArtworkTintProvider(store: store, theme: themeState))
                .tint(themeState.accent)
                .onOpenURL { store.handleDeepLink($0) }
                .onAppear {
                    themeState.setFixedHex(accentHex)
                    themeState.setMode(
                        AppThemeColorMode(rawValue: themeColorModeRawValue)
                            ?? AppThemePreferences.defaultColorMode
                    )
                }
                .onChange(of: accentHex) { _, value in
                    themeState.setFixedHex(value)
                }
                .onChange(of: themeColorModeRawValue) { _, value in
                    themeState.setMode(
                        AppThemeColorMode(rawValue: value)
                            ?? AppThemePreferences.defaultColorMode
                    )
                }
                .task {
                    CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationIntents) { }
                    CloudKVSSync.shared.register(
                        key: CloudKVSKey.aiRecommendationHiddenPresets
                    ) { }
                    CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationSelectedIntent) { }
                    // 在手机、Mac 上改过的内置方向提示词,电视的推荐照样按改过的问。
                    CloudKVSSync.shared.register(key: CloudKVSKey.aiRecommendationPresetOverrides) { }
                    // 歌词的间奏提示点跟着 iPhone / Mac 的设置走(那两端由 InterfaceLayoutSync 登记同一个键)。
                    CloudKVSSync.shared.register(key: PlayerAppearancePreferences.showsLyricsInterludeKey) { }
                    CloudKVSSync.shared.register(key: PlayerAppearancePreferences.showsLyricsInterludeAlwaysKey) { }
                    // 播放页写不写专辑名也跟着 iPhone / Mac 的「歌名下显示专辑名」走。
                    CloudKVSSync.shared.register(key: PlayerAppearancePreferences.showsAlbumInSubtitleKey) { }
                    // 歌词的逐字波浪也跟着 iPhone / Mac 的设置走(那两端由 InterfaceLayoutSync 登记同一个键)。
                    CloudKVSSync.shared.register(key: LyricSyllableWavePolicy.preferenceKey) { }
                    // 歌词字体也跟着 iPhone / Mac 选的走;在电视上换了也推回去,几台设备同一份。
                    CloudKVSSync.shared.register(key: PlayerAppearancePreferences.lyricsFontKey) { }
                    CloudKVSSync.shared.register(key: LyricsFontLanguage.preferencesKey) { }
                    for key in PlayerLyricsColors.keys {
                        CloudKVSSync.shared.register(key: key) { }
                    }
                    // 艺人页几排专辑的先后与显隐跟着 iPhone / Mac 的「调整区块」走(那两端由 InterfaceLayoutSync 登记同一个键)。
                    CloudKVSSync.shared.register(key: ArtistPageSectionLayout.storageKey) { }
                    _ = ArtistNameSettingsStore.shared
                    // 歌词 API 服务的地址列表要有 store 登记才会跟 iCloud 键值同步,扫码直传来的
                    // 也靠它重新载入;电视上以前从没建过它,地址列表一直到不了。
                    _ = LyricsAPIServerStore.shared
                    _ = CommentAPIServerStore.shared
                    musicIntelligence.start()
                    PalveniConnectService.shared.start()
                    // 歌词选了智能翻译时交给它;没有它时电视只用离线翻译包。
                    TVLyricsTranslationController.shared.intelligence = musicIntelligence
                    // 罗马音选了「智能功能」生成时也交给它。
                    TVLyricsRomanizationController.shared.intelligence = musicIntelligence
                    FullscreenPlayerEffectSync.shared.install()
                    // 播客:订阅读盘、按店面判定能用哪些入口;刷新等启动忙完再做。
                    PodcastAvailabilityService.shared.start()
                    PodcastStore.shared.nowPlayingEpisodeID = { [weak tvStore = store] in tvStore?.currentPodcastEpisodeID }
                    PodcastStore.shared.loadIfNeeded()
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(8))
                        PodcastStore.shared.refreshAllIfDue()
                    }
                    #if DEBUG
                    switch ProcessInfo.processInfo.environment["TV_AUDIO_SMOKE"] {
                    case "1": store.engine.runSmokeTest()
                    case "hdr": store.engine.runSmokeTest(viaLoader: true)   // 验证 resource loader 代理路径
                    default: break
                    }
                    #endif
                    let autoSync = UserDefaults.standard.object(forKey: "tvAutoSync") as? Bool ?? true
                    if autoSync {
                        await store.bootstrap()
                    } else {
                        await store.prepareLocalLibrary()
                        // 这次启动不同步,本地电台列表就是全部了。
                        store.finishPendingRadioDeepLink()
                    }
                    store.recoverReceivedMusicIfNeeded()
                    // 电视自己扫过的服务器源:问一遍有没有新歌,有就在后台重扫。
                    store.startServerCatalogAutoRefresh()
                    RetiredLyricsAlignmentPack.scheduleRemovalAfterLaunch()
                }
                // 注意:不在回到前台时自动重新拉快照。否则会用手机端的权威状态覆盖
                // Apple TV 上的本地改动(如本地启用某个源)。仅在启动时拉一次 + 设置页
                // 手动刷新;只有那次没拉成(云端还没有快照、连不上)时才按退避重试,
                // 见 TVStore+CloudSnapshotRetry.swift。
        }
        .onChange(of: scenePhase, initial: true) { previousPhase, phase in
            plog("🎬 TV scenePhase \(String(describing: previousPhase))→\(String(describing: phase))"
                 + " appState=\(UIApplication.shared.applicationState.rawValue)")
            switch phase {
            case .active: appDelegate.sceneDidBecomeActive()
            case .background:
                if previousPhase != .background { appDelegate.sceneDidEnterBackground() }
            default: break
            }
        }
    }
}

/// 窗口是唯一的外观覆盖来源。再设置 preferredColorScheme 会让切回跟随时沿用旧外观。
private struct TVWindowAppearanceModifier: ViewModifier {
    let preference: TVAppearancePreference
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let scheme = preference.colorScheme ?? colorScheme
        let activeScheme = scenePhase == .active ? scheme : nil
        content
            .environment(\.colorScheme, scheme)
            .onAppear { apply(preference) }
            .onChange(of: preference) { _, newPreference in
                apply(newPreference)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { apply(preference) }
            }
            .task(id: activeScheme) {
                // 单元测试的宿主里不换:系统会弹「已更改图标」盖住整个 App,之后的界面用例都拿不到焦点。
                guard let activeScheme, !Task.isCancelled,
                      ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
                await AppIconService.shared.syncTVIcon(to: activeScheme)
            }
    }

    @MainActor
    private func apply(_ preference: TVAppearancePreference) {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        TVWindowAppearanceApplicator.apply(preference, to: windows)
    }
}

@MainActor
enum TVWindowAppearanceApplicator {
    static func apply(_ preference: TVAppearancePreference, to windows: [UIWindow]) {
        let style: UIUserInterfaceStyle
        switch preference {
        case .system: style = .unspecified
        case .light: style = .light
        case .dark: style = .dark
        }

        for window in windows {
            window.overrideUserInterfaceStyle = style
        }
    }
}

/// tvOS 诊断用轻量帧间隔监控：仅在传入 `-primuse.diagnostics.hitchLog YES` 时挂载，平时完全休眠零开销。
@MainActor
final class TVHitchLogMonitor: NSObject {
    static let shared = TVHitchLogMonitor()
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private var windowStart: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var frames = 0
    private var hitches = 0
    private var longest: CFTimeInterval = 0

    func startIfRequested() {
        guard link == nil, UserDefaults.standard.bool(forKey: "primuse.diagnostics.hitchLog") else { return }
        let dl = CADisplayLink(target: self, selector: #selector(tick(_:)))
        dl.add(to: .main, forMode: .common)
        link = dl
        let now = CACurrentMediaTime()
        startedAt = now
        windowStart = now
        last = now
        plog("🎞️ PrimuseTV hitch monitor enabled")
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        guard UIApplication.shared.applicationState == .active else {
            last = now
            windowStart = now
            frames = 0
            hitches = 0
            longest = 0
            return
        }
        let expected = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
        let gap = now - last
        last = now
        if now - startedAt > 1.0, gap <= 5.0 {
            if gap > expected * 1.5 { hitches += 1 }
            longest = max(longest, gap)
            if gap >= 0.050 {
                plog(String(format: "🎞️ hitch %.0fms expected=%.1fms", gap * 1_000, expected * 1_000))
            }
        }
        frames += 1
        let elapsed = now - windowStart
        guard elapsed >= 5.0 else { return }
        let fps = Double(frames) / elapsed
        plog(String(format: "🎞️ fps %.1f frames=%d hitches=%d maxGap=%.0fms", fps, frames, hitches, longest * 1_000))
        windowStart = now
        frames = 0
        hitches = 0
        longest = 0
    }
}
#endif

/// 给「封面取色」的歌词注入当前封面的代表色；电台没有封面色，不注入。
/// 两样都直接传进来：这个修饰符挂在 `.environment(store)` 外面，从环境里读不到。
/// 只认真封面取出来的调色板，没有封面时按歌曲 id 派生的兜底色不算。
private struct TVLyricsArtworkTintProvider: ViewModifier {
    let store: TVStore
    let theme: TVThemeState

    func body(content: Content) -> some View {
        content.environment(\.playerLyricsArtworkTint, tint)
    }

    private var tint: PlayerLyricsArtworkTint? {
        guard !store.isLiveRadio, store.currentSongID != nil else { return nil }
        return PlayerLyricsArtworkTint(hex: theme.artworkPrimaryHex)
    }
}
