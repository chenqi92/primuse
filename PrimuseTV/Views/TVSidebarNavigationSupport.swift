#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit

// 系统侧栏下的防误退、焦点监视与焦点找回。移植自 Viozi(真机上用着),改动见各处注释:
// 播放页由 `TVPlayerPresentationCenter` 管;Primuse 不做 tvOS 18–25 的分栏兜底,侧栏只在 tvOS 26 起提供;
// 只有侧栏外壳在用时才监视焦点、才可能拦返回键。

// MARK: - 焦点在不在侧栏里

/// 焦点此刻是不是在系统侧栏里。设置页等需要知道的地方读它(只在侧栏外壳在用时更新)。
@MainActor
@Observable
final class TVSidebarFocusState {
    private(set) var isSidebarFocused = false

    init() {}
}

extension TVSidebarFocusState {
    static let shared = TVSidebarFocusState()

    func update(_ focused: Bool) {
        if isSidebarFocused != focused { isSidebarFocused = focused }
    }
}

// MARK: - 防误退

/// 把 Kit 里的 `TVSidebarExitPolicy` 接到真实的焦点变化和窗口上的返回键上。
@MainActor
@Observable
final class TVSidebarExitController {
    private(set) var interceptsExit = false
    @ObservationIgnored private var policy = TVSidebarExitPolicy()
    @ObservationIgnored private var isSidebarActive = false
    @ObservationIgnored private var ownModalActive = false
    @ObservationIgnored private weak var lastContentFocusItem: (any UIFocusEnvironment)?
    @ObservationIgnored private weak var lastContentFocusView: UIView?
    @ObservationIgnored private weak var lastSidebarFocusView: UIView?
    @ObservationIgnored private weak var installedWindow: UIWindow?

    init() {}
}

extension TVSidebarExitController {
    static let shared = TVSidebarExitController()

    /// 侧栏外壳出现 / 消失。不在用时窗口上的识别器一律放行,换回经典顶栏后返回键照旧。
    func setSidebarActive(_ active: Bool) {
        isSidebarActive = active
        if active {
            installWindowMenuGuardIfNeeded()
        } else {
            policy = TVSidebarExitPolicy()
            if interceptsExit { interceptsExit = false }
            TVSidebarFocusState.shared.update(false)
        }
    }

    func configureRootState(ownModalActive: Bool) {
        self.ownModalActive = ownModalActive
        installWindowMenuGuardIfNeeded()
    }

    func noteMenuPressed() {
        policy.noteMenuPressed(at: ProcessInfo.processInfo.systemUptime)
    }

    func updateFocus(
        inSidebar: Bool,
        focusedItem: (any UIFocusEnvironment)? = nil,
        focusedView: UIView? = nil
    ) {
        guard isSidebarActive else { return }
        installWindowMenuGuardIfNeeded()
        if inSidebar {
            if let focusedView {
                lastSidebarFocusView = focusedView
            }
        } else {
            if let focusedItem {
                lastContentFocusItem = focusedItem
            }
            if let focusedView {
                lastContentFocusView = focusedView
            }
        }
        policy.focusChanged(inSidebar: inSidebar, at: ProcessInfo.processInfo.systemUptime)
        let shouldIntercept = policy.shouldInterceptExitInSidebar
        if interceptsExit != shouldIntercept {
            interceptsExit = shouldIntercept
        }
    }

    /// 窗口上收到一次实体返回键:冷启动或往左误进的侧栏里按的,吞下来收起侧栏(返回 true);
    /// 否则只记下时间,照常交给系统(返回 false)。
    func shouldConsumeWindowMenuPress(in window: UIWindow?) -> Bool {
        guard isSidebarActive else { return false }
        let hasPresentedModal = window?.rootViewController?.presentedViewController != nil
        if policy.shouldInterceptExitInSidebar,
           !ownModalActive,
           !TVPlayerPresentationCenter.shared.isPresented,
           !hasPresentedModal {
            return true
        }
        noteMenuPressed()
        return false
    }

    /// 收起侧栏,把焦点还给当前那一页。
    func handleInterceptedExit() {
        policy.consumeInterceptedExit()
        interceptsExit = policy.shouldInterceptExitInSidebar
        let collapsedNativeTabSidebar = TVSidebarFocusReturn.collapseSwiftUITabSidebarIfPresent(
            from: lastSidebarFocusView
        )
        let preferredItem = lastContentFocusItem
        let preferredView = lastContentFocusView
        if !collapsedNativeTabSidebar {
            _ = TVSidebarFocusReturn.returnFocusToActivePage(
                preferredItem: preferredItem,
                preferredView: preferredView
            )
        } else {
            DispatchQueue.main.async {
                _ = TVSidebarFocusReturn.returnFocusToActivePage(
                    preferredItem: preferredItem,
                    preferredView: preferredView
                )
            }
        }
    }

