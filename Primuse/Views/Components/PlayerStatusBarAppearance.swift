#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// SwiftUI 替换播放页时，新旧宿主可能同时挂在同一个父控制器上，且泛型内容不同。
private protocol PlayerStatusBarHost: AnyObject {}

/// 播放页的宿主控制器。SwiftUI 的根控制器自己没定状态栏时，交给最后加进来的子控制器，播放页第一次
/// 展开后就是这一个；下层导航栏在状态栏显隐链上始终保持归属，需要白字时仅在主窗口内由本控制器声明
/// `.lightContent`（见 `PlayerStatusBarOwnershipPolicy`），不再新建抢占状态栏归属的独立窗口（留言 #19）。
final class PlayerRenderHostController<Content: View>: UIViewController, PlayerStatusBarHost {
    private let hostingController: UIHostingController<Content>
    let stageView = PlayerOverlayMorphStageView()
    private(set) var isShowing = false
    private(set) var prefersLightStatusBar = false
    private(set) var isInteractive = true
    private(set) var coversUnderlyingContent = false
    /// 藏起或露出了元素，还没通知系统。
    private var owesAccessibilityUpdate = false
    var announceAccessibilityUpdate: @MainActor () -> Void = {
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    var rootView: Content {
        get { hostingController.rootView }
        set { hostingController.rootView = newValue }
    }

    init(rootView: Content) {
        let hosting = UIHostingController(rootView: rootView)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        self.hostingController = hosting
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var hostWindow: UIWindow? { viewIfLoaded?.window ?? parent?.viewIfLoaded?.window }

    override func loadView() {
        view = stageView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(hostingController)
        stageView.installHostedView(hostingController.view)
        hostingController.didMove(toParent: self)
        syncViewInteractionAndAccessibility()
    }

    func applySurfaceState(
        isShowing: Bool,
        prefersLightStatusBar: Bool,
        isInteractive: Bool,
        coversUnderlyingContent: Bool
    ) {
        if self.isInteractive != isInteractive || self.coversUnderlyingContent != coversUnderlyingContent {
            self.isInteractive = isInteractive
            self.coversUnderlyingContent = coversUnderlyingContent
            syncViewInteractionAndAccessibility()
        }
        applyStatusBarState(isShowing: isShowing, prefersLightStatusBar: prefersLightStatusBar)
        // 收到通知的读屏、语音控制会当场重读整棵元素树。展开和收起途中先记着，铺满停稳或落回迷你条后只说一次。
        if coversUnderlyingContent || !isShowing { settleAccessibilityUpdate() }
    }

    private func settleAccessibilityUpdate() {
        guard owesAccessibilityUpdate else { return }
        owesAccessibilityUpdate = false
        announceAccessibilityUpdate()
    }

    private func syncViewInteractionAndAccessibility() {
        guard let hostView = viewIfLoaded else { return }
        var accessibilityChanged = false
        if hostView.isUserInteractionEnabled != isInteractive {
            hostView.isUserInteractionEnabled = isInteractive
        }
        let hidesAccessibility = !isInteractive
        if hostView.accessibilityElementsHidden != hidesAccessibility {
            hostView.accessibilityElementsHidden = hidesAccessibility
            accessibilityChanged = true
        }
        if hostView.accessibilityViewIsModal != coversUnderlyingContent {
            hostView.accessibilityViewIsModal = coversUnderlyingContent
            accessibilityChanged = true
        }
        // 这两项直接改在 UIView 上，外层 SwiftUI 不知道；挂上窗口后变了要告诉系统重新取一遍元素。
        if accessibilityChanged, hostView.window != nil { owesAccessibilityUpdate = true }
    }

    func applyStatusBarState(isShowing: Bool, prefersLightStatusBar: Bool) {
        let showingChanged = self.isShowing != isShowing
        let lightChanged = self.prefersLightStatusBar != prefersLightStatusBar
        guard showingChanged || lightChanged else { return }
        let ownersBefore = statusBarOwners
        let lightContentBefore = self.isShowing && self.prefersLightStatusBar
        self.isShowing = isShowing
        self.prefersLightStatusBar = prefersLightStatusBar
        let ownersAfter = statusBarOwners
        var refreshesOnEveryChange = false
        if #available(iOS 26.0, *) { refreshesOnEveryChange = true }
        PlayerStatusBarOverlay.shared.apply(
            prefersLightContent: isShowing && prefersLightStatusBar,
            from: self,
            in: hostWindow,
            animated: lightChanged,
            showingChanged: showingChanged,
            isShowing: isShowing,
            refreshesAppearance: PlayerStatusBarOwnershipPolicy.needsAppearanceRefresh(
                lightContentChanged: lightContentBefore != (isShowing && prefersLightStatusBar),
                visibilityOwnerChanged: ownersBefore.visibility != ownersAfter.visibility,
                styleOwnerChanged: ownersBefore.style != ownersAfter.style,
                refreshesOnEveryChange: refreshesOnEveryChange
            )
        )
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isShowing && prefersLightStatusBar {
            PlayerStatusBarOverlay.shared.apply(
                prefersLightContent: true,
                from: self,
                in: hostWindow,
                animated: false,
                showingChanged: false,
                isShowing: true,
                refreshesAppearance: true
            )
        }
        PlayerUnderlyingLayoutProbe.record("appear", in: hostWindow, player: self)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // 电台、MV 收起就整页拆掉，等不到落定后的那次更新。
        settleAccessibilityUpdate()
        PlayerStatusBarOverlay.shared.release(from: self)
        PlayerUnderlyingLayoutProbe.record("disappear", in: hostWindow, player: self)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        let inner = hostingController.preferredStatusBarStyle
        if inner != .default { return inner }
        return isShowing && prefersLightStatusBar ? .lightContent : .default
    }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    /// 和播放页并排挂在根控制器下的可见页面（标签页、极简外壳、平板分栏），跳过透明预热子控制器。
    private var underlyingContent: UIViewController? {
        parent?.children.last { candidate in
            // 两个播放页都把对方当作下层会让 UIKit 在查询安全区时无限递归。
            !(candidate is PlayerStatusBarHost) && PlayerUnderlyingLayoutProbe.isHierarchyShown(candidate.viewIfLoaded)
        }
    }

    /// 只看播放页自己这一支时，系统最终问到的那个控制器（全屏效果、MV 可能挂在更里面的子控制器上）。
    private func playerEffectiveController(_ child: (UIViewController) -> UIViewController?, first: UIViewController?) -> UIViewController {
        var current: UIViewController = hostingController
        var next = first
        var steps = 0
        while let candidate = next, candidate !== current, steps < 16 {
            current = candidate
            next = child(candidate)
            steps += 1
        }
        return current
    }

    private var playerHidesStatusBar: Bool {
        playerEffectiveController({ $0.childForStatusBarHidden }, first: hostingController.childForStatusBarHidden).prefersStatusBarHidden
    }

    override var childForStatusBarHidden: UIViewController? {
        let underlying = underlyingContent
        switch visibilityOwner(hasUnderlyingContent: underlying != nil) {
        case .underlyingContent: return underlying
        case .player: return hostingController.childForStatusBarHidden ?? hostingController
        }
    }

    override var childForStatusBarStyle: UIViewController? {
        let underlying = underlyingContent
        let (owner, innerDeclaresStyle) = styleOwnership(hasUnderlyingContent: underlying != nil)
        switch owner {
        case .underlyingContent: return underlying
        case .player: return innerDeclaresStyle ? (hostingController.childForStatusBarStyle ?? hostingController) : nil
        }
    }

    private func visibilityOwner(hasUnderlyingContent: Bool) -> PlayerStatusBarOwnershipPolicy.Owner {
        PlayerStatusBarOwnershipPolicy.visibilityOwner(
            isPlayerShowing: isShowing,
            playerHidesStatusBar: playerHidesStatusBar,
            hasUnderlyingContent: hasUnderlyingContent
        )
    }

    private func styleOwnership(
        hasUnderlyingContent: Bool
    ) -> (owner: PlayerStatusBarOwnershipPolicy.Owner, innerDeclaresStyle: Bool) {
        let styleSource = playerEffectiveController({ $0.childForStatusBarStyle }, first: hostingController.childForStatusBarStyle)
        let innerDeclaresStyle = styleSource.preferredStatusBarStyle != .default
        let declaresStyle = prefersLightStatusBar || innerDeclaresStyle
        let owner = PlayerStatusBarOwnershipPolicy.styleOwner(
            isPlayerShowing: isShowing,
            playerHidesStatusBar: playerHidesStatusBar,
            playerDeclaresStyle: declaresStyle,
            hasUnderlyingContent: hasUnderlyingContent
        )
        return (owner, innerDeclaresStyle)
    }

    /// 这一刻藏不藏状态栏、字色各听谁的;展开、收起前后比一比,决定要不要让系统重新问。
    private var statusBarOwners: (visibility: PlayerStatusBarOwnershipPolicy.Owner, style: PlayerStatusBarOwnershipPolicy.Owner) {
        let hasUnderlying = underlyingContent != nil
        return (visibilityOwner(hasUnderlyingContent: hasUnderlying), styleOwnership(hasUnderlyingContent: hasUnderlying).owner)
    }
}

/// 「播放页始终用深色」而系统是浅色时,播放页开着的那段时间状态栏换成白字(#313 那时只能整个藏起来)。
///
/// 主路径直接由主窗口里的 `PlayerRenderHostController` 通过 `preferredStatusBarStyle = .lightContent`
/// 与 `childForStatusBarStyle` 驱动,不新建额外 `UIWindow`:iOS 18 灵动岛机型上一旦盖上 `windowLevel = .normal + 1`
/// 的独立状态栏窗口,主窗口会失去场景的状态栏归属,里面的 `UINavigationController` 随即在状态栏底(54pt)
/// 与安全区顶(59pt)之间来回重算而跳动(留言 #19 / REQ-165)。
///
/// 仅在 iOS 26 起(无 54pt↔59pt 归属跳变)且根控制器显式锁死了 `preferredColorScheme(.light)` 不把样式链
/// 往下传给 `PlayerRenderHostController` 时,才退回透明覆盖窗口兜底。
@MainActor
final class PlayerStatusBarOverlay {
    static let shared = PlayerStatusBarOverlay()

    private var window: PassthroughWindow?
    private let controller = StatusBarStyleController()
    /// 仅兜底小窗口盖着时用来跟主窗口对状态栏显隐与边缘手势。
    private var hostWatch: Timer?
    private weak var activePlayer: UIViewController?
    private var lastLightContent = false

    private init() {}

    func apply(
        prefersLightContent: Bool,
        from player: UIViewController,
        in host: UIWindow?,
        animated: Bool,
        showingChanged: Bool,
        isShowing: Bool,
        refreshesAppearance: Bool
    ) {
        activePlayer = player
        let lightChanged = lastLightContent != prefersLightContent
        lastLightContent = prefersLightContent

        let refreshHost = {
            player.setNeedsStatusBarAppearanceUpdate()
            player.parent?.setNeedsStatusBarAppearanceUpdate()
            host?.rootViewController?.setNeedsStatusBarAppearanceUpdate()
        }
        // iOS 26 以下字色与归属都没变时不让系统重问(见 `PlayerStatusBarOwnershipPolicy.needsAppearanceRefresh`)。
        if refreshesAppearance, animated, host != nil {
            UIView.animate(withDuration: 0.25, animations: refreshHost)
        } else if refreshesAppearance {
            refreshHost()
        }

        let needsOverlayFallback: Bool
        if prefersLightContent, #available(iOS 26.0, *), let host {
            needsOverlayFallback = !Self.styleChainReaches(player, from: host.rootViewController)
        } else {
            needsOverlayFallback = false
        }
        setLightContent(needsOverlayFallback, over: host)

        if showingChanged {
            PlayerUnderlyingLayoutProbe.record(
                isShowing ? "show" : "dormant",
                in: host,
                player: player,
                followUps: true
            )
        } else if lightChanged, !needsOverlayFallback {
            PlayerUnderlyingLayoutProbe.record(
                prefersLightContent ? "statusBarStyle on" : "statusBarStyle off",
                in: host,
                player: player,
                followUps: true
            )
        }
    }

    func release(from player: UIViewController) {
        guard activePlayer === nil || activePlayer === player else { return }
        activePlayer = nil
        lastLightContent = false
        let host = controller.host ?? player.viewIfLoaded?.window ?? player.parent?.viewIfLoaded?.window
        setLightContent(false, over: host)
        host?.rootViewController?.setNeedsStatusBarAppearanceUpdate()
    }

    private static func styleChainReaches(_ target: UIViewController, from root: UIViewController?) -> Bool {
        var current = root
        var steps = 0
        while let vc = current, steps < 12 {
            if vc === target { return true }
            let next = vc.childForStatusBarStyle
            current = next === vc ? nil : next
            steps += 1
        }
        return false
    }

    func setLightContent(_ isOn: Bool, over host: UIWindow?) {
        guard #available(iOS 26.0, *) else {
            // iOS 18 等旧系统绝不启用额外状态栏窗口，保持主窗口的状态栏归属恒定。
            if let window, !window.isHidden {
                hostWatch?.invalidate()
                hostWatch = nil
                window.isHidden = true
                controller.host = nil
            }
            return
        }
        if isOn, let host, let scene = host.windowScene, scene.session.role == .windowApplication {
            controller.host = host
            let window: PassthroughWindow
            if let existing = self.window, existing.windowScene === scene {
                window = existing
            } else {
                self.window?.isHidden = true
                window = PassthroughWindow(windowScene: scene)
                window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
                window.backgroundColor = .clear
                window.accessibilityElementsHidden = true
                window.rootViewController = controller
                self.window = window
            }
            guard window.isHidden else { return }
            window.isHidden = false
            _ = controller.appearanceChanged()
            refresh()
            startWatchingHost()
            PlayerUnderlyingLayoutProbe.record("statusBarWindow on", in: host, player: nil, followUps: true)
        } else {
            // 别的窗口(平板分屏)里的播放页撤掉时,不动这一个窗口上的。
            if let host, let owner = controller.host, owner !== host { return }
            guard let window, !window.isHidden else { return }
            hostWatch?.invalidate()
            hostWatch = nil
            window.isHidden = true
            let hostRoot = controller.host?.rootViewController
            hostRoot?.setNeedsStatusBarAppearanceUpdate()
            hostRoot?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            hostRoot?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            PlayerUnderlyingLayoutProbe.record("statusBarWindow off", in: controller.host, player: nil, followUps: true)
            controller.host = nil
        }
    }

