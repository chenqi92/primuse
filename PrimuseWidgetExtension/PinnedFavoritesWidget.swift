#if os(iOS)
import SwiftUI
import WidgetKit
import PrimuseKit

/// 「收藏」小组件：资料库「收藏」里排在前面的几项。小号四格封面，中号一行三项，大号两行。
struct PinnedFavoritesProvider: TimelineProvider {
    func placeholder(in context: Context) -> PinnedFavoritesEntry {
        PinnedFavoritesEntry(date: Date(), items: Self.demoItems, isInteractive: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (PinnedFavoritesEntry) -> Void) {
        completion(context.isPreview
            ? PinnedFavoritesEntry(date: Date(), items: Self.demoItems, isInteractive: false)
            : currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PinnedFavoritesEntry>) -> Void) {
        let entry = currentEntry()
        let next = WidgetSettings.nextRefreshDate(from: entry.date)
        completion(Timeline(entries: [entry], policy: next.map(TimelineReloadPolicy.after) ?? .never))
    }

    private func currentEntry() -> PinnedFavoritesEntry {
        PinnedFavoritesEntry(
            date: Date(),
            items: PinnedWidgetSnapshot.load()?.items ?? [],
            isInteractive: WidgetSettings.clickableInteractionEnabled()
        )
    }

    /// 画廊预览用：封面留空，落到各自的占位图。
    private static let demoItems: [PinnedWidgetSnapshot.Item] = [
        .init(id: "demo-liked", kind: .likedSongs, itemID: "demo-liked", title: PMString("ext.widget.pinned.demo.liked")),
        .init(id: "demo-1", kind: .album, itemID: "demo-1", title: "Kind of Blue"),
        .init(id: "demo-2", kind: .artist, itemID: "demo-2", title: "Radiohead"),
        .init(id: "demo-3", kind: .playlist, itemID: "demo-3", title: "Late Night"),
        .init(id: "demo-4", kind: .album, itemID: "demo-4", title: "Rumours"),
        .init(id: "demo-5", kind: .album, itemID: "demo-5", title: "Nevermind"),
    ]
}

struct PinnedFavoritesEntry: TimelineEntry {
    let date: Date
    let items: [PinnedWidgetSnapshot.Item]
    /// 关掉小组件交互时各项不单独点，整块打开「收藏」页。
    let isInteractive: Bool
}

struct PinnedFavoritesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: PinnedWidgetPolicy.widgetKind, provider: PinnedFavoritesProvider()) { entry in
            PinnedFavoritesWidgetView(entry: entry)
        }
        .contentMarginsDisabled()
        .configurationDisplayName(PMString("ext.widget.pinned.displayName"))
        .description(PMString("ext.widget.pinned.description"))
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct PinnedFavoritesWidgetView: View {
    let entry: PinnedFavoritesEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content.widgetURL(PinnedWidgetLink.favoritesURL)
    }

    @ViewBuilder
    private var content: some View {
        if entry.items.isEmpty {
            WidgetEmptyState(
                symbol: "heart",
                title: PMString("ext.widget.pinned.empty.title"),
                subtitle: PMString("ext.widget.pinned.empty.short")
            )
        } else {
            switch family {
            case .systemSmall:
                PinnedFavoritesSmallView(items: entry.items)
            case .systemLarge:
                PinnedFavoritesGrid(items: entry.items, rows: 2, isInteractive: entry.isInteractive)
            default:
                PinnedFavoritesGrid(items: entry.items, rows: 1, isInteractive: entry.isInteractive)
            }
        }
    }
}

/// 小号只能整块点，摆前四项的封面，不写名字。
private struct PinnedFavoritesSmallView: View {
    let items: [PinnedWidgetSnapshot.Item]

    var body: some View {
        WidgetCanvas(padding: 14) {
            GeometryReader { geometry in
                let gap: CGFloat = 8
                let side = max(1, (min(geometry.size.width, geometry.size.height) - gap) / 2)
                let shown = Array(items.prefix(4))
                VStack(spacing: gap) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: gap) {
                            ForEach(0..<2, id: \.self) { column in
                                let index = row * 2 + column
                                if shown.indices.contains(index) {
                                    PinnedFavoriteArtwork(item: shown[index], side: side, placeholderIndex: index)
                                } else {
                                    Color.clear.frame(width: side, height: side)
                                }
                            }
                        }
                    }
                }
                .widgetBounds(geometry.size, alignment: .center)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(shown.map(\.title).joined(separator: ", "))
            }
        }
    }
}

