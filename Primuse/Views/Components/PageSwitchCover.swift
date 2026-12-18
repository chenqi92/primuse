#if os(iOS)
import SwiftUI
import UIKit

/// 换页时先截下此刻屏上的旧页盖住一块区域，再在合成器里把它淡掉（可带平移）。新页在下面照常建：建得慢、主线程忙时
/// 盖着的旧页一直在，主线程一空出来这层就走完，不会出现半截动画被卡掉、看着像硬切。用 UIKit 的动画而不是 SwiftUI 的，
/// 道理同 `MinimalPageSwitchMotion`。首页顶上点选换一面（`HomeFaceSwitchMotion`）和底部标签换页（`TabSwitchFadeThrough`）共用。
@MainActor
enum PageSwitchCover {
    private static weak var current: UIView?

    /// 截下窗口里 `rect`（窗口坐标）这一块，原样盖在上面。连点时上一张先撤掉：新截的取的是合成器里此刻的画面，前后接得上。
    static func cover(_ rect: CGRect, in window: UIWindow) -> UIView? {
        cover(rect, from: window, in: window)
    }

    /// 优先只对 `sourceView`（如即将切走的标签子页）截取对应区域，避免整窗截图把底部液态玻璃标签栏、迷你播放条、休眠播放页宿主和帧率金属层一并合成。
    static func cover(_ rect: CGRect, from sourceView: UIView, in window: UIWindow) -> UIView? {
        current?.removeFromSuperview()
        let windowRect = rect.intersection(window.bounds)
        guard !windowRect.isNull, windowRect.width >= 1, windowRect.height >= 1 else { return nil }
        let localRect = sourceView === window
            ? windowRect
            : window.convert(windowRect, to: sourceView).intersection(sourceView.bounds)
        guard !localRect.isNull, localRect.width >= 1, localRect.height >= 1,
              let snapshot = sourceView.resizableSnapshotView(from: localRect, afterScreenUpdates: false, withCapInsets: .zero)
        else { return nil }
        snapshot.frame = windowRect
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        window.addSubview(snapshot)
        current = snapshot
        return snapshot
    }

    /// 让盖着的旧页用 `duration` 秒淡掉，同时横移 `slide` 点（0 不移），走完撤掉。
    static func fade(_ snapshot: UIView, duration: TimeInterval, delay: TimeInterval = 0, slide: CGFloat = 0) {
        UIView.animate(
            withDuration: duration,
            delay: delay,
            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
        ) {
            snapshot.alpha = 0
            snapshot.transform = CGAffineTransform(translationX: slide, y: 0)
        } completion: { _ in
            snapshot.removeFromSuperview()
        }
    }
}

/// 一块空的 UIView，挂在 SwiftUI 视图的背景里：换页时从它找到所在的窗口、这块视图在窗口里的位置。
struct PageSwitchAnchor: UIViewRepresentable {
    let attach: (UIView) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        attach(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        attach(uiView)
    }
}

extension UIView {
    /// 最近的一层滚动视图（SwiftUI `ScrollView` 底下那一个）。
    var pageSwitchEnclosingScrollView: UIScrollView? {
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView { return scroll }
            view = current.superview
        }
        return nil
    }
}
#endif
