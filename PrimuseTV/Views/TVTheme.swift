#if os(tvOS)
import SwiftUI
import UIKit
import PrimuseKit

@MainActor
@Observable
final class TVThemeState {
    static let shared = TVThemeState()

    private(set) var mode: AppThemeColorMode
    private(set) var fixedHex: String
    private(set) var artworkPrimaryHex: String?
    private(set) var artworkSecondaryHex: String?

    private init() {
        let defaults = UserDefaults.standard
        mode = AppThemePreferences.colorMode(in: defaults)
        fixedHex = AppThemePreferences.normalizedHex(
            defaults.string(forKey: AppThemePreferences.accentHexKey)
                ?? AppThemePreferences.defaultAccentHex
        )
    }

    var accent: Color {
        TVColor.brand(hex: mode == .automatic ? artworkPrimaryHex ?? fixedHex : fixedHex)
    }

    var secondary: Color {
        TVColor.brandSecondary(hex: mode == .automatic ? artworkSecondaryHex ?? fixedHex : fixedHex)
    }

    var onAccent: Color {
        TVColor.onBrand(hex: mode == .automatic ? artworkPrimaryHex ?? fixedHex : fixedHex)
    }

    func setMode(_ mode: AppThemeColorMode) {
        self.mode = mode
    }

    func setFixedHex(_ hex: String) {
        fixedHex = AppThemePreferences.normalizedHex(hex)
    }

    func setArtworkPalette(primaryHex: String, secondaryHex: String) {
        artworkPrimaryHex = AppThemePreferences.normalizedHex(primaryHex)
        artworkSecondaryHex = AppThemePreferences.normalizedHex(secondaryHex)
    }

    func resetArtworkPalette() {
        artworkPrimaryHex = nil
        artworkSecondaryHex = nil
    }
}

// MARK: - 设计 token
//
// 保留原有 10ft 字号和焦点层级，颜色 token 同时适配 tvOS 浅色与深色外观。
// 封面色只负责氛围和强调，文字、卡片、分隔线始终由语义色保证对比度。

enum TVColor {
    static let bg = adaptive(light: rgb(0xF2EFEB), dark: rgb(0x000000))
    static let bgDeep = adaptive(light: rgb(0xE9E4DE), dark: rgb(0x0A0A0A))
    static let bgElev = adaptive(light: rgb(0xFFFCF8), dark: rgb(0x1A1715))
    static let text = adaptive(light: rgb(0x1B1816), dark: rgb(0xF3EEE7))
    static func textAlpha(_ a: Double) -> Color { text.opacity(a) }
    static let textMuted = adaptive(light: rgb(0x544F4A), dark: rgb(0xC7BFB7))
    static let textFaint = adaptive(light: rgb(0x69635E), dark: rgb(0xA8A098))
    static let textGhost = adaptive(light: rgb(0x726C66), dark: rgb(0x8F8881))
    static let card = adaptive(light: UIColor.white.withAlphaComponent(0.70),
                               dark: UIColor.white.withAlphaComponent(0.06))
    static let cardElev = adaptive(light: UIColor.white.withAlphaComponent(0.92),
                                   dark: UIColor.white.withAlphaComponent(0.10))
    static let cardBorder = adaptive(light: UIColor.black.withAlphaComponent(0.11),
                                     dark: UIColor.white.withAlphaComponent(0.12))
    static let divider = adaptive(light: UIColor.black.withAlphaComponent(0.10),
                                  dark: UIColor.white.withAlphaComponent(0.10))
    static let surfaceSubtle = adaptive(light: UIColor.black.withAlphaComponent(0.045),
                                        dark: UIColor.white.withAlphaComponent(0.06))
    static let surface = adaptive(light: UIColor.black.withAlphaComponent(0.075),
                                  dark: UIColor.white.withAlphaComponent(0.10))
    static let surfaceStrong = adaptive(light: UIColor.black.withAlphaComponent(0.13),
                                        dark: UIColor.white.withAlphaComponent(0.18))
    static let chrome = adaptive(light: UIColor.white.withAlphaComponent(0.82),
                                 dark: UIColor.black.withAlphaComponent(0.72))
    static let cardShadow = adaptive(light: UIColor.black.withAlphaComponent(0.10),
                                     dark: UIColor.black.withAlphaComponent(0.24))
    static let focusShadow = adaptive(light: UIColor.black.withAlphaComponent(0.26),
                                      dark: UIColor.black.withAlphaComponent(0.54))
    /// 焦点描边用正文色(深色外观白、浅色外观近黑):主题色描边压在封面取色的氛围底上
    /// 对比不够,隔着几米看不出焦点在哪。
    static let focusRing = text
    /// 获得焦点的按钮 / 胶囊反白:底用正文色,字用页面底色。tvOS 系统按钮也是这样提示焦点。
    static let focusFill = text
    static let onFocusFill = bg
    /// 品牌底色在浅色外观中加深、深色外观中提亮，并提供对应前景色，
    /// 让 16pt 普通文本和焦点图标都达到稳定对比度。
    @MainActor static var brand: Color {
        TVThemeState.shared.accent
    }
    @MainActor static var brandSecondary: Color {
        TVThemeState.shared.secondary
    }
    @MainActor static var onBrand: Color {
        TVThemeState.shared.onAccent
    }
    static let ok = adaptive(light: rgb(0x287A3B), dark: rgb(0x7ED187))
    static let warn = adaptive(light: rgb(0x9A551F), dark: rgb(0xF0B078))
    static let bad = adaptive(light: rgb(0xB8322B), dark: rgb(0xFF7565))
    /// 电台、有声、播客各自的标识色,与手机端、小组件同一份色值(`ListeningSpace.fixedTint`);音乐跟随品牌色。
    static let radioSpace = space(.radio)
    static let spokenWordSpace = space(.spokenWord)
    static let podcastSpace = space(.podcast)

