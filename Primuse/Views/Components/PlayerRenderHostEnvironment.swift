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
    /// 开始拖动后，初次定位和后台回来的对齐任务都可能晚于手指到达。
    static func allowsLyricSnap(browsing: Bool, pinching: Bool, timeSinceDrag: TimeInterval = .infinity,
                                gracePeriod: TimeInterval = 0) -> Bool {
        !browsing && !pinching && timeSinceDrag >= gracePeriod
    }

    @MainActor static func beginHiddenLayout(_ presentation: NowPlayingLyricsPresentation?,
                                             isVisible: Bool, mounted: Bool) -> Bool {
        guard !Task.isCancelled, !mounted, !(presentation?.isVisible ?? isVisible) else { return false }
        presentation?.hiddenRowLimit = 0
        return true
    }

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

enum LyricsDragPolicy {
    enum Step: Equatable { case begin, end }

    /// 收起控件会增高歌词区。只调整尾部留白，避免把手指下的歌词往回推。
    static func insets(viewport: CGSize, held: CGSize?, anchor: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        let top = anchor * (held.map { isSameColumn($0, viewport) ? $0.height : viewport.height } ?? viewport.height)
        return (top, max(0, viewport.height - top))
    }

    /// 开始拖动时记下的歌词区大小。已经按同一栏宽记过就沿用，免得第二次拖动时留白又变。
    static func heldViewport(_ held: CGSize?, dragging viewport: CGSize) -> CGSize {
        if let held, isSameColumn(held, viewport) { return held }
        return viewport
    }

    private static func isSameColumn(_ lhs: CGSize, _ rhs: CGSize) -> Bool { abs(lhs.width - rhs.width) < 1 }

    /// 仅在翻到占位行附近时补齐真实行高，防止初次轻拖就改变上方布局。
    static func rowToReveal(floor: Int, lowestBuiltRow: Int?, margin: Int) -> Int? {
        guard floor > 0 else { return nil }
        guard let lowestBuiltRow else { return 0 }
        return lowestBuiltRow - floor <= margin ? lowestBuiltRow : nil
    }

    /// 手指在拖，或松手后的惯性还没停。
    static func isUserDriven(_ phase: ScrollPhase) -> Bool {
        phase == .tracking || phase == .interacting || phase == .decelerating
    }

