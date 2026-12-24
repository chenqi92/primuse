import PrimuseKit
import SwiftUI

extension EnvironmentValues {
    /// 首页各区块铺成网格时按哪种画布分列（`HomeGridPolicy`），由 `HomeView` 下发给各区块。
    @Entry var homeGridCanvas: HomeGridCanvas = .narrow
    /// 首页编辑页：这一块在编辑框里左右各让多少，让它和首页上一样宽（`HomeEditorBlockMetrics.previewMargin`）。
    /// 真首页上是 0。
    @Entry var homeEditorPreviewMargin: CGFloat = 0
}

/// 首页各区块共有的、跟着画布走的环境。合成一个修饰符，首页那串修饰不再加长。
struct HomeSectionsEnvironment: ViewModifier {
    let traits: HomeCanvasTraits
    let sizeClass: UserInterfaceSizeClass?

    func body(content: Content) -> some View {
        content
            .environment(\.homeGridCanvas, traits.grid)
            .environment(\.horizontalSizeClass, traits.isUnfoldedPhone ? .compact : sizeClass)
            // 两栏时左栏的网格不贴着竖栏,铺过去会压到右栏上:两栏都不铺,封面网格停在竖栏左侧。
            .transformEnvironment(\.pmVerticalBarOverlap) { overlap in
                if traits.isUnfoldedPhone { overlap = 0 }
            }
    }
}

/// 首页每一块自己的环境：封面卡的边长（接着听、书、播客、电台、文件夹几块从环境里读，各调各的）、
/// 编辑框里画多宽；再把这一块的位置记下来，折叠屏开合后好停在原来那一块。
struct HomeSectionRowContext: ViewModifier {
    let section: HomeSectionKind
    let coverCardWidth: CGFloat
    let previewMargin: CGFloat

    func body(content: Content) -> some View {
        content
            .environment(\.homeCoverCardWidth, coverCardWidth)
            .environment(\.homeEditorPreviewMargin, previewMargin)
            .homeFoldSlot(section.rawValue)
    }
}

extension HomeGridTracks {
    /// 换成 `LazyVGrid` 的列。按宽度分列的交给 `.adaptive`：排布时直接按网格拿到的宽度算，不用先量一遍再改，
    /// 开合、转屏的第一帧就是对的。只有 `.adaptive` 排不够 `leastColumns` 列时才按量到的 `width` 固定列数。
    func gridItems(width: CGFloat = 0, alignment: Alignment? = .top) -> [GridItem] {
        switch rule {
        case .fixed(let count):
            return equalColumns(max(1, count), alignment: alignment)
        case .fitting(let minimum):
            if leastColumns > 1, width > 0, columnCount(width: Double(width)) == leastColumns {
                return equalColumns(leastColumns, alignment: alignment)
            }
            return [GridItem(.adaptive(minimum: CGFloat(minimum)), spacing: CGFloat(spacing), alignment: alignment)]
        }
    }

    private func equalColumns(_ count: Int, alignment: Alignment?) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: CGFloat(spacing), alignment: alignment), count: count)
    }
}

/// 首页区块里铺开的网格：列数跟着这一块真正拿到的宽度走，用户没调过条目数时把最后一行补满。
///
/// 开合、转屏时还是同一个网格、同样的格子，只重新分列；量到的宽度用来算最后一行补几格，补的是空着的位置，
/// 整块高度不变，也就不会反过来再引起排版。`cell` 连同此刻摆出来的那几项一起拿到，点一格要接着放别的几格时用。
///
/// 首页各区块外面是普通的竖排，不是懒加载容器。别把它放进 `LazyVStack` 这类容器里：那样格子会在渲染线程上建
/// （见 `LazyItemCell`）。
struct HomeSectionGrid<Item: Identifiable, Cell: View>: View {
    let section: HomeSectionKind
    let items: [Item]
    /// 用户在界面编辑里调过的条目数，没调过是 nil。
    let chosenCount: Int?
    /// 没调过时至少摆几项。
    let baseCount: Int
    let rowSpacing: CGFloat
    var alignment: HorizontalAlignment = .center
    /// 「常听艺术家」画成哪一种，列宽跟着它。
    var artistStyle = HomeArtistStyle.default
    @ViewBuilder let cell: (Item, ArraySlice<Item>) -> Cell

    @Environment(\.homeGridCanvas) private var canvas
    @Environment(\.homeCoverCardWidth) private var coverWidth
    @State private var width: CGFloat = 0

    var body: some View {
        let tracks = HomeGridPolicy.tracks(for: section, on: canvas, coverWidth: Double(coverWidth), artistStyle: artistStyle)
        let shown = items.prefix(tracks.itemCount(
            chosen: chosenCount, base: baseCount, width: Double(width), available: items.count
        ))
        LazyVGrid(columns: tracks.gridItems(width: width), alignment: alignment, spacing: rowSpacing) {
            ForEach(shown) { item in
                cell(item, shown)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measured in
            if abs(measured - width) > 0.5 { width = measured }
        }
    }
}