    private static func space(_ space: ListeningSpace) -> Color {
        guard let tint = space.fixedTint else { return .accentColor }
        return adaptive(light: rgb(tint.light), dark: rgb(tint.dark))
    }

    static func brand(hex: String) -> Color {
        let source = color(hex: hex)
        return adaptive(
            light: adjusted(source, saturation: 0.32...0.88, brightness: 0.34...0.58),
            dark: adjusted(source, saturation: 0.28...0.76, brightness: 0.78...0.92)
        )
    }

    static func brandSecondary(hex: String) -> Color {
        let source = color(hex: hex)
        return adaptive(
            light: adjusted(source, saturation: 0.24...0.68, brightness: 0.30...0.44),
            dark: adjusted(source, saturation: 0.24...0.68, brightness: 0.24...0.38)
        )
    }

    static func onBrand(hex: String) -> Color {
        let source = color(hex: hex)
        let lightBrand = adjusted(source, saturation: 0.32...0.88, brightness: 0.34...0.58)
        let darkBrand = adjusted(source, saturation: 0.28...0.76, brightness: 0.78...0.92)
        return adaptive(
            light: contrastingForeground(for: lightBrand),
            dark: contrastingForeground(for: darkBrand)
        )
    }

    private static func adaptive(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { @Sendable traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    static func uiColor(_ color: Color) -> UIColor {
        UIColor { @Sendable traits in
            var environment = EnvironmentValues()
            environment.colorScheme = traits.userInterfaceStyle == .dark ? .dark : .light
            let resolved = color.resolve(in: environment)
            return UIColor(
                red: CGFloat(resolved.red),
                green: CGFloat(resolved.green),
                blue: CGFloat(resolved.blue),
                alpha: CGFloat(resolved.opacity)
            )
        }
    }

    private static func rgb(_ value: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    private static func color(hex: String) -> UIColor {
        let normalized = AppThemePreferences.normalizedHex(hex)
        guard let value = UInt32(normalized, radix: 16) else {
            return rgb(0xC96442)
        }
        return rgb(value)
    }

    private static func adjusted(
        _ source: UIColor,
        saturation: ClosedRange<CGFloat>,
        brightness: ClosedRange<CGFloat>
    ) -> UIColor {
        var hue: CGFloat = 0
        var sourceSaturation: CGFloat = 0
        var sourceBrightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard source.getHue(
            &hue,
            saturation: &sourceSaturation,
            brightness: &sourceBrightness,
            alpha: &alpha
        ) else { return source }
        return UIColor(
            hue: hue,
            saturation: min(max(sourceSaturation, saturation.lowerBound), saturation.upperBound),
            brightness: min(max(sourceBrightness, brightness.lowerBound), brightness.upperBound),
            alpha: alpha
        )
    }

    private static func contrastingForeground(for background: UIColor) -> UIColor {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard background.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return .white
        }

        func linearized(_ component: CGFloat) -> CGFloat {
            component <= 0.04045
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linearized(red)
            + 0.7152 * linearized(green)
            + 0.0722 * linearized(blue)
        return luminance > 0.179 ? .black : .white
    }
}

enum TVSpace {
    static let pageTop: CGFloat = 30
    static let pageBottom: CGFloat = 48  // 保留焦点放大和电视过扫描安全区
    static let pageH: CGFloat = 80
    static let row: CGFloat = 28
    static let card: CGFloat = 22
}

/// 三个收听空间(音乐、电台、有声)一级页的封面网格。
///
/// 三页共用同一套算法:页面左右各让出 `TVSpace.pageH`,网格两侧再各留 `edgeInset`
/// 给首尾卡片的焦点描边和放大。列数与间距各页一份,但要按同一把尺子定:
/// 有声书封面和电台台标都是方形,同一行高、同一间距(一行五张),
/// 不跟专辑墙的每行张数走。专辑墙(含年份墙)与艺人墙默认一行六张,可在资料库
/// 页头右侧改(`music(columns:)`),其余网格不跟这个设置。
struct TVBrowseGridMetrics {
    let columns: Int
    let gap: CGFloat
    let minimumCell: CGFloat

    static let edgeInset: CGFloat = 14

    /// 音乐:专辑 / 艺人墙,默认一行六张(海报墙一屏看得到三行左右)。
    static let music = TVBrowseGridMetrics(columns: 6, gap: 24, minimumCell: 140)
    /// 专辑 / 艺人墙可选的每行张数,存在 `musicColumnsStorageKey`(只存在这台电视上)。
    static let musicColumnOptions = [4, 5, 6, 7]
    static let musicColumnsStorageKey = "primuse.tv.libraryGridColumns.v1"

    /// 专辑 / 艺人墙按设置的每行张数排。六、七张时一格只剩两百出头,缝跟着收到 24:
    /// 仍放得下焦点放大(`TVFocusEmphasis.cardScale`)向两边各多出的那点,缝也不比卡片抢眼。
    /// 四、五张时缝照旧 28。存的值不在可选范围里(手改、以后删了某一档)就按默认的六张。
    static func music(columns: Int) -> TVBrowseGridMetrics {
        let resolved = musicColumnOptions.contains(columns) ? columns : music.columns
        return TVBrowseGridMetrics(
            columns: resolved,
            gap: resolved >= 6 ? 24 : 28,
            minimumCell: music.minimumCell
        )
    }
    /// 电台:方形台标,一行五张,间距同有声书架。
    static let radio = TVBrowseGridMetrics(columns: 5, gap: 36, minimumCell: 140)
    /// 有声:方形书封,一行五本,同电台。
    static let spokenWord = TVBrowseGridMetrics(columns: 5, gap: 36, minimumCell: 160)

    /// `pageWidth` 是整页宽(资料库左右不让安全区,传的是整屏宽),返回一格的宽度。
    func cellWidth(pageWidth: CGFloat) -> CGFloat {
        let content = pageWidth - TVSpace.pageH * 2 - Self.edgeInset * 2
        let available = content - gap * CGFloat(columns - 1)
        return max(minimumCell, available / CGFloat(columns))
    }

    func gridItems(cell: CGFloat) -> [GridItem] {
        Array(repeating: GridItem(.fixed(cell), spacing: gap, alignment: .top), count: columns)
    }
}

enum TVRadius {
    static let card: CGFloat = 14
    static let cover: CGFloat = 12
    static let pill: CGFloat = 999
}

struct TVFont {
    let size: CGFloat
    let weight: Font.Weight
    let relativeTo: Font.TextStyle

    // 先统一电视布局的基础比例，再随系统文字大小缩放，避免按钮继承标题级字号。
    static let heroTitle = TVFont(size: 64, weight: .bold, relativeTo: .largeTitle)
    static let pageTitle = TVFont(size: 48, weight: .bold, relativeTo: .title)
    static let sectionTitle = TVFont(size: 32, weight: .bold, relativeTo: .title2)
    static let cardTitle = TVFont(size: 28, weight: .semibold, relativeTo: .headline)
    static let body = TVFont(size: 29, weight: .regular, relativeTo: .body)
    static let caption = TVFont(size: 23, weight: .regular, relativeTo: .caption)
    static let eyebrow = TVFont(size: 24, weight: .semibold, relativeTo: .subheadline)
    static let button = TVFont(size: 30, weight: .semibold, relativeTo: .body)
    static let input = TVFont(size: 32, weight: .regular, relativeTo: .body)
    /// 列表行标题(来源 / 队列 / 回收站这类一行一条的主标题)
    static let rowTitle = TVFont(size: 26, weight: .semibold, relativeTo: .headline)
    /// 次要信息:徽标、时长、状态、路径。电视上的可读下限,不要再往下调
    static let meta = TVFont(size: 20, weight: .regular, relativeTo: .caption)
}

private struct TVFontModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight
    let design: Font.Design

    init(_ font: TVFont, weight: Font.Weight?, design: Font.Design) {
        _size = ScaledMetric(wrappedValue: font.size, relativeTo: font.relativeTo)
        self.weight = weight ?? font.weight
        self.design = design
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight, design: design))
    }
}

