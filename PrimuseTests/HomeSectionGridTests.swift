import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 首页网格(`HomeSectionGrid`)在真实 SwiftUI 里排几列、摆几格,开合时格子还是不是原来那几个。
@MainActor
final class HomeSectionGridTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        try await super.tearDown()
    }

    /// 占到整行时按整行的宽度排,半栏里和手机上一样多;系统排出来的和 `HomeGridPolicy` 算的是同一个数。
    func testColumnsFollowTheWidthTheGridReallyGets() async throws {
        let probe = GridProbe(section: .recentlyAdded, canvas: .wide, width: 827)
        try await host(probe)
        XCTAssertEqual(probe.columnCount, 5)
        let sections: [HomeSectionKind] = [.recentlyAdded, .recentlyAddedSongs, .musicVideos, .quickAccess, .topArtists]
        // iPad 的几档:整行、开着侧边栏的半栏(收藏在那里固定三列)、再回到整行。
        let canvases: [(HomeGridCanvas, Double)] = [
            (.narrow, 350), (.narrow, 426), (.wide, 827), (.wide, 766), (.wide, 393.5), (.wide, 363),
            (.compactHeight, 734), (.pad, 1140), (.pad, 369), (.pad, 766),
        ]
        for section in sections {
            for (canvas, width) in canvases {
                probe.section = section
                probe.canvas = canvas
                probe.width = CGFloat(width)
                try await settle(milliseconds: 100)
                let tracks = HomeGridPolicy.tracks(for: section, on: canvas, coverWidth: 140)
                let label = "\(section.rawValue) \(canvas.rawValue) \(width)"
                XCTAssertEqual(probe.columnCount, tracks.columnCount(width: width), label)
                XCTAssertEqual(Double(probe.cellWidth), tracks.cellWidth(width: width), accuracy: 1, label)
            }
        }
    }

    /// 开合时是同一面网格、同样的格子重新分列,不拆了重建;宽的时候把最后一行补满,合上回到原来那几张。
    func testFoldingKeepsTheSameCellsAndFillsTheLastRow() async throws {
        let probe = GridProbe(section: .recentlyAdded, canvas: .narrow, width: 426)
        try await host(probe)
        XCTAssertEqual(probe.columnCount, 2)
        XCTAssertEqual(probe.frames.count, 6)
        let before = probe.tokens

        probe.canvas = .wide
        probe.width = 827
        try await settle()
        XCTAssertEqual(probe.columnCount, 5)
        XCTAssertEqual(probe.frames.count, 10, "五列里放六张,第二行只有一张")
        for id in 0..<6 {
            XCTAssertEqual(probe.tokens[id], before[id], "第 \(id) 张换了列数就被重建了")
        }

        probe.canvas = .narrow
        probe.width = 426
        try await settle()
        XCTAssertEqual(probe.columnCount, 2)
        XCTAssertEqual(probe.frames.count, 6)
        for id in 0..<6 {
            XCTAssertEqual(probe.tokens[id], before[id], "第 \(id) 张换了列数就被重建了")
        }
    }

    /// 用户调过条目数的,宽窄都照调的摆,不替他补。
    func testChosenItemCountIsKeptOnEveryCanvas() async throws {
        let probe = GridProbe(section: .recentlyAdded, canvas: .wide, width: 827)
        probe.chosenCount = 7
        try await host(probe)
        XCTAssertEqual(probe.columnCount, 5)
        XCTAssertEqual(probe.frames.count, 7)
    }

    /// 「MV」点一支从它起连着放的,就是和它一起摆出来的那几支:手机上还是原来那十支,宽画布上连同补满最后一行的几支;
    /// 多挑来备着、没摆出来的不排进去。
    func testMusicVideosQueueExactlyTheOnesOnScreen() async throws {
        let shown = HomeSectionLayoutPolicy.defaultItemCount(for: .musicVideos)
        XCTAssertEqual(HomeMusicVideoPicks.limit(shown: shown, style: .carousel, isChosen: false), shown)
        XCTAssertEqual(HomeMusicVideoPicks.limit(shown: shown, style: .list, isChosen: false), shown)
        XCTAssertEqual(HomeMusicVideoPicks.limit(shown: 7, style: .grid, isChosen: true), 7)

        let probe = GridProbe(section: .musicVideos, canvas: .narrow, width: 426)
        probe.baseCount = shown
        probe.itemCount = HomeMusicVideoPicks.limit(shown: shown, style: .grid, isChosen: false)
        try await host(probe)
        // 外屏、Duo 内屏整行与半栏、iPad 整行。
        for (canvas, width, expected) in [
            (.narrow, 426, 10), (.wide, 827, 12), (.wide, 393.5, 10), (.pad, 1140, 12),
        ] as [(HomeGridCanvas, CGFloat, Int)] {
            probe.canvas = canvas
            probe.width = width
            try await settle()
            XCTAssertEqual(probe.frames.count, expected, "\(canvas) \(width)")
            XCTAssertEqual(probe.handedOver, Array(0..<expected), "\(canvas) \(width):排进去的和摆出来的不是同一些")
        }
    }

    /// 编辑框里的内容和首页上一样宽:占半栏的画成半栏,铺成网格的整行区块把编辑框占掉的那一圈补回来。
    func testEditorPreviewIsAsWideAsTheHomePage() {
        for canvas in [867, 806, 951, 1180] as [CGFloat] {
            let framed = HomeEditorBlockMetrics.contentWidth(canvasWidth: canvas, editorMode: true)
            let half = HomeEditorBlockMetrics.previewMargin(canvasWidth: canvas, isHalf: true, isGrid: true)
            XCTAssertEqual(framed - 2 * half, canvas / 2, accuracy: 0.01)
            let full = HomeEditorBlockMetrics.previewMargin(canvasWidth: canvas, isHalf: false, isGrid: true)
            XCTAssertEqual(framed - 2 * full, canvas, accuracy: 0.01)
            // 编辑条按这个宽度算条目数:区块左右各留 20,收藏的底板里面再各留 14。
            XCTAssertEqual(HomeEditorBlockMetrics.gridWidth(for: .recentlyAdded, canvasWidth: canvas, isHalf: false), canvas - 40)
            XCTAssertEqual(HomeEditorBlockMetrics.gridWidth(for: .recentlyAdded, canvasWidth: canvas, isHalf: true), canvas / 2 - 40)
            XCTAssertEqual(HomeEditorBlockMetrics.gridWidth(for: .quickAccess, canvasWidth: canvas, isHalf: false), canvas - 68)
        }
        XCTAssertEqual(HomeEditorBlockMetrics.gridWidth(for: .recentlyAdded, canvasWidth: 0, isHalf: true), 0)
        // 横滑的整行区块留在编辑框里,卡片不画到虚线外面。
        XCTAssertEqual(HomeEditorBlockMetrics.previewMargin(canvasWidth: 867, isHalf: false, isGrid: false), 0)
        XCTAssertEqual(HomeEditorBlockMetrics.previewMargin(canvasWidth: 0, isHalf: true, isGrid: true), 0)
    }

    private func host(_ probe: GridProbe) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1200, height: 1600)
        window.rootViewController = UIHostingController(rootView: GridHarness(probe: probe))
        window.isHidden = false
        self.window = window
        try await settle()
    }

    private func settle(milliseconds: Int = 200) async throws {
        window?.rootViewController?.view.setNeedsLayout()
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(milliseconds))
    }
}

