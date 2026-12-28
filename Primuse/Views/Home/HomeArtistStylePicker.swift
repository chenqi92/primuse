import PrimuseKit
import SwiftUI

/// 「艺术家样式」：圆形头像、折影卡片、品牌顶栏与 THIS IS 撞色四种样式直选。
/// 首页编辑（iPhone、iPad）、自由排版方案设置和 Mac 的设置里共用同一组。
struct HomeArtistStylePicker: View {
    /// 自由排版区块已明确选了「人像卡片」时只列三种卡片样式；其余入口列完整四种。
    var cardsOnly: Bool = false

    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var layoutRawValue = ""

    var body: some View {
        let current = HomeConfigurationDecodeCache.sectionLayout(layoutRawValue).artistStyle
        let selected = cardsOnly ? current.resolvedCardStyle : current
        Group {
            if cardsOnly {
                HStack(spacing: 8) {
                    ForEach([HomeArtistStyle.portraitCard, .brandBand, .thisIs]) { style in
                        option(style, isSelected: style == selected, compact: true)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        option(.round, isSelected: selected == .round, compact: false)
                        option(.portraitCard, isSelected: selected == .portraitCard, compact: false)
                    }
                    HStack(spacing: 10) {
                        option(.brandBand, isSelected: selected == .brandBand, compact: false)
                        option(.thisIs, isSelected: selected == .thisIs, compact: false)
                    }
                }
            }
        }
        // iPad 和 Mac 上地方宽，格子不无限拉长。
        .frame(maxWidth: 440, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("home_artist_style_title"))
    }

    private func option(_ style: HomeArtistStyle, isSelected: Bool, compact: Bool) -> some View {
        Button {
            choose(style)
        } label: {
            VStack(spacing: 8) {
                HomeArtistStylePreview(style: style, compact: compact)
                Text(LocalizedStringKey(style.titleKey))
                    .font(.caption2.weight(isSelected ? .bold : .medium))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, compact ? 8 : 10)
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

/// 一种样式画出来什么样：三位（紧凑排时两位）假想的艺术家。
struct HomeArtistStylePreview: View {
    let style: HomeArtistStyle
    var compact: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    private var circleSide: CGFloat { compact ? 24 : 28 }
    private var cardSide: CGFloat { compact ? 31 : 36 }

    /// 三张照片的主色。
    private static let photos = [
        LiquidBackdropColor(red: 0.72, green: 0.42, blue: 0.24),
        LiquidBackdropColor(red: 0.30, green: 0.44, blue: 0.80),
        LiquidBackdropColor(red: 0.20, green: 0.56, blue: 0.42),
    ]

    var body: some View {
        let shown = compact ? Array(Self.photos.prefix(2)) : Self.photos
        HStack(spacing: compact ? 6 : 7) {
            ForEach(shown, id: \.self) { photo in
                sample(HomeArtistCardTone.tone(for: .picture(photo), isDark: colorScheme == .dark))
            }
        }
        .frame(height: cardSide + 8)
        .accessibilityHidden(true)
    }

    private func sample(_ tone: HomeArtistCardTone) -> some View {
        VStack(alignment: style == .round ? .center : .leading, spacing: 5) {
            switch style {
            case .round:
                HomeArtistFigure(ground: tone.ground.swiftUIColor, figure: tone.letter.swiftUIColor)
                    .frame(width: circleSide, height: circleSide)
                    .clipShape(Circle())
            case .portraitCard:
                HomeArtistCardDrawing(
                    side: cardSide, cornerRadius: 5,
                    band: tone.band.swiftUIColor,
                    ink: tone.ink.swiftUIColor,
                    secondaryInk: tone.secondaryInk.swiftUIColor,
                    ground: tone.ground.swiftUIColor,
                    figure: tone.letter.swiftUIColor
                )
            case .brandBand:
                HomeArtistBrandBandDrawing(
                    side: cardSide, cornerRadius: 5,
                    band: tone.band.swiftUIColor,
                    ink: tone.ink.swiftUIColor,
                    ground: tone.ground.swiftUIColor,
                    figure: tone.letter.swiftUIColor
                )
            case .thisIs:
                HomeArtistThisIsDrawing(
                    side: cardSide, cornerRadius: 5,
                    paper: Color(white: colorScheme == .dark ? 0.96 : 0.99),
                    posterBlock: tone.posterBlock.swiftUIColor,
                    ink: tone.posterInk.swiftUIColor,
                    ground: tone.ground.swiftUIColor,
                    figure: tone.letter.swiftUIColor
                )
            }
            Capsule()
                .fill(Color.primary.opacity(style.isCard ? 0.16 : 0.24))
                .frame(width: style.isCard ? 16 : 20, height: 3)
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
                    HomeArtistCardDrawing(
                        side: 15, cornerRadius: 3.5,
                        band: strong, ink: soft, secondaryInk: soft.opacity(0.8),
                        ground: soft, figure: strong
                    )
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(soft)
                        .frame(width: 11, height: 2.5)
                }
            }
        }
    }
}

/// 画出来的一张「折影破界」人像卡片：按 `HomeArtistCardLayout` 画斜切顶栏、左上报头线，人影头顶微微越过斜切线。
private struct HomeArtistCardDrawing: View {
    let side: CGFloat
    let cornerRadius: CGFloat
    let band: Color
    let ink: Color
    let secondaryInk: Color
    let ground: Color
    let figure: Color