    private func installWindowMenuGuardIfNeeded() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            guard let window = scene.keyWindow ?? scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else {
                continue
            }
            guard installedWindow !== window else { return }
            let recognizer = TVWindowMenuGuardRecognizer()
            window.addGestureRecognizer(recognizer)
            installedWindow = window
            return
        }
    }
}

/// 窗口级的返回键识别器。平时完全被动(`shouldReceive` 返回 false);只有焦点是冷启动时或往左误进了侧栏
/// 时才吞下这一下返回键,免得 UIKit 把 App 退回主屏,并把侧栏收回内容里。
private final class TVWindowMenuGuardRecognizer: UITapGestureRecognizer, UIGestureRecognizerDelegate {
    init() {
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(handleRecognizedMenuPress))
        allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        // 必须是 true:决定拦下的那一下,UIKit 才会发 `pressesCancelled`,而不是让 `pressesEnded`
        // 冒到 `UIApplication` 把 App 退回主屏(Viozi 实测)。
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    @objc private func handleRecognizedMenuPress() {
        guard state == .ended else { return }
        MainActor.assumeIsolated {
            TVSidebarExitController.shared.handleInterceptedExit()
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
        guard press.type == .menu else { return false }
        return MainActor.assumeIsolated {
            TVSidebarExitController.shared.shouldConsumeWindowMenuPress(in: gestureRecognizer.view as? UIWindow)
        }
    }
}

// MARK: - 焦点监视

/// 焦点是不是在系统侧栏里。系统不直接说:每次焦点换了,看现在的焦点在不在当前那一页里——tvOS 26 起的
/// `TabView` 底下是 `UITabBarController`,页在它选中的那一项里,侧栏在它自己的视图里。认不出这样的结构时
/// 一律当作不在侧栏里。只在侧栏外壳出现期间监视。
@MainActor
enum TVSidebarFocusMonitor {
    private static var observer: NSObjectProtocol?

    static func start() {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: UIFocusSystem.didUpdateNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { update() }
            }
        }
        update()
    }

    static func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
    }

    static func activeTabPageViewController(in tabs: UITabBarController) -> UIViewController? {
        if #available(tvOS 18.0, *) {
            if let nav = tabs.selectedTab?.managingTabGroup?.managingNavigationController {
                return nav
            }
            if let tabVC = tabs.selectedTab?.viewController {
                return tabVC
            }
        }
        return tabs.selectedViewController
    }

    static func resolvedView(for item: UIFocusItem) -> UIView? {
        var environment: UIFocusEnvironment? = item
        while let current = environment {
            if let found = current as? UIView { return found }
            if let controller = current as? UIViewController { return controller.viewIfLoaded }
            environment = current.parentFocusEnvironment
        }
        return nil
    }

    private static func update() {
        var inSidebar = false
        var focusedItem: (any UIFocusItem)?
        var focusedView: UIView?
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            guard let root = scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController,
                  let item = UIFocusSystem.focusSystem(for: root)?.focusedItem else { continue }
            focusedItem = item
            focusedView = resolvedView(for: item)
            inSidebar = isInSidebar(view: focusedView)
            break
        }
        TVSidebarFocusState.shared.update(inSidebar)
        TVSidebarExitController.shared.updateFocus(
            inSidebar: inSidebar,
            focusedItem: focusedItem,
            focusedView: focusedView
        )
    }

    /// 侧栏选择值的类型名会出现在系统列表视图的泛型类型名里。
    private static let sidebarSelectionTypeName = String(describing: TVSidebarSelection.self)

    static func isSidebarContainerView(_ view: UIView) -> Bool {
        let typeName = String(describing: type(of: view))
        // Viozi 在这里认的是字面量 "TVTabBarItem"(在 Viozi 里那是侧栏选择值的类型)。Primuse 的 Kit 里也有一个
        // `TVTabBarItem`(一级页的名字),经典顶栏、设置页等视图的类型名里都可能带上它,照搬会把它们误判成侧栏;
        // 这里只认侧栏自己的选择类型 `TVSidebarSelection`。
        if typeName.contains(sidebarSelectionTypeName) {
            return true
        }
        if let id = view.accessibilityIdentifier, id.hasPrefix(TVSidebarShellIdentifier.prefix) {
            return true
        }
        // Viozi 实测:tvOS 26 / 27 的 `TabView` 浮动侧栏渲染成
        // `UIKitPlatformViewHost<ListRepresentable<CollectionViewListDataSource<Never>, ...>>`,直接挂在根窗口里
        // (没有弹出的控制器)。宿主视图本身可能和屏幕一样宽,侧栏的几行贴在左边。
        // Primuse 的电视页面目前都没用 SwiftUI 的 `List`,不会被这一条误认。
        if typeName.contains("ListRepresentable"),
           let window = view.window,
           window.rootViewController?.presentedViewController == nil {
            return true
        }
        return false
    }

    static func isInSidebar(view: UIView?) -> Bool {
        guard let view else { return false }
        if containsSidebarIdentifier(in: view, maxDepth: 4) {
            return true
        }
        var responder: UIResponder? = view
        while let next = responder {
            if let currentView = next as? UIView, isSidebarContainerView(currentView) {
                return true
            }
            // Viozi 这里还认 `UISplitViewController`(tvOS 18 的分栏兜底),Primuse 不做那一套,删掉。
            if let tabs = next as? UITabBarController {
                guard let page = activeTabPageViewController(in: tabs)?.viewIfLoaded else { return false }
                return !view.isDescendant(of: page)
            }
            responder = next.next
        }
        return false
    }

    private static func containsSidebarIdentifier(in root: UIView, maxDepth: Int) -> Bool {
        if let id = root.accessibilityIdentifier, id.hasPrefix(TVSidebarShellIdentifier.prefix) {
            return true
        }
        guard maxDepth > 0 else { return false }
        for child in root.subviews {
            if containsSidebarIdentifier(in: child, maxDepth: maxDepth - 1) {
                return true
            }
        }
        return false
    }
}

