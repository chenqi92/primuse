#if os(macOS)
import Foundation
import AppKit
import QuartzCore
import PrimuseKit
import SwiftUI

enum MacRoute: Hashable {
    case home
    case stats
    case search
    case sources
    case section(LibrarySection)
    /// 单独的"我喜欢的"快捷入口 — 等同于 .section(.songs) + isLiked 过滤。
    case liked
    /// 直接打开指定歌单 (从侧栏歌单列表点入)。
    case playlist(Playlist)
    /// 直接打开指定智能歌单 (从侧栏智能歌单列表点入)。
    case smartPlaylist(SmartPlaylist)
    case source(String)
}

extension MacRoute {
    var stableID: String {
        switch self {
        case .home: return "home"
        case .stats: return "stats"
        case .search: return "search"
        case .sources: return "sources"
        case .section(let section): return "section-\(section)"
        case .liked: return "liked"
        case .playlist(let playlist): return "playlist-\(playlist.id)"
        case .smartPlaylist(let smart): return "smartPlaylist-\(smart.id)"
        case .source(let id): return "source-\(id)"
        }
    }
}

/// 侧栏换页的两步(见 `MacContentView.requestRoute`)共用的状态。放进可观察对象, 谁读谁重画:
/// 第一步只动侧栏、标题栏里读了 `requested` 的那几行和详情区外面那层, 第二步只重建详情区;
/// 主窗口的 body 两步都不再求一遍 —— 那会把侧栏、标题栏、底栏连同当前页整个重建。
///
/// 侧栏、标题栏拿的是这个对象, 不是 `Binding`: 绑定一建出来就先读一遍值, 主窗口在 body 里
/// 给它们建绑定, 就等于主窗口自己订上了选中项, 每换一次高亮整个主窗口照样重算。
@MainActor
@Observable
final class MacRouteSwitch {
    /// 侧栏、标题栏高亮的那一项。点下去就变, 详情区等第二步才换。
    var requested: MacRoute = .home {
        didSet { updateRowHighlights() }
    }
    /// 详情区正在显示的那一页。
    var shown: MacRoute = .home
    /// 每换一次页换一个: 详情栈连同里面压进去的页整个重建。
    var navigationID = UUID()
    /// 旧页已藏起来、新页还没建。
    var isSwitching = false
    @ObservationIgnored var backStack: [MacRoute] = []
    @ObservationIgnored var forwardStack: [MacRoute] = []
    @ObservationIgnored private var detailBackHandlers: [DetailBackHandler] = []
    @ObservationIgnored private var detailPathNavigationID: UUID?
    @ObservationIgnored private var detailPathDepth: (@MainActor () -> Int)?
    @ObservationIgnored private var detailPathPopper: (@MainActor () -> Bool)?
    /// 侧栏每一行各订一份「是不是我」: 换高亮时只惊动新旧两行, 不是二十来行全部重算。
    @ObservationIgnored private var rowHighlights: [String: MacRouteRowHighlight] = [:]
    /// `requested` 的不观察副本: 侧栏建行时取一份高亮要看它, 读 `requested` 的话侧栏自己就订上了。
    @ObservationIgnored private var requestedKey: String

    init(initial: MacRoute = .home) {
        self.requested = initial
        self.shown = initial
        self.requestedKey = initial.stableID
    }
}

extension MacRouteSwitch {
    func rowHighlight(for route: MacRoute) -> MacRouteRowHighlight {
        let key = route.stableID
        if let highlight = rowHighlights[key] { return highlight }
        let highlight = MacRouteRowHighlight(isSelected: key == requestedKey)
        rowHighlights[key] = highlight
        return highlight
    }

    func hasRowHighlight(for route: MacRoute) -> Bool {
        rowHighlights[route.stableID] != nil
    }

    func removeRowHighlight(for route: MacRoute) {
        rowHighlights.removeValue(forKey: route.stableID)
    }