/// 中号、大号：标题下面每行三项，封面下面一行名字，点哪项打开哪项。
private struct PinnedFavoritesGrid: View {
    let items: [PinnedWidgetSnapshot.Item]
    let rows: Int
    let isInteractive: Bool

    private static let columns = 3
    private static let titleHeight: CGFloat = 15
    private static let titleSpacing: CGFloat = 5

    var body: some View {
        WidgetCanvas(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Text(PMString("ext.widget.pinned.displayName"))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(WidgetDesign.strongText)
                    .lineLimit(1)
                GeometryReader { geometry in
                    let columns = Self.columns
                    let rowGap: CGFloat = 12
                    let byWidth = (geometry.size.width - CGFloat(columns - 1) * 12) / CGFloat(columns)
                    let byHeight = (geometry.size.height - CGFloat(rows - 1) * rowGap) / CGFloat(rows)
                        - Self.titleHeight - Self.titleSpacing
                    let side = max(1, min(byWidth, byHeight))
                    let rowHeight = side + Self.titleSpacing + Self.titleHeight
                    let verticalGap = rows > 1
                        ? min(26, max(rowGap, (geometry.size.height - rowHeight * CGFloat(rows)) * 0.45))
                        : rowGap
                    // 封面由行高定边长时比平分的列窄：多出的宽度放在列与列之间，两头贴边。
                    let columnGap = max(12, (geometry.size.width - side * CGFloat(columns)) / CGFloat(columns - 1))
                    let shown = Array(items.prefix(columns * rows))
                    VStack(alignment: .leading, spacing: verticalGap) {
                        ForEach(0..<rows, id: \.self) { row in
                            HStack(alignment: .top, spacing: columnGap) {
                                ForEach(Array(shown.enumerated().dropFirst(row * columns).prefix(columns)), id: \.element.id) { index, item in
                                    tile(item, side: side, index: index)
                                }
                            }
                        }
                    }
                    .widgetBounds(geometry.size)
                }
            }
        }
    }

    @ViewBuilder
    private func tile(_ item: PinnedWidgetSnapshot.Item, side: CGFloat, index: Int) -> some View {
        let label = VStack(spacing: Self.titleSpacing) {
            PinnedFavoriteArtwork(item: item, side: side, placeholderIndex: index)
            Text(item.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WidgetDesign.strongText)
                .lineLimit(1)
                .frame(width: side, height: Self.titleHeight)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        if isInteractive, let url = item.url {
            Link(destination: url) { label }
        } else {
            label
        }
    }
}

/// 一项的封面：「我喜欢」是心形，艺人是圆的，其余圆角方图；没有封面时画各自类型的占位图。
private struct PinnedFavoriteArtwork: View {
    let item: PinnedWidgetSnapshot.Item
    let side: CGFloat
    var placeholderIndex = 0

    private var cornerRadius: CGFloat {
        item.kind == .artist ? side / 2 : max(6, side * 0.12)
    }

    var body: some View {
        Group {
            if item.kind == .likedSongs {
                likedSongs
            } else if let image = WidgetCoverLoader.thumbnail(named: item.coverImageName, maxPixelSize: 300) {
                Color.clear
                    .overlay {
                        Image(widgetImage: image)
                            .resizable()
                            .widgetAccentedRenderingMode(.fullColor)
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                    }
            } else {
                WidgetPlaceholderArtwork(systemName: placeholderSymbol, cornerRadius: cornerRadius,
                                         placeholderIndex: placeholderIndex)
            }
        }
        .frame(width: side, height: side)
    }

    /// 同 App 里「我喜欢」的封面：粉红渐变上一颗心。
    private var likedSongs: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(LinearGradient(colors: [.pink, .red], startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "heart.fill")
                .font(.system(size: side * 0.36, weight: .semibold))
                .foregroundStyle(.white)
                .widgetAccentable()
        }
    }

    private var placeholderSymbol: String {
        switch item.kind {
        case .album: "square.stack"
        case .artist: "music.mic"
        case .playlist: "music.note.list"
        case .likedSongs: "heart.fill"
        case .book: "book.closed"
        }
    }
}
#endif
