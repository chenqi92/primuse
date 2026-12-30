import Foundation
import Testing
@testable import PrimuseKit

/// 空当取自 iPhone Duo 外屏竖握(466×678)实测:资料库首页竖排状态栏以下到标签栏约 170–428,
/// 专辑页多了返回和一颗页面按钮约 220–428,歌曲页收成返回 +「⋯」后约 280–428;
/// 各扣掉上下与系统胶囊之间的 12。分类是常见的六个(歌曲、专辑、艺人、流派、发行日期、歌单)。
@Suite("Duo 竖栏里资料库分类的排法")
struct LibrarySectionRailLayoutPolicyTests {
    private typealias Policy = LibrarySectionRailLayoutPolicy

    @Test("首页空当够:六个分类全部露出,不滑")
    func hubShowsEverything() throws {
        let layout = try #require(Policy.layout(available: 258 - 24, itemCount: 6))
        #expect(layout.pitch == 37)
        #expect(layout.visibleCount == 6)
        #expect(!layout.scrolls)
        #expect(layout.height == 230)
        #expect(layout.maximumOffset == 0)
    }

    @Test("空当很宽裕时格距不超过系统标签栏那一档")
    func roomyCapsAtPreferredPitch() throws {
        let layout = try #require(Policy.layout(available: 400, itemCount: 6))
        #expect(layout.pitch == Policy.preferredPitch)
        #expect(layout.height == 6 * Policy.preferredPitch + 2 * Policy.inset)
    }

    @Test("专辑页压到最小格距也放不下:露五格整格,能滑一格")
    func albumsPageScrollsByWholeItems() throws {
        let layout = try #require(Policy.layout(available: 208 - 24, itemCount: 6))
        #expect(layout.visibleCount == 5)
        #expect(layout.pitch == 35)
        #expect(layout.scrolls)
        #expect(layout.height == 183)
        #expect(layout.maximumOffset == 35)
    }

    @Test("歌曲页只剩一百二十来点:露三格,格距回到宽松那一档")
    func songsPageShowsThree() throws {
        let layout = try #require(Policy.layout(available: 148 - 24, itemCount: 6))
        #expect(layout.visibleCount == 3)
        #expect(layout.pitch == 38)
        #expect(layout.height <= 124)
        #expect(layout.maximumOffset == 3 * 38)
    }

    @Test("灵动岛录屏或实时活动把返回和「⋯」往下顶到只剩八十来点时:露两格或一格继续留在竖栏里")
    func recordingExpandedIslandKeepsTwoOrOneItemInRail() throws {
        let twoItems = try #require(Policy.layout(available: 108 - 24, itemCount: 8))
        #expect(twoItems.visibleCount == 2)
        #expect(twoItems.pitch == 38)
        #expect(twoItems.scrolls)
        #expect(Policy.firstVisibleIndex(selectedIndex: 2, layout: twoItems) == 2)
        #expect(Policy.firstVisibleIndex(selectedIndex: 7, layout: twoItems) == 6)

        let oneItem = try #require(Policy.layout(available: 68 - 24, itemCount: 8))
        #expect(oneItem.visibleCount == 1)
        #expect(oneItem.pitch == 36)
        #expect(oneItem.scrolls)
        #expect(Policy.firstVisibleIndex(selectedIndex: 5, layout: oneItem) == 5)
    }

    @Test("连一格最小高度都放不下时才收起")
    func tooShortForEvenOneItemHidesRail() {
        #expect(Policy.layout(available: 36, itemCount: 6) == nil)
        #expect(Policy.layout(available: 70, itemCount: 2)?.visibleCount == 2)
        #expect(Policy.layout(available: 0, itemCount: 6) == nil)
        #expect(Policy.layout(available: 300, itemCount: 0) == nil)
        #expect(Policy.layout(available: .infinity, itemCount: 6) == nil)
    }

    @Test("选中的分类停在露出那几格的中间,靠头靠尾时贴边")
    func selectionStaysCentered() throws {
        let layout = try #require(Policy.layout(available: 124, itemCount: 6))
        #expect(Policy.firstVisibleIndex(selectedIndex: 0, layout: layout) == 0)
        #expect(Policy.firstVisibleIndex(selectedIndex: 1, layout: layout) == 0)
        #expect(Policy.firstVisibleIndex(selectedIndex: 2, layout: layout) == 1)
        #expect(Policy.firstVisibleIndex(selectedIndex: 4, layout: layout) == 3)
        #expect(Policy.firstVisibleIndex(selectedIndex: 5, layout: layout) == 3)
        #expect(Policy.firstVisibleIndex(selectedIndex: nil, layout: layout) == 0)
        #expect(layout.rests.offset(of: Policy.firstVisibleIndex(selectedIndex: 3, layout: layout)) == 2 * 38)

        let all = try #require(Policy.layout(available: 400, itemCount: 6))
        #expect(Policy.firstVisibleIndex(selectedIndex: 5, layout: all) == 0)
    }