    func pruneSourceRowHighlights(validSourceIDs: Set<String>) {
        let validKeys = Set(validSourceIDs.map { MacRoute.source($0).stableID })
        for key in rowHighlights.keys where key.hasPrefix("source-") && !validKeys.contains(key) {
            rowHighlights.removeValue(forKey: key)
        }
        backStack.removeAll {
            if case .source(let id) = $0 { return !validSourceIDs.contains(id) }
            return false
        }
        forwardStack.removeAll {
            if case .source(let id) = $0 { return !validSourceIDs.contains(id) }
            return false
        }
    }

    private func updateRowHighlights() {
        requestedKey = requested.stableID
        for (key, highlight) in rowHighlights {
            let isSelected = key == requestedKey
            if highlight.isSelected != isSelected { highlight.isSelected = isSelected }
        }
    }
    struct DetailBackHandler {
        let id: UUID
        let navigationID: UUID
        let pathDepth: Int
        let action: () -> Void
    }

    private static let maxHistoryDepth = 50

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canPopDetail: Bool {
        guard !isSwitching else { return false }
        let activeNavigationID = navigationID
        if detailBackHandlers.contains(where: { $0.navigationID == activeNavigationID }) {
            return true
        }
        return detailPathNavigationID == activeNavigationID && (detailPathDepth?() ?? 0) > 0
    }
    var currentDetailPathDepth: Int {
        guard detailPathNavigationID == navigationID else { return 0 }
        return detailPathDepth?() ?? 0
    }

    func setDetailPathHandler(
        navigationID: UUID,
        depth: @escaping @MainActor () -> Int,
        pop: @escaping @MainActor () -> Bool
    ) {
        detailPathNavigationID = navigationID
        detailPathDepth = depth
        detailPathPopper = pop
    }

    func clearDetailPathHandler(navigationID: UUID) {
        guard detailPathNavigationID == navigationID else { return }
        detailPathNavigationID = nil
        detailPathDepth = nil
        detailPathPopper = nil
    }

    func registerDetailBackHandler(id: UUID, action: @escaping () -> Void) {
        let entry = DetailBackHandler(
            id: id,
            navigationID: navigationID,
            pathDepth: currentDetailPathDepth,
            action: action
        )
        if let existing = detailBackHandlers.firstIndex(where: { $0.id == id }) {
            detailBackHandlers[existing] = entry
        } else {
            detailBackHandlers.append(entry)
        }
    }

    func unregisterDetailBackHandler(id: UUID) {
        detailBackHandlers.removeAll { $0.id == id }
    }

    func resetDetailNavigation(to newNavigationID: UUID = UUID()) {
        MacMultiClickPageMonitor.shared.pageDidChange()
        navigationID = newNavigationID
        detailBackHandlers.removeAll { $0.navigationID != newNavigationID }
        if detailPathNavigationID != newNavigationID {
            detailPathNavigationID = nil
            detailPathDepth = nil
            detailPathPopper = nil
        }
    }

    @discardableResult
    func popDetailIfPossible() -> Bool {
        guard !isSwitching else { return false }
        let activeNavigationID = navigationID
        detailBackHandlers.removeAll { $0.navigationID != activeNavigationID }
        let liveDepth = detailPathNavigationID == activeNavigationID ? (detailPathDepth?() ?? 0) : 0
        if let top = detailBackHandlers.last, top.pathDepth >= liveDepth {
            top.action()
            return true
        }
        if detailPathNavigationID == activeNavigationID, detailPathPopper?() == true {
            return true
        }
        if let top = detailBackHandlers.last {
            top.action()
            return true
        }
        return false
    }

    func recordTransition(from previous: MacRoute, to destination: MacRoute) {
        guard previous.stableID != destination.stableID else { return }
        if backStack.last?.stableID != previous.stableID {
            backStack.append(previous)
            if backStack.count > Self.maxHistoryDepth {
                backStack.removeFirst(backStack.count - Self.maxHistoryDepth)
            }
        }
        forwardStack.removeAll()
    }