extension View {
    func tvFont(_ font: TVFont, weight: Font.Weight? = nil,
                design: Font.Design = .default) -> some View {
        modifier(TVFontModifier(font, weight: weight, design: design))
    }

    /// 设计稿上的一次性字号(大标题、展示数字等)也要走同一套缩放。
    /// 界面文字一律用本方法或上面的字号档,不要直接写 `.font(.system(size:))`——
    /// 那样的字号是死数值,不随系统文字尺寸变化。图标字号例外:它跟随所在容器的固定尺寸。
    func tvFont(size: CGFloat, weight: Font.Weight = .regular,
                design: Font.Design = .default,
                relativeTo textStyle: Font.TextStyle = .body) -> some View {
        modifier(TVFontModifier(TVFont(size: size, weight: weight, relativeTo: textStyle),
                                weight: weight, design: design))
    }
}

// MARK: - 轻量双语

/// tvOS 界面文案原本写死中文,这里按当前语言在中/英之间取串。
/// 语言判定:DEBUG 下可用 `SIMCTL_CHILD_TV_LANG=en` 强制(截图用);否则跟随系统首选语言。
enum TVLang {
    static let isEnglish: Bool = {
        #if DEBUG
        if let v = ProcessInfo.processInfo.environment["TV_LANG"], !v.isEmpty {
            return v.lowercased().hasPrefix("en")
        }
        #endif
        let lang = (UserDefaults.standard.array(forKey: "AppleLanguages")?.first as? String)
            ?? Locale.preferredLanguages.first
            ?? "zh"
        return lang.lowercased().hasPrefix("en")
    }()
}

