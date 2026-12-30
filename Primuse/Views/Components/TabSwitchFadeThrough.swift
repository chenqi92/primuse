#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 切页时写偏好会唤醒已访问页面的 AppStorage。选中状态立即生效，连续点按只在停稳后写一次。
@MainActor @Observable
final class AppTabSelection {
    private(set) var pending: Change?
    private var committed: Int?
}

extension AppTabSelection {
    struct Change: Equatable {
        let source: Int
        let destination: Int
    }

    static let key = "primuse.navigation.selectedTab.v1"
    private(set) static weak var latest: AppTabSelection?

    func value(stored: Int) -> Int {
        // 导航回调可能保留上一次渲染的 AppStorage，落盘后仍要读到最新选择。
        pending?.destination ?? committed ?? stored
    }

    func select(_ tab: Int, stored: Binding<Int>, afterTransition: Bool = false) {
        Self.latest = self
        let source = committed ?? stored.wrappedValue
        if afterTransition, tab != source {
            pending = Change(source: source, destination: tab)
        } else {
            committed = tab
            pending = nil
            if source != tab { stored.wrappedValue = tab }
        }
    }

    func restore(_ tab: Int) {
        if committed != tab { committed = tab }
        if let pending, pending.source != tab { self.pending = nil }
    }

    func flush(to stored: Binding<Int>) {
        guard let pending else { return }
        // 另一窗口或外部导航已改过选择时，以它为准。
        let current = stored.wrappedValue
        guard current == pending.source else { restore(current); return }
        committed = pending.destination
        self.pending = nil
        stored.wrappedValue = pending.destination
    }
}

struct TabSelectionObserver: View {
    let selection: AppTabSelection
    @Binding var stored: Int
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let change = selection.pending
        Color.clear.frame(width: 0, height: 0)
            .task(id: change) {
                guard change != nil else { return }
                await UserScrollActivityMonitor.shared.waitUntilSettled()
                guard !Task.isCancelled, change == selection.pending else { return }
                selection.flush(to: $stored)
            }
            .onChange(of: stored) { _, tab in selection.restore(tab) }
            .onChange(of: phase) { _, phase in if phase != .active { selection.flush(to: $stored) } }
            .onDisappear { selection.flush(to: $stored) }
    }
}

/// Binding 初始化会读取当前标签，将这次观察限制在 TabView 内。
struct TabSelectionHost<Content: View>: View {
    let content: () -> Content
    @AppStorage(AppTabConfiguration.scrollToTopStorageKey) private var scrollToTop = false

    var body: some View {
        // 整个 TabView 共用一个观察者。把控制器包在单页的 NavigationStack 外面会阻断系统的点按返回。
        content().background {
            if scrollToTop, UIDevice.current.userInterfaceIdiom == .phone {
                ActiveTabTapObserver(enabled: true)
            }
        }
    }
}

/// 没有触摸时，首屏布局和资料库恢复也可能占满主线程。连续几次按时醒来才开始一段预排。
struct SettingsTabIdleWindow {
    static let interval = Duration.milliseconds(60)
    private var samples = 0

    mutating func record(elapsed: Duration, settled: Bool) -> Bool {
        // 多等了一帧以上，或者中间有过交互，从头观察。
        if !settled || elapsed > Self.interval + .milliseconds(16) {
            samples = 0
            return false
        }
        samples += 1
        return samples >= 5
    }

    @MainActor static func wait(until deadline: ContinuousClock.Instant) async -> Bool {
        var idle = Self()
        while !Task.isCancelled {
            let start = ContinuousClock.now
            guard start < deadline else { return false }
            do { try await Task.sleep(for: interval, tolerance: .milliseconds(3)) }
            catch { return false }
            let end = ContinuousClock.now
            guard end < deadline, !Task.isCancelled else { return false }
            let now = Date()
            let activity = UserScrollActivityMonitor.shared.activity(now: now)
            let settled = LibraryPublishTimingPolicy.isSettled(activity, now: now)
            if idle.record(elapsed: end - start, settled: settled) { return true }
        }
        return false
    }
}