    /// 惯性途中被系统的滚动接走（点状态栏回顶）时不会再回到 idle，也要算拖完。
    static func step(from old: ScrollPhase, to new: ScrollPhase, isBrowsing: Bool) -> Step? {
        if isUserDriven(new) { return .begin }
        return isUserDriven(old) && (new == .idle || isBrowsing) ? .end : nil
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
    /// 播放页宿主把整包环境重新写了几次。每写一次，整页读环境的视图都要重新核对，开合途中应该是 0。
    static var hostRoots = 0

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
/// 整页共享的排版与外观配置放在 `LyricRowRenderPass`，单行随换句变化的局部视觉状态放在 `LyricRowCellVisualState`，
/// 使换句时未受影响的远端歌词行在 `VStack` 与 `LazyVStack` 下均能 O(1) 短路跳过 `body` 重算。
@MainActor
final class LyricRowRenderPass: @MainActor Equatable {
    struct Inputs: Equatable {
        // 拖动带来的透明度、虚化与交接变化由各行的 LyricRowPackedVisualState 决定。
        let pinching: Bool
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
        let waveFeel: LyricSyllableWaveFeel
        let rowSpacing: CGFloat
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
    /// 封面下的歌词扫光逐帧重画了几次。
    var sweptFrames = 0
}

extension EnvironmentValues {
    @Entry var lyricRowBuildProbe: LyricRowBuildProbe? = nil
}
#endif

struct LyricRowPackedVisualState: Equatable, Sendable {
    let opacityBits: UInt64
    let scaleBits: UInt64
    let blurBits: UInt64
    let activeBackgroundMask: UInt64
    let packedFlags: UInt64

    init(
        isLive: Bool,
        isActive: Bool,
        isPast: Bool,
        opacity: Double,
        scale: Double,
        blurRadius: CGFloat,
        isIntroActive: Bool,
        isInterludeActive: Bool,
        activeBackgroundMask: UInt64,
        pulses: Bool,
        usesLiveWordTimeline: Bool
    ) {
        self.opacityBits = (opacity + 0).bitPattern
        self.scaleBits = (scale + 0).bitPattern
        self.blurBits = (Double(blurRadius) + 0).bitPattern
        self.activeBackgroundMask = activeBackgroundMask
        var flags: UInt64 = 0
        if isLive { flags |= 1 << 0 }
        if isActive { flags |= 1 << 1 }
        if isPast { flags |= 1 << 2 }
        if isIntroActive { flags |= 1 << 3 }
        if isInterludeActive { flags |= 1 << 4 }
        if pulses { flags |= 1 << 5 }
        if usesLiveWordTimeline { flags |= 1 << 6 }
        self.packedFlags = flags
    }

    var isLive: Bool { (packedFlags & (1 << 0)) != 0 }
}

/// 持有行构建闭包与当前 `LyricRowRenderPass` 的稳定引用盒：
/// 整页共享外观与曲目未变时复用同一实例指针（仅原地刷新构建闭包），配合无填充空隙、无闭包字段的
/// `DeferredLyricRowCell` / `EquatableLyricRowContent`，同时满足 SwiftUI `nonisolated Equatable` 与逐字节 `memcmp` 短路。
@MainActor
final class LyricRowCellRenderer<RowContent: View> {
    let pass: LyricRowRenderPass
    #if DEBUG
    var buildProbe: LyricRowBuildProbe?
    #endif
    var buildRow: (Int) -> RowContent

    init(pass: LyricRowRenderPass, buildRow: @escaping (Int) -> RowContent) {
        self.pass = pass
        self.buildRow = buildRow
    }
}

/// 歌词滚动页的非观察运行态盒子：保存 `ScrollViewProxy`、最近一次轮询时间（避免直接观察 `@Observable player.currentTime`）、
/// 和声活跃位摘要以及行渲染器实例缓存，支撑换句更新与 `scrollTo` 同帧同事务提交。
@MainActor
final class LyricScrollDriver {
    var proxy: ScrollViewProxy?
    var viewportSize: CGSize = .zero
    var animatesOnlyWhilePlaying = false
    /// 手指在拖或惯性没停（见 `LyricsDragPolicy.isUserDriven`）。
    var isUserScrolling = false
    var polledTime: TimeInterval = 0
    var activeBackgroundSummary: UInt64 = 0
    var cachedLazyRenderer: AnyObject?
    var cachedEagerRenderer: AnyObject?

    private static let collapseDistance: CGFloat = 24
    private var collapseOrigin: CGFloat?
    private var collapseDeadline: ContinuousClock.Instant?
    private var collapseTask: Task<Void, Never>?

    func trackCollapse(from old: ScrollPhase, to new: ScrollPhase, offsetY: CGFloat, pinching: Bool, perform: (() -> Void)?) {
        if pinching || perform == nil || new == .animating || new == .tracking {
            cancelCollapse()
        } else if new == .interacting, old != .interacting {
            cancelCollapse()
            collapseOrigin = offsetY
        } else if new == .idle {
            let reached = collapseDeadline != nil || collapseOrigin.map { offsetY - $0 >= Self.collapseDistance } == true
            cancelCollapse()
            if reached { perform?() }
        }
    }

    /// 拖动中改变视口高度会让 SwiftUI 写回前一帧的偏移。越过门槛后等手指停稳，松手后仍有惯性时继续等。
    func updateCollapse(offsetY: CGFloat, pinching: Bool, perform: (() -> Void)?) {
        guard let origin = collapseOrigin else { return }
        guard !pinching, let perform else { cancelCollapse(); return }
        guard collapseDeadline != nil || offsetY - origin >= Self.collapseDistance else { return }
        collapseDeadline = .now.advanced(by: .milliseconds(100))
        guard collapseTask == nil else { return }
        collapseTask = Task { @MainActor [weak self] in
            while let deadline = self?.collapseDeadline {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self else { return }
                if self.collapseDeadline == deadline {
                    self.collapseOrigin = nil
                    self.collapseDeadline = nil
                    self.collapseTask = nil
                    perform()
                    return
                }
            }
        }
    }

    func cancelCollapse() {
        collapseTask?.cancel()
        collapseTask = nil
        collapseOrigin = nil
        collapseDeadline = nil
    }

    func bind(proxy: ScrollViewProxy, viewportSize: CGSize, animatesOnlyWhilePlaying: Bool) {
        self.proxy = proxy
        self.viewportSize = viewportSize
        self.animatesOnlyWhilePlaying = animatesOnlyWhilePlaying
    }

    func resolveRenderer<RowContent: View>(
        in slot: ReferenceWritableKeyPath<LyricScrollDriver, AnyObject?>,
        pass: LyricRowRenderPass,
        configure: (LyricRowCellRenderer<RowContent>) -> Void = { _ in },
        build: @escaping (Int) -> RowContent
    ) -> LyricRowCellRenderer<RowContent> {
        if let existing = self[keyPath: slot] as? LyricRowCellRenderer<RowContent>,
           existing.pass == pass {
            existing.buildRow = build
            configure(existing)
            return existing
        }
        let created = LyricRowCellRenderer(pass: pass, buildRow: build)
        configure(created)
        self[keyPath: slot] = created
        return created
    }
}

struct DeferredLyricRowCell<Content: View>: View, Equatable {
    let renderer: LyricRowCellRenderer<Content>
    let visualState: LyricRowPackedVisualState
    let index: Int
    let textWidthBits: UInt64
    let placeholderHeightBits: UInt64

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.renderer === rhs.renderer
            && lhs.visualState == rhs.visualState
            && lhs.index == rhs.index
            && lhs.textWidthBits == rhs.textWidthBits
            && lhs.placeholderHeightBits == rhs.placeholderHeightBits
    }

    var body: some View {
        if visualState.isLive {
            #if DEBUG
            let _ = {
                DebugLyricRowBuildCounter.count += 1
                renderer.buildProbe?.count += 1
                renderer.buildProbe?.onBuild?(index, ObjectIdentifier(renderer.pass))
            }()
            #endif
            renderer.buildRow(index)
        } else {
            Color.clear.frame(height: CGFloat(Double(bitPattern: placeholderHeightBits)))
        }
    }
}

struct EquatableLyricRowContent<Content: View>: View, Equatable {
    let renderer: LyricRowCellRenderer<Content>
    let visualState: LyricRowPackedVisualState
    let index: Int
    let textWidthBits: UInt64

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.renderer === rhs.renderer
            && lhs.visualState == rhs.visualState
            && lhs.index == rhs.index
            && lhs.textWidthBits == rhs.textWidthBits
    }

    var body: some View {
        renderer.buildRow(index)
    }
}

extension CGRect {
    /// 播放页开合时外层在缩放，锚点换算每一步都带一点极小的误差。对齐到屏幕像素，误差不再传给里面的列表，免得每一帧都重新排版。
    /// 居中排出来的坐标常常正好落在半个像素上，先去掉误差再取整，才不会在相邻两个像素之间来回跳；
    /// 加 0 把 -0 变回 0：两者数值相等，SwiftUI 逐字节比较时却算变了。
    func steadiedToPixels(_ displayScale: CGFloat) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat {
            ((value * displayScale * 1_024).rounded() / 1_024).rounded() / displayScale + 0
        }
        return CGRect(x: snap(minX), y: snap(minY), width: snap(width), height: snap(height))
    }
}