    @Test("松手后停在最近的整格上,不越过两头")
    func snapsToWholeItems() throws {
        let layout = try #require(Policy.layout(available: 124, itemCount: 6))
        func rest(_ offset: Double) -> Double? { layout.rests.rest(near: offset, limit: layout.maximumOffset)?.offset }
        #expect(rest(20) == 38)
        #expect(rest(18) == 0)
        #expect(rest(-40) == 0)
        #expect(rest(1000) == layout.maximumOffset)
        #expect(rest(.nan) == nil)
        #expect(layout.rests.offset(of: layout.rests.count - 1) == layout.maximumOffset)
    }
}

/// 竖栏中线按 4 点一格取样,外屏竖握歌曲页:状态栏 0–170、返回和「⋯」到 276、标签栏 432 起。
@Suite("Duo 竖栏空当的量法")
struct LibrarySectionRailProbePolicyTests {
    private typealias Policy = LibrarySectionRailProbePolicy

    private func samples(
        height: Double = 678,
        _ hit: (Double) -> Policy.Hit
    ) -> [Policy.Sample] {
        stride(from: 0.0, through: height, by: 4).map { Policy.Sample(y: $0, hit: hit($0)) }
    }

    private func songsPage(_ y: Double) -> Policy.Hit {
        if y < 172 { return .occluded }
        if y < 280 { return .chrome }
        if y < 432 { return .pageContent }
        return .chrome
    }

    @Test("返回和「⋯」与标签栏之间那段就是空当")
    func measuresTheGapBetweenSystemCapsules() {
        #expect(Policy.reading(samples(songsPage)) == .span(.init(minY: 280, maxY: 428)))
    }

    @Test("点开「⋯」弹出的菜单盖在竖栏上时这次不算,而不是当成竖栏放不下")
    func openMenuDoesNotCountAsNoRoom() {
        let menu = samples { y in (228..<548).contains(y) ? .overlay : songsPage(y) }
        #expect(Policy.reading(menu) == .covered)

        // 面板、提示框把整条竖栏都盖住时也一样。
        #expect(Policy.reading(samples { _ in .overlay }) == .covered)
        // 只盖住竖栏一角(遮挡区以外任何一点落在上面)也不算。
        let corner = samples { y in y >= 660 ? .overlay : songsPage(y) }
        #expect(Policy.reading(corner) == .covered)
    }

    @Test("整条都被系统按钮和遮挡区占着时没有空当")
    func fullyOccupiedHasNoGap() {
        #expect(Policy.reading(samples { $0 < 172 ? .occluded : .chrome }) == .unavailable)
        #expect(Policy.reading([]) == .unavailable)
        // 只空出一个点不算一段。
        #expect(Policy.reading(samples { $0 == 300 ? .pageContent : .chrome }) == .unavailable)
    }

    @Test("几段空当取最长的,一样长时取靠上的")
    func picksTheLongestRunThenTheUpperOne() {
        let twoRuns = samples { y in
            if (200..<240).contains(y) { return .pageContent }
            if (300..<400).contains(y) { return .pageContent }
            return .chrome
        }
        #expect(Policy.reading(twoRuns) == .span(.init(minY: 300, maxY: 396)))

        let equalRuns = samples { y in
            if (200..<240).contains(y) || (300..<340).contains(y) { return .pageContent }
            return .chrome
        }
        #expect(Policy.reading(equalRuns) == .span(.init(minY: 200, maxY: 236)))

        // 空当一直通到最下面一个点。
        #expect(Policy.reading(samples { $0 < 500 ? .chrome : .pageContent }) == .span(.init(minY: 500, maxY: 676)))
    }
}

extension LibrarySectionRailLayoutPolicyTests {
    @Test("极端高度与过期的分类序号不会越界")
    func extremeDimensionsAndSelection() throws {
        #expect(Policy.layout(available: -.greatestFiniteMagnitude, itemCount: 6) == nil)
        #expect(Policy.layout(available: .greatestFiniteMagnitude, itemCount: .max)?.pitch == 38)
        let layout = try #require(Policy.layout(available: 128, itemCount: .max))
        #expect(layout.visibleCount == 4)
        #expect(Policy.firstVisibleIndex(selectedIndex: .min, layout: layout) == 0)
        #expect(Policy.firstVisibleIndex(selectedIndex: .max, layout: layout) == Int.max - 4)
    }
}

extension LibrarySectionRailProbePolicyTests {
    @Test("跳回旧坐标、读数缺失都中断连续区间，遮挡优先")
    func invalidSamplesSplitTheSpan() {
        func read(_ ys: [Double]) -> Policy.Reading {
            Policy.reading(ys.map { .init(y: $0, hit: .pageContent) })
        }
        #expect(read([0, 4, .nan, 12, 16, 20]) == .span(.init(minY: 12, maxY: 20)))
        #expect(read([20, 24, -100, 28, 32]) == .span(.init(minY: 20, maxY: 24)))
        #expect(read([20, 20, .infinity]) == .unavailable)
        #expect(read([-.greatestFiniteMagnitude, .greatestFiniteMagnitude]) == .unavailable)
        #expect(Policy.reading([.init(y: .nan, hit: .overlay)]) == .covered)
    }
}
