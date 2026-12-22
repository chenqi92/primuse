import PrimuseKit
import SwiftUI

extension EnvironmentValues {
    @Entry var playerLyricsArtworkSource: ThemeService? = nil
}

/// 根视图只传稳定的服务引用。把取色留给正在画歌词的行和设置预览，切歌时不改整棵导航树的环境。
struct PlayerLyricsArtworkTintProvider: ViewModifier {
    let theme: ThemeService

    func body(content: Content) -> some View {
        content.environment(\.playerLyricsArtworkSource, theme)
    }
}

@propertyWrapper
struct PlayerLyricsTint: DynamicProperty {
    @Environment(\.playerLyricsArtworkTint) private var explicitTint
    @Environment(\.playerLyricsArtworkSource) private var source

    @MainActor var wrappedValue: PlayerLyricsArtworkTint? { explicitTint ?? source?.lyricsArtworkTint }
}

enum PlayerCoveredSettlePolicy {
    // 后台曲库任务超时后允许继续交付，隐藏歌词可以等到真正空闲。用户切到歌词时由可见任务直接接管。
    @MainActor static func waitForHiddenLyrics(
        thermalState: () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    ) async {
        let monitor = UserScrollActivityMonitor.shared
        while !Task.isCancelled {
            await monitor.waitUntilSettled()
            guard !Task.isCancelled else { return }
            if thermalState().rawValue < ProcessInfo.ThermalState.serious.rawValue,
               LibraryPublishTimingPolicy.isSettled(monitor.activity(), now: Date()) { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}

#if DEBUG
/// 取证用:惰性歌词列表一共建过几行(`lyricsToggle` 每次开关记一次增量)。
@MainActor
enum DebugLyricRowBuildCounter {
    static var count = 0
    /// 播放页整页那一层(GeometryReader 闭包)重算了几次。
    static var pageBodies = 0
    static var portraitBodies = 0

    static func noteDeferredBody(_ label: String) {
        if label == "portrait" {
            portraitBodies += 1
        }
    }
}
#endif

/// 歌词各行的竖排容器:行数多时惰性排版,只建屏幕附近的行(见 `LyricsScrollView.usesLazyRows`)。
struct LyricsRowStack<Content: View>: View {
    let isLazy: Bool
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        if isLazy {
            LazyVStack(alignment: .leading, spacing: spacing) { content }
        } else {
            VStack(alignment: .leading, spacing: spacing) { content }
        }
    }
}

/// 卡片变换时 SwiftUI 仍可能重新生成行闭包。列表内容由 LyricsScrollView 比较，
/// 设置与句子状态要在生成闭包时取值，不能事后从两份共享的状态里读。逐字时钟仍由活动行单独观察。
@MainActor
final class LyricRowRenderPass: @MainActor Equatable {
    struct Inputs: Equatable {
        let line: Int
        let concurrent: LyricActiveRows?
        let interlude: LyricsScrollView.ActiveInterludeMarker?
        let browsing: Bool
        let browsedLine: Int?
        let pinching: Bool
        let restoring: Bool
        let scale: Double
        let companionScale: Double
        let typeface: LyricsTypeface
        let alignment: PlayerLyricsAlignment
        let direction: LayoutDirection
        let motion: PlayerLyricsMotion
        let scheme: ColorScheme
        let contrast: ColorSchemeContrast
        let reduceMotion: Bool
        let transparency: Bool
        let blur: Bool
        let seek: Bool
        let interludes: Bool
        let alwaysShowInterludes: Bool
        let words: Bool
        let glow: Bool
        let waves: Bool
        let colorMode: PlayerLyricsColorMode
        let custom: String
        let gradientStart: String
        let gradientEnd: String
        let artwork: PlayerLyricsArtworkTint?
    }

    private let source: LyricsScrollView
    private let inputs: Inputs

    init(source: LyricsScrollView, inputs: Inputs) {
        self.source = source
        self.inputs = inputs
    }

    static func == (lhs: LyricRowRenderPass, rhs: LyricRowRenderPass) -> Bool {
        lhs === rhs || (lhs.inputs == rhs.inputs && lhs.source == rhs.source)
    }
}

#if DEBUG
/// 同一进程里可能还有主窗口的常驻歌词，只统计挂在指定视图下的行。
@MainActor final class LyricRowBuildProbe {
    var count = 0
    var onBuild: ((Int, ObjectIdentifier) -> Void)?
}

extension EnvironmentValues {
    @Entry var lyricRowBuildProbe: LyricRowBuildProbe? = nil
}
#endif

struct DeferredLyricRowCell<Content: View>: View, @MainActor Equatable {
    #if DEBUG
    @Environment(\.lyricRowBuildProbe) var buildProbe
    #endif
    let pass: LyricRowRenderPass
    let index: Int
    let textWidth: CGFloat
    let isLive: Bool
    let placeholderHeight: CGFloat
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pass == rhs.pass && lhs.index == rhs.index && lhs.textWidth == rhs.textWidth
            && lhs.isLive == rhs.isLive && lhs.placeholderHeight == rhs.placeholderHeight
    }

    var body: some View {
        if isLive {
            #if DEBUG
            let _ = {
                DebugLyricRowBuildCounter.count += 1
                buildProbe?.count += 1
                buildProbe?.onBuild?(index, ObjectIdentifier(pass))
            }()
            #endif
            content()
        } else {
            Color.clear.frame(height: placeholderHeight)
        }
    }
}

extension NowPlayingLyricsPresentation {
    func rowCount(for total: Int) -> Int {
        guard let hiddenRowLimit, !isVisible else { return total }
        return min(total, hiddenRowLimit)
    }