    private func refresh() {
        UIView.animate(withDuration: 0.25) {
            self.controller.setNeedsStatusBarAppearanceUpdate()
        }
        controller.setNeedsUpdateOfHomeIndicatorAutoHidden()
        controller.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    private func startWatchingHost() {
        guard hostWatch == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.controller.appearanceChanged() else { return }
                self.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hostWatch = timer
    }
}

/// 只为了管状态栏的窗口:点不中、不当主窗口。
private final class PassthroughWindow: UIWindow {
    override var canBecomeKey: Bool { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

private final class StatusBarStyleController: UIViewController {
    weak var host: UIWindow?

    private struct HostAppearance: Equatable {
        var statusBarHidden: Bool
        var presentedStyle: UIStatusBarStyle?
        var homeIndicatorHidden: Bool
        var deferredEdges: UIRectEdge
    }

    private var lastAppearance: HostAppearance?

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        self.view = view
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    override var prefersStatusBarHidden: Bool { hostAppearance.statusBarHidden }

    override var prefersHomeIndicatorAutoHidden: Bool { hostAppearance.homeIndicatorHidden }

    /// 屏幕边缘的系统手势让不让给 App 也照主窗口的(iPhone Duo 上播放页让开顶边,见 `PlayerBareTopEdgeReader`)。
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { hostAppearance.deferredEdges }

    /// 主窗口这一刻跟上次比有没有变(藏不藏状态栏、全屏弹出页要的字色、主屏指示条)。
    func appearanceChanged() -> Bool {
        let current = hostAppearance
        defer { lastAppearance = current }
        return current != lastAppearance
    }

    /// 主窗口这一刻要的样子:有全屏弹出的页面看它,没有就看主窗口自己(播放页里的全屏效果、MV 都在这里要藏)。
    private var hostAppearance: HostAppearance {
        let presentation = fullScreenPresentation
        let source = presentation ?? host?.rootViewController
        let hiddenSource = Self.resolved(source) { $0.childForStatusBarHidden }
        let homeIndicatorSource = Self.resolved(source) { $0.childForHomeIndicatorAutoHidden }
        let deferringSource = Self.resolved(source) { $0.childForScreenEdgesDeferringSystemGestures }
        return HostAppearance(
            statusBarHidden: hiddenSource?.prefersStatusBarHidden ?? false,
            presentedStyle: Self.resolved(presentation) { $0.childForStatusBarStyle }?.preferredStatusBarStyle,
            homeIndicatorHidden: homeIndicatorSource?.prefersHomeIndicatorAutoHidden ?? false,
            deferredEdges: deferringSource?.preferredScreenEdgesDeferringSystemGestures ?? []
        )
    }

    private static func resolved(
        _ start: UIViewController?,
        child: (UIViewController) -> UIViewController?
    ) -> UIViewController? {
        var current = start
        var visited = Set<ObjectIdentifier>()
        while let controller = current {
            guard visited.insert(ObjectIdentifier(controller)).inserted else { return nil }
            guard let next = child(controller) else { return controller }
            current = next
        }
        return nil
    }

    /// 主窗口里全屏弹出的那一页:它自己定样式和藏不藏。
    private var fullScreenPresentation: UIViewController? {
        var presented = host?.rootViewController?.presentedViewController
        var capturing: UIViewController?
        while let current = presented {
            if current.modalPresentationCapturesStatusBarAppearance
                || current.modalPresentationStyle == .fullScreen
                || current.modalPresentationStyle == .overFullScreen {
                capturing = current
            }
            presented = current.presentedViewController
        }
        return capturing
    }

    override var childForStatusBarStyle: UIViewController? { fullScreenPresentation }

    /// 方向仍由主窗口和播放页的方向锁决定,这一层不拦。
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
}

/// 挂在播放页上:拿到所在的窗口,按 `isActive` 盖上或撤掉那层管状态栏的窗口。
struct PlayerLightStatusBar: UIViewRepresentable {
    let isActive: Bool

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.isActive = isActive
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.isActive = isActive
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Void) {
        PlayerStatusBarOverlay.shared.setLightContent(false, over: nil)
    }

    final class ProbeView: UIView {
        var isActive = false {
            didSet {
                guard isActive != oldValue else { return }
                apply()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        private func apply() {
            PlayerStatusBarOverlay.shared.setLightContent(isActive && window != nil, over: window)
        }
    }
}

/// 窗口顶上有没有状态栏。iPhone Duo 把状态栏竖排进侧边竖栏后顶部安全区是 0,播放页的把手和下拉收起
/// 那一截就贴着屏幕顶边,和系统从顶边拉通知中心的手势抢同一下。播放页据此让系统先把顶边让给自己
/// (`defersSystemGestures`):第一下拉播放页,要拉通知中心再拉一下。
struct PlayerBareTopEdgeReader: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ReaderView, context: Context) {
        uiView.onChange = onChange
        uiView.publishIfNeeded()
    }

    final class ReaderView: UIView {
        var onChange: ((Bool) -> Void)?
        private var lastValue: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            publishIfNeeded()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            publishIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            publishIfNeeded()
        }

        func publishIfNeeded() {
            guard let window else { return }
            let isBare = window.safeAreaInsets.top < 1
            guard isBare != lastValue else { return }
            lastValue = isBare
            DispatchQueue.main.async { [weak self] in
                self?.onChange?(isBare)
            }
        }
    }
}

/// 诊断模式里记几行：播放页醒来、收进休眠、盖上或撤掉管状态栏的那层窗口时，下层导航栏的顶边，以及
/// 状态栏、安全区、根控制器把状态栏交给谁、各子控制器看不看得见。留言 #19：iOS 18 灵动岛机型上展开播放页时
/// 下层整条导航栏往下挪、收起又挪回来，iOS 26 起没有；挪的那一刻跟哪一样一起变，要在那台机器上看这几行。
/// 常规模式下什么都不算。
@MainActor
enum PlayerUnderlyingLayoutProbe {
    /// `player` 是播放页宿主，没有时传 nil。`followUps` 时之后再隔几拍各记一行，赶上随后那次排版。
    static func record(_ event: String, in window: UIWindow?, player: UIViewController?, followUps: Bool = false) {
        guard FileLogger.isDiagnosticModeActive, let window else { return }
        plog(report(event, window: window, player: player))
        guard followUps else { return }
        Task { @MainActor [weak window, weak player] in
            var elapsed = 0
            for mark in [50, 150, 400, 1_000] {
                try? await Task.sleep(for: .milliseconds(mark - elapsed))
                elapsed = mark
                guard let window else { return }
                plog(report("\(event)+\(mark)ms", window: window, player: player))
            }
        }
    }

