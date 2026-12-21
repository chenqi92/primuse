#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 宽画布首页排布(`HomeWideBandsLayout`)在真实 SwiftUI 里的摆放。
///
/// 整行 / 半栏的标记要打在排布容器的直接子视图上:默认首页由 `HomeStagedSections` 在每块那一层打,
/// 自由排版画布打在每个区块视图外面。打在区块内容里、外面再隔一层带量尺寸修饰符的套子时,排布容器读不到。
@MainActor
final class HomeWideBandsLayoutTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    func testPhoneSectionsSkipEmptyRowsAndKeepSpacingBetweenVisibleBlocks() async throws {
        let probe = BandsProbe()
        let blocks = [
            BandsBlock(section: .startListening, height: 100, isFull: nil),
            BandsBlock(section: .albumPick, height: 0, isFull: nil),
            BandsBlock(section: .radio, height: 80, isFull: nil),
        ]
        try await host(ScrollView {
            HomePhoneSections(sections: blocks.map(\.section)) { section in
                if let block = blocks.first(where: { $0.section == section }) {
                    BandsBlockView(block: block, probe: probe)
                }
            }
            .coordinateSpace(.named("home.wideBands.test"))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe.containerHeight = $0 }
        })
        XCTAssertEqual(probe.frames["startListening"]?.minY, 0)
        XCTAssertEqual(probe.frames["radio"]?.minY, 124)
        XCTAssertEqual(probe.containerHeight, 204)
    }

    func testPhoneSectionCanOpenAndReturnFromAllIntents() async throws {
        let probe = BandsProbe()
        let services = AppServices.shared
        try await host(NavigationStack {
            ScrollView {
                HomePhoneSections(sections: [.startListening]) { _ in
                    PhoneSectionLink(probe: probe)
                }
            }
        }
        .environment(services.musicLibrary)
        .environment(services.playerService)
        .environment(services.sourceManager))
        func navigation(in controller: UIViewController) -> UINavigationController? {
            if let nav = controller as? UINavigationController { return nav }
            return controller.children.lazy.compactMap { navigation(in: $0) }.first
        }
        let root = try XCTUnwrap(window?.rootViewController)
        let nav = try XCTUnwrap(navigation(in: root))
        let depth = nav.viewControllers.count
        let routes = try XCTUnwrap(probe.routes)
        routes.allIntents.wrappedValue = true
        try await Task.sleep(for: .milliseconds(750))
        XCTAssertEqual(nav.viewControllers.count, depth + 1)
        routes.allIntents.wrappedValue = false
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(nav.viewControllers.count, depth)
    }

    func testStagedHomeSectionsStackFullRowsAndPairHalfRuns() async throws {
        let probe = BandsProbe()
        try await host(StagedBandsHarness(probe: probe, blocks: [
            BandsBlock(section: .continueSpaces, height: 100, isFull: true),
            BandsBlock(section: .startListening, height: 200, isFull: false),
            BandsBlock(section: .albumPick, height: 120, isFull: false),
            BandsBlock(section: .continueListening, height: 60, isFull: false),
            BandsBlock(section: .radio, height: 80, isFull: true),
        ]))
        XCTAssertEqual(probe.frames["continueSpaces"], CGRect(x: 0, y: 0, width: 1000, height: 100))
        // 半栏一段从 110 开始:200 在左栏,120 在右栏,60 进较矮的右栏。
        XCTAssertEqual(probe.frames["startListening"], CGRect(x: 0, y: 110, width: 500, height: 200))
        XCTAssertEqual(probe.frames["albumPick"], CGRect(x: 500, y: 110, width: 500, height: 120))
        XCTAssertEqual(probe.frames["continueListening"], CGRect(x: 500, y: 240, width: 500, height: 60))
        // 下一块整行从较长的左栏(到 310)下面接着排。
        XCTAssertEqual(probe.frames["radio"], CGRect(x: 0, y: 320, width: 1000, height: 80))
        XCTAssertEqual(probe.containerHeight, 400)
    }

    func testStagedLoneHalfSectionTakesAFullRowAndEmptySectionsTakeNoSpace() async throws {
        let probe = BandsProbe()
        try await host(StagedBandsHarness(probe: probe, blocks: [
            BandsBlock(section: .continueSpaces, height: 100, isFull: true),
            BandsBlock(section: .startListening, height: 0, isFull: false),
            BandsBlock(section: .albumPick, height: 50, isFull: false),
            BandsBlock(section: .radio, height: 70, isFull: true),
        ]))
        XCTAssertEqual(probe.frames["albumPick"], CGRect(x: 0, y: 110, width: 1000, height: 50))
        XCTAssertEqual(probe.frames["radio"], CGRect(x: 0, y: 170, width: 1000, height: 70))
        XCTAssertEqual(probe.containerHeight, 240)
    }

    func testMarksOutsideEachBlockViewAreRead() async throws {
        // 自由排版画布的写法:标记打在每个区块视图外面,区块视图里面自己再挂修饰符。
        let probe = BandsProbe()
        try await host(DirectBandsHarness(probe: probe, blocks: [
            BandsBlock(section: .continueSpaces, height: 100, isFull: true),
            BandsBlock(section: .startListening, height: 200, isFull: false),
            BandsBlock(section: .albumPick, height: 120, isFull: false),
        ]))
        XCTAssertEqual(probe.frames["continueSpaces"], CGRect(x: 0, y: 0, width: 1000, height: 100))
        XCTAssertEqual(probe.frames["startListening"], CGRect(x: 0, y: 110, width: 500, height: 200))
        XCTAssertEqual(probe.frames["albumPick"], CGRect(x: 500, y: 110, width: 500, height: 120))
    }

    func testUnmarkedBlocksFollowTheLayoutDefault() async throws {
        // 加载骨架不标占位,传 `unmarkedIsFull: false` 就是旧版两栏。
        let probe = BandsProbe()
        try await host(DirectBandsHarness(probe: probe, blocks: [
            BandsBlock(section: .continueSpaces, height: 100, isFull: nil),
            BandsBlock(section: .startListening, height: 60, isFull: nil),
        ], unmarkedIsFull: false))
        XCTAssertEqual(probe.frames["continueSpaces"], CGRect(x: 0, y: 0, width: 500, height: 100))
        XCTAssertEqual(probe.frames["startListening"], CGRect(x: 500, y: 0, width: 500, height: 60))
    }

    func testDefaultHomeWideSettingsTravelWithTheOtherLayoutSettings() {
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(HomeWideArrangement.storageKey))
        XCTAssertTrue(InterfaceLayoutSync.keys.contains(HomeWideSpanOverrides.storageKey))
    }

    func testStartListeningPreviewMatchesGridWidthWithAndWithoutANeighbor() async throws {
        let paired = BandsProbe()
        let alone = BandsProbe()
        try await host(VStack {
            ListeningPreviewHarness(probe: paired, rankingHeight: 60)
            ListeningPreviewHarness(probe: alone, rankingHeight: 0)
        })

        for (probe, expectedWidth, columns, lead, count) in [
            (paired, CGFloat(376), 2, ListeningIntentLeadPlacement.fullRow, 4),
            (alone, CGFloat(792), 5, ListeningIntentLeadPlacement.block, 6)
        ] {
            let actual = try XCTUnwrap(probe.frames["home"])
            let preview = try XCTUnwrap(probe.frames["editor"])
            XCTAssertEqual(actual.width, expectedWidth, accuracy: 0.5)
            XCTAssertEqual(preview.width, actual.width, accuracy: 0.5)
            XCTAssertEqual(preview.midX, 416, accuracy: 0.5)
            let rendered = ListeningIntentShelfPolicy.gridColumns(width: preview.width, spacing: 8, narrowColumns: 2)
            XCTAssertEqual(rendered, columns)
            let placement = ListeningIntentShelfPolicy.leadPlacement(columns: rendered, otherTiles: 31)
            XCTAssertEqual(placement, lead)
            XCTAssertEqual(ListeningIntentShelfPolicy.collapsedGridCount(
                limit: 6, columns: rendered, available: 31, lead: placement
            ), count)
        }
    }

    func testStartListeningPreviewRespectsStoredSpansAndIndependentStyleSettings() {
        var layout = HomeSectionLayoutConfiguration()
        layout.setColumnCount(3, for: .startListening)
        layout.setItemCount(11, for: .startListening)
        layout.setStyle(.carousel, for: .startListening)
        layout.setRowCount(2, for: .startListening)
        layout = .decode(layout.encoded())
        XCTAssertEqual(StartListeningShelf.Arrangement.home(layout, isCompactHeight: false), .carousel(rows: 2, limit: 11))
        XCTAssertEqual(StartListeningShelf.Arrangement.home(layout, isCompactHeight: true), .carousel(rows: 1, limit: 11))

        func preview(_ arrangement: HomeWideArrangement, _ span: HomeWideSpan) -> StartListeningPreviewMetrics {
            let overrides = HomeWideSpanOverrides(spans: [HomeSectionKind.startListening.rawValue: span])
            let sections = [HomeSectionKind.listeningRanking, .startListening].map { section in
                HomeEditorContentSection(section: section, isFull: HomeWideArrangementPolicy.isFullSpan(
                    section, style: layout.style(for: section), overrides: .decode(overrides.encoded()), arrangement: arrangement
                ))
            }
            return StartListeningPreviewMetrics(
                canvasWidth: 832, halfWidth: HomeEditorContentSection.startListeningUsesHalfWidth(sections),
                style: layout.style(for: .startListening)
            )
        }

        XCTAssertEqual(preview(.automatic, .automatic).margin, 0)
        XCTAssertGreaterThan(preview(.automatic, .half).margin, 0)
        layout.setStyle(.grid, for: .startListening)
        layout = .decode(layout.encoded())
        XCTAssertEqual(StartListeningShelf.Arrangement.home(layout, isCompactHeight: false), .grid(limit: 11, narrowColumns: 3))
        // 网格默认也占整行，与预览一样；改成半栏或「全部两栏」时才按半栏宽度给列数。
        XCTAssertEqual(preview(.automatic, .automatic).margin, 0)
        XCTAssertFalse(preview(.automatic, .automatic).followsPickedColumns)
        XCTAssertTrue(preview(.automatic, .half).followsPickedColumns)
        XCTAssertTrue(preview(.twoColumns, .automatic).followsPickedColumns)
        XCTAssertFalse(preview(.twoColumns, .full).followsPickedColumns)
        XCTAssertFalse(preview(.fullWidth, .automatic).followsPickedColumns)
        layout.setStyle(.carousel, for: .startListening)
        XCTAssertEqual(StartListeningShelf.Arrangement.home(.decode(layout.encoded()), isCompactHeight: false), .carousel(rows: 2, limit: 11))
    }

    private func host(_ view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1000, height: 1400)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        self.window = window
        window.rootViewController?.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
    }
}

