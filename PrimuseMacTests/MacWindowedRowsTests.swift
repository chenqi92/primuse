import AppKit
import SwiftUI
import XCTest
@testable import Primuse

/// 只搭屏幕附近几行的滚动区(#638):挂着的行数有上限,滚到哪里都有内容,长短与全部搭出来时相同。
@MainActor
final class MacWindowedRowsTests: XCTestCase {
    /// 此刻搭着哪几行、每行重画过几次。
    @MainActor
    private final class Mounted {
        var rows: Set<Int> = []
        var draws: [Int: Int] = [:]
        var reported: Range<Int>?

        func drew(_ row: Int) { draws[row, default: 0] += 1 }
    }

    @MainActor
    @Observable
    fileprivate final class Rows {
        var count: Int
        var height: CGFloat
        var headerHeight: CGFloat = 0

        init(count: Int, height: CGFloat) {
            self.count = count
            self.height = height
        }
    }

    private struct Page: View {
        let rows: Rows
        let mounted: Mounted

        var body: some View {
            MacWindowedRows(
                rowCount: rows.count, rowHeight: rows.height, bottomPadding: 40, overscan: 2,
                onRowsChange: { mounted.reported = $0 }
            ) {
                if rows.headerHeight > 0 { Color.gray.frame(height: rows.headerHeight) }
            } row: { index in
                let _ = mounted.drew(index)
                Color.blue
                    .onAppear { mounted.rows.insert(index) }
                    .onDisappear { mounted.rows.remove(index) }
            }
        }
    }

    private func open(_ rows: Rows, _ mounted: Mounted) throws -> (window: NSWindow, scroll: NSScrollView) {
        let host = NSHostingView(rootView: Page(rows: rows, mounted: mounted))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: -3_000, y: 0, width: 400, height: 500), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 500)
        window.contentView = host
        window.orderFront(nil)
        settle(host)
        func find(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        return (window, try XCTUnwrap(find(host)))
    }

    private func settle(_ view: NSView) {
        let end = Date().addingTimeInterval(0.25)
        repeat {
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        } while Date() < end
    }

    private func jump(_ scroll: NSScrollView, to y: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        settle(scroll)
    }

    /// 露在屏幕上的每一行都搭着,挂着的不多于屏幕上的加上下几行。
    private func expectScreenFilled(_ scroll: NSScrollView, _ rows: Rows, _ mounted: Mounted, line: UInt = #line) {
        let visible = scroll.documentVisibleRect
        let first = Int(max(0, visible.minY - rows.headerHeight) / rows.height)
        let end = min(rows.count, Int(((visible.maxY - rows.headerHeight) / rows.height).rounded(.up)))
        XCTAssertTrue(mounted.rows.isSuperset(of: first..<max(first, end)), "\(first)..<\(end) of \(mounted.rows.sorted())", line: line)
        XCTAssertLessThanOrEqual(mounted.rows.count, Int(500 / rows.height) + 2 + 4, line: line)
    }

    func testOnlyTheRowsAroundTheScreenAreMountedWhereverTheListIsScrolled() throws {
        let rows = Rows(count: 10_000, height: 50), mounted = Mounted()
        let (window, scroll) = try open(rows, mounted)
        defer { window.contentView = nil; window.close() }
        XCTAssertEqual(try XCTUnwrap(scroll.documentView).frame.height, 10_000 * 50 + 40, accuracy: 1)
        expectScreenFilled(scroll, rows, mounted)
        for y in [240_000, 125, 499_540, 0, 77_777] as [CGFloat] {
            jump(scroll, to: y)
            XCTAssertEqual(scroll.documentVisibleRect.minY, y, accuracy: 1)
            expectScreenFilled(scroll, rows, mounted)
        }
        XCTAssertEqual(mounted.reported, 1_553..<1_568)
    }

    /// 滚一行只多搭一行:留在窗口里的不重画。
    func testScrollingLeavesTheRowsThatStayAlone() throws {
        let rows = Rows(count: 1_000, height: 50), mounted = Mounted()
        let (window, scroll) = try open(rows, mounted)
        defer { window.contentView = nil; window.close() }
        jump(scroll, to: 5_000)
        let drawn = mounted.draws[105]
        for row in 101...104 { jump(scroll, to: CGFloat(row) * 50) }
        XCTAssertEqual(mounted.draws[105], drawn)
        expectScreenFilled(scroll, rows, mounted)
    }

    /// 查找把列表变短、换成列表视图(行变矮)、页头冒出进度卡片时,屏幕上都不空。
    func testTheScreenStaysFilledWhenTheListOrItsRowsChange() throws {
        let rows = Rows(count: 5_000, height: 200), mounted = Mounted()
        let (window, scroll) = try open(rows, mounted)
        defer { window.contentView = nil; window.close() }
        jump(scroll, to: 600_000)
        expectScreenFilled(scroll, rows, mounted)
        rows.height = 61
        settle(scroll)
        expectScreenFilled(scroll, rows, mounted)
        rows.headerHeight = 90
        settle(scroll)
        jump(scroll, to: 30_000)
        expectScreenFilled(scroll, rows, mounted)
        rows.count = 3
        settle(scroll)
        XCTAssertEqual(mounted.rows, [0, 1, 2])
        rows.count = 0
        settle(scroll)
        XCTAssertEqual(mounted.rows, [])
    }

    func testTheWindowStopsAtBothEnds() {
        XCTAssertEqual(MacRowWindow.rows(top: 0, height: 500, rowHeight: 50, rowCount: 1_000, overscan: 8), 0..<19)
        XCTAssertEqual(MacRowWindow.rows(top: 5_000, height: 500, rowHeight: 50, rowCount: 1_000, overscan: 8), 92..<119)
        XCTAssertEqual(MacRowWindow.rows(top: 49_500, height: 500, rowHeight: 50, rowCount: 1_000, overscan: 8), 982..<1_000)
        XCTAssertEqual(MacRowWindow.rows(top: 49_500, height: 500, rowHeight: 50, rowCount: 3, overscan: 8), 0..<3)
        XCTAssertEqual(MacRowWindow.rows(top: 0, height: 500, rowHeight: 50, rowCount: 0, overscan: 8), 0..<0)
    }
}