    private static func report(_ event: String, window: UIWindow, player: UIViewController?) -> String {
        let root = window.rootViewController
        let statusBar = window.windowScene?.statusBarManager
        let navigationTops = navigationBarTops(from: root).map { format($0) }
        let children = (root?.children ?? []).map { child in
            "\(name(child, player: player)):\(visibility(of: child.viewIfLoaded))"
        }
        let windows = (window.windowScene?.windows ?? []).filter { !$0.isHidden }.map { shown in
            "\(Int(shown.windowLevel.rawValue))\(shown.isKeyWindow ? "k" : "")"
        }
        var parts = ["[player-layout] \(event)"]
        parts.append("t=" + String(format: "%.3f", CACurrentMediaTime()))
        parts.append("navTop=" + (navigationTops.isEmpty ? "-" : navigationTops.joined(separator: "/")))
        parts.append("safeTop=" + format(window.safeAreaInsets.top))
        parts.append("statusBar=" + format(statusBar?.statusBarFrame.height ?? -1)
            + (statusBar?.isStatusBarHidden == true ? "hidden" : ""))
        parts.append("player=" + visibility(of: player?.viewIfLoaded))
        parts.append("hiddenChain=" + chain(from: root, player: player) { $0.childForStatusBarHidden })
        parts.append("styleChain=" + chain(from: root, player: player) { $0.childForStatusBarStyle })
        parts.append("children=" + children.joined(separator: ","))
        parts.append("windows=" + windows.joined(separator: ","))
        return parts.joined(separator: " ")
    }

