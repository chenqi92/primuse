import PrimuseKit
import SwiftUI

/// 「艺术家样式」：圆形头像和人像卡片各一格，点哪格就用哪格。首页编辑（iPhone、iPad）和 Mac 的设置里是同一排。
///
/// 示意图按真卡片的比例和颜色画，人影是画的；首页编辑里下面就是真的那一块，选了当场换。
struct HomeArtistStylePicker: View {
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var layoutRawValue = ""

    var body: some View {
        let selected = HomeConfigurationDecodeCache.sectionLayout(layoutRawValue).artistStyle
        HStack(spacing: 10) {
            ForEach(HomeArtistStyle.allCases) { style in
                option(style, isSelected: style == selected)
            }
        }
        // iPad 和 Mac 上地方宽，两格不跟着拉长。
        .frame(maxWidth: 420, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("home_artist_style_title"))
    }

    private func option(_ style: HomeArtistStyle, isSelected: Bool) -> some View {
        Button {
            choose(style)
        } label: {
            VStack(spacing: 8) {
                HomeArtistStylePreview(style: style)
                Text(LocalizedStringKey(style.titleKey))
                    .font(.caption2.weight(isSelected ? .bold : .medium))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 6)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(Color.primary.opacity(0.04)))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.08)),
                        lineWidth: isSelected ? 1.5 : 0.5
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("home.edit.artistStyle." + style.rawValue)
    }

    private func choose(_ style: HomeArtistStyle) {
        var configuration = HomeSectionLayoutConfiguration.decode(layoutRawValue)
        guard configuration.artistStyle != style else { return }
        configuration.artistStyle = style
        pmWithAnimation(.list) { layoutRawValue = configuration.encoded() }
    }
}

/// 一种样式画出来什么样：三位假想的艺术家。
struct HomeArtistStylePreview: View {
    let style: HomeArtistStyle
    @Environment(\.colorScheme) private var colorScheme

    /// 真首页上圆形头像比人像卡片小一截，示意图里也是。
    private static let circleSide: CGFloat = 28
    private static let cardSide: CGFloat = 38

    /// 三张照片的主色。
    private static let photos = [
        LiquidBackdropColor(red: 0.72, green: 0.42, blue: 0.24),
        LiquidBackdropColor(red: 0.30, green: 0.44, blue: 0.80),
        LiquidBackdropColor(red: 0.20, green: 0.56, blue: 0.42),
    ]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Self.photos, id: \.self) { photo in
                sample(HomeArtistCardTone.tone(for: .picture(photo), isDark: colorScheme == .dark))
            }
        }
        .frame(height: Self.cardSide + 8)
        .accessibilityHidden(true)
    }

    private func sample(_ tone: HomeArtistCardTone) -> some View {
        VStack(alignment: style == .round ? .center : .leading, spacing: 5) {
            switch style {
            case .round:
                HomeArtistFigure(ground: tone.ground.swiftUIColor, figure: tone.letter.swiftUIColor)
                    .frame(width: Self.circleSide, height: Self.circleSide)
                    .clipShape(Circle())
            case .portraitCard:
                HomeArtistCardDrawing(
                    side: Self.cardSide, cornerRadius: 5,
                    band: tone.band.swiftUIColor, ground: tone.ground.swiftUIColor, figure: tone.letter.swiftUIColor
                )
            }
            Capsule()
                .fill(Color.primary.opacity(0.24))
                .frame(width: 22, height: 3)
        }
    }
}

/// 自由排版选样式的那排小示意图里的一格，和旁边几种一样只用一深一浅两档，比例照真卡片。
struct HomeArtistCardsSchematic: View {
    let strong: Color
    let soft: Color

    var body: some View {
        HStack(spacing: 3.5) {
            ForEach(0..<3, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 2) {
                    HomeArtistCardDrawing(side: 15, cornerRadius: 3.5, band: strong, ground: soft, figure: strong)
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(soft)
                        .frame(width: 15, height: 2.5)
                }
            }
        }
    }
}

/// 画出来的一张人像卡片，按 `HomeArtistCardLayout` 分上下两块。
private struct HomeArtistCardDrawing: View {
    let side: CGFloat
    let cornerRadius: CGFloat
    let band: Color
    let ground: Color
    let figure: Color

    var body: some View {
        let layout = HomeArtistCardLayout(side: Double(side))
        let stack = layout.discographyStack
        VStack(spacing: 0) {
            band.frame(height: CGFloat(layout.bandHeight))
                .overlay(alignment: .trailing) {
                    if stack.coverSide > 0 {
                        miniDiscography(stack)
                            .padding(.trailing, CGFloat(stack.trailingInset))
                    }
                }
            HomeArtistFigure(ground: ground, figure: figure)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func miniDiscography(_ stack: HomeArtistCardLayout.DiscographyStack) -> some View {
        let tileSide = CGFloat(stack.coverSide)
        let radius = CGFloat(stack.cornerRadius)
        let rim = CGFloat(stack.rimWidth)
        let fills = [figure.opacity(0.68), ground]
        return ZStack(alignment: .leading) {
            ForEach(0..<fills.count, id: \.self) { index in
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(fills[index])
                    .frame(width: tileSide, height: tileSide)
                    .background {
                        RoundedRectangle(cornerRadius: radius + rim, style: .continuous)
                            .fill(band)
                            .padding(-rim)
                    }
                    .offset(x: CGFloat(Double(index) * stack.step))
                    .zIndex(Double(fills.count - index))
            }
        }
        .frame(width: CGFloat(stack.totalWidth(count: fills.count)), height: tileSide, alignment: .leading)
    }
}

/// 照片的替身：一块底色，前面一个人影，肩膀被下边裁掉。
private struct HomeArtistFigure: View {
    let ground: Color
    let figure: Color

    var body: some View {
        ground
            .overlay { HomeArtistSilhouette().fill(figure.opacity(0.78)) }
            .clipped()
    }
}

/// 头和肩膀的剪影。
private struct HomeArtistSilhouette: Shape {
    func path(in rect: CGRect) -> Path {
        let head = rect.height * 0.46
        let shoulders = rect.height * 1.02
        var path = Path()
        path.addEllipse(in: CGRect(
            x: rect.midX - head * 0.42, y: rect.minY + rect.height * 0.14, width: head * 0.84, height: head
        ))
        path.addEllipse(in: CGRect(
            x: rect.midX - shoulders / 2, y: rect.minY + rect.height * 0.68, width: shoulders, height: rect.height * 0.7
        ))
        return path
    }
}
