#if os(macOS)
import SwiftUI

/// 每一行一样高的长列表、网格,只搭屏幕上的和上下几行,其余的用空白撑着:滚动条长短、滚到的位置与全部搭出来时相同。
///
/// 系统的 `LazyVStack`、`LazyVGrid` 滚过的行一直挂着。专辑页滚到几百行以后挂着几千个格子,曲库每提交一次它们全部重画一遍,
/// 又各自去要自己那一页,主线程一停几秒,屏幕上的格子轮不到,一直是灰的(#638)。
struct MacWindowedRows<Header: View, Row: View>: View {
    let rowCount: Int
    /// 一行占多高,含它与下一行之间的空隙。
    let rowHeight: CGFloat
    var bottomPadding: CGFloat = 0
    /// 屏幕外上下各多搭几行。
    var overscan = 8
    /// 滚动以后搭着的是哪几行。
    var onRowsChange: (Range<Int>) -> Void = { _ in }
    @ViewBuilder let header: Header
    @ViewBuilder let row: (Int) -> Row

    private struct Viewport: Equatable {
        /// 最上面露出来的那一行,顶边在各行里的位置(不含页头)。
        var top: CGFloat = 0
        /// 还没量到时按这么高搭。
        var height: CGFloat = 900
    }

    @State private var viewport = Viewport()
    @State private var headerHeight: CGFloat = 0

    var body: some View {
        let rows = rows(in: viewport)
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) { header }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                space(rows: rows.lowerBound)
                ForEach(rows, id: \.self) { index in
                    MacWindowedRow(index: index, content: row)
                        .frame(height: rowHeight, alignment: .top)
                }
                space(rows: rowCount - rows.upperBound)
                    .padding(.bottom, bottomPadding)
            }
        }
        .onScrollGeometryChange(for: Viewport.self) { geometry in
            let row = (max(0, geometry.visibleRect.minY - headerHeight) / rowHeight).rounded(.down)
            return Viewport(top: row * rowHeight, height: geometry.containerSize.height.rounded())
        } action: { _, next in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { viewport = next }
            onRowsChange(self.rows(in: next))
        }
    }

    private func rows(in viewport: Viewport) -> Range<Int> {
        MacRowWindow.rows(
            top: viewport.top, height: viewport.height, rowHeight: rowHeight, rowCount: rowCount, overscan: overscan
        )
    }

    private func space(rows: Int) -> some View {
        Color.clear
            .frame(height: CGFloat(rows) * rowHeight)
            .accessibilityHidden(true)
    }
}

/// 一行单独一个视图:它读到的东西变了只重画它自己,窗口挪动时留下的行不重画。
private struct MacWindowedRow<Content: View>: View {
    let index: Int
    let content: (Int) -> Content

    var body: some View { content(index) }
}

enum MacRowWindow {
    /// 该搭哪几行。`top`:最上面露出来的那一行的顶边;露出半行时屏幕上比「高度 ÷ 行高」多一行。
    static func rows(top: CGFloat, height: CGFloat, rowHeight: CGFloat, rowCount: Int, overscan: Int) -> Range<Int> {
        guard rowCount > 0, rowHeight > 0 else { return 0..<0 }
        let last = rowCount - 1
        let first = min(last, max(0, Int((top / rowHeight).rounded())))
        let shown = Int((max(0, height) / rowHeight).rounded(.up)) + 1
        return max(0, first - overscan)..<min(rowCount, first + shown + overscan)
    }
}
#endif