    private static func format(_ value: CGFloat) -> String {
        String(format: "%.1f", Double(value))
    }

    /// 系统顺着问「状态栏听谁的」的那一串：从根控制器起，每层问一次，最多六层。
    private static func chain(
        from root: UIViewController?,
        player: UIViewController?,
        next: (UIViewController) -> UIViewController?
    ) -> String {
        var names: [String] = []
        var current = root
        while let controller = current, names.count < 6 {
            names.append(name(controller, player: player))
            let child = next(controller)
            current = child === controller ? nil : child
        }
        return names.joined(separator: ">")
    }

    private static func name(_ controller: UIViewController, player: UIViewController?) -> String {
        if controller === player { return "player" }
        let typeName = String(describing: type(of: controller))
        // SwiftUI 宿主的类型名后面拖着一长串泛型参数，留尖括号前面那段就认得出来。
        return String(typeName.prefix(while: { $0 != "<" }).prefix(40))
    }

    static func isHierarchyShown(_ view: UIView?) -> Bool {
        visibility(of: view) == "shown"
    }

    /// off：不在窗口里；hidden：自己或上面哪一层藏着、几乎全透明；shown：看得见。
    private static func visibility(of view: UIView?) -> String {
        guard let view, view.window != nil else { return "off" }
        var current: UIView? = view
        while let ancestor = current {
            if ancestor.isHidden || ancestor.alpha < 0.01 { return "hidden" }
            current = ancestor.superview
        }
        return "shown"
    }