    // 逐字行首次创建还要加载字体并测量换行。先单独建立第一行，后续小批排版，全部就绪后才定位。
    func prepareHiddenRows(count: Int, usesLazyRows: Bool = false) async {
        guard var prepared = hiddenRowLimit else { return }
        // 惰性列表只需放行一次。切歌时若直接给出全部行，首屏逐字排版仍会和封面动画抢主线程。
        if usesLazyRows, !isVisible, count > 0 {
            await PlayerCoveredSettlePolicy.waitForHiddenLyrics()
            guard !Task.isCancelled else { return }
            hiddenRowLimit = nil
            return
        }
        while prepared < count && !isVisible {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            await PlayerCoveredSettlePolicy.waitForHiddenLyrics()
            guard !Task.isCancelled else { return }
            guard !isVisible else { break }
            prepared = prepared == 0 ? 1 : min(prepared + 8, count)
            hiddenRowLimit = prepared
        }
        if !Task.isCancelled { hiddenRowLimit = nil }
    }
}

#if os(iOS)
/// 播放页收起落定后，让弹簧收尾、迷你条与底栏先以满帧稳定，再唤醒首页观察者与后台推荐任务。
extension PlayerCoveredSettlePolicy {
    static let uncoverReleaseDelay: Duration = .milliseconds(320)

    static var allowsPreparation: Bool {
        let process = ProcessInfo.processInfo
        return !process.isLowPowerModeEnabled && process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    @MainActor static func canKeepMounted(_ player: AudioPlayerService) -> Bool {
        !player.isLiveRadio &&
        PlayerOverlayResidencyPolicy.allowsResidency(
            hasCurrentItem: player.hasCurrentSong, isMusicVideoActive: player.isMusicVideoPlaybackActive
        )
    }

    // 刚展开就收起时，给下一次点开留一个很短的复用窗口。正常听歌后收起仍按原时机停表。
    static func dormancyDelay(sinceEntrance: Duration?, canReuse: Bool) -> Duration {
        guard canReuse, let sinceEntrance, sinceEntrance <= .seconds(2) else { return .milliseconds(350) }
        return .milliseconds(1_200)
    }
}

/// 休眠和唤醒在常驻播放器内部生效，避免每次切换都替换宿主的根视图。
@MainActor @Observable
final class PlayerOverlayActivity {
    /// 歌词和大图在首次入场停稳后才加载，休眠时保留。
    private(set) var hasSettled = false
    var isLive = false
    @ObservationIgnored var isInteracting = false
    @ObservationIgnored private var activeRequest: UUID?
    @ObservationIgnored private var settledAt: ContinuousClock.Instant?
    @ObservationIgnored private(set) var visibleDuration: Duration?
}

extension PlayerOverlayActivity {
    func willPresent(_ request: UUID) {
        activeRequest = request
        settledAt = nil
        visibleDuration = nil
    }

