import PrimuseKit
import SwiftUI

/// 优先把标题和所有可见栏目排在一行。大字号或较长的译名放不下时，均分到尽量少的几行，
/// 每行仍按文字的实际宽度分配空间。测量用选中时的字重，切换栏目不会挪动旁边的按钮。
struct HomeInlineTitleLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.midX, y: bounds.minY + frame.midY),
                       anchor: .center, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat?, subviews: Subviews) -> [CGRect] {
        guard !subviews.isEmpty else { return [] }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let ideal = sizes.reduce(CGFloat.zero) { $0 + $1.width }
        let available = max(44, min(width ?? ideal, ideal + 68 * CGFloat(sizes.count - 1)))
        func lineWidth(_ range: Range<Int>) -> CGFloat {
            range.reduce(.zero) { $0 + sizes[$1].width }
        }
        var lines: [Range<Int>] = []
        for rows in 1...sizes.count {
            let count = sizes.count / rows, remainder = sizes.count % rows
            lines = (0..<rows).map { row in
                let start = row * count + min(row, remainder)
                return start..<(start + count + (row < remainder ? 1 : 0))
            }
            if lines.allSatisfy({ $0.count == 1 || lineWidth($0) <= available }) { break }
        }
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for indices in lines {
            var remaining = available - lineWidth(indices)
            let height = indices.map { index in
                sizes[index].width > available
                    ? subviews[index].sizeThatFits(ProposedViewSize(width: available, height: nil)).height
                    : sizes[index].height
            }.max() ?? 0
            var x: CGFloat = 0
            for index in indices {
                let share = remaining / CGFloat(indices.upperBound - index)
                // 单行时让「首页」靠近页面前沿，剩下的空间交给各栏目。
                let inset = index == 0 && lines.count == 1 && sizes.count > 1 ? min(share, 8) : share
                remaining -= inset
                let width = sizes[index].width + inset
                frames.append(CGRect(x: x, y: y, width: width, height: height))
                x += width
            }
            y += height + 4
        }
        return frames
    }
}

/// 首页区块的单栏排布:从上往下排、贴前沿。没内容(量出来零高度)的区块不占位置,也不占区块间距 ——
/// 有的区块没内容时还留着一个看不见的零高度视图(挂着 `navigationDestination(item:)` 的空分支就是;
/// 情景推荐专辑没挑出专辑时正是这样),`VStackLayout` 照样给它留一份间距,上一块下面就平白多空出一截。
/// 宽画布上换成同间距的 `HomeWideBandsLayout`,两者经 `AnyLayout` 互换,区块的视图身份不变。
struct HomeSingleColumnSectionsLayout: Layout {
    var spacing: CGFloat

    struct Cache {
        var width: CGFloat?
        var sizes: [CGSize] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.sizes.removeAll(keepingCapacity: true)
    }

    /// 同一轮排版中容器询问高度、再摆放区块时，共用同一宽度下的测量。
    private func measure(width: CGFloat?, subviews: Subviews, cache: inout Cache) {
        guard cache.width != width || cache.sizes.count != subviews.count else { return }
        cache.width = width
        cache.sizes.removeAll(keepingCapacity: true)
        let proposal = ProposedViewSize(width: width, height: nil)
        for subview in subviews { cache.sizes.append(subview.sizeThatFits(proposal)) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        measure(width: width, subviews: subviews, cache: &cache)
        var size = CGSize.zero
        for item in cache.sizes where item.height > 0 {
            if size.height > 0 { size.height += spacing }
            size.height += item.height
            size.width = max(size.width, item.width)
        }
        return CGSize(width: width ?? size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        measure(width: bounds.width, subviews: subviews, cache: &cache)
        var y = bounds.minY
        var placedAny = false
        for (subview, size) in zip(subviews, cache.sizes) {
            guard size.height > 0 else {
                // 没内容的区块放在左上角、按零尺寸摆,和宽画布排布一样。
                subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: .zero)
                continue
            }
            if placedAny { y += spacing }
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: size.height)
            )
            y += size.height
            placedAny = true
        }
    }
}

