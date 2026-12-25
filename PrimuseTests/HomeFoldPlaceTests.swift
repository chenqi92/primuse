import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// iPhone Duo 开着首页开合:列数变了、整页变短了,页面还停在原来看的那一块;开了又合上,回到原来那一点。
@MainActor
final class HomeFoldPlaceTests: XCTestCase {
    private var window: UIWindow?
    private var owners: [String: HomeFoldPlaceKeeper.Owner] = [:]

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        owners = [:]
        try await super.tearDown()
    }

    private static let viewportHeight: CGFloat = 620

    /// 外屏:一栏往下叠。
    private let outer: [String: CGRect] = [
        "resume": CGRect(x: 0, y: 500, width: 466, height: 200),
        "albums": CGRect(x: 0, y: 724, width: 466, height: 900),
        "songs": CGRect(x: 0, y: 1648, width: 466, height: 300),
        "folders": CGRect(x: 0, y: 1972, width: 466, height: 260),
        "artists": CGRect(x: 0, y: 2256, width: 466, height: 700),
    ]
    /// 内屏:封面网格多排几列,歌曲和文件夹并排、顶边一样高。
    private let inner: [String: CGRect] = [
        "resume": CGRect(x: 0, y: 420, width: 867, height: 200),
        "albums": CGRect(x: 0, y: 644, width: 867, height: 420),
        "songs": CGRect(x: 0, y: 1088, width: 433, height: 300),
        "folders": CGRect(x: 433, y: 1088, width: 434, height: 240),
        "artists": CGRect(x: 0, y: 1412, width: 867, height: 320),
    ]

    private func report(_ frames: [String: CGRect], width: CGFloat, to keeper: HomeFoldPlaceKeeper) {
        for (id, frame) in frames {
            let owner = owners[id] ?? HomeFoldPlaceKeeper.Owner()
            owners[id] = owner
            keeper.record(id, .init(frame: frame, viewportWidth: width), owner: owner)
        }
    }

    private func viewport(_ y: CGFloat, width: CGFloat, bottomY: CGFloat = 5_000) -> HomeFoldPlaceKeeper.Viewport {
        .init(y: y, size: CGSize(width: width, height: Self.viewportHeight), bottomY: bottomY)
    }

    /// 开合一次:各块报出新位置,系统先把滚动位置收进新页面里,再照 `target` 滚过去。返回最后停在哪。
    private func fold(
        _ keeper: HomeFoldPlaceKeeper, from y: CGFloat, to frames: [String: CGRect], width: CGFloat
    ) -> CGFloat {
        let bottomY = (frames.values.map(\.maxY).max() ?? 0) + 16 - Self.viewportHeight
        report(frames, width: width, to: keeper)
        let clamped = min(y, bottomY)
        XCTAssertTrue(keeper.viewportChanged(to: viewport(clamped, width: width, bottomY: bottomY)))
        let landed = keeper.target() ?? clamped
        XCTAssertLessThanOrEqual(landed, bottomY, "滚过了头,底下会露出一截空白")
        XCTAssertFalse(keeper.viewportChanged(to: viewport(landed, width: width, bottomY: bottomY)))
        XCTAssertNil(keeper.target(), "已经停在那儿了")
        keeper.finishFold()
        return landed
    }

    /// 区块先报出新位置、滚动区后报:认的仍是展开之前看的那一块。
    func testKeepsTheSectionWhenTheSectionsReportFirst() {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        XCTAssertFalse(keeper.viewportChanged(to: viewport(1000, width: 466)))
        XCTAssertNil(keeper.target(), "没在开合,不去动页面")

        report(inner, width: 867, to: keeper)
        XCTAssertTrue(keeper.viewportChanged(to: viewport(1000, width: 867)))
        XCTAssertEqual(keeper.target(), 644)
        XCTAssertFalse(keeper.viewportChanged(to: viewport(644, width: 867)))
        XCTAssertNil(keeper.target(), "已经停在那儿了")
        keeper.finishFold()
        XCTAssertNil(keeper.target())
    }

    /// 反过来滚动区先报,结果一样。
    func testKeepsTheSectionWhenTheViewportReportsFirst() {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(1000, width: 466))
        XCTAssertTrue(keeper.viewportChanged(to: viewport(1000, width: 867)))
        report(inner, width: 867, to: keeper)
        XCTAssertEqual(keeper.target(), 644)
    }

    /// 展开看一眼又合上,中间没滑过:回到原来那一块的原来那一点。展开后只记得停在哪儿的话,右栏的那一块会被认成
    /// 左栏的,看到网格深处的会退回它的顶上。
    func testOpeningAndClosingWithoutScrollingReturnsToTheSamePoint() {
        let starts: [(y: CGFloat, section: String)] = [
            (480, "顶部封面还露着"), (560, "接着听"), (670, "上一块只剩一条边"), (1000, "专辑"), (1264, "专辑网格六成深"),
            (1700, "歌曲,展开后在左栏"), (2080, "文件夹,展开后在右栏"), (2340, "艺人"),
        ]
        for start in starts {
            let keeper = HomeFoldPlaceKeeper()
            report(outer, width: 466, to: keeper)
            _ = keeper.viewportChanged(to: viewport(start.y, width: 466))
            var y = start.y
            // 来回开合几次也不会一点点挪走。
            for _ in 0..<3 {
                let opened = fold(keeper, from: y, to: inner, width: 867)
                y = fold(keeper, from: opened, to: outer, width: 466)
                XCTAssertEqual(y, start.y, accuracy: 0.5, start.section)
            }
        }
    }

    /// 展开以后自己滑到了别处,合上时照新看的那一处,不回到老地方。
    func testScrollingWhileOpenStartsFromTheNewPlace() {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(2080, width: 466))
        XCTAssertEqual(fold(keeper, from: 2080, to: inner, width: 867), 1088, "文件夹那一块从顶边看起")
        _ = keeper.viewportChanged(to: viewport(700, width: 867))
        // 内屏上看到专辑那一块的 (700 − 644) / 420 处,外屏上它有 900 高。
        XCTAssertEqual(fold(keeper, from: 700, to: outer, width: 466), 724 + 900 * (700 - 644) / 420, accuracy: 0.5)
    }

    /// 内屏那一页短,滚不到那一块的顶边:停在底上,不滚过头;合上照样回到原来那一点。
    func testShortUnfoldedPageStopsAtItsBottomAndStillComesBack() {
        var short = inner
        short["artists"] = CGRect(x: 0, y: 1412, width: 867, height: 160)
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(2080, width: 466))
        let opened = fold(keeper, from: 2080, to: short, width: 867)
        XCTAssertEqual(opened, 1412 + 160 + 16 - Self.viewportHeight)
        XCTAssertEqual(fold(keeper, from: opened, to: outer, width: 466), 2080, accuracy: 0.5)
    }

    /// 和上一次要求的位置一模一样时系统不会再滚。来回开合时每次合上要求的都是同一处,差一点点才真的滚过去。
    func testRepeatedRequestForTheSamePlaceIsNeverIdentical() throws {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(2340, width: 466))
        var requests: [CGFloat] = []
        for _ in 0..<3 {
            report(inner, width: 867, to: keeper)
            // 内屏那一页短,系统已经把位置收到底上,不用再滚。
            _ = keeper.viewportChanged(to: viewport(1128, width: 867, bottomY: 1128))
            XCTAssertNil(keeper.target())
            keeper.finishFold()
            report(outer, width: 466, to: keeper)
            _ = keeper.viewportChanged(to: viewport(1128, width: 466))
            let request = try XCTUnwrap(keeper.target())
            XCTAssertEqual(request, 2340, accuracy: 0.1)
            XCTAssertNotEqual(request, requests.last)
            requests.append(request)
            _ = keeper.viewportChanged(to: viewport(request, width: 466))
            keeper.finishFold()
        }
    }

    /// 区块滑到新位置的动画里高度还会变:落定后照最后的位置再校正一次;人已经自己滑走了就不拽回来。
    func testCorrectsAfterTheLayoutSettlesButNeverFightsTheReader() {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(1000, width: 466))
        report(inner, width: 867, to: keeper)
        _ = keeper.viewportChanged(to: viewport(1000, width: 867))
        XCTAssertEqual(keeper.target(), 644)
        _ = keeper.viewportChanged(to: viewport(644, width: 867))
        report(["albums": CGRect(x: 0, y: 700, width: 867, height: 420)], width: 867, to: keeper)
        XCTAssertEqual(keeper.target(), 700)
        _ = keeper.viewportChanged(to: viewport(1100, width: 867))
        XCTAssertNil(keeper.target(), "放回去以后人又滑了")
    }

    /// 停在顶上时开合,照样停在顶上。之后滑过了,下一次开合重新认。
    func testStaysAtTheTopAndStartsOverNextTime() {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(0, width: 466))
        report(inner, width: 867, to: keeper)
        XCTAssertTrue(keeper.viewportChanged(to: viewport(0, width: 867)))
        XCTAssertNil(keeper.target())
        keeper.finishFold()

        _ = keeper.viewportChanged(to: viewport(800, width: 867))
        report(outer, width: 466, to: keeper)
        XCTAssertTrue(keeper.viewportChanged(to: viewport(800, width: 466)))
        // 内屏上看到专辑那一块的 (800 − 644) / 420 处,外屏上它有 900 高。
        XCTAssertEqual(keeper.target() ?? 0, 724 + 900 * (800 - 644) / 420, accuracy: 0.5)
    }

    /// 区块关掉了、换到别的分类了,它报过的位置不再算数。
    func testForgetsSectionsThatAreGone() {
        let keeper = HomeFoldPlaceKeeper()
        report(outer, width: 466, to: keeper)
        _ = keeper.viewportChanged(to: viewport(1000, width: 466))
        report(inner, width: 867, to: keeper)
        _ = keeper.viewportChanged(to: viewport(1000, width: 867))
        owners["albums"] = nil
        XCTAssertNil(keeper.target(), "专辑那一块已经拆掉了,留在现在的地方")
    }

    /// 真实的滚动区:从外屏的宽度换到内屏的宽度,再换回来。中间没滑过,回到原来那一点;深处的、展开后在右栏的也一样。
    func testScrollViewComesBackToTheSamePoint() async throws {
        for (start, section) in [(1000, "albums"), (1264, "albums"), (2080, "folders")] as [(CGFloat, String)] {
            let probe = FoldProbe()
            let scroll = try await mountHarness(probe)
            try await scrollByHand(scroll, to: start)

            try await resize(to: 867)
            XCTAssertTrue(Self.scrollView(in: window?.rootViewController?.view) === scroll, "开合时滚动区不能重建")
            let opened = try XCTUnwrap(probe.frames[section])
            XCTAssertEqual(opened.minX, section == "folders" ? 433.5 : 0, accuracy: 1, section)
            XCTAssertEqual(Self.position(of: scroll), opened.minY, accuracy: 2, section)

            try await resize(to: 466)
            XCTAssertEqual(Self.position(of: scroll), start, accuracy: 2, section)
        }
    }

    /// 停在外屏那一页的底上来回开合两次。内屏那一页短,系统把位置收到它的底上,没有用到 `scrollTo`;第二次合上时
    /// 要求的位置和第一次合上时一模一样,也得真的滚回去。上下各有一条留白,和真首页的标题栏、标签栏一样。
    func testScrollViewComesBackToTheBottomEveryTime() async throws {
        let scroll = try await mountHarness(FoldProbe())
        let bottom = Self.bottom(of: scroll)
        try await scrollByHand(scroll, to: bottom)
        for round in 1...2 {
            try await resize(to: 867)
            XCTAssertLessThanOrEqual(Self.position(of: scroll), Self.bottom(of: scroll) + 1, "第 \(round) 次展开滚过了头")
            XCTAssertLessThan(Self.position(of: scroll), bottom - 100, "内屏那一页没有这么长")
            try await resize(to: 466)
            XCTAssertEqual(Self.position(of: scroll), bottom, accuracy: 2, "第 \(round) 次合上没有回到底上")
        }
    }

    private func mountHarness(_ probe: FoldProbe) async throws -> UIScrollView {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let host = UIHostingController(rootView: FoldHarness(probe: probe))
        host.safeAreaRegions = []
        self.window?.isHidden = true
        let window = UIWindow(windowScene: scene)
        self.window = window
        window.frame = CGRect(x: 0, y: 0, width: 466, height: 744)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(probe.frames["albums"]?.minY ?? 0, 724, accuracy: 1)
        XCTAssertEqual(probe.frames["folders"]?.minY ?? 0, 1972, accuracy: 1)
        return try XCTUnwrap(Self.scrollView(in: host.view))
    }

    private func scrollByHand(_ scroll: UIScrollView, to y: CGFloat) async throws {
        scroll.setContentOffset(CGPoint(x: 0, y: y - scroll.adjustedContentInset.top), animated: false)
        try await Task.sleep(for: .milliseconds(200))
    }

    private func resize(to width: CGFloat) async throws {
        window?.frame.size.width = width
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(1_000))
    }

    private static func position(of scroll: UIScrollView) -> CGFloat {
        scroll.contentOffset.y + scroll.adjustedContentInset.top
    }

    private static func bottom(of scroll: UIScrollView) -> CGFloat {
        let insets = scroll.adjustedContentInset
        return scroll.contentSize.height + insets.top + insets.bottom - scroll.bounds.height
    }

    private static func scrollView(in view: UIView?) -> UIScrollView? {
        guard let view else { return nil }
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
}