    /// 窗口里显示着的导航栏顶边(窗口坐标)，最多三条。
    private static func navigationBarTops(from root: UIViewController?) -> [CGFloat] {
        var tops: [CGFloat] = []
        var pending: [UIViewController] = root.map { [$0] } ?? []
        var visited = 0
        while let controller = pending.popLast(), visited < 200, tops.count < 3 {
            visited += 1
            if let navigation = controller as? UINavigationController,
               !navigation.isNavigationBarHidden,
               visibility(of: navigation.viewIfLoaded) == "shown" {
                let bar = navigation.navigationBar
                tops.append(bar.convert(bar.bounds, to: nil).minY)
            }
            pending.append(contentsOf: controller.children)
        }
        return tops
    }
}

/// 播放页备场与入场阶段盖在屏幕空白处的透明触摸护盾。直接改 `UIView.isUserInteractionEnabled`，
/// 不改动外层 SwiftUI 的 `.opacity` / `.allowsHitTesting` / `.accessibilityHidden`，避免根宿主重算状态栏偏好种子。
struct PlayerTouchShield: UIViewRepresentable {
    let isBlocking: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.accessibilityElementsHidden = true
        view.isUserInteractionEnabled = isBlocking
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if uiView.isUserInteractionEnabled != isBlocking {
            uiView.isUserInteractionEnabled = isBlocking
        }
    }
}

