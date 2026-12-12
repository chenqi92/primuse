import Foundation

/// Apple TV 播放页背景图的「亮图压暗」和换图溶解的快慢。
///
/// 电视多在暗处看，整屏铺一张浅色图（专辑封底、我的图片）很刺眼。保护渐变已经按图的亮度加厚
/// （`PlayerBackdropScrimPolicy`）；深色外观下再整幅盖一层黑，让图的上沿——渐变最薄、最亮的地方——
/// 看到的亮度不超过上限。换图时从暗图换到明显更亮的图，溶解放慢。浅色外观不额外压。
/// 亮度是背景图估出的 0…1 相对亮度（70 分位，`PlayerBackdropImaging.estimatedLuminance`），
/// 和保护渐变用的是同一个数。iOS 不用这里：它的背景只按亮度调保护渐变。
public enum PlayerBackdropBrightnessPolicy {
    /// 额外那层黑最多多浓：再黑就看不出是张图了。
    public static let maximumExtraDim = 0.45
    /// 亮度跳得最多时溶解放到多慢。
    public static let slowestDissolveSeconds: TimeInterval = 2.2
    /// 新图比旧图亮出多少开始放慢、亮出多少放到最慢。
    public static let dissolveSlowdownRange: ClosedRange<Double> = 0.10...0.50
    /// 新图溶解完以后旧图再垫多久才拿掉（与 `PlayerBackdropTransitionPolicy.previousFrameLifetimeSeconds` 同一份余量）。
    public static let previousLayerGraceSeconds: TimeInterval = 0.8

    /// 图上沿看到的亮度上限（显示编码值 0…1）。背景浓淡调得越高，允许图越亮一点。
    public static func visibleBrightnessCap(strength: Double) -> Double {
        0.40 + 0.08 * unit(strength)
    }

    /// 深色外观下，保护渐变之外再整幅盖的那层黑有多浓（0 表示不盖）。
    ///
    /// 看到的亮度按「编码亮度 ×（1 − 渐变上沿的不透明度）」算，超过上限时补一层黑把它压回上限。
    /// 普通封面（亮度 0.3 以下，默认浓淡）不受影响。
    public static func extraDimOpacity(imageLuminance: Double?, isLight: Bool, strength: Double) -> Double {
        guard !isLight, let imageLuminance, imageLuminance.isFinite else { return 0 }
        let luminance = min(max(imageLuminance, 0), 1)
        let value = unit(strength)
        let scrimTop = PlayerBackdropScrimPolicy.scrim(
            isLight: false,
            strength: value,
            usesIncreasedContrast: false,
            imageLuminance: luminance
        ).topOpacity
        let visible = pow(luminance, 1 / 2.2) * (1 - scrimTop)
        let cap = visibleBrightnessCap(strength: value)
        guard visible > cap else { return 0 }
        return min(maximumExtraDim, 1 - cap / visible)
    }

    /// 换图溶解多久：新图比旧图亮出 0.1 以内照旧 1.2 秒，亮出 0.5 以上 2.2 秒，中间按亮度差插值；
    /// 变暗、任何一边不知道亮度时照旧。
    public static func dissolveSeconds(fromLuminance: Double?, toLuminance: Double?) -> TimeInterval {
        let base = PlayerBackdropTransitionPolicy.dissolveSeconds
        guard let fromLuminance, let toLuminance, fromLuminance.isFinite, toLuminance.isFinite else { return base }
        let rise = min(max(toLuminance, 0), 1) - min(max(fromLuminance, 0), 1)
        let range = dissolveSlowdownRange
        let progress = min(max((rise - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
        return base + (slowestDissolveSeconds - base) * progress
    }

    /// 旧图垫多久再拿掉：等这一次的溶解放完再留一点余量。溶解放慢了旧图也要跟着多留，
    /// 不然溶解到一半旧图先没了，会露出底下的色场。
    public static func previousLayerLifetime(dissolveSeconds: TimeInterval) -> TimeInterval {
        let seconds = dissolveSeconds.isFinite ? max(0, dissolveSeconds) : PlayerBackdropTransitionPolicy.dissolveSeconds
        return seconds + previousLayerGraceSeconds
    }

    private static func unit(_ value: Double) -> Double {
        min(max(value.isFinite ? value : 0.7, 0), 1)
    }
}
