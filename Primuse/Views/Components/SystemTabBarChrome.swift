#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// 挂在每个标签页的内容上(导航栈外面),推进去的每一页都算:标签栏显不显(多选、极简模式时藏起来),
    /// iOS 26 以前顺带让标签栏的底一直铺着。
    ///
    /// iOS 18 的标签栏在列表滚到底边时用 `scrollEdgeAppearance`,底是透明的。刚推进去的一页(歌曲、艺术家、
    /// 专辑、流派、歌单详情……)列表还没排出来、或者目录还没读回来,系统就当它停在底边,标签栏的磨砂先没了,
    /// 列表排好才回来;上面那条迷你条是自己的磨砂,不跟着变,两层一明一暗地闪一下(留言 #36 / REQ-237)。底一直铺着,
    /// 推入、返回都不变。iOS 26 起是玻璃标签栏,不动它。
    func systemTabBarChrome(_ visibility: Visibility) -> some View {
        modifier(SystemTabBarChrome(visibility: visibility))
    }
}

private struct SystemTabBarChrome: ViewModifier {
    let visibility: Visibility

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.toolbar(visibility, for: .tabBar)
        } else {
            content
                .toolbar(visibility, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
        }
    }
}

/// 系统照常处理切页和出栈。触摸开始时就要区分根页与详情页，否则出栈后会连带滚动根页。
struct ActiveTabTapObserver: UIViewControllerRepresentable {
    let enabled: Bool
    var onHomeDoubleTap: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.enabled = enabled
        controller.onHomeDoubleTap = onHomeDoubleTap
        controller.attach()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.detach()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var enabled = false
        var onHomeDoubleTap: (() -> Void)?
        private weak var tappedRoot: UIViewController?
        private weak var observedController: UITabBarController?
        private weak var observedTabBar: UITabBar?
        private lazy var recognizer: UITapGestureRecognizer = {
            let gesture = UITapGestureRecognizer(target: self, action: #selector(tapped))
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            gesture.delegate = self
            return gesture
        }()

        override func loadView() {
            view = UIView(frame: .zero)
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            attach()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attach()
        }

        func attach() {
            let tabs = tabBarController ?? TabSwitchFadeThrough.tabBarController(in: viewIfLoaded?.window?.rootViewController)
            let tabBar = tabs?.tabBar
            if observedTabBar !== tabBar {
                detach()
                observedController = tabs
                observedTabBar = tabBar
                tabBar?.addGestureRecognizer(recognizer)
            }
            recognizer.numberOfTapsRequired = onHomeDoubleTap == nil ? 1 : 2
            recognizer.isEnabled = enabled
        }

        func detach() {
            observedTabBar?.removeGestureRecognizer(recognizer)
            observedController = nil
            observedTabBar = nil
        }

        @objc private func tapped() {
            guard enabled, recognizer.state == .ended else { return }
            if let onHomeDoubleTap {
                onHomeDoubleTap()
            } else if let root = tappedRoot, root === selectedRoot, let view = root.viewIfLoaded {
                TabRootScroll.scrollToTop(in: view)
            }
        }

        private var selectedRoot: UIViewController? {
            guard let selected = observedController?.selectedViewController,
                  let window = viewIfLoaded?.window, selected.viewIfLoaded?.window === window,
                  let stack = IOSKeyboardNavigationHierarchy.firstNavigationController(in: selected),
                  stack.viewControllers.count == 1, stack.transitionCoordinator == nil,
                  stack.presentedViewController == nil else { return nil }
            return stack.topViewController
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard enabled, let tabBar = observedTabBar, !tabBar.isHidden,
                  let selected = tabBar.selectedItem, let title = selected.title else { return false }
            if onHomeDoubleTap != nil {
                guard selected === tabBar.items?.first else { return false }
            } else {
                tappedRoot = selectedRoot
                guard tappedRoot != nil else { return false }
            }
            var candidate = touch.view
            while let view = candidate, view !== tabBar {
                if view.accessibilityLabel == title { return true }
                if let control = view as? UIControl {
                    return Self.containsTitle(title, in: control)
                }
                candidate = view.superview
            }
            return false
        }

        private static func containsTitle(_ title: String, in view: UIView) -> Bool {
            view.accessibilityLabel == title || (view as? UILabel)?.text == title
                || view.subviews.contains { containsTitle(title, in: $0) }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }
    }
}

@MainActor
enum TabRootScroll {
    static func scrollToTop(in root: UIView) {
        guard let scroll = verticalList(in: root) else { return }
        let top = -scroll.adjustedContentInset.top
        guard scroll.contentOffset.y > top else { return }
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: top),
                                animated: !UIAccessibility.isReduceMotionEnabled)
    }

    /// 找到页面的纵向列表就停下，避免遍历各行或改变横向封面架的位置。
    private static func verticalList(in view: UIView) -> UIScrollView? {
        guard !view.isHidden, view.alpha > 0.01 else { return nil }
        if let scroll = view as? UIScrollView {
            let inset = scroll.adjustedContentInset
            if scroll.isScrollEnabled, scroll.bounds.height > 0,
               scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height + 1 {
                return scroll
            }
        }
        for child in view.subviews {
            if let list = verticalList(in: child) { return list }
        }
        return nil
    }
}
#endif
