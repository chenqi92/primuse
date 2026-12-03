import PrimuseKit
import SwiftUI

/// 深色播放页上次要图标(随机、循环这类开关没开时、有声书的几颗键、投放键,以及同一档的提示字)的不透明度。
/// 设计值在最亮的色场上不到 3:1 时提到刚好够(`ThemeIconContrastPolicy`),够的原样;浅色外观不经过这里。
/// 算一次存起来:播放页每次重画都要读好几遍。
enum NowPlayingDarkIconOpacity {
    static let tertiary = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.52, increasedContrast: false)
    static let tertiaryIncreased = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.72, increasedContrast: true)
    static let faint = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.38, increasedContrast: false)
    static let faintIncreased = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.60, increasedContrast: true)
    /// 投放键与有声书播放页上传输键以外的按钮(#336)。
    static let routePicker = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.52, increasedContrast: false)
    static let routePickerIncreased = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.72, increasedContrast: true)
    /// Mac 播放页最淡的那一档(原来 0.5)。
    static let macFaint = ThemeIconContrastPolicy.darkPlayerIconOpacity(0.5, increasedContrast: false)
}

/// 深色播放页上用主题色画的控件(开着的开关、选中态、进度条、音量条):封面取色太暗、在色场上不到 3:1 时
/// 保留色相提亮到刚好够(`ThemeIconContrastPolicy.darkPlayerIconColor`),够的原样。按颜色记一份,换歌才重算。
@MainActor
enum NowPlayingDarkIconAccent {
    private struct Key: Hashable {
        let red: Int
        let green: Int
        let blue: Int
        let increasedContrast: Bool
    }

    private static var cache: [Key: Color] = [:]

    static func legible(_ color: Color, increasedContrast: Bool) -> Color {
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        let resolved = color.resolve(in: environment)
        let key = Key(
            red: Int((Double(resolved.red) * 1_000).rounded()),
            green: Int((Double(resolved.green) * 1_000).rounded()),
            blue: Int((Double(resolved.blue) * 1_000).rounded()),
            increasedContrast: increasedContrast
        )
        if let cached = cache[key] { return cached }
        let rgb = ThemeIconContrastPolicy.RGB(
            red: Double(resolved.red), green: Double(resolved.green), blue: Double(resolved.blue)
        )
        let legible = ThemeIconContrastPolicy.darkPlayerIconColor(rgb, increasedContrast: increasedContrast)
        let result = legible == rgb
            ? color
            : Color(.sRGB, red: legible.red, green: legible.green, blue: legible.blue, opacity: Double(resolved.opacity))
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[key] = result
        return result
    }
}
