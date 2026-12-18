#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 底部标签换页的「淡出淡入」（规则见 `TabSwitchTransitionPolicy`）：换之前截下旧页盖住内容区，换完旧页先淡出，
/// 新页随后淡入并从略小一点放大到原大。系统的标签页（`TabView`）本身换页没有过渡。
///
/// 盖的是标签子页底部安全区以上那一块：标签栏、iOS 26 的底部附件（迷你播放条）、更早系统上让出来的迷你条位置都在
/// 安全区里，不进截图，换页时不闪。动画在合成器里跑：新页第一次建得慢时旧页一直盖着，建好后照样走完。
@MainActor
enum TabSwitchFadeThrough {
    /// 各窗口里标签页根上的锚点（iPad 多窗口时各有一个），从它找到窗口和标签控制器。
    private static let anchors = NSHashTable<UIView>.weakObjects()

    static func attach(_ anchor: UIView) {
        anchors.add(anchor)
    }

    /// 用户点了另一个标签、真的换页之前调用。
    static func begin(from: Int, to: Int) {
        guard TabSwitchTransitionPolicy.animates(from: from, to: to) else { return }
        let windows = anchors.allObjects.compactMap(\.window)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              let tabs = tabBarController(in: window.rootViewController),
              let outgoing = tabs.selectedViewController?.view else { return }
        let frame = outgoing.convert(outgoing.bounds, to: window)
        let content = CGRect(x: frame.minX, y: frame.minY, width: frame.width,
                             height: frame.height - outgoing.safeAreaInsets.bottom)
        UserScrollActivityMonitor.shared.recordInteraction(
            lasting: TabSwitchTransitionPolicy.fadeOutDuration + TabSwitchTransitionPolicy.fadeInDuration
        )
        guard let cover = PageSwitchCover.cover(content, from: outgoing, in: window) else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        // 下一拍再走：这一拍里换页、建新页，盖着的旧页跟新页的第一帧一起提交。
        Task { @MainActor in
            PageSwitchCover.fade(cover, duration: TabSwitchTransitionPolicy.fadeOutDuration)
            guard let incoming = tabs.selectedViewController?.view, incoming !== outgoing else { return }
            let scale = CGFloat(TabSwitchTransitionPolicy.startScale(reduceMotion: reduceMotion))
            incoming.alpha = 0
            incoming.transform = CGAffineTransform(scaleX: scale, y: scale)
            UIView.animate(
                withDuration: TabSwitchTransitionPolicy.fadeInDuration,
                delay: TabSwitchTransitionPolicy.fadeOutDuration,
                options: [.curveEaseOut, .allowUserInteraction]
            ) {
                incoming.alpha = 1
                incoming.transform = .identity
            } completion: { _ in
                incoming.alpha = 1
                incoming.transform = .identity
            }
        }
    }

    private static func tabBarController(in root: UIViewController?) -> UITabBarController? {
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