@MainActor
@Observable
private final class BandsProbe {
    var frames: [String: CGRect] = [:]
    var containerHeight: CGFloat = 0
    @ObservationIgnored var routes: HomeSectionNavigation?
}

private struct PhoneSectionLink: View {
    let probe: BandsProbe
    @Environment(\.homeSectionNavigation) private var routes

    var body: some View {
        Color.blue.frame(height: 100).onAppear { probe.routes = routes }
    }
}

/// 同一组内容同时放入首页和单栏编辑框。排行没内容时仍有编辑条，不能算作半栏邻居。
private struct ListeningPreviewHarness: View {
    let probe: BandsProbe
    let rankingHeight: CGFloat
    @State private var halfWidth = false

    var body: some View {
        let metrics = StartListeningPreviewMetrics(canvasWidth: 832, halfWidth: halfWidth, style: .grid)
        VStack {
            HomeWideBandsLayout(spacing: 24) {
                Color.gray.frame(height: rankingHeight).homeWideSpan(isFull: false)
                grid("home").padding(.horizontal, 20).homeWideSpan(isFull: false)
                Color.gray.frame(height: 20).homeWideSpan(isFull: true)
            }
            VStack {
                Color.gray.frame(height: 24)
                Color.gray.frame(height: rankingHeight).homeEditorContentSection(.listeningRanking, isFull: false)
                grid("editor")
                    .padding(.horizontal, metrics.horizontalInset)
                    .padding(.horizontal, metrics.margin)
                    .homeEditorContentSection(.startListening, isFull: false)
                Color.gray.frame(height: 20).homeEditorContentSection(.forYou, isFull: true)
            }
            .padding(.horizontal, HomeEditorBlockMetrics.horizontalInset)
            .onPreferenceChange(HomeEditorContentSection.self) {
                halfWidth = HomeEditorContentSection.startListeningUsesHalfWidth($0)
            }
        }
        .frame(width: 832)
        .coordinateSpace(.named("listening.preview"))
    }

