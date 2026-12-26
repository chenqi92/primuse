#if os(iOS)
import SwiftUI
import UIKit
import WidgetKit
import PrimuseKit

/// iOS 主题偏好。自动模式让全局控件跟随当前封面；固定模式使用色板或
/// 自定义颜色。播放背景的封面氛围仍是独立偏好。
@MainActor
@Observable
final class ThemeColorSettings {
    static let shared = ThemeColorSettings()

    typealias Swatch = AppThemePreferences.Swatch
    static let swatches = AppThemePreferences.swatches
    static let defaultFixedHex = AppThemePreferences.defaultAccentHex

    struct HSB {
        var hue: CGFloat
        var saturation: CGFloat
        var brightness: CGFloat
    }

    var mode: AppThemeColorMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: AppThemePreferences.colorModeKey)
            applySwitchThumbAppearance()
        }
    }

    var fixedColorHex: String {
        didSet {
            UserDefaults.standard.set(
                AppThemePreferences.normalizedHex(fixedColorHex),
                forKey: AppThemePreferences.accentHexKey
            )
            applySwitchThumbAppearance()
        }
    }

    var coverDrivenAmbient: Bool {
        didSet {
            UserDefaults.standard.set(
                coverDrivenAmbient,
                forKey: AppThemePreferences.coverDrivenAmbientKey
            )
        }
    }

    var ambientStrength: Double {
        didSet {
            UserDefaults.standard.set(
                AppThemePreferences.normalizedAmbientStrength(ambientStrength),
                forKey: AppThemePreferences.ambientStrengthKey
            )
        }
    }

    var fixedColor: Color { AppThemePreferences.themeColor(hex: fixedColorHex) }
    var baseAccent: Color { fixedColor }

    private init() {
        let defaults = UserDefaults.standard
        let resolvedMode = AppThemePreferences.colorMode(in: defaults)

        mode = resolvedMode

        if defaults.object(forKey: AppThemePreferences.coverDrivenAmbientKey) == nil {
            defaults.set(
                resolvedMode == .automatic,
                forKey: AppThemePreferences.coverDrivenAmbientKey
            )
        }

        if defaults.object(forKey: AppThemePreferences.accentHexKey) == nil {
            // 旧版安装迁移原图标对应的回退色；全新安装直接采用三端一致的
            // 默认色。直接读取稳定图标 id，避免两个 shared 初始化互相递归。
            let iconKey = AppIconService.storageKey
            let hasLegacyPreference = defaults.object(forKey: AppThemePreferences.colorModeKey) != nil
                || defaults.object(forKey: iconKey) != nil
            let iconID = defaults.string(forKey: iconKey) ?? ""
            defaults.set(
                hasLegacyPreference
                    ? Self.legacyIconAccentHex(iconID)
                    : Self.defaultFixedHex,
                forKey: AppThemePreferences.accentHexKey
            )
        }

        let storedHex = defaults.string(forKey: AppThemePreferences.accentHexKey)
            ?? Self.defaultFixedHex
        fixedColorHex = AppThemePreferences.normalizedHex(storedHex)
        coverDrivenAmbient = defaults.object(forKey: AppThemePreferences.coverDrivenAmbientKey) as? Bool
            ?? AppThemePreferences.defaultCoverDrivenAmbient
        ambientStrength = AppThemePreferences.normalizedAmbientStrength(
            defaults.object(forKey: AppThemePreferences.ambientStrengthKey) as? Double
                ?? AppThemePreferences.defaultAmbientStrength
        )

        // 把可能来自早期版本的非法值归一，确保其它端直接读取同一键也安全。
        defaults.set(mode.rawValue, forKey: AppThemePreferences.colorModeKey)
        defaults.set(fixedColorHex, forKey: AppThemePreferences.accentHexKey)
        defaults.set(coverDrivenAmbient, forKey: AppThemePreferences.coverDrivenAmbientKey)
        defaults.set(ambientStrength, forKey: AppThemePreferences.ambientStrengthKey)
        applySwitchThumbAppearance()
    }

    /// 别的设备改过、经 iCloud 拉下来的值(#320)。没变的不赋,免得 didSet 再写一遍。
    /// 返回有没有变。
    func reloadFromDefaults() -> Bool {
        let defaults = UserDefaults.standard
        var changed = false
        let storedMode = AppThemePreferences.colorMode(in: defaults)
        if mode != storedMode {
            mode = storedMode
            changed = true
        }
        if let stored = defaults.string(forKey: AppThemePreferences.accentHexKey) {
            let hex = AppThemePreferences.normalizedHex(stored)
            if fixedColorHex != hex {
                fixedColorHex = hex
                changed = true
            }
        }
        if let stored = defaults.object(forKey: AppThemePreferences.coverDrivenAmbientKey) as? Bool,
           coverDrivenAmbient != stored {
            coverDrivenAmbient = stored
            changed = true
        }
        if let stored = defaults.object(forKey: AppThemePreferences.ambientStrengthKey) as? Double {
            let strength = AppThemePreferences.normalizedAmbientStrength(stored)
            if ambientStrength != strength {
                ambientStrength = strength
                changed = true
            }
        }
        return changed
    }

    /// 「白色」主题在深色外观下开关打开时轨道是白的,白圆钮压在上面看不出开没开,圆钮换成灰色。
    /// 走 UIKit 外观代理而不是 SwiftUI 的开关样式:样式进不了弹出页,外观代理对所有开关都有效。
    /// 只影响之后才出现的开关,已经在屏幕上的要换个身份重建(主题色设置页就是这么做的)。
    private func applySwitchThumbAppearance() {
        UISwitch.appearance().thumbTintColor = isWhiteTheme
            ? UIColor { @Sendable traits in traits.userInterfaceStyle == .dark ? .systemGray : .white }
            : nil
    }

    /// 主题色选的是不是「白色」。开关圆钮跟着换色(设置页拿它当开关的身份,切换时重建开关),
    /// 播放页控件也按单色画。
    var isWhiteTheme: Bool {
        mode == .fixed && AppThemePreferences.isMonochrome(fixedColorHex)
    }

    private static func legacyIconAccentHex(_ iconID: String) -> String {
        switch iconID {
        case "AppIcon12": return "F6406C"
        case "AppIcon11": return "2DA6E3"
        case "AppIcon6": return "40D5C8"
        case "AppIcon9": return "147D8A"
        default: return "E95043"
        }
    }

    static func isValidHex(_ hex: String) -> Bool {
        AppThemePreferences.isValidHex(hex)
    }

    static func hsb(fromHex hex: String) -> HSB {
        let color = Color(hex: hex)
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        UIColor(color).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return HSB(hue: h, saturation: s, brightness: b)
    }

    /// 系统取色器挑出的颜色写成 RRGGBB。它可能给出 Display P3 里超出 sRGB 的分量,按 sRGB 截到 0...1。
    static func hex(from color: Color) -> String {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        func channel(_ value: CGFloat) -> Int { Int(round(min(max(value, 0), 1) * 255)) }
        return String(format: "%02X%02X%02X", channel(r), channel(g), channel(b))
    }

    static func hex(fromHSB hsb: HSB) -> String {
        let color = UIColor(
            hue: hsb.hue,
            saturation: hsb.saturation,
            brightness: hsb.brightness,
            alpha: 1
        )
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(
            format: "%02X%02X%02X",
            Int(round(r * 255)),
            Int(round(g * 255)),
            Int(round(b * 255))
        )
    }

    static func publishBaseAccentToWidget(_ color: Color) {
        // 主题色跟随封面时小组件画的是封面色,由 `ThemeService` 随封面写,这里不拿固定色盖掉它(#283)。
        guard shared.mode == .fixed else { return }
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        // 小组件按浅色取值,深色时它自己往亮处提;随外观变的主题色(「白色」)在这里取浅色那一档。
        let resolved = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        guard resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return
        }
        BrandTintStore.save(
            BrandTintStore.RGB(red: Double(red), green: Double(green), blue: Double(blue))
        )
        WidgetCenter.shared.reloadAllTimelines()
    }
}

#endif
