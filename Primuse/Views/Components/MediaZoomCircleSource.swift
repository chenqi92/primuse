import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - 详情页 zoom 展开与作用域隔离

/// 列表卡片与详情页之间的转场标识。专辑 / 艺术家 / 歌单 / 流派 / 智能歌单 / 有声书共用一层
/// 导航栈的命名空间，靠 `kind` 与 `scope` 区分，避免同一项在首页多个区块重复出现时抢夺缩放锚点。
struct MediaZoomTransitionID: Hashable, Sendable {
    enum Kind: String, Sendable {
        case album
        case artist
        case playlist
        case genre
        case smartPlaylist
        case spokenWordBook
    }

    let kind: Kind
    let id: String
    var scope: String = "default"
}

/// 携带触发区块作用域的导航路由包装，让首页「收藏」「最近播放」「我的歌单」「自由排版」
/// 等多处同 ID 卡片一对一匹配各自的 `.mediaZoomSource`。
struct MediaZoomScopedRoute<Item: Hashable>: Hashable {
    let item: Item
    let scope: String
}

/// 首页各区块（收藏、最近播放、我的歌单、自由排版）共享导航栈时使用的强类型作用域路由，
/// 避免 `AnyHashable` 擦除类型导致 `NavigationPath` 无法匹配 `.navigationDestination`。
enum MediaZoomScopedDestination: Hashable {
    case album(Album, scope: String)
    case artist(Artist, scope: String)
    case playlist(Playlist, scope: String)
    case smartPlaylist(SmartPlaylist, scope: String)
    case likedSongs(HomeFreeformSliceDestination, scope: String)
}

/// 列表页缩放转场源的裁剪形状：纯封面或圆形头像直接按自身形状飞出与缩回，避免拉扯标题文字。
enum MediaZoomSourceShape: Equatable {
    case automatic
    case roundedRect(CGFloat)
    case circle
}

extension MediaZoomSourceShape {
    /// 圆形转场源的裁剪圆角：正好是自身较短边的一半。
    /// 转场源的裁剪只收圆角矩形，而且这个裁剪平时也画在源视图上；圆角大过半边（例如写成 999）时，
    /// 系统算出的裁剪路径是空的，头像在列表里整块不显示。所以圆角必须按实际边长给，不能写一个「足够大」的数。
    static func circleClipRadius(for size: CGSize) -> CGFloat {
        max(0, min(size.width, size.height)) / 2
    }
}

extension QuickAccessArtworkItem {
    var zoomIdentity: (kind: MediaZoomTransitionID.Kind, id: String) {
        switch self {
        case .album(let album): return (.album, album.id)
        case .artist(let artist): return (.artist, artist.id)
        case .playlist(let playlist): return (.playlist, playlist.id)
        }
    }

    func zoomSourceShape(isCircle: Bool, isAutomatic: Bool, cornerRadius: CGFloat) -> MediaZoomSourceShape {
        (isCircle || (isAutomatic && zoomIdentity.kind == .artist))
            ? .circle : .roundedRect(cornerRadius)
    }
}

/// 用可选值:绝大多数视图不在这套转场里,取不到命名空间时两个修饰符都原样
/// 返回内容,页面照常 push,只是没有放大动画。
private struct MediaZoomNamespaceEnvironmentKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

private struct MediaZoomSourceScopeEnvironmentKey: EnvironmentKey {
    static let defaultValue = "default"
}

struct FreeformBlockZoomScope: Equatable {
    let id: String
    let songsOpenLikedDetail: Bool
}

private struct FreeformBlockZoomScopeEnvironmentKey: EnvironmentKey {
    static let defaultValue: FreeformBlockZoomScope? = nil
}

extension EnvironmentValues {
    var mediaZoomNamespace: Namespace.ID? {
        get { self[MediaZoomNamespaceEnvironmentKey.self] }
        set { self[MediaZoomNamespaceEnvironmentKey.self] = newValue }
    }

    var mediaZoomSourceScope: String {
        get { self[MediaZoomSourceScopeEnvironmentKey.self] }
        set { self[MediaZoomSourceScopeEnvironmentKey.self] = newValue }
    }

