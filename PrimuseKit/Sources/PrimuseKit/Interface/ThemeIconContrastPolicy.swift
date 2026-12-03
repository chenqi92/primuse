import Foundation

/// 深色底上的按钮图标要多亮才看得清。
///
/// 播放页的次要图标(随机、循环这类开关没开时、有声书的几颗键、投放键)是白色按不透明度变淡,开着时是
/// 主题色。主题色只保证在纯黑底上 4.5:1(`ThemeAccentContrastPolicy`),封面取色本身(播放页用的那份)
/// 什么都不保证;而深色播放页的底不是纯黑,是封面取色压暗后的色场,最亮能到相对亮度 0.125
/// (`NowPlayingAmbientLegibilityPolicy` 压到的上限,打开「增强对比度」时 0.06)。深封面的主题色、
/// 半透明的白在这样的底上就糊了。
///
/// 这里按图形元素的门槛(WCAG 2.x 1.4.11,3:1)算出刚好够的那一档:只提不降,设计值够用就原样;
/// 浅色外观不经过这里(底是亮的,图标是压暗的黑,本来就够)。合成按 sRGB 数值线性混合算,与
/// 屏幕上半透明叠在底上的结果一致。刻意不用平台颜色类型,规则要能在没有图形栈的地方直接跑测试。
public enum ThemeIconContrastPolicy {
    public typealias RGB = ThemeAccentContrastPolicy.RGB

    /// 图形元素(图标、控件边界)的最低对比度。
    public static let minimumIconContrastRatio = 3.0

    /// 深色播放页色场最亮的那一档(灰色,相对亮度取 `NowPlayingAmbientLegibilityPolicy` 的上限)。
    public static func darkPlayerField(increasedContrast: Bool) -> RGB {
        gray(withRelativeLuminance: increasedContrast ? 0.06 : 0.125)
    }

    /// `foreground` 以 `opacity` 盖在 `background` 上看到的颜色。
    public static func composite(_ foreground: RGB, opacity: Double, over background: RGB) -> RGB {
        let alpha = min(max(opacity.isFinite ? opacity : 0, 0), 1)
        return RGB(
            red: foreground.red * alpha + background.red * (1 - alpha),
            green: foreground.green * alpha + background.green * (1 - alpha),
            blue: foreground.blue * alpha + background.blue * (1 - alpha)
        )
    }

    public static func contrast(_ foreground: RGB, opacity: Double, over background: RGB) -> Double {
        ThemeAccentContrastPolicy.contrastRatio(composite(foreground, opacity: opacity, over: background), background)
    }

    /// 半透明前景刚好够 `ratio` 的不透明度:设计值已经够就原样返回(只提不降);整块不透明也不够时给 1。
    public static func legibleOpacity(
        _ designed: Double,
        foreground: RGB,
        over background: RGB,
        ratio: Double = minimumIconContrastRatio
    ) -> Double {
        let designed = min(max(designed.isFinite ? designed : 0, 0), 1)
        if contrast(foreground, opacity: designed, over: background) >= ratio { return designed }
        guard contrast(foreground, opacity: 1, over: background) >= ratio else { return 1 }
        // 前景与底的对比度随不透明度单调上升,可以二分。
        var low = designed
        var high = 1.0
        for _ in 0..<32 {
            let mid = (low + high) / 2
            if contrast(foreground, opacity: mid, over: background) >= ratio {
                high = mid
            } else {
                low = mid
            }
        }
        return high
    }

    /// 深色播放页上白色次要图标的不透明度(设计值不够才提)。
    public static func darkPlayerIconOpacity(_ designed: Double, increasedContrast: Bool) -> Double {
        legibleOpacity(designed, foreground: .white, over: darkPlayerField(increasedContrast: increasedContrast))
    }

    /// 深色播放页上用主题色画的图标(开着的开关、选中态):不够 3:1 时保留色相提亮到刚好够。
    public static func darkPlayerIconColor(_ color: RGB, increasedContrast: Bool) -> RGB {
        ThemeAccentContrastPolicy.legible(
            color, against: darkPlayerField(increasedContrast: increasedContrast), ratio: minimumIconContrastRatio
        )
    }

    /// 相对亮度为 `luminance` 的灰。
    static func gray(withRelativeLuminance luminance: Double) -> RGB {
        let linear = min(max(luminance, 0), 1)
        let component = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        return RGB(red: component, green: component, blue: component)
    }
}