    func popBack(current: MacRoute) -> MacRoute? {
        guard let previous = backStack.popLast() else { return nil }
        if forwardStack.last?.stableID != current.stableID {
            forwardStack.append(current)
            if forwardStack.count > Self.maxHistoryDepth {
                forwardStack.removeFirst(forwardStack.count - Self.maxHistoryDepth)
            }
        }
        return previous
    }

    func popForward(current: MacRoute) -> MacRoute? {
        guard let next = forwardStack.popLast() else { return nil }
        if backStack.last?.stableID != current.stableID {
            backStack.append(current)
            if backStack.count > Self.maxHistoryDepth {
                backStack.removeFirst(backStack.count - Self.maxHistoryDepth)
            }
        }
        return next
    }
}

private struct MacDetailBackRouterKey: EnvironmentKey {
    static let defaultValue: MacRouteSwitch? = nil
}

extension EnvironmentValues {
    var macDetailBackRouter: MacRouteSwitch? {
        get { self[MacDetailBackRouterKey.self] }
        set { self[MacDetailBackRouterKey.self] = newValue }
    }
}

/// 侧栏一行是不是当前高亮的那一项。歌单、智能歌单按 id 认(`MacRoute.stableID`): 改了名的同一张仍算选中。
@MainActor
@Observable
final class MacRouteRowHighlight {
    var isSelected: Bool

    init(isSelected: Bool) {
        self.isSelected = isSelected
    }
}

/// 原生 macOS 侧栏在左键按下(`leftMouseDown`)瞬间切换选中项,不等松手(`mouseUp`)。
/// 这里在命中检测时即刻通知路由并返回 `nil`,让底下的 `Button`、`.onHover`、右键菜单与滚轮原样工作。
struct MacSidebarInstantPressOverlay: NSViewRepresentable {
    let onPress: @MainActor () -> Void

    func makeNSView(context: Context) -> PressNSView {
        let view = PressNSView()
        view.onPress = onPress
        return view
    }

    func updateNSView(_ nsView: PressNSView, context: Context) {
        nsView.onPress = onPress
    }

    final class PressNSView: NSView {
        var onPress: (@MainActor () -> Void)?
        private var lastHandledEventNumber: Int?

        override func hitTest(_ point: NSPoint) -> NSView? {
            _ = handleHitTest(pointInSuperview: point, event: NSApp?.currentEvent)
            return nil
        }

        @discardableResult
        func handleHitTest(pointInSuperview point: NSPoint, event: NSEvent?) -> Bool {
            let localPoint = superview.map { convert(point, from: $0) } ?? point
            guard bounds.contains(localPoint),
                  let event,
                  event.type == .leftMouseDown,
                  !event.modifierFlags.contains(.control) else {
                return false
            }
            guard lastHandledEventNumber != event.eventNumber else {
                return false
            }
            lastHandledEventNumber = event.eventNumber
            MainActor.assumeIsolated {
                onPress?()
            }
            return true
        }
    }
}

/// 工具面板。标题栏的工具菜单和菜单栏「工具」里打开, 以弹框 (`.sheet`) 盖在当前页上 ——
/// 工具是临时操作面板, 用完即关, 不占侧栏。`Identifiable` 让 `MacContentView` 能直接
/// `.sheet(item:)`。
enum MacTool: String, Identifiable, Hashable, CaseIterable {
    case cacheSync
    case deviceTransfer
    case lyricsConverter
    case duplicates

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cacheSync: CacheSyncLocalization.text("cache_sync_title")
        case .deviceTransfer: WiFiTransferText.string("nativeTitle")
        case .lyricsConverter: String(localized: "lyrics_converter_title")
        case .duplicates: String(localized: "Duplicate Song Cleanup")
        }
    }

    var systemImage: String {
        switch self {
        case .cacheSync: "externaldrive.badge.wifi"
        case .deviceTransfer: "laptopcomputer.and.iphone"
        case .lyricsConverter: "arrow.left.arrow.right"
        case .duplicates: "arrow.triangle.2.circlepath"
        }
    }
}