/// 双语取串:`TVL("首页", "Home")` —— 英文环境返回第二个参数,否则中文。
/// Deprecated: 只支持中/英,其余语言退化成中文。界面文案改用 PrimuseKit 的
/// 7 语言 `PMString("key")`;本函数仅保留兼容,不应再新增调用点。
@available(*, deprecated, message: "Use PMString(\"key\") from PrimuseKit instead — TVL only covers zh/en.")
func TVL(_ zh: String, _ en: String) -> String { TVLang.isEnglish ? en : zh }

// MARK: - Hex 颜色

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        let r = Double((v >> 16) & 0xff) / 255
        let g = Double((v >> 8) & 0xff) / 255
        let b = Double(v & 0xff) / 255
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - 格式化

enum TVFmt {
    static func time(_ s: Double) -> String {
        guard s.isFinite else { return "–:––" }
        let m = s.finiteInt() / 60
        let r = s.finiteInt() % 60
        return "\(m):\(String(format: "%02d", r))"
    }
    static func count(_ n: Int, locale: Locale = .autoupdatingCurrent) -> String {
        n.formatted(.number.locale(locale))
    }
}

// MARK: - 焦点高亮

enum TVFocusScale {
    static let base: CGFloat = 1.04
    /// 标准控件与宽列表行聚焦时的总扩张上限（单侧约 8pt），避免宽行按固定百分比横向暴涨。
    static let maxExpansion: CGFloat = 16

    static func scale(requested: CGFloat, for size: CGSize) -> CGFloat {
        guard requested > 1.001 else { return 1 }
        let longest = max(size.width, size.height)
        guard longest.isFinite, longest > 0 else { return min(requested, base) }
        return min(requested, 1 + maxExpansion / longest)
    }
}

private struct TVFocusRingModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let focused: Bool
    let radius: CGFloat
    let capsule: Bool
    let accent: Color
    let scale: CGFloat
    let lift: CGFloat
    let prominent: Bool
    var clips = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if capsule {
            ring(content, shape: Capsule())
        } else {
            ring(content, shape: RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }

    private func ring<S: InsettableShape>(_ content: Content, shape: S) -> some View {
        let motion: Animation? = reduceMotion ? nil : .easeOut(duration: focused ? 0.13 : 0.09)
        return Group {
            if clips { content.clipShape(shape) } else { content }
        }
            .overlay {
                shape.strokeBorder(accent, lineWidth: focused ? (prominent ? 4 : 3) : 0)
            }
            .shadow(color: focused ? TVColor.focusShadow.opacity(prominent ? 0.85 : 0.55) : TVColor.cardShadow,
                    radius: focused ? (prominent ? 20 : 12) : 8, x: 0, y: focused ? (prominent ? 10 : 5) : 4)
            .visualEffect { view, proxy in
                let factor: CGFloat
                if !focused || reduceMotion {
                    factor = 1
                } else if prominent {
                    factor = min(scale, TVFocusEmphasis.cardScale)
                } else {
                    factor = TVFocusScale.scale(requested: scale, for: proxy.size)
                }
                return view.scaleEffect(factor)
            }
            .zIndex(focused && !prominent ? 1 : 0)
            .animation(motion, value: focused)
    }
}