@MainActor
private final class FoldProbe {
    var frames: [String: CGRect] = [:]
}

/// 首页的写法:每块挂 `homeFoldSlot`,滚动内容带坐标系,滚动区上下让出标题栏和标签栏,外面套 `HomeFoldPlaceKeeping`,
/// 宽的时候换成 `HomeWideBandsLayout`,半栏的两两并排。块的高度跟着宽度走,和真首页一样在同一轮排版里变。
private struct FoldHarness: View {
    let probe: FoldProbe
    @State private var keeper = HomeFoldPlaceKeeper()
    @State private var position = ScrollPosition(edge: .top)

    private struct Block: Identifiable {
        let id: String
        let outer: CGFloat
        let inner: CGFloat
        var isFull = true
    }

    private static let blocks = [
        Block(id: "resume", outer: 200, inner: 120),
        Block(id: "albums", outer: 900, inner: 420),
        Block(id: "songs", outer: 300, inner: 300, isFull: false),
        Block(id: "folders", outer: 260, inner: 240, isFull: false),
        Block(id: "artists", outer: 900, inner: 900),
    ]

    var body: some View {
        GeometryReader { proxy in
            let isWide = proxy.size.width > 700
            let layout = isWide
                ? AnyLayout(HomeWideBandsLayout(spacing: 24))
                : AnyLayout(HomeSingleColumnSectionsLayout(spacing: 24))
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Color.gray.frame(height: 476)
                    layout {
                        ForEach(Self.blocks) { block in
                            Color.red
                                .frame(height: isWide ? block.inner : block.outer)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(HomeFaceStaging.contentSpace)) } action: {
                                    probe.frames[block.id] = $0
                                }
                                .homeFoldSlot(block.id)
                                .homeWideSpan(isFull: block.isFull)
                        }
                    }
                }
                .modifier(HomeScrollContentSpace(bottomPadding: 16))
            }
            .safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: 44) }
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 80) }
            .modifier(HomeFoldPlaceKeeping(keeper: keeper, position: $position, isEnabled: true))
        }
    }
}