/// Release-safe, event-driven diagnostics. A busy run-loop turn is not a frame
/// time or a sampled stack; sleeping and nested modal loops are excluded.
@MainActor
final class MacHomePerformanceDiagnostics {
    private let now: () -> TimeInterval
    private let emit: (String) -> Void
    private let applicationIsActive: () -> Bool
    nonisolated(unsafe) private var observer: CFRunLoopObserver?
    private var context: (() -> String)?
    private var visible = false
    private var active = false
    private var covered = false
    private var visit = ""
    private var appearedAt: TimeInterval = 0
    private var navigationStartedAt: TimeInterval?
    private var busySince: TimeInterval?
    private var scrollStartedAt: TimeInterval?
    private var lastScrollLogAt = -Double.infinity
    private var logWindowAt: TimeInterval = 0
    private var loggedBusyTurns = 0
    private var busyTurns = 0
    private var suppressedBusyTurns = 0
    private var longestBusyTurn: TimeInterval = 0
    var refreshStage = "idle"
    var scheduledRefreshes = 0
    var refreshReason = "appear"
    var refreshDelay: TimeInterval = 0
    var refreshSequence = 0

    init(
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        applicationIsActive: @escaping () -> Bool = { NSApp?.isActive == true },
        emit: @escaping (String) -> Void = { plog($0) }
    ) {
        self.now = now
        self.applicationIsActive = applicationIsActive
        self.emit = emit
    }

    deinit {
        if let observer {
            CFRunLoopObserverInvalidate(observer)
        }
    }

    var isMonitoring: Bool { observer != nil }

    func navigationRequested() {
        navigationStartedAt = now()
        mark("navigate")
    }

    func setVisible(_ value: Bool, context: (() -> String)? = nil) {
        guard value != visible else { return }
        visible = value
        if value {
            self.context = context
            visit = String(UUID().uuidString.prefix(8))
            appearedAt = now()
            busyTurns = 0
            suppressedBusyTurns = 0
            longestBusyTurn = 0
            loggedBusyTurns = 0
            logWindowAt = appearedAt
            lastScrollLogAt = -Double.infinity
            let navigationMS = navigationStartedAt.map { Self.ms(appearedAt - $0) } ?? -1
            navigationStartedAt = nil
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
            let sectionList = PMScrollingControls.recyclesDashboardSections ? 1 : 0
            mark("appear", "version=\(version) build=\(build) navigation_ms=\(navigationMS) section_list=\(sectionList)")
        } else {
            mark("disappear", "visible_ms=\(Self.ms(now() - appearedAt)) busy_turns=\(busyTurns) worst_busy_ms=\(Self.ms(longestBusyTurn)) suppressed=\(suppressedBusyTurns)")
            self.context = nil
        }
        updateMonitoring()
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        if visible { mark(value ? "resume" : "suspend") }
        updateMonitoring()
    }

    func setCovered(_ value: Bool) {
        guard covered != value else { return }
        covered = value
        if visible { mark(value ? "covered" : "uncovered") }
        updateMonitoring()
    }

    func mark(_ event: String, _ fields: String = "") {
        emit("HomePerf v=1 visit=\(visit) uptime_ms=\(Self.ms(now())) event=\(event) stage=\(refreshStage) scrolling=\(scrollStartedAt != nil) \(fields) \(context?() ?? "")")
    }