/// 封面卡片(专辑、歌曲、电台、艺人)的焦点参数（圆形头像及回退态使用；方形/长方形封面已统一切至系统 `.card` 视差）。
enum TVFocusEmphasis {
    static let cardScale: CGFloat = 1.06
    static let cardLift: CGFloat = 0
}

extension View {
    /// 正文色粗描边 + 轻微浮起:不用彩色光晕,免得和封面氛围叠在一起。
    /// `capsule` 用于胶囊形的按钮:描边和裁切跟着胶囊走,圆角不随按钮高度对不上。
    func tvFocusRing(_ focused: Bool,
                     radius: CGFloat = TVRadius.card,
                     capsule: Bool = false,
                     accent: Color = TVColor.focusRing,
                     scale: CGFloat = 1.06,
                     lift: CGFloat = 12) -> some View {
        modifier(TVFocusRingModifier(
            focused: focused,
            radius: radius,
            capsule: capsule,
            accent: accent,
            scale: scale,
            lift: lift,
            prominent: false
        ))
    }

    /// 封面卡片的焦点,见 `TVFocusEmphasis`。
    func tvCardFocus(_ focused: Bool, radius: CGFloat, clips: Bool = true) -> some View {
        modifier(TVFocusRingModifier(
            focused: focused,
            radius: radius,
            capsule: false,
            accent: TVColor.focusRing,
            scale: TVFocusEmphasis.cardScale,
            lift: TVFocusEmphasis.cardLift,
            prominent: true, clips: clips
        ))
    }

    /// 页面级分组面板。浅色下用细描边明确边界，深色下用低对比表面保持层级。
    func tvPanel(radius: CGFloat = 22) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(TVColor.card, in: shape)
            .overlay {
                shape.strokeBorder(TVColor.cardBorder, lineWidth: 1)
            }
    }

    /// 详情页右栏这种没到屏幕底就结束的滚动列表:上下沿淡出,不在半行处硬切。
    /// 列表内容的上下留白不要少于淡出高度,滚到两头时首末行才完整。
    func tvScrollEdgeFade(top: CGFloat = 20, bottom: CGFloat = TVScrollEdgeFade.bottom) -> some View {
        mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: top)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: bottom)
            }
        }
    }

    /// 圆形艺术家头像专用焦点：不套系统 `.card` 方形框，按纯圆无上跳阻尼放大并亮出光环。
    func tvCircularCardFocus(_ focused: Bool, size: CGFloat) -> some View {
        modifier(TVFocusRingModifier(
            focused: focused,
            radius: size / 2,
            capsule: false,
            accent: TVColor.focusRing,
            scale: TVFocusEmphasis.cardScale,
            lift: 0,
            prominent: true,
            clips: true
        ))
    }

    /// 纯色背景上的滚动上下沿淡出：用同底色渐变盖住边缘，避免 `.mask` 在 4K 焦点动画期间每帧触发离屏合成。
    func tvSolidScrollEdgeFade(
        color: Color = TVColor.bg,
        top: CGFloat = 20,
        bottom: CGFloat = TVScrollEdgeFade.bottom
    ) -> some View {
        overlay(alignment: .top) {
            LinearGradient(colors: [color, color.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: top)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [color.opacity(0), color], startPoint: .top, endPoint: .bottom)
                .frame(height: bottom)
                .allowsHitTesting(false)
        }
    }
}

enum TVScrollEdgeFade {
    static let bottom: CGFloat = 48
}

