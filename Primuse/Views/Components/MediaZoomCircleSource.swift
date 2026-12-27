import SwiftUI
#if os(iOS)
import UIKit
#endif

extension MediaZoomSourceShape {
    /// 圆形转场源的裁剪圆角：正好是自身较短边的一半。
    /// 转场源的裁剪只收圆角矩形，而且这个裁剪平时也画在源视图上；圆角大过半边（例如写成 999）时，
    /// 系统算出的裁剪路径是空的，头像在列表里整块不显示。所以圆角必须按实际边长给，不能写一个「足够大」的数。
    static func circleClipRadius(for size: CGSize) -> CGFloat {
        max(0, min(size.width, size.height)) / 2
    }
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
                MediaZoomPopHitTestShield()
                    .frame(width: 0, height: 0)
            }
            .navigationTransition(.zoom(sourceID: transitionID, in: namespace))
    }
}

struct MediaZoomPopHitTestShield: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ShieldViewController {
        ShieldViewController()
    }

    func updateUIViewController(_ uiViewController: ShieldViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: ShieldViewController, coordinator: ()) {
        uiViewController.restoreDisabledViews(includingPageView: false)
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

    @MainActor
    final class ShieldViewController: UIViewController {
        private struct DisabledViewRecord {
            weak var view: UIView?
            let isPageView: Bool
        }

        private struct PopTransition {
            let coordinator: any UIViewControllerTransitionCoordinator
            let fromViewController: UIViewController
            let toViewController: UIViewController?
        }

        private weak var cachedStackPage: UIViewController?
        private weak var cachedNavigationController: UINavigationController?
        private var disabledViews: [DisabledViewRecord] = []
        private var popGeneration: UInt64 = 0

        override func loadView() {
            let view = UIView(frame: .zero)
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
            self.view = view
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            refreshStackAttachment()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            refreshStackAttachment()
            restoreDisabledViews(includingPageView: true)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            refreshStackAttachment()
            restoreDisabledViews(includingPageView: true)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard let pop = activePopTransition() else { return }

            popGeneration &+= 1
            let generation = popGeneration
            let fromView = pop.fromViewController.view
            let toView = pop.toViewController?.view
            let containerView = pop.coordinator.containerView

            if !pop.coordinator.isInteractive, !pop.coordinator.isCancelled, let fromView {
                disableHitTesting(fromView: fromView, toView: toView, containerView: containerView)
            }

            pop.coordinator.notifyWhenInteractionChanges { [weak self, weak fromView, weak toView, weak containerView] context in
                guard let self, self.popGeneration == generation else { return }
                if context.isCancelled {
                    self.restoreDisabledViews(includingPageView: true)
                } else if !context.isInteractive, let fromView {
                    self.disableHitTesting(fromView: fromView, toView: toView, containerView: containerView)
                }
            }

            pop.coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard let self, self.popGeneration == generation else { return }
                self.restoreDisabledViews(includingPageView: context.isCancelled)
            }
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

        private func refreshStackAttachment() {
            var current: UIViewController? = parent
            while let controller = current {
                if let navigation = controller.parent as? UINavigationController {
                    cachedStackPage = controller
                    cachedNavigationController = navigation
                    return
                }
                if let navigation = controller.navigationController,
                   navigation.viewControllers.contains(where: { $0 === controller }) {
                    cachedStackPage = controller
                    cachedNavigationController = navigation
                    return
                }
                current = controller.parent
            }
        }

        private func activePopTransition() -> PopTransition? {
            let navigationController = enclosingNavigationController ?? cachedNavigationController
            guard let coordinator = transitionCoordinator
                    ?? cachedStackPage?.transitionCoordinator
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
            if cachedStackPage === candidate { return true }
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