    func didSettle(at now: ContinuousClock.Instant = .now) {
        hasSettled = true
        isLive = true
        settledAt = now
        visibleDuration = nil
    }

    // 收起弹簧的时长随样式和手势变化，不计入用户停留时间。
    func willDismiss(at now: ContinuousClock.Instant = .now) {
        visibleDuration = settledAt?.duration(to: now) ?? (isLive ? .zero : nil)
    }

    func finishDismissal(
        _ state: inout PlayerOverlayDismissalState, generation: UInt64, latestRequest: UUID
    ) -> Bool {
        // 点开已更新绑定，但 onChange 还未来得及取消上次收起时，旧回调不能关掉新请求。
        activeRequest == latestRequest && state.complete(generation: generation)
    }
}

/// 仅空闲预备时使用。壳、竖屏布局和按钮分开挂载，用户点开时同步跳过余下的等待。
@MainActor @Observable
final class PlayerOverlayPreparation {
    private(set) var hasLayout = false
    private(set) var hasControls = false
}

extension PlayerOverlayPreparation {
    func prepareWhileIdle() async {
        while !hasControls {
            // SwiftUI 的 task 可能在首轮布局前启动。先交还主线程，再给这一层留出提交时间。
            await Task.yield()
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard !hasControls else { return }
            let monitor = UserScrollActivityMonitor.shared
            await monitor.waitUntilSettled()
            guard !Task.isCancelled, !hasControls, PlayerCoveredSettlePolicy.allowsPreparation,
                  LibraryPublishTimingPolicy.isSettled(monitor.activity(), now: Date()) else { return }
            if hasLayout { hasControls = true } else { hasLayout = true }
        }
    }

    func finish() {
        guard !hasControls else { return }
        hasLayout = true
        hasControls = true
    }
}

/// 开合绑定留在这一层，避免每次进入播放器都重算下方的标签页。
/// 有曲目时只在空闲期准备休眠中的界面，歌词、动效和大图仍等真正入场后启动。
struct PlayerOverlayMount: View {
    @Binding var isPresented: Bool
    @Binding var isCoveringContent: Bool
    @Binding var presentationID: UUID
    let onOpenAlbum: (PrimuseKit.Album) -> Void
    let onOpenArtist: (PrimuseKit.Artist) -> Void
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.isRenderingSceneActive) private var sceneActive
    @State private var isResident = false
    @State private var canPrepare = true
    @State private var preparation: PlayerOverlayPreparation?

    private var allowsResidency: Bool {
        PlayerOverlayResidencyPolicy.allowsResidency(
            hasCurrentItem: player.hasCurrentSong,
            isMusicVideoActive: player.isMusicVideoPlaybackActive
        )
    }

    private var waitsForIdle: Bool {
        canPrepare && !isResident && !isPresented && sceneActive && allowsResidency
            && !player.isLoading && !player.isLiveRadio
    }