/// 常驻歌词的内容，由歌词槽位那层持有。播放页开合时外层图层每动一步，歌词槽位都要重新换算一次位置；
/// 认同一个引用就知道内容没变，不再把整份歌词重造一遍交给 SwiftUI 比较。
@MainActor
final class PlayerRetainedLyricsSource<Lyrics: View> {
    let lyrics: (Bool) -> Lyrics

    init(lyrics: @escaping (Bool) -> Lyrics) {
        self.lyrics = lyrics
    }
}

/// 不能只靠 `.equatable()`：SwiftUI 比较一种视图要用到它的布局信息，第一次用到时才排进低优先级的后台队列里算，
/// 设备正忙时几秒都算不完，这期间一律逐字节比较，闭包和字段空隙一变就当成变了，歌词每一步都整屏重建。
/// 这里只放一个引用和一个开关，引用在前、中间没有空隙，逐字节比较也认得出没变。加字段前先想清楚这一点。
struct PlayerRetainedLyricsContent<Lyrics: View>: View {
    let source: PlayerRetainedLyricsSource<Lyrics>
    let collapsesChrome: Bool

    var body: some View {
        source.lyrics(collapsesChrome)
    }
}

extension NowPlayingLyricsPresentation {
    func rowCount(for total: Int) -> Int {
        guard let hiddenRowLimit, !isVisible else { return total }
        return min(total, hiddenRowLimit)
    }