/// 纯渲染 label 的 ButtonStyle — 不加 tvOS 默认的聚焦平台层(大白卡)/缩放,
/// 焦点视觉完全由各 label 根据 @FocusState 自定义。tvOS 的 `.plain` 仍会画系统
/// 平台层,所以这里用空实现彻底去掉。
struct TVBareButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 可聚焦按钮 — 选中触发 action，label 闭包拿到当前焦点态自行换样式。
struct TVFocusButton<Label: View>: View {
    var radius: CGFloat
    /// 按钮本身画成胶囊时打开,焦点描边才和按钮外形重合(`radius` 此时不用)。
    var capsule: Bool
    var accent: Color
    var scale: CGFloat
    var lift: CGFloat
    var ring: Bool
    var action: () -> Void
    var onFocusChanged: (Bool) -> Void
    /// 可选的外部焦点绑定:持有列表的父视图按 `focusID` 把焦点放到这颗按钮上
    /// (比如删掉一张卡片后交给它的邻居)。按钮自己的 `@FocusState` 照旧管焦点外观。
    var focusBinding: FocusState<String?>.Binding?
    var focusID: String?
    @ViewBuilder var label: (Bool) -> Label

    @FocusState private var focused: Bool

    init(radius: CGFloat = TVRadius.card,
         capsule: Bool = false,
         accent: Color = TVColor.focusRing,
         scale: CGFloat = 1.06,
         lift: CGFloat = 12,
         ring: Bool = true,
         action: @escaping () -> Void = {},
         onFocusChanged: @escaping (Bool) -> Void = { _ in },
         focusBinding: FocusState<String?>.Binding? = nil,
         focusID: String? = nil,
         @ViewBuilder label: @escaping (Bool) -> Label) {
        self.radius = radius
        self.capsule = capsule
        self.accent = accent
        self.scale = scale
        self.lift = lift
        self.ring = ring
        self.action = action
        self.onFocusChanged = onFocusChanged
        self.focusBinding = focusBinding
        self.focusID = focusID
        self.label = label
    }

    var body: some View {
        Button(action: action) {
            Group {
                if ring {
                    label(focused).tvFocusRing(
                        focused, radius: radius, capsule: capsule, accent: accent, scale: scale, lift: lift
                    )
                } else {
                    label(focused)
                }
            }
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focused)
        .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))
        .focusEffectDisabled()   // 关掉 tvOS 默认白卡焦点效果,只保留自定义高亮
        .onChange(of: focused) { _, value in
            onFocusChanged(value)
        }
    }
}

/// `TVFocusButton` 与系统 `.card` 卡片共用的外部焦点绑定。两份绑定跟随同一个焦点:没给绑定时什么也不挂。
struct TVExternalFocusModifier: ViewModifier {
    let binding: FocusState<String?>.Binding?
    let id: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let binding, let id {
            content.focused(binding, equals: id)
        } else {
            content
        }
    }
}

/// 只读的可滚动说明:要能停焦点遥控器才滚得动,停在上面时描一圈边。
/// 不描边的话看不出焦点在这里,按确认键没有动作,会被当成旁边的按钮点了没反应。
private struct TVReadOnlyScrollFocus: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .padding(12)
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(TVColor.focusRing.opacity(focused ? 0.9 : 0), lineWidth: 3)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
            }
            .padding(-12)
    }
}

/// 盖在播放页上的弹窗背景：单层静态深色渐变调暗遮罩，避免再叠第二套 4K 动态 `TVAmbientBackdrop`。
struct TVModalDimScrim: View {
    var tint: Color = TVColor.brand
    var tint2: Color = TVColor.brandSecondary

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        let baseAlpha = colorScheme == .dark ? 0.78 : 0.84
        let tintAlpha = colorScheme == .dark ? 0.14 : 0.08
        ZStack {
            TVColor.bg.opacity(baseAlpha)
            LinearGradient(
                colors: [tint.opacity(tintAlpha), .clear, tint2.opacity(tintAlpha * 0.6)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        .ignoresSafeArea()
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.20)) {
                shown = true
            }
        }
    }
}

/// 前景浮层卡片的轻量景深组合入场；开启减弱动态效果时退化为纯透明度渐现。
struct TVModalCardEntrance: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(reduceMotion ? 1.0 : (shown ? 1.0 : 0.96))
            .opacity(shown ? 1.0 : 0.0)
            .onAppear {
                let animation: Animation = reduceMotion
                    ? .easeOut(duration: 0.18)
                    : .spring(response: 0.28, dampingFraction: 0.9)
                withAnimation(animation) {
                    shown = true
                }
            }
    }
}

extension View {
    func tvModalCardEntrance() -> some View {
        modifier(TVModalCardEntrance())
    }
}

extension View {
    func tvReadOnlyScrollFocus() -> some View {
        modifier(TVReadOnlyScrollFocus())
    }
}

// MARK: - Ambient 背景