/// 播放器拥有独立的更新图，动画帧不再传播到下面的资料库、首页和设置页。
/// 控制器常驻，rootView 更新只传真正变化了的环境与状态，歌词滚动视图仍保留原来的身份。
struct PlayerRenderHost<Content: View & Equatable>: UIViewControllerRepresentable {
    let content: Content
    let motion: PlayerOverlayMotion
    let capsule: CGRect
    let containerSize: CGSize
    /// 播放页看得见（展开、收起途中也算）。收着休眠时状态栏一律交还给下层页面。
    var isShowing = true
    /// 浅色外观下播放页使用深色底时，展开态由主窗口根链直接请求白色状态栏字。
    var prefersLightStatusBar = false
    var isInteractive = true
    var coversUnderlyingContent = false
    /// 里面的控件交不交给读屏、语音控制和自动化。停稳后才交、休眠时才收回：给整页生成或拆掉这些元素很贵，
    /// 不能放在展开和收起的第一帧。途中由 `accessibilityElementsHidden` 挡着。
    var exposesControls = true

    struct Root: View {
        let content: Content
        let environment: EnvironmentValues
        let scene: PlayerHostScene
        /// 播放页自己这个宿主的值。系统开始读辅助功能元素时才变成 true。
        @Environment(\.accessibilityEnabled) private var hostAccessibilityEnabled

