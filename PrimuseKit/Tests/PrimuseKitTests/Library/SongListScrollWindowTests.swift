import Testing
@testable import PrimuseKit

@Suite("SongListScrollWindow")
struct SongListScrollWindowTests {
    @Test("Numbering a large lazy collection reads only requested rows and preserves slice offsets")
    func numberedRowsStayLazy() {
        var reads: [Int] = []
        let source = (0..<400_000).lazy.map { index in
            reads.append(index)
            return index * 2
        }
        let rows = EnumeratedRows(source)
        #expect(rows.count == 400_000)
        #expect(reads.isEmpty)
        #expect(rows[399_999].element == 799_998)
        #expect(rows[128].offset == 128)
        #expect(reads == [399_999, 128])

        let slice = EnumeratedRows(["a", "b", "c", "d"][2...])
        #expect(slice.map(\.offset) == [0, 1])
        #expect(slice.map(\.element) == ["c", "d"])
        #expect(EnumeratedRows([Int]()).isEmpty)
    }

    @Test("Smaller rowStride and overscan keep every visible row covered with bounded burst size")
    func customStrideAndOverscanCoverViewport() {
        let total = 1_472
        for firstRow in stride(from: 0, to: total, by: 3) {
            let range = SongListScrollWindow.range(
                totalCount: total,
                firstVisibleRow: firstRow,
                viewportHeight: 480,
                rowHeight: 40,
                rowStride: 4,
                overscan: 6
            )
            let lastVisible = min(total - 1, firstRow + 12)
            #expect(range.contains(firstRow))
            #expect(range.contains(lastVisible))
            #expect(range.count <= 29)
        }
    }

    @Test("Fixed-height visibility and centered scroll offset account for scrollable hero and pinned chrome")
    func fixedHeightRowVisibilityAndCenteredScrollOffset() {
        let heroHeight = 250.0
        let stickyHeight = 70.0
        let rowsOriginY = heroHeight + stickyHeight
        let rowHeight = 40.0
        let viewportHeight = 600.0

        #expect(SongListScrollWindow.isRowVisible(
            rowIndex: 0, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: 0, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        ))
        #expect(SongListScrollWindow.isRowVisible(
            rowIndex: 6, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: 0, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        ))
        #expect(!SongListScrollWindow.isRowVisible(
            rowIndex: 7, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: 0, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        ))

        #expect(!SongListScrollWindow.isRowVisible(
            rowIndex: 4, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: 450, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        ))
        #expect(SongListScrollWindow.isRowVisible(
            rowIndex: 5, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: 450, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        ))

        #expect(!SongListScrollWindow.isRowVisible(
            rowIndex: 14, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: 450, viewportHeight: 360, pinnedTopInset: stickyHeight
        ))

        let targetY = SongListScrollWindow.centeredScrollOffset(
            forRow: 500, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        )
        #expect(targetY != nil)
        #expect(SongListScrollWindow.isRowVisible(
            rowIndex: 500, rowCount: 1_472, rowHeight: rowHeight,
            rowsOriginY: rowsOriginY, scrollY: targetY ?? 0, viewportHeight: viewportHeight, pinnedTopInset: stickyHeight
        ))
    }
}