    var freeformBlockZoomScope: FreeformBlockZoomScope? {
        get { self[FreeformBlockZoomScopeEnvironmentKey.self] }
        set { self[FreeformBlockZoomScopeEnvironmentKey.self] = newValue }
    }
}

private struct MediaZoomSourceModifier: ViewModifier {
    let kind: MediaZoomTransitionID.Kind
    let id: String
    let explicitScope: String?
    let shape: MediaZoomSourceShape
    @Environment(\.mediaZoomNamespace) private var namespace
    @Environment(\.mediaZoomSourceScope) private var environmentScope
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace, !reduceMotion {
            let transitionID = MediaZoomTransitionID(kind: kind, id: id, scope: explicitScope ?? environmentScope)
            switch shape {
            case .automatic:
                content.matchedTransitionSource(id: transitionID, in: namespace)
            case .roundedRect(let radius):
                content.matchedTransitionSource(id: transitionID, in: namespace) { source in
                    source.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                }
            case .circle:
                // 圆角按实际边长的一半给；写成超大圆角时源视图整块不显示。
                content.modifier(MediaZoomCircleSourceModifier(transitionID: transitionID, namespace: namespace))
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct MediaZoomDestinationModifier: ViewModifier {
    let transitionID: MediaZoomTransitionID
    @Environment(\.mediaZoomNamespace) private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if let namespace, !reduceMotion {
            content.modifier(MediaZoomDestinationTransitionModifier(transitionID: transitionID, namespace: namespace))
        } else {
            content.background {
                MediaZoomPopHitTestShield(transitionID: transitionID)
                    .frame(width: 0, height: 0)
            }
        }
        #else
        content
        #endif
    }
}

extension View {
    /// 挂在 NavigationStack 上,给这一层导航建立共享命名空间。
    func mediaZoomNamespace(_ namespace: Namespace.ID) -> some View {
        environment(\.mediaZoomNamespace, namespace)
    }

    /// 给同一导航栈下的区块指定独立缩放源作用域，避免同 ID 卡片互相抢夺回缩锚点。
    func mediaZoomSourceScope(_ scope: String) -> some View {
        environment(\.mediaZoomSourceScope, scope)
    }

    /// 挂在列表卡片或封面容器上:详情页从源形状放大出来,返回时缩回原位。
    func mediaZoomSource(
        _ kind: MediaZoomTransitionID.Kind,
        id: String,
        scope: String? = nil,
        shape: MediaZoomSourceShape = .automatic
    ) -> some View {
        modifier(
            MediaZoomSourceModifier(
                kind: kind,
                id: id,
                explicitScope: scope,
                shape: shape
            )
        )
    }

    /// 挂在 navigationDestination 给出的详情页根视图上。
    func mediaZoomDestination(
        _ kind: MediaZoomTransitionID.Kind,
        id: String,
        scope: String = "default"
    ) -> some View {
        modifier(
            MediaZoomDestinationModifier(
                transitionID: MediaZoomTransitionID(kind: kind, id: id, scope: scope)
            )
        )
    }

    /// 给不走 `.mediaZoomDestination` 的详情页（如搜索结果、减弱动态效果、弹层内嵌栈）同样挂上退场护盾与播放门禁。
    func navigationPopHitTestShield(
        _ kind: MediaZoomTransitionID.Kind? = nil,
        id: String = ""
    ) -> some View {
        #if os(iOS)
        background {
            MediaZoomPopHitTestShield(
                transitionID: kind.map { MediaZoomTransitionID(kind: $0, id: id) }
            )
            .frame(width: 0, height: 0)
        }
        #else
        self
        #endif
    }
}

// MARK: - 详情页导航栈顶播放门禁

/// 第二层纵深防御：详情页发起播放前自检宿主控制器是否仍在所属 `UINavigationController` 栈顶且未处于退场过程，
/// 即使退场残影因系统手势接管或非缩放路由意外收到点击，业务层也绝不会误播歌曲。
@MainActor
enum NavigationTransitionPlaybackGate {
    #if os(iOS)
    private struct Registration {
        let transitionID: MediaZoomTransitionID?
        weak var pageController: UIViewController?
        weak var navigationController: UINavigationController?
        var hasAppearedInWindow: Bool
    }

    private static var registrations: [ObjectIdentifier: Registration] = [:]

    static func register(
        shieldID: ObjectIdentifier,
        transitionID: MediaZoomTransitionID?,
        pageController: UIViewController?,
        navigationController: UINavigationController?,
        appearedInWindow: Bool
    ) {
        pruneDeadRegistrations()
        let previousAppeared = registrations[shieldID]?.hasAppearedInWindow ?? false
        registrations[shieldID] = Registration(
            transitionID: transitionID,
            pageController: pageController,
            navigationController: navigationController,
            hasAppearedInWindow: previousAppeared || appearedInWindow || (pageController?.viewIfLoaded?.window != nil)
        )
    }

    static func markDetached(shieldID: ObjectIdentifier) {
        guard var entry = registrations[shieldID] else { return }
        if entry.pageController == nil {
            registrations.removeValue(forKey: shieldID)
            return
        }
        entry.hasAppearedInWindow = entry.hasAppearedInWindow || (entry.pageController?.viewIfLoaded?.window != nil)
        registrations[shieldID] = entry
    }

    static func unregister(shieldID: ObjectIdentifier) {
        registrations.removeValue(forKey: shieldID)
    }

    static func resetForTesting() {
        registrations.removeAll()
    }

    static func isControllerEligibleForPlayback(_ controller: UIViewController) -> Bool {
        if controller.isMovingFromParent || controller.isBeingDismissed {
            return false
        }
        if controller.viewIfLoaded?.isUserInteractionEnabled == false {
            return false
        }
        if let navigation = (controller.parent as? UINavigationController) ?? controller.navigationController {
            guard navigation.topViewController === controller,
                  navigation.viewControllers.last === controller else {
                return false
            }
            if navigation.transitionCoordinator?.viewController(forKey: .from) === controller {
                return false
            }
        }
        return true
    }

    static func allowsPlayback(for kind: MediaZoomTransitionID.Kind, id: String) -> Bool {
        if FollowUpTapRecognizer.isHandlingExitingTouch {
            return false
        }
        pruneDeadRegistrations()
        let matches = registrations.values.filter {
            $0.transitionID?.kind == kind && $0.transitionID?.id == id
        }
        let mountedMatches = matches.filter {
            $0.hasAppearedInWindow || $0.pageController?.viewIfLoaded?.window != nil
        }
        if !mountedMatches.isEmpty {
            return mountedMatches.contains { entry in
                guard let page = entry.pageController, page.viewIfLoaded?.window != nil else { return false }
                if let nav = entry.navigationController,
                   nav.topViewController !== page || nav.viewControllers.last !== page {
                    return false
                }
                return isControllerEligibleForPlayback(page)
            }
        }
        if let touched = FollowUpTapRecognizer.lastTouchedStackPageController,
           touched.viewIfLoaded?.window != nil,
           !isControllerEligibleForPlayback(touched) {
            return false
        }
        return true
    }

    private static func pruneDeadRegistrations() {
        registrations = registrations.filter { _, entry in
            entry.pageController != nil
        }
    }
    #else
    static func allowsPlayback(for kind: MediaZoomTransitionID.Kind, id: String) -> Bool {
        true
    }
    #endif
}

#if os(iOS)
/// 圆形头像的缩放转场源：量出自身尺寸再给裁剪圆角，详情页从这个圆飞出、缩回这个圆。
/// 只量尺寸，不量位置，列表滚动时不会触发；量到之前圆角是 0（方形裁剪），内容本身已经是圆的，看不出差别。
struct MediaZoomCircleSourceModifier: ViewModifier {
    let transitionID: MediaZoomTransitionID
    let namespace: Namespace.ID
    @State private var clipRadius: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .matchedTransitionSource(id: transitionID, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: clipRadius, style: .circular))
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                MediaZoomSourceShape.circleClipRadius(for: proxy.size)
            } action: { radius in
                clipRadius = radius
            }
    }
}