        /// `environment` 是上次赋值时拍下的整包环境。播放页常在辅助功能启用之前就预备好，照搬那时的
        /// false 会让 SwiftUI 一直不给里面的控件生成辅助功能元素，读屏和语音控制都看不到播放页。
        private var resolvedEnvironment: EnvironmentValues {
            var values = environment
            // 没有辅助功能在用时不去读 `isExposed`。读了就会在它每次变化时重写整包环境，整页读环境的视图都要重新核对一遍。
            values.accessibilityEnabled = (environment.accessibilityEnabled || hostAccessibilityEnabled) && scene.isExposed
            return values
        }

        var body: some View {
            #if DEBUG
            let _ = { DebugLyricRowBuildCounter.hostRoots += 1 }()
            #endif
            content.equatable()
                .modifier(PlayerHostSceneModifier(scene: scene))
                .environment(\.self, resolvedEnvironment)
        }
    }

    @MainActor
    final class Coordinator {
        let scene = PlayerHostScene()
        var lastContent: Content
        var lastSignature: PlayerHostEnvironmentSignature?
        private(set) var rootAssignmentCount = 0

        init(content: Content) {
            self.lastContent = content
        }

        func recordInitialMount(content: Content, signature: PlayerHostEnvironmentSignature) {
            lastContent = content
            lastSignature = signature
            rootAssignmentCount = 1
        }

        func shouldAssignRoot(content: Content, signature: PlayerHostEnvironmentSignature) -> Bool {
            if lastSignature == signature, lastContent == content { return false }
            lastContent = content
            lastSignature = signature
            rootAssignmentCount += 1
            return true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(content: content)
    }

    func makeUIViewController(context: Context) -> PlayerRenderHostController<Root> {
        let signature = PlayerHostEnvironmentSignature(context.environment)
        context.coordinator.recordInitialMount(content: content, signature: signature)
        let scene = context.coordinator.scene
        scene.phase = context.environment.scenePhase
        scene.isExposed = exposesControls
        let controller = PlayerRenderHostController(rootView: Root(content: content, environment: context.environment, scene: scene))
        motion.capsule = capsule
        motion.containerSize = containerSize
        motion.attach(stageView: controller.stageView)
        controller.applySurfaceState(
            isShowing: isShowing, prefersLightStatusBar: prefersLightStatusBar,
            isInteractive: isInteractive, coversUnderlyingContent: coversUnderlyingContent
        )
        return controller
    }