/// 区块在宽画布上想不想占整行(`HomeWideArrangementPolicy.isFullSpan` 算出来的结果)。
/// 没标的听 `HomeWideBandsLayout.unmarkedIsFull`。
struct HomeWideSpanLayoutKey: LayoutValueKey {
    static let defaultValue: Bool? = nil
}

/// 编辑条始终有高度，只有下面的实际内容参与首页的半栏配对。
struct HomeEditorContentSection: PreferenceKey, Equatable {
    let section: HomeSectionKind
    let isFull: Bool

    static let defaultValue: [Self] = []

    static func reduce(value: inout [Self], nextValue: () -> [Self]) {
        value.append(contentsOf: nextValue())
    }

    /// 首页上占半栏的那几块；单独夹在整行之间、首页会改成整行的不算。
    static func halfWidthSections(_ sections: [Self]) -> Set<HomeSectionKind> {
        let resolved = HomeWideArrangementPolicy.resolvedFullSpans(sections.map(\.isFull))
        return Set(zip(sections, resolved).compactMap { entry, isFull -> HomeSectionKind? in isFull ? nil : entry.section })
    }

    static func startListeningUsesHalfWidth(_ sections: [Self]) -> Bool {
        halfWidthSections(sections).contains(.startListening)
    }
}

extension StartListeningShelf.Arrangement {
    static func home(_ layout: HomeSectionLayoutConfiguration, isCompactHeight: Bool) -> Self {
        let section = HomeSectionKind.startListening
        let limit = layout.itemCount(for: section) ?? HomeSectionLayoutPolicy.defaultItemCount(for: section)
        guard layout.style(for: section) == .carousel else {
            return .grid(limit: limit, narrowColumns: layout.columnCount(for: section))
        }
        let rows = HomeSectionLayoutPolicy.renderedRowCount(
            configured: layout.rowCount(for: section), isCompactHeight: isCompactHeight
        )
        return .carousel(rows: rows, limit: limit)
    }
}

/// 编辑框保留单栏，框内的「开始听」按首页分栏后的宽度居中。
struct StartListeningPreviewMetrics {
    let margin: CGFloat
    let horizontalInset: CGFloat
    let gridWidth: CGFloat

    init(canvasWidth: CGFloat, halfWidth: Bool, style: HomeSectionLayoutStyle) {
        let inset = HomeEditorBlockMetrics.horizontalInset
        let shelfInset: CGFloat = 20
        margin = halfWidth ? max(0, canvasWidth / 4 - inset) : 0
        // 整行网格的编辑框已经占掉一部分留白，重复扣会让临界宽度少一列。
        horizontalInset = !halfWidth && style == .grid ? shelfInset - inset : shelfInset
        gridWidth = max(0, (halfWidth ? canvasWidth / 2 : canvasWidth) - 2 * shelfInset)
    }

    var followsPickedColumns: Bool {
        ListeningIntentShelfPolicy.followsPickedColumns(width: Double(gridWidth), spacing: Double(StartListeningShelf.gridSpacing))
    }
}

/// 编辑框里的内容：画成和首页上一样宽，并报出这一块有没有内容。
private struct HomeEditorContent: ViewModifier {
    let section: HomeSectionKind
    let isFull: Bool?
    @Environment(\.homeEditorPreviewMargin) private var margin

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, margin)
            .background {
                if let isFull {
                    GeometryReader { proxy in
                        if proxy.size.height > 0 {
                            Color.clear.preference(key: HomeEditorContentSection.self, value: [.init(section: section, isFull: isFull)])
                        }
                    }
                }
            }
    }
}

extension View {
    func homeEditorContentSection(_ section: HomeSectionKind, isFull: Bool?) -> some View {
        modifier(HomeEditorContent(section: section, isFull: isFull))
    }

    /// 标出这一块在宽画布上占整行还是半栏;只有 `HomeWideBandsLayout` 读它。
    func homeWideSpan(isFull: Bool) -> some View {
        layoutValue(key: HomeWideSpanLayoutKey.self, value: isFull)
    }
}