    var body: some View {
        let layout = HomeArtistCardLayout(side: Double(side))
        let bandShape = HomeArtistDiagonalBandShape(
            leadingHeight: CGFloat(layout.bandLeadingHeight),
            trailingHeight: CGFloat(layout.bandTrailingHeight)
        )
        ZStack(alignment: .topLeading) {
            ground
            bandShape.fill(band)
            if side >= 28 {
                mastheadLines
            }
            HomeArtistSilhouette()
                .fill(figure.opacity(0.82))
                .frame(width: side, height: side - CGFloat(layout.photoTopY))
                .frame(width: side, height: side, alignment: .bottom)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private var mastheadLines: some View {
        VStack(alignment: .leading, spacing: 2) {
            Capsule().fill(ink.opacity(0.88)).frame(width: side * 0.44, height: 2.4)
            Capsule().fill(secondaryInk.opacity(0.70)).frame(width: side * 0.26, height: 1.7)
        }
        .padding(.leading, 3.5)
        .padding(.top, 3)
    }
}

/// 画出来的一张「品牌顶栏」人像卡片：平切顶栏，左下名字条、右上品牌点标，下方人影。
private struct HomeArtistBrandBandDrawing: View {
    let side: CGFloat
    let cornerRadius: CGFloat
    let band: Color
    let ink: Color
    let ground: Color
    let figure: Color

    var body: some View {
        let bandH = (side / 3).rounded()
        VStack(spacing: 0) {
            ZStack {
                band
                Capsule()
                    .fill(ink.opacity(0.75))
                    .frame(width: side * 0.24, height: 1.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 2.5)
                    .padding(.trailing, 3)
                Capsule()
                    .fill(ink.opacity(0.90))
                    .frame(width: side * 0.48, height: 2.4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 3)
                    .padding(.bottom, 2.5)
            }
            .frame(width: side, height: bandH)

            HomeArtistFigure(ground: ground, figure: figure)
                .frame(width: side, height: side - bandH)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// 画出来的一张「THIS IS 撞色」人像卡片：上白下彩分割，顶部标题条、居中内嵌方图、底部居中艺人条。
private struct HomeArtistThisIsDrawing: View {
    let side: CGFloat
    let cornerRadius: CGFloat
    let paper: Color
    let posterBlock: Color
    let ink: Color
    let ground: Color
    let figure: Color

    var body: some View {
        let splitY = (side * 0.52).rounded()
        let inset = (side * 0.54).rounded()
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                paper.frame(width: side, height: splitY)
                posterBlock.frame(width: side, height: side - splitY)
            }
            Capsule()
                .fill(Color.black.opacity(0.82))
                .frame(width: side * 0.50, height: 2.2)
                .padding(.top, 3)
            HomeArtistFigure(ground: ground, figure: figure)
                .frame(width: inset, height: inset)
                .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))
                .padding(.top, (side * 0.22).rounded())
            Capsule()
                .fill(ink.opacity(0.88))
                .frame(width: side * 0.46, height: 2.3)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, 2.5)
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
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
        let head = rect.height * 0.42
        let shoulders = rect.height * 0.96
        var path = Path()
        path.addEllipse(in: CGRect(
            x: rect.midX - head * 0.40 + rect.width * 0.06,
            y: rect.minY + rect.height * 0.14,
            width: head * 0.84,
            height: head
        ))
        path.addEllipse(in: CGRect(
            x: rect.midX - shoulders / 2 + rect.width * 0.05,
            y: rect.minY + rect.height * 0.64,
            width: shoulders,
            height: rect.height * 0.68
        ))
        return path
    }
}