    private func grid(_ id: String) -> some View {
        Color.red.frame(height: 80)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("listening.preview")) } action: {
                probe.frames[id] = $0
            }
    }
}

private struct BandsBlock: Identifiable {
    let section: HomeSectionKind
    let height: CGFloat
    /// nil:不标占位,听排布的默认。
    let isFull: Bool?

    var id: String { section.rawValue }
}

/// 一块区块的内容:固定高度,自己量出在排布容器里的位置。
private struct BandsBlockView: View {
    let block: BandsBlock
    let probe: BandsProbe

    var body: some View {
        Color.red
            .frame(height: block.height)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("home.wideBands.test")) } action: {
                probe.frames[block.id] = $0
            }
    }
}

/// 默认首页的写法:真实的 `HomeStagedSections`(每块套一层、量尺寸),整行 / 半栏经 `wideSpan` 给。
private struct StagedBandsHarness: View {
    let probe: BandsProbe
    let blocks: [BandsBlock]

    var body: some View {
        VStack(spacing: 0) {
            HomeStagedSections(
                layout: AnyLayout(HomeWideBandsLayout(spacing: 10)),
                sections: blocks.map(\.section),
                staging: HomeFaceStaging.Context(
                    face: "home.wideBands.test", scrollOffset: 0, viewportHeight: 0, canvasWidth: 1000, isEnabled: false
                ),
                wideSpan: { section in blocks.first { $0.section == section }?.isFull }
            ) { section in
                if let block = blocks.first(where: { $0.section == section }) {
                    BandsBlockView(block: block, probe: probe)
                }
            }
            .coordinateSpace(.named("home.wideBands.test"))
            .frame(width: 1000)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe.containerHeight = $0 }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 自由排版画布的写法:`ForEach` 里每个区块视图外面打标记。
private struct DirectBandsHarness: View {
    let probe: BandsProbe
    let blocks: [BandsBlock]
    var unmarkedIsFull = true

    var body: some View {
        VStack(spacing: 0) {
            HomeWideBandsLayout(spacing: 10, unmarkedIsFull: unmarkedIsFull) {
                ForEach(blocks) { block in
                    if let isFull = block.isFull {
                        BandsBlockView(block: block, probe: probe)
                            .homeWideSpan(isFull: isFull)
                    } else {
                        BandsBlockView(block: block, probe: probe)
                    }
                }
            }
            .coordinateSpace(.named("home.wideBands.test"))
            .frame(width: 1000)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { probe.containerHeight = $0 }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
#endif