/// 缩放转场详情页：挂上 `.navigationTransition(.zoom)` 的同时，在返回转场一旦脱手提交后立即摘掉退场分支的命中测试。
/// UIKit 的缩放返回靠 `_UIPortalView` 画缩回封面的视觉形变，原详情页根视图在约 0.8 秒的弹簧收敛期内仍以全屏尺寸留在转场容器顶层；
/// 不关掉交互的话，视觉缩回后点底下根页的封面或列表行，触摸会被隐形的旧详情页截走并触发对应纵坐标处的曲目播放。
struct MediaZoomDestinationTransitionModifier: ViewModifier {
    let transitionID: MediaZoomTransitionID
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        content
            .background {
                MediaZoomPopHitTestShield(transitionID: transitionID)
                    .frame(width: 0, height: 0)
            }
            .navigationTransition(.zoom(sourceID: transitionID, in: namespace))
    }
}

struct MediaZoomPopHitTestShield: UIViewControllerRepresentable {
    var transitionID: MediaZoomTransitionID? = nil

    func makeUIViewController(context: Context) -> ShieldViewController {
        ShieldViewController(transitionID: transitionID)
    }

    func updateUIViewController(_ uiViewController: ShieldViewController, context: Context) {
        uiViewController.updateTransitionID(transitionID)
    }