/// 在当前窗口里预排设置标签，避免第一次切换时才创建导航栏、搜索框和列表。
struct SettingsTabPrewarmer: View {
    @Binding var isPlayerPresented: Bool
    let isEnabled: Bool
    let selection: AppTabSelection
    let stored: Int
    @State private var target = Target()
    @State private var finished = false

    private final class Target {
        weak var anchor: UIView?
    }

    var body: some View {
        if !finished {
            let selected = selection.value(stored: stored) == AppNavigationTab.settings.rawValue
            let eligible = isEnabled && !selected && !isPlayerPresented
            PageSwitchAnchor { target.anchor = $0 }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onChange(of: selected, initial: true) { _, showing in
                    if showing { finished = true }
                }
                .task(id: eligible) {
                    guard eligible else { return }
                    do { try await Task.sleep(for: .seconds(3)) }
                    catch { return }
                    guard let window = target.anchor?.window else { return }
                    let deadline = ContinuousClock.now + .seconds(LibraryPublishTimingPolicy.maximumScrollHold)
                    _ = await TabSwitchFadeThrough.prepareSettings(in: window) {
                        guard await SettingsTabIdleWindow.wait(until: deadline) else { return false }
                        return target.anchor?.window === window && !finished && !isPlayerPresented
                            && selection.value(stored: stored) != AppNavigationTab.settings.rawValue
                    }
                    if !Task.isCancelled { finished = true }
                }
        }
    }
}

/// 预排也会触发 SwiftUI 的出现回调。首次真正选中前不接导航请求、不请求商店。
struct SettingsTabActivation: ViewModifier {
    let selection: AppTabSelection
    let stored: Int
    @State private var opened = false

    func body(content: Content) -> some View {
        let active = opened || selection.value(stored: stored) == AppNavigationTab.settings.rawValue
        content.environment(\.isSettingsPrewarm, !active)
            .onChange(of: active, initial: true) { _, active in
                if active { opened = true }
            }
    }
}

/// 标签换页会让旧页的缩略图一起消失。短时间切回时保留原图层，普通列表滚出仍立即释放。
@MainActor
final class TabThumbnailRelease {
    static let shared = TabThumbnailRelease()
    // 首页轮播卡比列表图标大，按原来 48 张 256² RGBA 图的总量共用额度。
    private static let byteLimit = 48 * 256 * 256 * 4
    private var bytes = 0
    private var deadline: ContinuousClock.Instant?
    private typealias Batch = [ObjectIdentifier: (bytes: Int, release: () -> Void)]
    private var pending: Batch = [:]
    private var draining: Batch?
    private var cleanup: Task<Void, Never>?

    func begin() {
        deadline = .now + .seconds(TabSwitchTransitionPolicy.fadeOutDuration + TabSwitchTransitionPolicy.fadeInDuration)
        // 连续横拖时，从最后一次换页算释放上限，避免刚切回就批量清空缩略图。
        if cleanup != nil {
            cleanup?.cancel()
            cleanup = nil
            if !pending.isEmpty { scheduleCleanup() }
        }
    }

    func postpone(_ owner: AnyObject, image: UIImage, release: @escaping () -> Void) -> Bool {
        cancel(owner)
        guard let deadline, ContinuousClock.now < deadline, pending.count + (draining?.count ?? 0) < 48,
              let bitmap = image.cgImage, max(bitmap.width, bitmap.height) <= 768 else { return false }
        let cost = bitmap.bytesPerRow * bitmap.height
        guard cost <= Self.byteLimit - bytes else { return false }
        pending[ObjectIdentifier(owner)] = (cost, release)
        bytes += cost
        if cleanup == nil { scheduleCleanup() }
        return true
    }

