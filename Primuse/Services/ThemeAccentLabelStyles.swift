import SwiftUI

// MARK: - 主题色实底上的字

/// 压在实底上的字与图标:平时是白色;底色浅到压不住白字时(「白色」主题在深色外观下的主题色)换成黑色。
struct TextOnFillShapeStyle: ShapeStyle {
    var fill: Color = .accentColor

    func resolve(in environment: EnvironmentValues) -> Color {
        ThemeService.isTooLightForWhiteText(fill, in: environment) ? .black : .white
    }
}

extension ShapeStyle where Self == TextOnFillShapeStyle {
    /// 压在主题色实底上的字。
    static var textOnAccent: TextOnFillShapeStyle { TextOnFillShapeStyle() }
    /// 压在 `fill` 实底上的字。
    static func text(on fill: Color) -> TextOnFillShapeStyle { TextOnFillShapeStyle(fill: fill) }
}

/// `.borderedProminent` 按钮系统固定画白字,主题色太浅时换黑字。只在需要时才设前景色,
/// 平时整个交给系统(停用时变灰也照旧)。
///
/// 底色跟随封面的详情页(专辑、艺人、歌单)把 tint 换成了白色,按钮成了白底:字改用这一页的底色,
/// 和那几页自绘的主按钮(`LibraryDetailActionButton`)一个样子,不再白底白字。
///
/// 按钮实底是根上 `.tint(theme.uiAccentColor)` 给的主题色,判断深浅也看它。Mac 上 `Color.accentColor`
/// 是系统强调色(多半是蓝色),拿它判断会在「白色」主题的深色外观、很浅的封面取色下照旧画白字,
/// 白底白字看不见(智能提示条的按钮就是这样)。
private struct ProminentLabelOnAccent: ViewModifier {
    @Environment(\.self) private var environment
    @Environment(ThemeService.self) private var theme: ThemeService?
    #if os(iOS)
    @Environment(\.libraryDetailTint) private var detailTint
    #endif

    private var pageColor: Color? {
        #if os(iOS)
        detailTint?.bottom
        #else
        nil
        #endif
    }

    func body(content: Content) -> some View {
        if let pageColor {
            content.foregroundStyle(pageColor)
        } else if ThemeService.isTooLightForWhiteText(theme?.uiAccentColor ?? .accentColor, in: environment) {
            content.foregroundStyle(.black)
        } else {
            content
        }
    }
}

extension View {
    /// 跟在 `.buttonStyle(.borderedProminent)` 后面,主题色太浅时把按钮字换成黑色。
    func prominentLabelOnAccent() -> some View {
        modifier(ProminentLabelOnAccent())
    }
}