    var body: some View {
        ZStack {
            if isPresented || isResident {
                PlayerOverlay(
                    isPresented: $isPresented,
                    isResident: $isResident,
                    isCoveringContent: $isCoveringContent,
                    presentationRequest: $presentationID,
                    onOpenAlbum: onOpenAlbum,
                    onOpenArtist: onOpenArtist
                )
                .environment(preparation)
                .task(id: sceneActive) {
                    guard !isPresented, sceneActive else { return }
                    await preparation?.prepareWhileIdle()
                }
            }
        }
        .task(id: waitsForIdle) {
            guard waitsForIdle else { return }
            // 给起播、首屏滚动和设置页预热让路。用户先点开时直接走正常入场，不等预备任务。
            do { try await Task.sleep(for: .milliseconds(1_200)) } catch { return }
            let monitor = UserScrollActivityMonitor.shared
            await monitor.waitUntilSettled()
            guard !Task.isCancelled, waitsForIdle,
                  LibraryPublishTimingPolicy.isSettled(monitor.activity(), now: Date()),
                  PlayerCoveredSettlePolicy.allowsPreparation
            else { return }
            canPrepare = false
            preparation = PlayerOverlayPreparation()
            isResident = true
        }
        .onChange(of: isPresented, initial: true) { _, presented in
            if presented {
                canPrepare = false
                preparation?.finish()
            } else {
                isCoveringContent = false
                if !allowsResidency { isResident = false }
            }
        }
        .onChange(of: allowsResidency) { _, allows in
            if !allows, !isPresented { isResident = false }
        }
        .onChange(of: isResident) { _, resident in
            if !resident { preparation = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: MiniPlayerView.willTraverse)) { note in
            // 换歌会连续发布曲目、封面、主题和播放状态。让收起的旧页先退出观察，
            // 连划停稳后再为最后一首分段预备。点开时仍由 isPresented 直接接管。
            guard note.object as? AudioPlayerService === player, isResident, !isPresented else { return }
            isResident = false
            canPrepare = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            canPrepare = false
            releaseForMemoryRelief()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            releaseForMemoryRelief()
        }
    }

    private func releaseForMemoryRelief() {
        let survives = PlayerOverlayResidencyPolicy.survivesMemoryRelief(isPresented: isPresented)
        if !survives { isResident = false }
        PlayerBackdropResolver.shared.releaseDecodedFrames(keepingCurrent: survives)
    }
}

/// 独立记录播放页开合交互与全屏遮挡期间的推荐推算暂停，不再包裹下层 `TabView` 容器。
struct PlayerCoveredWorkTracker: View {
    @Binding var isPlayerPresented: Bool
    @Binding var isPlayerCovering: Bool
    @State private var presentationWorkOwner = UUID()
    @State private var unsuspendTask: Task<Void, Never>?

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: isPlayerPresented) { oldValue, presented in
                if oldValue != presented {
                    UserScrollActivityMonitor.shared.recordInteraction(
                        lasting: PlayerCoveredContentLayout.presentationTransitionDuration
                    )
                }
            }
            .onChange(of: isPlayerCovering, initial: true) { oldValue, covered in
                unsuspendTask?.cancel()
                unsuspendTask = nil
                if covered || oldValue == covered {
                    ListeningIntentService.shared.setRefreshSuspended(covered, for: .player(presentationWorkOwner))
                    AlbumRecommendationService.shared.setRefreshSuspended(covered, for: .player(presentationWorkOwner))
                } else {
                    let owner = presentationWorkOwner
                    unsuspendTask = Task { @MainActor in
                        do {
                            try await Task.sleep(for: PlayerCoveredSettlePolicy.uncoverReleaseDelay)
                        } catch {
                            return
                        }
                        guard !isPlayerCovering else { return }
                        ListeningIntentService.shared.setRefreshSuspended(false, for: .player(owner))
                        AlbumRecommendationService.shared.setRefreshSuspended(false, for: .player(owner))
                    }
                }
            }
            .onDisappear {
                unsuspendTask?.cancel()
                unsuspendTask = nil
                ListeningIntentService.shared.setRefreshSuspended(false, for: .player(presentationWorkOwner))
                AlbumRecommendationService.shared.setRefreshSuspended(false, for: .player(presentationWorkOwner))
            }
    }
}

/// 仅向首页子树注入 `playerCoversContent`，避免展开/收起时更新资料库等其余标签的导航宿主环境。
/// 收起落定那一帧延后释放遮挡标记，避免弹簧落地与首页环境重算同帧碰撞。
struct PlayerCoveredHomeScope<Content: View>: View {
    @Binding var isCovered: Bool
    @ViewBuilder let content: () -> Content
    @State private var effectiveCovered = false
    @State private var uncoverTask: Task<Void, Never>?