    private func scheduleCleanup() {
        cleanup = Task { @MainActor [weak self] in
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 2)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func cancel(_ owner: AnyObject) {
        guard !pending.isEmpty || draining != nil else { return }
        let key = ObjectIdentifier(owner)
        if let entry = pending.removeValue(forKey: key) ?? draining?.removeValue(forKey: key) {
            bytes -= entry.bytes
        }
    }

    func flush() {
        guard draining == nil else { return }
        cleanup?.cancel()
        cleanup = nil
        deadline = nil
        // 释放回调中可能切回或再次离屏。未执行项仍可取消，同一封面重新登记时只进下一批。
        draining = pending
        pending = [:]
        defer { draining = nil }
        while let entry = draining?.popFirst()?.value {
            bytes -= entry.bytes
            entry.release()
        }
    }
}

/// 从第一次切页起停下已开始的整库推荐计算。播放页和应用后台各有自己的暂停原因。
@MainActor
final class TabRecommendationPause {
    static let shared = TabRecommendationPause(intents: .shared, albums: .shared)

    private let intents: ListeningIntentService
    private let albums: AlbumRecommendationService
    private var resuming: Task<Void, Never>?

    init(intents: ListeningIntentService, albums: AlbumRecommendationService) {
        self.intents = intents
        self.albums = albums
    }

    func begin() {
        guard resuming == nil else { return }
        intents.setRefreshSuspended(true, for: .tabSwitch)
        albums.setRefreshSuspended(true, for: .tabSwitch)
        resuming = Task { @MainActor in
            await UserScrollActivityMonitor.shared.waitUntilSettled()
            resuming = nil
            intents.setRefreshSuspended(false, for: .tabSwitch)
            albums.setRefreshSuspended(false, for: .tabSwitch)
        }
    }
}

/// 底部标签换页的「淡出淡入」（规则见 `TabSwitchTransitionPolicy`）：换之前截下旧页盖住内容区，换完旧页先淡出，
/// 新页随后淡入并从略小一点放大到原大。系统的标签页（`TabView`）本身换页没有过渡。
///
/// 盖的是标签子页底部安全区以上那一块：标签栏、iOS 26 的底部附件（迷你播放条）、更早系统上让出来的迷你条位置都在
/// 安全区里，不进截图，换页时不闪。动画在合成器里跑：新页第一次建得慢时旧页一直盖着，建好后照样走完。
@MainActor
enum TabSwitchFadeThrough {
    /// 各窗口里标签页根上的锚点（iPad 多窗口时各有一个），从它找到窗口和标签控制器。
    private static let anchors = NSHashTable<UIView>.weakObjects()
    private static weak var pendingCover: UIView?
    private static weak var lastTabs: UITabBarController?
    private static var lastSwitch: (from: Int, to: Int, until: ContinuousClock.Instant)?
    private static weak var enteringView: UIView?
    private static let scaleKey = "primuse.tab.entry"
    private static let opacityKey = "primuse.tab.opacity"

    static func attach(_ anchor: UIView) {
        anchors.add(anchor)
    }

    private static func settingsTarget(in window: UIWindow) -> (page: UIViewController, visible: UIView)? {
        guard window.isKeyWindow, !window.isHidden, window.rootViewController?.presentedViewController == nil,
              let tabs = tabBarController(in: window.rootViewController), tabs.presentedViewController == nil,
              let visible = tabs.selectedViewController?.viewIfLoaded, visible.window === window,
              !visible.bounds.isEmpty, tabs.transitionCoordinator == nil else { return nil }
        let title = String(localized: "settings_title")
        guard let tab = tabs.tabs.first(where: { !$0.isHidden && $0.title == title }),
              tab !== tabs.selectedTab, let page = tab.viewController,
              page !== tabs.selectedViewController, page.viewIfLoaded?.superview == nil else { return nil }
        return (page, visible)
    }