    static func dismantleUIViewController(_ uiViewController: ShieldViewController, coordinator: ()) {
        uiViewController.handleDismantle()
    }

    /// 找到转场容器下面专门承载退场页（且不包含入场目标页）的整条父视图链，一并关掉交互，
    /// 避免中间包装层在子视图 `hitTest` 返回 `nil` 后退回 `return self` 挡住底下的根页。
    @MainActor
    static func exitingBranchViews(
        fromView: UIView,
        toView: UIView?,
        in containerView: UIView?
    ) -> [UIView] {
        var views: [UIView] = [fromView]
        guard let containerView, fromView.isDescendant(of: containerView), fromView !== containerView else {
            return views
        }
        var current = fromView
        while let superview = current.superview, superview !== containerView {
            if let toView, toView.isDescendant(of: superview) {
                break
            }
            views.append(superview)
            current = superview
        }
        return views
    }

    /// 独立引用计数的退场命中状态跟踪器：由转场闭包强捕获，不因 SwiftUI 提前 `dismantle` 子控制器而丢失回调。
    @MainActor
    final class PopHitTestTracker {
        private struct DisabledViewRecord {
            weak var view: UIView?
            let isPageView: Bool
        }

        weak var pageController: UIViewController?
        weak var navigationController: UINavigationController?
        private var disabledViews: [DisabledViewRecord] = []
        var popGeneration: UInt64 = 0
        private var cleanupTask: Task<Void, Never>?

        var isStillTopOfNavigationStack: Bool {
            guard let pageController, !pageController.isMovingFromParent else { return false }
            guard let navigationController else { return true }
            return navigationController.topViewController === pageController
                && navigationController.viewControllers.last === pageController
        }

        func disableHitTesting(fromView: UIView, toView: UIView?, containerView: UIView?) {
            for candidate in MediaZoomPopHitTestShield.exitingBranchViews(
                fromView: fromView,
                toView: toView,
                in: containerView
            ) where candidate.isUserInteractionEnabled {
                candidate.isUserInteractionEnabled = false
                disabledViews.append(DisabledViewRecord(view: candidate, isPageView: candidate === fromView))
            }
        }

        func restoreDisabledViews(includingPageView: Bool) {
            var remaining: [DisabledViewRecord] = []
            for record in disabledViews {
                guard let view = record.view else { continue }
                if includingPageView || !record.isPageView {
                    view.isUserInteractionEnabled = true
                } else {
                    remaining.append(record)
                }
            }
            disabledViews = remaining
        }