/// 宽画布(iPad 横屏、iPhone Duo 内屏横握、Mac 宽窗口)上的首页排布:整行区块独占一行,横排铺满屏宽;
/// 相邻的半栏区块合成一段、分进左右两栏且底部尽量齐平,下一块整行区块从较长那栏下面接着排
/// (`HomeWideArrangementPolicy.placements`)。前后都是整行、单独一块的半栏区块改成整行,右边不空出半屏。
///
/// 全部标成整行时就是单栏;全部标成半栏时就是旧版 iPhone Duo 横握的两栏。
struct HomeWideBandsLayout: Layout {
    var spacing: CGFloat
    /// 两栏之间额外的间隔。iOS 首页各区块自己带左右留白,这里是 0;Mac 自由排版的区块不带留白,要留一道缝。
    var columnSpacing: CGFloat = 0
    /// 没标占位的区块算整行还是半栏。
    var unmarkedIsFull = true

    struct Arrangement {
        var width: CGFloat
        var columnWidth: CGFloat
        var indices: [Int] = []
        var isFull: [Bool] = []
        var heights: [CGFloat] = []
        var placements: [HomeWideArrangementPolicy.Placement] = []
        var height: CGFloat = 0
    }

    struct Cache {
        var arrangement: Arrangement?
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.arrangement = nil
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let width = proposal.width.flatMap({ $0.isFinite ? $0 : nil }) else {
            // 求理想尺寸时没有宽度可分栏,按单栏量。
            let sizes = subviews.map { $0.sizeThatFits(.unspecified) }.filter { $0.height > 0 }
            let height = sizes.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(sizes.count - 1, 0))
            return CGSize(width: sizes.map(\.width).max() ?? 0, height: height)
        }
        let arrangement = resolveArrangement(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: arrangement.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let arrangement = resolveArrangement(width: bounds.width, subviews: subviews, cache: &cache)
        var placed = Set<Int>()
        for (position, index) in arrangement.indices.enumerated() {
            let placement = arrangement.placements[position]
            let isFull = arrangement.isFull[position]
            let x: CGFloat = switch placement.column {
            case .some(let column): CGFloat(column) * (arrangement.columnWidth + columnSpacing)
            case .none: 0
            }
            subviews[index].place(
                at: CGPoint(x: bounds.minX + x, y: bounds.minY + CGFloat(placement.y)),
                anchor: .topLeading,
                proposal: ProposedViewSize(
                    width: isFull ? arrangement.width : arrangement.columnWidth,
                    height: arrangement.heights[position]
                )
            )
            placed.insert(index)
        }
        // 没内容(量出来零高度)的区块不占位置,放在左上角、按零尺寸摆。
        for index in subviews.indices where !placed.contains(index) {
            subviews[index].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: .zero)
        }
    }

    private func resolveArrangement(width: CGFloat, subviews: Subviews, cache: inout Cache) -> Arrangement {
        if let cached = cache.arrangement, cached.width == width {
            return cached
        }
        let columnWidth = max(0, (width - columnSpacing) / 2)
        var result = Arrangement(width: width, columnWidth: columnWidth)

        // 先按各自想要的宽度量一遍:零高度的不排,单独夹在整行之间的半栏区块改成整行后再按整行量。
        var probes: [(index: Int, prefersFull: Bool, size: CGSize)] = []
        for index in subviews.indices {
            let prefersFull = subviews[index][HomeWideSpanLayoutKey.self] ?? unmarkedIsFull
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: prefersFull ? width : columnWidth, height: nil))
            if size.height > 0 {
                probes.append((index, prefersFull, size))
            }
        }
        let resolved = HomeWideArrangementPolicy.resolvedFullSpans(probes.map(\.prefersFull))
        for (probe, isFull) in zip(probes, resolved) {
            let height = isFull == probe.prefersFull
                ? probe.size.height
                : subviews[probe.index].sizeThatFits(ProposedViewSize(width: isFull ? width : columnWidth, height: nil)).height
            result.indices.append(probe.index)
            result.isFull.append(isFull)
            result.heights.append(height)
        }
        result.placements = HomeWideArrangementPolicy.placements(
            isFull: result.isFull,
            heights: result.heights.map { Double($0) },
            spacing: Double(spacing)
        )
        result.height = CGFloat(HomeWideArrangementPolicy.totalHeight(
            of: result.placements,
            heights: result.heights.map { Double($0) }
        ))
        cache.arrangement = result
        return result
    }
}
