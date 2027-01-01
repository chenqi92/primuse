import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 首页「听歌排行」里,领奖台和名次榜什么时候左右排、什么时候上下叠,名次榜在宽屏上怎么横着翻。
@MainActor
final class HomeListeningRankingBoardTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        try await super.tearDown()
    }

    /// iPhone Duo 内屏横握:这一块占到整行时和 iPad 一样左右排,占半栏时放不下、上下叠;手机竖着拿照旧上下叠。
    func testUnfoldedPhoneGoesSideBySideOnlyInAFullRow() async throws {
        for (canvas, width, isSideBySide) in [
            (.wide, 827, true), (.wide, 766, true), (.wide, 393.5, false), (.wide, 363, false),
            (.narrow, 426, false), (.narrow, 353, false),
        ] as [(HomeGridCanvas, CGFloat, Bool)] {
            let probe = BoardProbe()
            try await host(BoardHarness(canvas: canvas, width: width, probe: probe))
            let label = "\(canvas.rawValue) \(width)"
            let podium = try XCTUnwrap(probe.podium, label)
            let card = try XCTUnwrap(probe.card, label)
            if isSideBySide {
                XCTAssertGreaterThanOrEqual(card.minX, podium.maxX, label)
                XCTAssertEqual(card.minY, podium.minY, accuracy: 1, label)
            } else {
                XCTAssertGreaterThanOrEqual(card.minY, podium.maxY, label)
            }
            XCTAssertLessThanOrEqual(max(podium.maxX, card.maxX), width + 1, "\(label):比这一栏还宽,首页会被撑开")
        }
    }

    func testSwipeCategoryStopsAtEdgesAndRespectsDirectionAndReversal() {
        let target = HomeListeningRankingSection.swipeTarget
        XCTAssertEqual(target(.songs, -80, 0, false), .artists)
        XCTAssertEqual(target(.artists, -44, -950, false), .albums)
        XCTAssertEqual(target(.albums, -85, 0, false), .folders)
        XCTAssertEqual(target(.folders, -110, 0, false), .folders)
        XCTAssertEqual(target(.songs, 90, 0, false), .songs)
        XCTAssertEqual(target(.artists, 90, 0, true), .albums)
        XCTAssertEqual(target(.albums, -65, 0, true), .artists)
        XCTAssertEqual(target(.albums, -120, 500, false), .albums)
        XCTAssertEqual(target(.artists, 15, 1000, false), .artists)
    }

    /// 宽屏上榜单多长都和领奖台差不多高(MSG-234):iPhone Duo 占整行、iPad 横放。第二十名往左翻就看得到。
    func testWideBoardIsAsTallAsThePodiumHoweverLongTheList() async throws {
        for width in [CGFloat(827), 1336] {
            var heights: [CGFloat] = []
            for last in [8, 20] {
                let probe = BoardProbe()
                try await host(ColumnBoardHarness(width: width, last: last, probe: probe))
                let label = "\(width) 到第 \(last) 名"
                let podium = try XCTUnwrap(probe.podium, label), card = try XCTUnwrap(probe.card, label)
                XCTAssertGreaterThanOrEqual(card.minX, podium.maxX, label)
                XCTAssertEqual(card.maxX, width, accuracy: 1, label)
                XCTAssertEqual(podium.maxY, card.maxY, accuracy: 1, "\(label):领奖台和名次卡站在同一条底线上")
                XCTAssertLessThan(card.height, podium.height + 40, label)
                heights.append(card.height)
            }
            XCTAssertEqual(heights[0], heights[1], accuracy: 1, "名次多了整块也不长高")
        }
        let scroller = try XCTUnwrap(rankScroller())
        XCTAssertGreaterThan(scroller.contentSize.width, scroller.bounds.width + 100)
        XCTAssertTrue(scroller.isScrollEnabled)
    }

    /// 停下来总是停在一列的开头:十七名四名一列是五列,翻到最后一列贴着右边。
    func testTheColumnsRestOnTheirFirstRank() async throws {
        let probe = BoardProbe()
        try await host(ColumnBoardHarness(width: 827, last: 20, probe: probe))
        let scroller = try XCTUnwrap(rankScroller())
        let spacing = CGFloat(HomeListeningRankColumns.spacing)
        let columns = HomeListeningRankColumns(fitting: Double(scroller.bounds.width), rowCount: 17, rowsPerColumn: 4)
        let pitch = CGFloat(columns.width) + spacing
        XCTAssertEqual(scroller.contentSize.width, 5 * pitch - spacing, accuracy: 1)
        scroller.setContentOffset(CGPoint(x: pitch * 1.3, y: 0), animated: true)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(scroller.contentOffset.x, pitch, accuracy: 2)
    }

    /// 半栏放不下左右排:上下叠着,名次榜照样横着翻,三名一列。
    func testHalfAColumnStacksAndStillTurnsSideways() async throws {
        let probe = BoardProbe()
        try await host(ColumnBoardHarness(width: 393.5, last: 20, probe: probe))
        let podium = try XCTUnwrap(probe.podium), card = try XCTUnwrap(probe.card)
        XCTAssertGreaterThanOrEqual(card.minY, podium.maxY)
        XCTAssertEqual(card.width, 393.5, accuracy: 1)
        XCTAssertEqual(card.height, 3 * 60, accuracy: 1)
        let scroller = try XCTUnwrap(rankScroller())
        XCTAssertGreaterThan(scroller.contentSize.width, scroller.bounds.width + 100)
    }

    /// 特大字号下一列要宽得多:横屏手机放不下左右排,上下叠着,名次榜占整宽。
    func testTheLargestTextStacksWhereAColumnDoesNotFit() async throws {
        for (width, isSideBySide) in [(CGFloat(766), false), (1336, true)] {
            let probe = BoardProbe()
            try await host(ColumnBoardHarness(width: width, last: 20, probe: probe, typeSize: .accessibility5))
            let podium = try XCTUnwrap(probe.podium), card = try XCTUnwrap(probe.card)
            XCTAssertEqual(card.minY < podium.maxY, isSideBySide, "\(width)")
        }
    }

    /// 名次不多、一屏放得下时平分整宽,没有可翻的,横划照旧换分类。
    func testAShortListFillsTheCardAndDoesNotScroll() async throws {
        for (width, last) in [(CGFloat(827), 6), (1336, 11)] {
            let probe = BoardProbe()
            try await host(ColumnBoardHarness(width: width, last: last, probe: probe))
            let scroller = try XCTUnwrap(rankScroller())
            XCTAssertEqual(scroller.contentSize.width, scroller.bounds.width, accuracy: 1, "\(width)")
            XCTAssertEqual(try XCTUnwrap(probe.podium).maxY, try XCTUnwrap(probe.card).maxY, accuracy: 1, "\(width)")
        }
    }

    /// 手机竖着拿还是一名一行往下排,展开后也一样,横滑容器不接手势。
    func testAnUprightPhoneKeepsOneRowPerRank() async throws {
        let probe = BoardProbe()
        try await host(ListeningRankRows(ids: (4...20).map(String.init), inColumns: false) { rows(4...20) }
            .frame(width: 353)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.card = $0 })
        XCTAssertEqual(try XCTUnwrap(probe.card).height, 17 * 60, accuracy: 1)
        XCTAssertFalse(try XCTUnwrap(rankScroller()).isScrollEnabled)
        XCTAssertFalse(HomeListeningRankingSection.expandsAcrossBoard(remainingRows: 2, expanded: false))
    }

    /// 从横屏转回来、名次是收起的:多出来的行还在(长按菜单的宿主不能在转屏时拿掉),只是不占地方。
    func testRowsPutAwayOnAnUprightPhoneTakeNoRoom() async throws {
        let probe = BoardProbe()
        var made = 0
        try await host(ListeningRankRows(ids: (4...20).map(String.init), inColumns: false, shown: 2) {
            ForEach(4...20, id: \.self) { place in
                Text("Track \(place)").frame(maxWidth: .infinity).frame(height: 60).onAppear { made += 1 }
            }
        }
            .frame(width: 353)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.card = $0 })
        XCTAssertEqual(try XCTUnwrap(probe.card).height, 2 * 60, accuracy: 1)
        XCTAssertEqual(made, 17)
    }

    /// 宽屏上标题、分类、时间范围并成一行;放不下时分类另起一行。
    func testHeadingJoinsTheCategoriesOnlyWhereTheyFit() async throws {
        for (width, prefersOneRow, height) in [(CGFloat(867), true, CGFloat(32)), (393.5, true, 76), (867, false, 76)] {
            let probe = BoardProbe()
            try await host(ListeningRankHeaderLayout(prefersOneRow: prefersOneRow) {
                Color.clear.frame(width: 90, height: 24)
                Color.clear.frame(width: 72, height: 32)
                ScrollView(.horizontal) { Color.clear.frame(width: 320, height: 32) }
            }
            .frame(width: width)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe.card = $0 })
            XCTAssertEqual(try XCTUnwrap(probe.card).height, height, accuracy: 1, "\(width) \(prefersOneRow)")
        }
    }

    /// iPad 和横屏的手机本来就想左右排,和画布是哪一种无关;竖着拿的手机不想。
    func testOtherDevicesKeepTheirChoice() {
        for canvas in HomeGridCanvas.allCases {
            XCTAssertTrue(HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: true, canvas: canvas), canvas.rawValue)
        }
        XCTAssertFalse(HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: false, canvas: .narrow))
        XCTAssertTrue(HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: false, canvas: .wide))
    }

    private func rows(_ places: ClosedRange<Int>) -> some View {
        ForEach(places, id: \.self) { place in
            Text("Track \(place)").frame(maxWidth: .infinity).frame(height: 60)
        }
    }

    /// 名次榜的横滑容器。
    private func rankScroller() -> UIScrollView? {
        var queue: [UIView] = window.map { [$0] } ?? []
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let scroller = view as? UIScrollView { return scroller }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    private func host(_ view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        self.window?.isHidden = true
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1400, height: 1200)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        self.window = window
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
    }
}