    var body: some View {
        content()
            .environment(\.playerCoversContent, effectiveCovered)
            .onChange(of: isCovered, initial: true) { _, covered in
                uncoverTask?.cancel()
                uncoverTask = nil
                if covered {
                    if !effectiveCovered { effectiveCovered = true }
                } else if effectiveCovered {
                    uncoverTask = Task { @MainActor in
                        do {
                            try await Task.sleep(for: PlayerCoveredSettlePolicy.uncoverReleaseDelay)
                        } catch {
                            return
                        }
                        if !isCovered { effectiveCovered = false }
                    }
                }
            }
            .onDisappear {
                uncoverTask?.cancel()
                uncoverTask = nil
            }
    }
}

/// 场景离开前台时仍要通知歌词、动效和麦克风，但不必替换播放器的整棵视图。
@MainActor @Observable
final class PlayerHostScene {
    var phase: ScenePhase = .inactive
    var isExposed = false
}

struct PlayerHostSceneModifier: ViewModifier {
    let scene: PlayerHostScene

    func body(content: Content) -> some View {
        content.environment(\.scenePhase, scene.phase)
    }
}

/// 播放页内部实际消费的动态环境签名。外层 `GeometryReader` 或 `PlayerOverlay` 仅因相位、胶囊外框刷新时，
/// 只要内容与这些环境值均未变化，就不必把整包 `EnvironmentValues` 重新灌入 `UIHostingController`。
struct PlayerHostEnvironmentSignature: Equatable {
    let colorScheme: ColorScheme
    let appColorScheme: ColorScheme?
    let playerForcesDarkAppearance: Bool
    let playerSurfaceIsAwake: Bool
    let lyricsTypeface: LyricsTypeface
    let duoMusicStyle: DuoMusicStyle
    let layoutDirection: LayoutDirection
    let dynamicTypeSize: DynamicTypeSize
    let horizontalSizeClass: UserInterfaceSizeClass?
    let verticalSizeClass: UserInterfaceSizeClass?
    let displayScale: CGFloat
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let accessibilityEnabled: Bool
    let voiceOverEnabled: Bool
    let switchControlEnabled: Bool
    let colorSchemeContrast: ColorSchemeContrast
    let isEnabled: Bool
    let heightClass: PMHeightClass
    let verticalBarEdge: HorizontalEdge?
    let isPhoneIdiom: Bool
    #if DEBUG
    let debugFoldAxis: Axis?
    let debugPlayerMode: String?
    let debugSuppressesVerticalBar: Bool
    #endif
    let queueParksAtCurrent: Bool

    init(_ env: EnvironmentValues) {
        colorScheme = env.colorScheme
        appColorScheme = env.appColorScheme
        playerForcesDarkAppearance = env.playerForcesDarkAppearance
        playerSurfaceIsAwake = env.playerSurfaceIsAwake
        lyricsTypeface = env.lyricsTypeface
        duoMusicStyle = env.duoMusicStyle
        layoutDirection = env.layoutDirection
        dynamicTypeSize = env.dynamicTypeSize
        horizontalSizeClass = env.horizontalSizeClass
        verticalSizeClass = env.verticalSizeClass
        displayScale = env.displayScale
        reduceMotion = env.accessibilityReduceMotion
        reduceTransparency = env.accessibilityReduceTransparency
        accessibilityEnabled = env.accessibilityEnabled
        voiceOverEnabled = env.accessibilityVoiceOverEnabled
        switchControlEnabled = env.accessibilitySwitchControlEnabled
        colorSchemeContrast = env.colorSchemeContrast
        isEnabled = env.isEnabled
        heightClass = env.pmHeightClass
        verticalBarEdge = env.pmVerticalBarEdge
        isPhoneIdiom = env.pmIsPhoneIdiom
        #if DEBUG
        debugFoldAxis = env.pmDebugFoldAxis
        debugPlayerMode = env.pmDebugPlayerMode
        debugSuppressesVerticalBar = env.pmDebugSuppressesVerticalBar
        #endif
        queueParksAtCurrent = env.queueParksAtCurrent
    }
}
#endif
