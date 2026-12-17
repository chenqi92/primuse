import CoreGraphics

/// iOS 18 全宽迷你条与播放页之间那张卡片怎么收、怎么弹回去。
///
/// 卡片停在哪和它像不像迷你条是两回事，各走一条弹簧：位置接着手指的速度走，变样子那条
/// （`PlayerOverlayMorphGeometry.blend`）不带速度，甩得再快也看得清卡片变成迷你条的过程。
public enum PlayerSheetMotionPolicy {
    /// 展开、收起都是临界阻尼，这里是弹簧的时长（秒）。快甩时的回弹来自手指的速度，弹簧自己不弹。
    public static let expansionDuration: Double = 0.4
    public static let collapseDuration: Double = 0.36
    /// 快甩时迷你条最多冲过原位这么远（点），再远就出屏幕了。
    public static let maximumOvershoot: CGFloat = 60

    /// 松手时交给位置弹簧的速度（点/秒，往下为正）。`distance` 是卡片顶边离迷你条还有多远，已经拉过头时是负的。
    /// 一般就是手指的速度，只在冲过头会超出 `maximumOvershoot` 时压下来。
    public static func landingSpeed(_ speed: CGFloat, distance: CGFloat) -> CGFloat {
        // 临界阻尼的弹簧从 d 点以 v 的速度出发，冲过头不超过 (v / ω − d) / e。
        let omega = 2 * CGFloat.pi / CGFloat(collapseDuration)
        return min(speed, omega * max(distance + 2.718 * maximumOvershoot, 0))
    }

    /// 没收起、弹回铺满时弹多少。拉得不远照旧轻轻弹一下；拉得远了几乎不弹，免得整页往上拉长一大截。
    public static func snapBackBounce(distance: CGFloat) -> Double {
        0.3 - 0.2 * Double(min(max((distance - 110) / 150, 0), 1))
    }
}

/// iPhone 屏幕四角的圆角（点）。系统没有公开的读法，照屏幕的像素尺寸查，数值取自各机型模拟器自带的描述。
/// 只收能跑 iOS 18 的机型；直角屏、iPad 和查不到的给 nil，用的地方自己定一个柔和的圆角。
public enum PhoneDisplayCornerPolicy {
    private struct Display {
        let pixelWidth: Int
        let pixelHeight: Int
        let pointWidth: CGFloat
        let radius: CGFloat
    }

    private static let displays = [
        Display(pixelWidth: 828, pixelHeight: 1792, pointWidth: 414, radius: 41.5), // XR、11
        Display(pixelWidth: 1080, pixelHeight: 2340, pointWidth: 375, radius: 44), // 12 mini、13 mini
        Display(pixelWidth: 1125, pixelHeight: 2436, pointWidth: 375, radius: 39), // XS、11 Pro
        Display(pixelWidth: 1170, pixelHeight: 2532, pointWidth: 390, radius: 47.33), // 12、13、14、16e
        Display(pixelWidth: 1179, pixelHeight: 2556, pointWidth: 393, radius: 55), // 14 Pro、15、16
        Display(pixelWidth: 1206, pixelHeight: 2622, pointWidth: 402, radius: 62), // 16 Pro
        Display(pixelWidth: 1242, pixelHeight: 2688, pointWidth: 414, radius: 39), // XS Max、11 Pro Max
        Display(pixelWidth: 1284, pixelHeight: 2778, pointWidth: 428, radius: 53.33), // 12、13 Pro Max、14 Plus
        Display(pixelWidth: 1290, pixelHeight: 2796, pointWidth: 430, radius: 55), // 14 Pro Max、15 与 16 Plus
        Display(pixelWidth: 1320, pixelHeight: 2868, pointWidth: 440, radius: 62) // 16 Pro Max
    ]

    /// `nativePixels` 是竖屏方向的像素尺寸。`pointWidth` 是此刻竖屏有多少点宽：打开「放大显示」后点数变少，
    /// 同一块玻璃上的圆角折成的点数也跟着变小。
    public static func radius(nativePixels: CGSize, pointWidth: CGFloat) -> CGFloat? {
        let width = Int(nativePixels.width.rounded())
        let height = Int(nativePixels.height.rounded())
        guard pointWidth > 0,
              let display = displays.first(where: { $0.pixelWidth == width && $0.pixelHeight == height }) else {
            return nil
        }
        return display.radius * pointWidth / display.pointWidth
    }
}