@MainActor
private final class BoardProbe {
    var podium: CGRect?
    var card: CGRect?
}

/// 真实的领奖台和名次行,按首页那样交给 `ListeningRankBoardLayout` 排。Duo 内屏上各区块的尺寸等级是紧凑的,
/// 所以 `isPadOrLandscape` 是 false。
private struct BoardHarness: View {
    let canvas: HomeGridCanvas
    let width: CGFloat
    let probe: BoardProbe

    var body: some View {
        ListeningRankBoardLayout(
            prefersSideBySide: HomeListeningRankingSection.prefersSideBySide(isPadOrLandscape: false, canvas: canvas)
        ) {
            ListeningRankPodium(count: 3) { place in
                ListeningRankPodiumColumn(place: place, tintSong: nil) {
                    ListeningRankPodiumHeadline(
                        place: place, title: "Track \(place)", subtitle: "Fixture Artist", playCount: 24 - place, trend: nil
                    ) { size in
                        ListeningRankArtwork(song: nil, size: size)
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.rankingBoard.test")) } action: {
                probe.podium = $0
            }

            VStack(spacing: 0) {
                ForEach(3..<5, id: \.self) { position in
                    ListeningRankRowLabel(
                        position: position, title: "Track \(position)", subtitle: "Fixture Artist",
                        playCount: 12, listenedSeconds: 2_400, trend: nil, share: 0.4
                    ) {
                        ListeningRankArtwork(song: nil, size: 42)
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.rankingBoard.test")) } action: {
                probe.card = $0
            }
        }
        .frame(width: width, alignment: .topLeading)
        .coordinateSpace(.named("home.rankingBoard.test"))
    }
}

/// 宽屏的整块:真实的领奖台,右边是第四名起分列横着翻的名次卡。
private struct ColumnBoardHarness: View {
    let width: CGFloat
    let last: Int
    let probe: BoardProbe
    var typeSize = DynamicTypeSize.large

    var body: some View {
        ListeningRankBoardLayout(
            prefersSideBySide: true, minimumColumnWidth: ListeningRankRowsLayout.minimumColumnWidth(for: typeSize)
        ) {
            ListeningRankPodium(count: 3) { place in
                ListeningRankPodiumColumn(place: place, tintSong: nil) {
                    ListeningRankPodiumHeadline(
                        place: place, title: "Track \(place)", subtitle: "Fixture Artist", playCount: 24 - place, trend: nil
                    ) { size in
                        ListeningRankArtwork(song: nil, size: size)
                    }
                }
            }
            .frame(maxWidth: 360)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.rankingBoard.test")) } action: {
                probe.podium = $0
            }

            ListeningRankRows(ids: (4...last).map(String.init), inColumns: true) {
                ForEach((4...last).map(String.init), id: \.self) { place in
                    Text("Track \(place)").frame(maxWidth: .infinity).frame(height: 60)
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.rankingBoard.test")) } action: {
                probe.card = $0
            }
        }
        .frame(width: width, alignment: .topLeading)
        .coordinateSpace(.named("home.rankingBoard.test"))
    }
}
