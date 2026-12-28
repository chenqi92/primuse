#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

extension HomeFreeformArtworkThumb {
    @ViewBuilder
    func artistArtwork(_ artist: Artist) -> some View {
        if fillsProposedSize {
            GeometryReader { proxy in
                let side = max(1, min(proxy.size.width, proxy.size.height))
                ArtistArtworkView(artist: artist, size: side, cornerRadius: 0)
            }
        } else {
            ArtistArtworkView(artist: artist, size: size, cornerRadius: 0)
        }
    }
}

extension HomeFreeformSectionStyleRenderer {
    /// 横着排的方形卡片多宽。横向封面和人像卡片同一套。
    var carouselCardWidth: CGFloat {
        switch (block.coverSize, usesWideMetrics) {
        case (.large, true): 172
        case (.large, false): 148
        case (.small, true): 132
        case (.small, false): 114
        }
    }

    /// 横着排的方形卡片分几行。艺人名已收进顶栏报头，卡片下面只留一行副标题；手机横屏只排一行，卡片比行数少时不留空行。
    var artistCardCarouselRows: [GridItem] {
        let configured = isCompactHeight ? 1 : block.rowCount
        return Array(
            repeating: GridItem(.fixed(HomeArtistPortraitCard.carouselRowHeight(width: carouselCardWidth)), spacing: 14, alignment: .top),
            count: max(1, min(configured, max(1, resolved.items.count)))
        )
    }

    /// 横着排的方形卡片分几行。卡片下面有两行字;手机横屏只排一行,卡片比行数少时不留空行。
    var carouselRows: [GridItem] {
        let configured = isCompactHeight ? 1 : block.rowCount
        return Array(
            repeating: GridItem(.fixed(carouselCardWidth + 42), spacing: 14, alignment: .top),
            count: max(1, min(configured, max(1, resolved.items.count)))
        )
    }

    // MARK: - 9. 人像卡片 (Artist Cards)

    /// 「常听艺术家」的人像卡片,和默认首页是同一张。点按、长按菜单和旁边几种样式一样。
    var artistCardsView: some View {
        let side = carouselCardWidth
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(rows: artistCardCarouselRows, spacing: 14) {
                ForEach(Array(resolved.items.enumerated()), id: \.element.id) { index, item in LazyItemCell {
                    PMScrollingButton {
                        onActivateItem(item)
                    } label: {
                        artistCard(item, side: side, rank: index + 1)
                    }
                    .contextMenu { itemContextMenu(item) }
                    .accessibilityIdentifier("home.freeform.item.\(item.id)")
                } }
            }
            .padding(.horizontal, horizontalInset)
        }
    }

    @ViewBuilder
    private func artistCard(_ item: HomeFreeformCardItem, side: CGFloat, rank: Int) -> some View {
        if case .artist(let artist) = item.payload {
            FreeformConfiguredArtistCard(artist: artist, side: side, detail: item.subtitle, rank: rank)
        } else {
            squareCoverCard(item, width: side)
        }
    }
}

private struct FreeformConfiguredArtistCard: View {
    let artist: Artist
    let side: CGFloat
    let detail: String
    let rank: Int
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var layoutRawValue = ""

    var body: some View {
        let cardStyle = HomeConfigurationDecodeCache.sectionLayout(layoutRawValue).artistStyle.resolvedCardStyle
        HomeArtistPortraitCard(artist: artist, side: side, detail: detail, rank: rank, cardStyle: cardStyle, cornerRadius: 12)
    }
}
#endif