// MARK: - 把焦点还给当前那一页

@MainActor
enum TVSidebarFocusReturn {
    /// tvOS 26 / 27 的 `TabView(.sidebarAdaptable)` 里,在侧栏背后的 `UICollectionView` 上重新选中当前那一行,
    /// 会触发系统自带的收起动画、不换页(Viozi 实测)。
    @discardableResult
    static func collapseSwiftUITabSidebarIfPresent(from sidebarView: UIView?) -> Bool {
        guard let sidebarView else { return false }
        var current: UIView? = sidebarView
        var collectionView: UICollectionView?
        while let view = current {
            if let candidate = view as? UICollectionView {
                collectionView = candidate
                break
            }
            current = view.superview
        }
        guard let collectionView, let delegate = collectionView.delegate else { return false }
        let selectedIndexPath: IndexPath? =
            collectionView.indexPathsForSelectedItems?.first
            ?? collectionView.visibleCells.first(where: { cell in
                cell.isSelected || containsSelectedTrait(in: cell, maxDepth: 5)
            }).flatMap { collectionView.indexPath(for: $0) }
        guard let indexPath = selectedIndexPath else { return false }
        delegate.collectionView?(collectionView, didSelectItemAt: indexPath)
        return true
    }

    private static func containsSelectedTrait(in view: UIView, maxDepth: Int) -> Bool {
        if view.accessibilityTraits.contains(.selected) { return true }
        guard maxDepth > 0 else { return false }
        for child in view.subviews {
            if containsSelectedTrait(in: child, maxDepth: maxDepth - 1) {
                return true
            }
        }
        return false
    }