    func markAfterCommit(_ event: String, since start: TimeInterval, fields: String = "") {
        let expectedVisit = visit
        // onAppear may itself run inside the commit observer. Enqueue first so
        // the measurement cannot sit idle waiting for the next user event.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isMonitoring, self.visit == expectedVisit else { return }
            MacFrameCommit.afterCurrentCommit { [weak self] in
                guard let self, self.isMonitoring, self.visit == expectedVisit else { return }
                self.mark(event, "elapsed_ms=\(Self.ms(self.now() - start)) \(fields)")
            }
        }
    }

    func scrollChanged(isScrolling: Bool) {
        guard visible, active, !covered, applicationIsActive() else { return }
        if isScrolling {
            if scrollStartedAt == nil { scrollStartedAt = now() }
        } else if let start = scrollStartedAt {
            scrollStartedAt = nil
            let time = now()
            if time - lastScrollLogAt >= 2 {
                lastScrollLogAt = time
                mark("scroll", "duration_ms=\(Self.ms(time - start))")
            }
        }
    }

    private func updateMonitoring() {
        busySince = nil
        scrollStartedAt = nil
        if let observer {
            CFRunLoopObserverInvalidate(observer)
            self.observer = nil
        }
        guard visible, active, !covered else { return }
        let activities: CFRunLoopActivity = [.entry, .exit, .afterWaiting, .beforeWaiting]
        observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, activities.rawValue, true, 2_100_001
        ) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.observe(activity) }
        }
        if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
        busySince = now()
    }

    func observe(_ activity: CFRunLoopActivity) {
        guard visible, active, !covered, applicationIsActive() else {
            busySince = nil
            return
        }
        let time = now()
        if activity == .entry || activity == .afterWaiting {
            busySince = time
        } else if activity == .beforeWaiting || activity == .exit {
            defer { busySince = nil }
            guard let start = busySince else { return }
            let duration = time - start
            guard duration >= 0.1 else { return }
            busyTurns += 1
            longestBusyTurn = max(longestBusyTurn, duration)
            if time - logWindowAt >= 10 {
                logWindowAt = time
                loggedBusyTurns = 0
            }
            guard loggedBusyTurns < 4 else { suppressedBusyTurns += 1; return }
            loggedBusyTurns += 1
            mark("main_busy", "busy_ms=\(Self.ms(duration)) busy_turns=\(busyTurns) suppressed=\(suppressedBusyTurns)")
        } else {
            busySince = nil
        }
    }

    static func ms(_ duration: TimeInterval) -> Int { Int((duration * 1000).rounded()) }
}

#if DEBUG
/// 侧栏换页的耗时: 点下去 → 新页 `onAppear` → 这一帧提交给屏幕 → 内容真正摆出来。
/// 每段一行 🧪 日志, 编译机上用调试脚本的 `route:` 换页量出来; 之后一秒的显示链接
/// 节拍另记一行(最长间隔、丢了几帧), 看入场动画卡不卡。
@MainActor
enum MacRouteTiming {
    private static var start: ContinuousClock.Instant?
    private static var label = ""
    private static var frames: MacRouteFrameRecorder?

    static func begin(_ route: MacRoute) {
        start = .now
        label = route.stableID
        PMWindowChromeTrace.start("route \(label)")
        frames?.stop()
        let recorder = MacRouteFrameRecorder(label: label)
        recorder.start()
        frames = recorder
        markAfterCommit("click committed")
    }

    static func mark(_ event: String) {
        guard let start else { return }
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        plog("🧪 route \(label) \(event) +\(Int(ms.rounded()))ms")
    }

    /// 这一轮主线程把图层树提交出去之后记一笔, 即「这一帧画好交出去了」。
    /// 要在运行循环的观察者回调之外调用(按钮动作、通知、主队列里的活): `onAppear` 这类
    /// 视图更新里的回调本身就在提交那一轮的观察者里, 那时挂上的要等下一轮才轮到。
    static func markAfterCommit(_ event: String) {
        MacFrameCommit.afterCurrentCommit { mark(event) }
    }
}

/// 换页之后一秒里显示链接的节拍。主线程被占住时回调会断档, 断档按屏幕刷新间隔折成丢了几帧。
@MainActor
private final class MacRouteFrameRecorder: NSObject {
    private let label: String
    private var link: CADisplayLink?
    private var origin: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var ticks = 0
    private var dropped = 0
    private var longest: CFTimeInterval = 0
    private var interval: CFTimeInterval = 1.0 / 60

    init(label: String) {
        self.label = label
    }

