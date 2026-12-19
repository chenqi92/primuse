import Foundation

/// 首启引导各页共用的阅读列。
///
/// 两页操作示意和手机横屏的滚动页一直收在 480pt 的居中列里；四页能力介绍在 iPad 上原来不收宽，
/// 清单每行铺满整屏、贴在最左，标题却在屏幕正中。现在各页和底部按钮都收进同一列居中，
/// 列里的清单仍左对齐。
///
/// 列宽跟正文字号一起放大（同 UIKit 的 readable content guide），但只放大不缩小：
/// 默认和更小的字号下仍是原来的 480pt，手机横屏和两页操作示意的版式不变；
/// 大字号下列跟着变宽，不至于把每行挤成几个字、把不滚动的能力页撑出分页区。
/// 手机竖屏本来就比这一列窄，各字号下都照旧铺满。
public enum OnboardingColumnPolicy {
    /// 默认字号下的列宽，也是这一列最窄的宽度。
    public static let baseWidth: CGFloat = 480

    /// 阅读列的最大宽度；页面比它窄时由布局取页面宽度。
    /// - Parameter scaledBaseWidth: `baseWidth` 按当前动态字体放大后的值
    ///   （界面里用相对正文的 `@ScaledMetric` 取得）。
    public static func readableWidth(scaledBaseWidth: CGFloat) -> CGFloat {
        guard scaledBaseWidth.isFinite else { return baseWidth }
        return max(baseWidth, scaledBaseWidth)
    }
}