    // 逐字行首次创建还要加载字体并测量换行。先单独建立第一行，后续小批排版，全部就绪后才定位。
    func prepareHiddenRows(count: Int, usesLazyRows: Bool = false) async {
        #if os(iOS)
        ForegroundReturnRecorder.shared.lyricsPrepared(self, lineCount: count, isLazy: usesLazyRows)
        #endif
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

/// 在迷你条上换歌时，收着的播放页要不要先拆掉。
/// 连着划的时候拆，中间那几首不用跟着排一遍。只换一首就留着：休眠的页面换一首歌和不挂着时差不多贵，
/// 拆了的话紧接着点开就得当场重搭整页，歌词、大图从头读，也忘了刚才开着的是歌词。
@MainActor
final class PlayerTraversalResidency {
    static let burstInterval: Duration = .milliseconds(1_200)
    private var lastTraversal: ContinuousClock.Instant?
    /// 连划时拆掉了，用户还没重新点开。本来就留着的一页，搭回来不算额外的预备，低电量和发热时也照做。
    private(set) var owesPage = false

    /// 每次换歌都要报，隔得够近才算连划。
    func isBurst(at now: ContinuousClock.Instant = .now) -> Bool {
        let previous = lastTraversal
        lastTraversal = now
        guard let previous else { return false }
        return previous.duration(to: now) <= Self.burstInterval
    }

    func didRemovePage() { owesPage = true }
    func didPresentPage() { owesPage = false }
}

/// 仅空闲预备时使用。壳、竖屏布局和按钮分开挂载，用户点开时同步跳过余下的等待。
@MainActor @Observable
final class PlayerOverlayPreparation {
    private(set) var hasLayout = false
    private(set) var hasControls = false
}

extension PlayerOverlayPreparation {
    /// `restoring`：把连划时拆掉的那一页搭回来，见 `PlayerTraversalResidency`。
    func prepareWhileIdle(restoring: Bool = false) async {
        while !hasControls {
            // SwiftUI 的 task 可能在首轮布局前启动。先交还主线程，再给这一层留出提交时间。
            await Task.yield()
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard !hasControls else { return }
            let monitor = UserScrollActivityMonitor.shared
            await monitor.waitUntilSettled()
            guard !Task.isCancelled, !hasControls, restoring || PlayerCoveredSettlePolicy.allowsPreparation,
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
    @State private var traversal = PlayerTraversalResidency()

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
                    await preparation?.prepareWhileIdle(restoring: traversal.owesPage)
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
                  traversal.owesPage || PlayerCoveredSettlePolicy.allowsPreparation
            else { return }
            canPrepare = false
            preparation = PlayerOverlayPreparation()
            isResident = true
        }
        .onChange(of: isPresented, initial: true) { _, presented in
            ForegroundReturnRecorder.shared.isPlayerPresented = presented
            if presented {
                #if DEBUG
                if FrameHitchMonitor.shared.isRunning { plog("🩺 player open page=\(isResident ? "resident" : "fresh")") }
                #endif
                canPrepare = false
                traversal.didPresentPage()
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
            ForegroundReturnRecorder.shared.isPlayerResident = resident
            if !resident { preparation = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: MiniPlayerView.willTraverse)) { note in
            // 换歌会连续发布曲目、封面、主题和播放状态。连划时让收起的旧页先退出观察，
            // 停稳后再为最后一首分段预备。点开时仍由 isPresented 直接接管。
            guard note.object as? AudioPlayerService === player, traversal.isBurst(),
                  isResident, !isPresented else { return }
            isResident = false
            traversal.didRemovePage()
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