    @discardableResult
    static func returnFocusToActivePage(
        preferredItem: (any UIFocusEnvironment)? = nil,
        preferredView: UIView? = nil
    ) -> Bool {
        if let preferredItem,
           let focusSystem = UIFocusSystem.focusSystem(for: preferredItem) {
            focusSystem.requestFocusUpdate(to: preferredItem)
            focusSystem.updateFocusIfNeeded()
            if isFocusedOutsideSidebar(in: focusSystem) {
                return true
            }
        }
        if let preferredView,
           preferredView.window != nil,
           !preferredView.isHidden,
           let focusSystem = UIFocusSystem.focusSystem(for: preferredView) {
            focusSystem.requestFocusUpdate(to: preferredView)
            focusSystem.updateFocusIfNeeded()
            if isFocusedOutsideSidebar(in: focusSystem) {
                return true
            }
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            guard let root = scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController else {
                continue
            }
            if let target = contentFocusTarget(from: root),
               let focusSystem = UIFocusSystem.focusSystem(for: target) {
                focusSystem.requestFocusUpdate(to: target)
                focusSystem.updateFocusIfNeeded()
                if isFocusedOutsideSidebar(in: focusSystem) {
                    return true
                }
            }
            if let rootView = root.viewIfLoaded,
               let fallback = firstFocusableContentEnvironment(in: rootView),
               let focusSystem = UIFocusSystem.focusSystem(for: fallback) {
                focusSystem.requestFocusUpdate(to: fallback)
                focusSystem.updateFocusIfNeeded()
                if isFocusedOutsideSidebar(in: focusSystem) {
                    return true
                }
            }
            if let rootView = root.viewIfLoaded,
               let scrollView = firstContentScrollView(in: rootView),
               let focusSystem = UIFocusSystem.focusSystem(for: scrollView) {
                focusSystem.requestFocusUpdate(to: scrollView)
                focusSystem.updateFocusIfNeeded()
                if isFocusedOutsideSidebar(in: focusSystem) {
                    return true
                }
            }
        }
        return false
    }

    private static func isFocusedOutsideSidebar(in focusSystem: UIFocusSystem) -> Bool {
        guard let focused = focusSystem.focusedItem else { return false }
        return !TVSidebarFocusMonitor.isInSidebar(view: TVSidebarFocusMonitor.resolvedView(for: focused))
    }

    private static func contentFocusTarget(from controller: UIViewController) -> UIViewController? {
        if let tabs = controller as? UITabBarController {
            return TVSidebarFocusMonitor.activeTabPageViewController(in: tabs)
        }
        for child in controller.children {
            if let found = contentFocusTarget(from: child) {
                return found
            }
        }
        return nil
    }

    private static func firstFocusableContentEnvironment(in root: UIView) -> (any UIFocusEnvironment)? {
        guard !root.isHidden, root.alpha > 0.01, root.isUserInteractionEnabled else { return nil }
        if TVSidebarFocusMonitor.isSidebarContainerView(root) { return nil }
        if root.canBecomeFocused { return root }
        if !root.bounds.isEmpty {
            for item in root.focusItems(in: root.bounds) where item.canBecomeFocused {
                if !TVSidebarFocusMonitor.isInSidebar(view: TVSidebarFocusMonitor.resolvedView(for: item)) {
                    return item
                }
            }
        }
        for child in root.subviews {
            if let found = firstFocusableContentEnvironment(in: child) {
                return found
            }
        }
        return nil
    }

    private static func firstContentScrollView(in root: UIView) -> UIScrollView? {
        guard !root.isHidden, root.alpha > 0.01, root.isUserInteractionEnabled else { return nil }
        if TVSidebarFocusMonitor.isSidebarContainerView(root) { return nil }
        if let scroll = root as? UIScrollView, !(scroll is UICollectionView) {
            return scroll
        }
        for child in root.subviews {
            if let found = firstContentScrollView(in: child) {
                return found
            }
        }
        return nil
    }
}

// MARK: - 从代码换页后找回焦点

/// 从代码换页、换外壳后,屏幕上没有焦点时请焦点引擎从窗口重新选一次
/// (`resetFocus(in:)` 在这里不管用,要从窗口的根请求;Viozi 实测)。
@MainActor
enum TVFocusRecovery {
    static func requestUpdateIfLost() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            guard let root = scene.keyWindow?.rootViewController,
                  UIFocusSystem.focusSystem(for: root)?.focusedItem == nil else { continue }
            root.setNeedsFocusUpdate()
            root.updateFocusIfNeeded()
        }
    }
}

// MARK: - 挂在侧栏外壳上

/// 让 `TVSidebarExitController` 知道根视图有没有自己的弹层,并在要拦的时候用 SwiftUI 的 `onExitCommand` 兜一层。
struct TVSidebarExitGuardModifier: ViewModifier {
    var ownModalActive: Bool
    @State private var controller = TVSidebarExitController.shared
    @State private var center = TVPlayerPresentationCenter.shared

    func body(content: Content) -> some View {
        let active = controller.interceptsExit && !ownModalActive && !center.isPresented
        content
            .onAppear {
                controller.configureRootState(ownModalActive: ownModalActive)
            }
            .onChange(of: ownModalActive) { _, next in
                controller.configureRootState(ownModalActive: next)
            }
            .onExitCommand(perform: active ? {
                controller.handleInterceptedExit()
            } : nil)
    }
}
#endif