    func start() {
        guard let screen = NSScreen.main else { return }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        // 从点下去那一刻算起: 点下去这一轮就建新页的话, 第一拍要等它建完才来。
        origin = CACurrentMediaTime()
        last = origin
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        interval = max(link.targetTimestamp - link.timestamp, 1.0 / 240)
        let gap = now - last
        longest = max(longest, gap)
        dropped += max(0, Int((gap / interval).rounded()) - 1)
        ticks += 1
        last = now
        guard now - origin >= 1 else { return }
        plog("🧪 route \(label) frames ticks=\(ticks) longest=\(Int((longest * 1000).rounded()))ms dropped=\(dropped) refresh=\(Int((1 / interval).rounded()))Hz")
        stop()
    }
}
#endif

/// 等这一轮主线程把改动提交给屏幕之后再做一件事。
///
/// Core Animation 在主运行循环进入休眠前(BeforeWaiting, order 2000000)提交图层树。这里挂一个
/// 排在它后面的一次性观察者, 提交完再把活投回主队列 —— 投进主队列会把运行循环马上叫醒,
/// 不用等下一个事件; 那一轮里改的状态在那一轮末尾另成一帧。
@MainActor
enum MacFrameCommit {
    static func afterCurrentCommit(_ body: @escaping @MainActor () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            false,
            2_100_000
        ) { _, _ in
            DispatchQueue.main.async { body() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}

@MainActor
enum MacPersistedRouteCodec {
    static let persistedRouteKey = "primuse.navigation.macRoute.v1"

    /// 首帧挂载前不依赖曲库实例算出的初始路由:
    /// 上次不在首页时直接落到目标栏(歌单/音乐源先落对应总览栏),避免启动首帧先挂载首页再立即切走。
    static func initialStaticRoute(defaults: UserDefaults = .standard) -> MacRoute {
        guard let persistedID = defaults.string(forKey: persistedRouteKey) else {
            return .home
        }
        return staticRoute(for: persistedID) ?? .home
    }

    static func staticRoute(for persistedID: String) -> MacRoute? {
        switch persistedID {
        case "home", "stats":
            return .home
        case "search":
            return .search
        case "sources":
            return .sources
        case "liked":
            return .liked
        default:
            break
        }
        if let rawValue = identifier(in: persistedID, after: "section:"),
           let section = LibrarySection(rawValue: rawValue) {
            switch section {
            case .statistics, .recommendations:
                return .home
            default:
                return .section(section)
            }
        }
        if identifier(in: persistedID, after: "playlist:") != nil ||
            identifier(in: persistedID, after: "smart:") != nil {
            return .section(.playlists)
        }
        if identifier(in: persistedID, after: "source:") != nil {
            return .sources
        }
        return nil
    }

    static func resolvedLaunchRoute(
        defaults: UserDefaults = .standard,
        library: MusicLibrary,
        sourcesStore: SourcesStore
    ) -> MacRoute {
        let restored = defaults.string(forKey: persistedRouteKey)
            .flatMap { route(for: $0, library: library, sourcesStore: sourcesStore) } ?? .home
        switch restored {
        case .stats, .section(.statistics), .section(.recommendations):
            return .home
        default:
            return restored
        }
    }

    static func persistenceID(for route: MacRoute) -> String {
        switch route {
        case .home: return "home"
        case .stats: return "stats"
        case .search: return "search"
        case .sources: return "sources"
        case .section(let section): return "section:\(section.rawValue)"
        case .liked: return "liked"
        case .playlist(let playlist): return "playlist:\(playlist.id)"
        case .smartPlaylist(let smartPlaylist): return "smart:\(smartPlaylist.id)"
        case .source(let sourceID): return "source:\(sourceID)"
        }
    }

    static func route(
        for persistedID: String,
        library: MusicLibrary,
        sourcesStore: SourcesStore
    ) -> MacRoute? {
        switch persistedID {
        case "home": return .home
        case "stats": return .stats
        case "search": return .search
        case "sources": return .sources
        case "liked": return .liked
        default: break
        }
        if let rawValue = identifier(in: persistedID, after: "section:"),
           let section = LibrarySection(rawValue: rawValue) {
            return .section(section)
        }
        if let playlistID = identifier(in: persistedID, after: "playlist:") {
            if playlistID == MusicLibrary.dislikedSongsPlaylistID, library.dislikedPlaylistEntryCount > 0 {
                return .playlist(library.dislikedPlaylistForDisplay)
            }
            guard let playlist = library.playlists.first(where: { $0.id == playlistID }) else {
                return .section(.playlists)
            }
            return .playlist(playlist)
        }
        if let smartPlaylistID = identifier(in: persistedID, after: "smart:") {
            guard let smartPlaylist = library.smartPlaylists.first(where: { $0.id == smartPlaylistID }) else {
                return .section(.playlists)
            }
            return .smartPlaylist(smartPlaylist)
        }
        if let sourceID = identifier(in: persistedID, after: "source:") {
            return sourcesStore.sources.contains(where: { $0.id == sourceID })
                ? .source(sourceID)
                : .sources
        }
        return nil
    }

    private static func identifier(in value: String, after prefix: String) -> String? {
        guard value.hasPrefix(prefix) else { return nil }
        return String(value.dropFirst(prefix.count))
    }
}

extension Notification.Name {
    static let primuseDetailOpenAlbum = Notification.Name("primuse.detail.openAlbum")
    static let primuseDetailOpenArtist = Notification.Name("primuse.detail.openArtist")
    static let primuseDetailOpenArtistAllSongs = Notification.Name("primuse.detail.openArtistAllSongs")
    /// 把一张歌单压进详情栈(object 是 `Playlist` 或 `SmartPlaylist`)。macOS 15 首页的点按面用它,
    /// 新系统上首页直接用 `NavigationLink`。
    static let primuseDetailOpenPlaylist = Notification.Name("primuse.detail.openPlaylist")
    static let primuseSelectScrobble = Notification.Name("primuse.route.scrobble")
    /// 跳到「歌单」总览 (删除当前歌单后用)。主容器同时会清掉详情栈, 避免栈里
    /// 还压着刚删掉那张歌单的空详情。
    static let primuseSelectPlaylists = Notification.Name("primuse.route.playlists")
    /// 把主窗口侧栏换到这个路由(object 是 `MacRoute`)。设置窗口里「不喜欢的歌」的「在歌单里打开」、通知记录里的「打开音乐源」用它。
    static let primuseSelectRoute = Notification.Name("primuse.route.select")
    /// 跳到侧栏的「电台」项。首页电台分区的「全部」用它 —— 侧栏本来就有这一项,
    /// push 一个带返回键的新页面等于同一个目的地有两条路径。
    static let primuseSelectRadio = Notification.Name("primuse.route.radio")
    /// 跳到侧栏的「有声」项。首页「在听的书」一栏的「全部」用它, 理由同上。
    /// object 是 `LibrarySection` 时跳到那一项(首页「播客更新」给 `.podcasts`)。
    static let primuseSelectSpokenWord = Notification.Name("primuse.route.spokenWord")
    /// 打开一本有声书的详情(object 是书的 id)。播放页「转到这本书」用它:
    /// 先切到侧栏的「有声」, 再把书压进那一栏的详情栈, 返回就回到书架。
    static let primuseDetailOpenSpokenWordBook = Notification.Name("primuse.detail.openSpokenWordBook")
    /// 菜单栏打开工具面板, object 是 `MacTool.rawValue`。
    static let primuseOpenMacTool = Notification.Name("primuse.mac.openTool")
    /// 菜单栏开关智能推荐面板。
    static let primuseToggleRecommendationsPanel = Notification.Name("primuse.mac.toggleRecommendations")
    /// 菜单栏打开听歌统计。
    static let primuseOpenListeningStats = Notification.Name("primuse.mac.openListeningStats")
    /// 菜单栏「显示 → 切换侧栏」。
    static let primuseToggleSidebar = Notification.Name("primuse.mac.toggleSidebar")
}
#endif