@MainActor
@Observable
private final class GridProbe {
    var section: HomeSectionKind
    var canvas: HomeGridCanvas
    var width: CGFloat
    var chosenCount: Int?
    var baseCount = 6
    var itemCount = 40
    @ObservationIgnored var frames: [Int: CGRect] = [:]
    /// 第一格拿到的「一起摆出来的那几项」。
    @ObservationIgnored var handedOver: [Int] = []
    /// 每一格出现过的几份状态。拆了重建的话会多出一份。
    @ObservationIgnored var tokens: [Int: Set<UUID>] = [:]

    init(section: HomeSectionKind, canvas: HomeGridCanvas, width: CGFloat) {
        self.section = section
        self.canvas = canvas
        self.width = width
    }
}

extension GridProbe {
    fileprivate var columnCount: Int { Set(frames.values.map { $0.minX.rounded() }).count }
    fileprivate var cellWidth: CGFloat { frames[0]?.width ?? 0 }
}

private struct GridItemFixture: Identifiable {
    let id: Int
}

private struct GridHarness: View {
    let probe: GridProbe

    var body: some View {
        ScrollView {
            HomeSectionGrid(
                section: probe.section, items: (0..<probe.itemCount).map(GridItemFixture.init(id:)),
                chosenCount: probe.chosenCount, baseCount: probe.baseCount, rowSpacing: 20
            ) { item, shown in
                GridCellFixture(id: item.id, shown: shown.map(\.id), probe: probe)
            }
            .frame(width: probe.width)
            .coordinateSpace(.named("home.sectionGrid.test"))
            .environment(\.homeGridCanvas, probe.canvas)
            .environment(\.homeCoverCardWidth, 140)
        }
    }
}

private struct GridCellFixture: View {
    let id: Int
    let shown: [Int]
    let probe: GridProbe
    @State private var token = UUID()

    var body: some View {
        Color.red
            .aspectRatio(1, contentMode: .fit)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.sectionGrid.test")) } action: {
                probe.frames[id] = $0
            }
            .onChange(of: shown, initial: true) { _, shown in
                if id == 0 { probe.handedOver = shown }
            }
            .onAppear { probe.tokens[id, default: []].insert(token) }
            .onDisappear { probe.frames[id] = nil }
    }
}