/// 封面双色氛围背景。浅色外观使用柔和色场，深色外观保留沉浸式明暗层次。
/// 给了 `image`（播放页背景选了模糊封面 / 专辑封底 / 我的图片）时，图铺满在色场上面，
/// 再盖一层保护文字的渐变；换图时淡入淡出。
struct TVAmbientBackdrop: View {
    var tint: Color = TVColor.brand
    var tint2: Color = TVColor.brandSecondary
    var strength: Double = 0.7
    var image: CGImage? = nil
    /// 图的身份，变了才算换图（同一张图重新解码不重播淡入）。
    var imageID: String? = nil
    /// 后台估出的图的亮度（0…1）：保护渐变按它加厚或减薄，深色外观下亮图再压一层黑。
    var imageLuminance: Double? = nil
    var softenedImage: CGImage?
    var lyricsOpacity: Double = 0
    var meshPalette: [LiquidBackdropColor]? = nil
    var liquidPalette: [LiquidBackdropColor]? = nil
    var isPlaying = false
    var isCovered = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.coverDrivenAmbientKey)
    private var coverDrivenAmbient = AppThemePreferences.defaultCoverDrivenAmbient
    @AppStorage(AppThemePreferences.ambientStrengthKey)
    private var ambientStrength = AppThemePreferences.defaultAmbientStrength

    var body: some View {
        let primary = coverDrivenAmbient ? tint : TVColor.brand(hex: accentHex)
        let secondary = coverDrivenAmbient ? tint2 : TVColor.brandSecondary(hex: accentHex)
        let s = AppThemePreferences.normalizedAmbientStrength(strength * ambientStrength)
        ZStack {
            TVColor.bgDeep
            if let liquidPalette {
                LiquidArtworkBackdrop(
                    palette: resolvedLiquidPalette(liquidPalette, primary: primary, secondary: secondary),
                    isLight: colorScheme == .light,
                    strength: s,
                    isVisible: isVisible && !isCovered,
                    isSceneActive: scenePhase == .active,
                    isPlaying: isPlaying
                )
            } else if #available(tvOS 18.0, *), let meshPalette {
                MeshGradient(
                    width: 3, height: 3,
                    points: MeshBackdropPalettePolicy.points(phase: 0, amplitude: 0),
                    colors: meshColors(meshPalette, primary: primary, secondary: secondary),
                    smoothsColors: false
                )
                .opacity((colorScheme == .dark ? 0.82 : 0.42) * s)
                .animation(.easeInOut(duration: 1.8), value: meshPalette)
            } else {
                GeometryReader { geo in
                    let w = geo.size.width
                    let h = geo.size.height
                    ZStack {
                        TVAmbientGlow(color: primary, diameter: w * 1.1, softness: 220)
                            .opacity((colorScheme == .dark ? 0.82 : 0.42) * s)
                            .offset(x: -w * 0.18, y: -h * 0.28)
                        TVAmbientGlow(color: secondary, diameter: w * 0.95, softness: 240)
                            .opacity((colorScheme == .dark ? 0.72 : 0.34) * s)
                            .offset(x: w * 0.28, y: h * 0.30)
                    }
                }
            }
            if colorScheme == .dark {
                LinearGradient(colors: [.black.opacity(0.20), .black.opacity(0.50)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                LinearGradient(colors: [.white.opacity(0.08), TVColor.bg.opacity(0.62)],
                               startPoint: .top, endPoint: .bottom)
            }
            TVBackdropImageStack(
                image: image, imageID: imageID, luminance: imageLuminance,
                softenedImage: softenedImage, lyricsOpacity: lyricsOpacity,
                isLight: colorScheme == .light, strength: ambientStrength
            )
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func resolvedLiquidPalette(
        _ palette: [LiquidBackdropColor], primary: Color, secondary: Color
    ) -> [LiquidBackdropColor] {
        if coverDrivenAmbient, !palette.isEmpty { return palette }
        let traits = UITraitCollection(userInterfaceStyle: colorScheme == .light ? .light : .dark)
        return [primary, secondary].compactMap { color in
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            guard TVColor.uiColor(color).resolvedColor(with: traits).getRed(
                &red, green: &green, blue: &blue, alpha: &alpha
            ) else { return nil }
            return LiquidBackdropColor(red: Double(red), green: Double(green), blue: Double(blue))
        }
    }

    private func meshColors(_ palette: [LiquidBackdropColor], primary: Color, secondary: Color) -> [Color] {
        if coverDrivenAmbient, !palette.isEmpty {
            return MeshBackdropPalettePolicy.colors(for: palette).map {
                Color(red: $0.red, green: $0.green, blue: $0.blue)
            }
        }
        return [primary, secondary, primary, secondary, primary, secondary, primary, secondary, primary]
    }
}

/// 一团柔和的色光:样子同「实心圆再加半径 `softness` 的高斯模糊」,用径向渐变画——中心实色,圆的边缘
/// 按高斯模糊的形状淡出。以前是真模糊(半径 220、240,比屏幕还大的两层),平时不动不费事,可系统侧栏的玻璃
/// 一展开、收起就要逐帧把后面的内容重画再模糊,4K 下首页每次连掉十几帧;渐变不用离屏模糊,也不多占显存。
struct TVAmbientGlow: View {
    let color: Color
    let diameter: CGFloat
    let softness: CGFloat

    private var radius: CGFloat { diameter / 2 }
    private var outer: CGFloat { radius + softness }

    var stops: [Gradient.Stop] {
        // 播放页刚呈现时可能先按零宽排版，圆心以内的负半径不能作为渐变位置。
        let inner = min(radius, softness)
        return [
            .init(color: color, location: 0),
            .init(color: color.opacity(0.98), location: (radius - inner) / outer),
            .init(color: color.opacity(0.84), location: (radius - inner / 2) / outer),
            .init(color: color.opacity(0.5), location: radius / outer),
            .init(color: color.opacity(0.16), location: (radius + softness / 2) / outer),
            .init(color: color.opacity(0), location: 1),
        ]
    }

    var body: some View {
        RadialGradient(stops: stops, center: .center, startRadius: 0, endRadius: outer)
            .frame(width: outer * 2, height: outer * 2)
            .allowsHitTesting(false)
    }
}

// MARK: - 无封面占位

enum TVArtworkPlaceholderKind: Equatable {
    case music
    case playlist
    case book
    case podcast
}

struct TVMusicPlaceholder: View {
    @AppStorage(MissingArtworkStyle.storageKey) private var missingArtworkStyle = MissingArtworkStyle.standard.rawValue
    @AppStorage(AppIconService.storageKey) private var iconID = ""
    private let width: CGFloat
    private let height: CGFloat
    private let radius: CGFloat
    private let kind: TVArtworkPlaceholderKind

    init(tint _: Color, tint2 _: Color, kind: TVArtworkPlaceholderKind = .music,
         size: CGFloat, height: CGFloat? = nil, radius: CGFloat = 0) {
        self.width = size
        self.height = height ?? size
        self.radius = radius
        self.kind = kind
    }

    var body: some View {
        Group {
            if (kind == .music || kind == .playlist) && MissingArtworkStyle(storedValue: missingArtworkStyle) == .appIcon {
                Image(AppIconService.shared.availableOptions.first { $0.id == iconID }?.previewAsset ?? "AppIconPreview")
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(TVColor.surfaceSubtle)
                    .overlay {
                        Image(systemName: kind == .book ? "book.closed" : kind == .playlist ? "music.note.list" : "music.note")
                            .font(.system(size: min(width, height) * 0.32, weight: .regular))
                            .foregroundStyle(TVColor.textMuted)
                    }
                    .frame(width: width, height: height)
                    .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - 艺术家字母头像

/// 仅用于艺术家等人物身份的 monogram；歌曲和专辑缺图使用 `TVMusicPlaceholder`。
struct TVCoverArt: View {
    var tint: Color
    var tint2: Color
    var glyph: String
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat = 0

    init(tint: Color, tint2: Color, glyph: String, size: CGFloat, height: CGFloat? = nil, radius: CGFloat = 0) {
        self.tint = tint; self.tint2 = tint2; self.glyph = glyph
        self.width = size; self.height = height ?? size; self.radius = radius
    }
    init(album: TVAlbum, size: CGFloat, height: CGFloat? = nil, radius: CGFloat = 0) {
        self.init(tint: album.tint, tint2: album.tint2, glyph: album.glyph, size: size, height: height, radius: radius)
    }

    var body: some View {
        let m = min(width, height)
        ZStack {
            LinearGradient(colors: [tint, tint2], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [.white.opacity(0.35), .clear],
                           center: UnitPoint(x: 0.3, y: 0.25),
                           startRadius: 0, endRadius: m * 0.6)
            ForEach([0.42, 0.34, 0.26], id: \.self) { r in
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: 0.6)
                    .frame(width: m * r * 2, height: m * r * 2)
            }
            Text(glyph)
                .font(.system(size: glyph.count > 1 ? m * 0.26 : m * 0.38, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
#endif