    func updateUIViewController(_ controller: PlayerRenderHostController<Root>, context: Context) {
        let scene = context.coordinator.scene
        if scene.phase != context.environment.scenePhase { scene.phase = context.environment.scenePhase }
        if scene.isExposed != exposesControls { scene.isExposed = exposesControls }
        let signature = PlayerHostEnvironmentSignature(context.environment)
        if context.coordinator.shouldAssignRoot(content: content, signature: signature) {
            controller.rootView = Root(content: content, environment: context.environment, scene: scene)
        }
        motion.capsule = capsule
        motion.containerSize = containerSize
        motion.attach(stageView: controller.stageView)
        controller.applySurfaceState(
            isShowing: isShowing, prefersLightStatusBar: prefersLightStatusBar,
            isInteractive: isInteractive, coversUnderlyingContent: coversUnderlyingContent
        )
    }
}

/// 播放页没展开时，把正在播的这首按播放页大封面的尺寸先解码进内存缓存，
/// 展开时大封面直接是清楚的图（见 `CachedArtworkView.prewarm`，只读本机已存的封面）。
/// Apple Music 的歌封面由 MusicKit 自己加载，不在这里备。换歌后稍等一会儿再做，不跟起播抢资源。
struct NowPlayingArtworkPrewarmer: View {
    /// 初次点击时解析播放页的泛型类型会占住主线程。只在后台解析一次，不构造视图或挂载播放页。
    private static let preparePlayerTypes = Task.detached(priority: .utility) {
        #if DEBUG
        let start = CACurrentMediaTime()
        #endif
        let types = [
            ObjectIdentifier(PlayerOverlay.Body.self),
            ObjectIdentifier(NowPlayingView.Body.self),
            ObjectIdentifier(AdaptiveNowPlayingBackdrop.Body.self),
            ObjectIdentifier(ProgressSlider.Body.self),
            ObjectIdentifier(PlayerOutputVolumeSlider.Body.self),
            ObjectIdentifier(NowPlayingStatusLine.Body.self),
            ObjectIdentifier(AirPlayButton.Body.self),
            ObjectIdentifier(LyricsScrollView.Body.self),
            ObjectIdentifier(KaraokeLineView.Body.self)
        ]
        #if DEBUG
        pdiag(String(format: "player body metadata %.1fms", (CACurrentMediaTime() - start) * 1000))
        #endif
        return types
    }

    var isActive = true
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isRenderingSceneActive) private var sceneActive

    private var prewarmsCard: Bool {
        guard let placement = NowPlayingCapsuleGeometry.shared.placement(in: nil) else { return false }
        if placement.bar.minX <= 2 { return true }
        guard #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .phone,
              placement.artwork.width > 1 else { return false }
        let style = UserDefaults.standard.string(forKey: PlayerAppearancePreferences.artworkStyleKey)
        return PlayerAppearancePreferences.artworkStyle(rawValue: style ?? NowPlayingArtworkStyle.card.rawValue) == .card
    }

    var body: some View {
        let song = player.isLiveRadio ? nil : player.currentSong
        let identity = [
            song?.id ?? "",
            song?.coverArtFileName ?? "",
            String(player.coverRevision),
            isActive && sceneActive ? "active" : "inactive",
        ].joined(separator: "|")
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: identity) {
                guard isActive, sceneActive, player.hasCurrentSong else { return }
                _ = Self.preparePlayerTypes
                guard let song, song.sourceID != AppleMusicLibraryService.systemSourceID else { return }
                for delay in [600, 3_000] {
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard !Task.isCancelled else { return }
                    if delay == 600, prewarmsCard {
                        let side = NowPlayingView.artworkRenderSize
                        let ratio = side / 320
                        _ = await LyricsCoverShadowSpriteCache.cardShadow(
                            side: side, cornerRadius: 12 * ratio,
                            shadow: LyricsArtworkShadow(opacity: 1, radius: 20 * ratio, y: 8 * ratio),
                            scale: LyricsCoverShadowSpriteCache.renderScale(for: displayScale)
                        )
                        guard !Task.isCancelled else { return }
                    }
                    if await CachedArtworkView.prewarm(
                        songID: song.id,
                        coverRef: song.coverArtFileName,
                        sourceID: song.sourceID,
                        filePath: song.filePath,
                        fileFormat: song.fileFormat,
                        revisionToken: player.coverRevision,
                        size: NowPlayingView.artworkRenderSize,
                        displayScale: displayScale
                    ) { return }
                }
            }
    }
}
#endif