        /// 无论是否走过标准 `notifyWhenInteractionChanges`（例如左滑/下拉手势接管），
        /// 只要页面已移出导航栈顶，就立刻锁死整条退场分支的命中测试。
        func lockIfDetachedFromStackTop() {
            guard let pageController, let pageView = pageController.viewIfLoaded else { return }
            let detached: Bool
            if let navigationController {
                detached = pageController.isMovingFromParent
                    || !navigationController.viewControllers.contains(where: { $0 === pageController })
                    || navigationController.topViewController !== pageController
            } else {
                detached = pageController.isMovingFromParent
            }
            guard detached else { return }
            let coordinator = navigationController?.transitionCoordinator ?? pageController.transitionCoordinator
            let toView = coordinator?.viewController(forKey: .to)?.view ?? navigationController?.topViewController?.view
            let containerView = coordinator?.containerView ?? navigationController?.view
            disableHitTesting(fromView: pageView, toView: toView, containerView: containerView)
        }

        func scheduleWrapperRestoreAfterTransitionEnds() {
            cleanupTask?.cancel()
            cleanupTask = Task { @MainActor [self] in
                for _ in 0..<24 {
                    if navigationController?.transitionCoordinator == nil {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                restoreDisabledViews(includingPageView: false)
                cleanupTask = nil
            }
        }
    }

    @MainActor
    final class ShieldViewController: UIViewController {
        private struct PopTransition {
            let coordinator: any UIViewControllerTransitionCoordinator
            let fromViewController: UIViewController
            let toViewController: UIViewController?
        }

        private var transitionID: MediaZoomTransitionID?
        let tracker = PopHitTestTracker()

        init(transitionID: MediaZoomTransitionID? = nil) {
            self.transitionID = transitionID
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func updateTransitionID(_ transitionID: MediaZoomTransitionID?) {
            self.transitionID = transitionID
            registerPlaybackGate(appearedInWindow: viewIfLoaded?.window != nil)
        }

        override func loadView() {
            let view = UIView(frame: .zero)
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
            self.view = view
        }

        override func willMove(toParent parent: UIViewController?) {
            super.willMove(toParent: parent)
            if parent == nil {
                tracker.lockIfDetachedFromStackTop()
            }
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            refreshStackAttachment()
            registerPlaybackGate(appearedInWindow: viewIfLoaded?.window != nil)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            refreshStackAttachment()
            if tracker.isStillTopOfNavigationStack {
                tracker.restoreDisabledViews(includingPageView: true)
            }
            registerPlaybackGate(appearedInWindow: true)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            refreshStackAttachment()
            if tracker.isStillTopOfNavigationStack {
                tracker.restoreDisabledViews(includingPageView: true)
            }
            registerPlaybackGate(appearedInWindow: true)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            refreshStackAttachment()
            guard let pop = activePopTransition() else { return }

            tracker.pageController = pop.fromViewController
            if let nav = enclosingNavigationController ?? tracker.navigationController {
                tracker.navigationController = nav
            }
            tracker.popGeneration &+= 1
            let generation = tracker.popGeneration
            let tracker = self.tracker
            let fromView = pop.fromViewController.view
            let toView = pop.toViewController?.view
            let containerView = pop.coordinator.containerView

            if !pop.coordinator.isInteractive, !pop.coordinator.isCancelled, let fromView {
                tracker.disableHitTesting(fromView: fromView, toView: toView, containerView: containerView)
            }

            pop.coordinator.notifyWhenInteractionChanges { [weak fromView, weak toView, weak containerView] context in
                guard tracker.popGeneration == generation else { return }
                if context.isCancelled {
                    // 缩放返回手势中途被另一手势接管时，前一次协调器会以 isCancelled 收尾但页面其实已出栈；
                    // 只有页面仍在栈顶才恢复可点，否则立刻补锁退场分支。
                    if tracker.isStillTopOfNavigationStack {
                        tracker.restoreDisabledViews(includingPageView: true)
                    } else {
                        tracker.lockIfDetachedFromStackTop()
                    }
                } else if !context.isInteractive, let fromView {
                    tracker.disableHitTesting(fromView: fromView, toView: toView, containerView: containerView)
                }
            }

            pop.coordinator.animate(alongsideTransition: nil) { context in
                guard tracker.popGeneration == generation else { return }
                let restorePage = context.isCancelled && tracker.isStillTopOfNavigationStack
                if !restorePage {
                    tracker.lockIfDetachedFromStackTop()
                }
                tracker.restoreDisabledViews(includingPageView: restorePage)
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            tracker.lockIfDetachedFromStackTop()
        }

        func handleDismantle() {
            tracker.lockIfDetachedFromStackTop()
            NavigationTransitionPlaybackGate.markDetached(shieldID: ObjectIdentifier(self))
            let coordinator = tracker.navigationController?.transitionCoordinator
                ?? tracker.pageController?.transitionCoordinator
                ?? transitionCoordinator
            if let coordinator {
                let tracker = self.tracker
                coordinator.animate(alongsideTransition: nil) { context in
                    let restorePage = context.isCancelled && tracker.isStillTopOfNavigationStack
                    if !restorePage {
                        tracker.lockIfDetachedFromStackTop()
                    }
                    tracker.restoreDisabledViews(includingPageView: restorePage)
                }
                tracker.scheduleWrapperRestoreAfterTransitionEnds()
            } else {
                tracker.restoreDisabledViews(includingPageView: false)
            }
        }

        func disableHitTesting(fromView: UIView, toView: UIView?, containerView: UIView?) {
            tracker.disableHitTesting(fromView: fromView, toView: toView, containerView: containerView)
        }

        func restoreDisabledViews(includingPageView: Bool) {
            tracker.restoreDisabledViews(includingPageView: includingPageView)
        }

        private func registerPlaybackGate(appearedInWindow: Bool) {
            NavigationTransitionPlaybackGate.register(
                shieldID: ObjectIdentifier(self),
                transitionID: transitionID,
                pageController: tracker.pageController ?? parent,
                navigationController: tracker.navigationController ?? enclosingNavigationController,
                appearedInWindow: appearedInWindow
            )
        }

        private func refreshStackAttachment() {
            var current: UIViewController? = parent
            while let controller = current {
                if let navigation = controller.parent as? UINavigationController {
                    tracker.pageController = controller
                    tracker.navigationController = navigation
                    return
                }
                if let navigation = controller.navigationController,
                   navigation.viewControllers.contains(where: { $0 === controller }) {
                    tracker.pageController = controller
                    tracker.navigationController = navigation
                    return
                }
                current = controller.parent
            }
        }

        private func activePopTransition() -> PopTransition? {
            let navigationController = enclosingNavigationController ?? tracker.navigationController
            guard let coordinator = transitionCoordinator
                    ?? tracker.pageController?.transitionCoordinator
                    ?? navigationController?.transitionCoordinator,
                  let fromViewController = coordinator.viewController(forKey: .from),
                  belongs(to: fromViewController) else {
                return nil
            }
            let toViewController = coordinator.viewController(forKey: .to)
            if let navigationController {
                guard let toViewController,
                      Self.isPop(from: fromViewController, to: toViewController, in: navigationController) else {
                    return nil
                }
                return PopTransition(
                    coordinator: coordinator,
                    fromViewController: fromViewController,
                    toViewController: toViewController
                )
            }
            guard fromViewController.isMovingFromParent else { return nil }
            return PopTransition(
                coordinator: coordinator,
                fromViewController: fromViewController,
                toViewController: toViewController
            )
        }

        private var enclosingNavigationController: UINavigationController? {
            var ancestor = parent
            while let viewController = ancestor {
                if let navigationController = viewController as? UINavigationController {
                    return navigationController
                }
                if let navigationController = viewController.navigationController {
                    return navigationController
                }
                ancestor = viewController.parent
            }
            return nil
        }

        private func belongs(to candidate: UIViewController) -> Bool {
            if tracker.pageController === candidate { return true }
            var current: UIViewController? = self
            while let controller = current {
                if controller === candidate { return true }
                current = controller.parent
            }
            if isViewLoaded, candidate.isViewLoaded, view.isDescendant(of: candidate.view) {
                return true
            }
            return false
        }

        private static func isPop(
            from fromViewController: UIViewController,
            to toViewController: UIViewController,
            in navigationController: UINavigationController
        ) -> Bool {
            let stack = navigationController.viewControllers
            let fromIndex = stack.firstIndex { $0 === fromViewController }
            let toIndex = stack.firstIndex { $0 === toViewController }
            if let fromIndex, let toIndex {
                return toIndex < fromIndex
            }
            return fromIndex == nil && toIndex != nil
        }
    }
}
#endif