    /// 加载和排版分开让出主线程。等待时不挂载隐藏视图，系统可随时接手真正的切页。
    static func prepareSettings(in window: UIWindow, whenIdle: @MainActor () async -> Bool) async -> Bool {
        guard await whenIdle(), !Task.isCancelled else { return false }
        let start = CACurrentMediaTime()
        guard let target = settingsTarget(in: window) else { return false }
        target.page.loadViewIfNeeded()
        let load = (CACurrentMediaTime() - start) * 1000
        guard await whenIdle(), !Task.isCancelled else { return false }
        let layoutStart = CACurrentMediaTime()
        guard let current = settingsTarget(in: window), current.page === target.page,
              current.visible === target.visible, let view = current.page.viewIfLoaded, view.window == nil else { return false }
        let prepared = layoutSettings(view, matching: current.visible, in: window)
        if FrameRateMonitor.shared.isRunning {
            let layout = (CACurrentMediaTime() - layoutStart) * 1000
            plog(String(format: "🎞️ settings tab prepare %@ %.1fms load %.1fms layout %.1fms",
                        prepared ? "ready" : "skipped", load + layout, load, layout))
        }
        return prepared
    }

    private static func layoutSettings(_ view: UIView, matching visible: UIView, in window: UIWindow) -> Bool {
        // 脱离窗口时，SwiftUI 即使做了 layout 也不会创建导航栈和列表。只在这一轮同步布局中挂载。
        let host = UIView(frame: visible.convert(visible.bounds, to: window))
        host.isHidden = true
        host.accessibilityElementsHidden = true
        host.isUserInteractionEnabled = false
        window.insertSubview(host, at: 0)
        defer {
            if view.superview === host { view.removeFromSuperview() }
            host.removeFromSuperview()
        }
        UIView.performWithoutAnimation {
            view.frame = host.bounds
            host.addSubview(view)
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
        return !view.subviews.isEmpty
    }

    private static var transitionDuration: TimeInterval {
        TabSwitchTransitionPolicy.fadeOutDuration + TabSwitchTransitionPolicy.fadeInDuration
    }

    /// 侧栏也要给新页的首次布局留出时间，但不触碰其他窗口的标签栏或转场截图。
    static func reserveContentSwitch(recommendations: TabRecommendationPause = .shared) {
        TabThumbnailRelease.shared.begin()
        UserScrollActivityMonitor.shared.recordInteraction(lasting: transitionDuration)
        recommendations.begin()
    }

    /// 用户点了另一个标签、真的换页之前调用。
    static func begin(from: Int, to: Int, extraSection: LibrarySection? = nil, now: ContinuousClock.Instant = .now,
                      recommendations: TabRecommendationPause = .shared, home: HomeRefreshCoordinator? = nil) {
        let started = CACurrentMediaTime()
        defer {
            if from != to { FrameRateMonitor.shared.measureTabSwitch(destination: to, started: started) }
        }
        pendingCover?.removeFromSuperview()
        pendingCover = nil
        enteringView?.layer.removeAnimation(forKey: scaleKey)
        enteringView?.layer.removeAnimation(forKey: opacityKey)
        enteringView = nil
        if from != to {
            reserveContentSwitch(recommendations: recommendations)
            // 旧页的 onDisappear 要等转场结束才执行，提前让这扇窗口里的整库遍历退出。
            if from == AppNavigationTab.home.rawValue, let home {
                home.cancelAll()
                home.tabSections?.leaveTab(scrollY: home.scrollY)
            }
        }
        guard TabSwitchTransitionPolicy.animates(from: from, to: to) else {
            lastSwitch = nil
            return
        }
        let windows = anchors.allObjects.compactMap(\.window)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              let tabs = tabBarController(in: window.rootViewController),
              let outgoing = tabs.selectedViewController?.view else { return }
        // 同一对标签还在来回切时，保留系统标签栏的跟手反馈，避免每次折返都合成一张整页快照和半透明的新页。
        let continuous = lastTabs === tabs && lastSwitch.map { $0.to == from && now < $0.until } == true
        let returning = continuous && lastSwitch?.from == to
        lastTabs = tabs
        lastSwitch = (from, to, now + .seconds(transitionDuration + LibraryPublishTimingPolicy.scrollSettleDelay))
        guard !returning else { return }
        // 系统横滑已完成选中时，截到的是新页本身。它既不需要旧页遮罩，也不会再换一次控制器。
        let title = AppNavigationTab(rawValue: to).map { String(localized: String.LocalizationValue($0.titleKey)) }
            ?? extraSection?.localizedTitle
        if let title, tabs.selectedTab?.title == title { return }
        var insets = UIEdgeInsets.zero
        insets.bottom = outgoing.safeAreaInsets.bottom
        let bar = tabs.tabBar
        if bar.window === window, !bar.isHidden, bar.bounds.height > bar.bounds.width {
            // Duo 竖栏与迷你条位于侧边，随界面方向切换左右。
            insets.left = outgoing.safeAreaInsets.left
            insets.right = outgoing.safeAreaInsets.right
        }
        let content = outgoing.convert(outgoing.bounds.inset(by: insets), to: window)
        guard let cover = PageSwitchCover.cover(content, from: outgoing, in: window) else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        // SwiftUI 可能到下一次布局才把选中页交给 UIKit。等到换页再揭开，取消选择时也要撤掉截图。
        pendingCover = cover
        Task { @MainActor [weak tabs, weak outgoing, weak cover] in
            for _ in 0..<4 {
                guard let cover, cover === pendingCover, cover.window != nil else { return }
                if let incoming = tabs?.selectedViewController?.viewIfLoaded, incoming !== outgoing { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard let cover, cover === pendingCover else { return }
            PageSwitchCover.fade(cover, duration: TabSwitchTransitionPolicy.fadeOutDuration)
            guard let incoming = tabs?.selectedViewController?.viewIfLoaded, incoming !== outgoing,
                  incoming.window != nil else { return }
            animateEntry(incoming, reduceMotion: reduceMotion)
        }
    }

    static func animateEntry(_ incoming: UIView, reduceMotion: Bool) {
        let delay = TabSwitchTransitionPolicy.fadeOutDuration
        let duration = TabSwitchTransitionPolicy.fadeInDuration
        // 不修改页面本身的透明度与坐标。折返时只撤掉本次动画，页面立即可见且不打断系统转场。
        incoming.layer.removeAnimation(forKey: scaleKey)
        incoming.layer.removeAnimation(forKey: opacityKey)
        guard UIView.areAnimationsEnabled else { return }
        enteringView = incoming
        func animate(_ path: String, from: Double, key: String) {
            let animation = CAKeyframeAnimation(keyPath: path)
            animation.values = [from, from, 1]
            animation.keyTimes = [0, NSNumber(value: delay / (delay + duration)), 1]
            animation.duration = delay + duration
            animation.timingFunctions = [.init(name: .linear), .init(name: .easeOut)]
            incoming.layer.add(animation, forKey: key)
        }
        animate("opacity", from: 0, key: opacityKey)
        if !reduceMotion {
            animate("transform.scale", from: TabSwitchTransitionPolicy.startScale(reduceMotion: false), key: scaleKey)
        }
    }

    static func tabBarController(in root: UIViewController?) -> UITabBarController? {
        guard let root else { return nil }
        if let tabs = root as? UITabBarController { return tabs }
        for child in root.children {
            if let tabs = tabBarController(in: child) { return tabs }
        }
        return nil
    }
}

extension View {
    /// 挂在标签页（`TabView`）上：换页时 `TabSwitchFadeThrough` 从这里找到所在的窗口。
    func tabSwitchFadeThroughAnchor() -> some View {
        background { PageSwitchAnchor { TabSwitchFadeThrough.attach($0) } }
    }
}
#endif
