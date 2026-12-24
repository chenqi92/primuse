#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class HomeHeroCardLayoutTests: XCTestCase {
    /// 界面编辑里封面墙外面多一圈编辑框,给它的地方比画布窄:卡片跟着变窄,不把外面撑宽。
    /// 撑宽了量到的画布会跟着变宽,一路撑到宽度上限,编辑页别的区块只剩一条条空白。
    func testCoverWallCardFollowsTheWidthItIsGiven() {
        for canvas in [CGFloat(375), 430, 834] {
            let available = HomeEditorBlockMetrics.contentWidth(canvasWidth: canvas, editorMode: true)
            XCTAssertEqual(available, canvas - 2 * HomeEditorBlockMetrics.horizontalInset)
            XCTAssertEqual(HomeEditorBlockMetrics.contentWidth(canvasWidth: canvas, editorMode: false), canvas)

            // 卡片按整块画布算尺寸,再放进编辑框里:旧写法(固定宽度)会量出 canvas 那么宽。
            let canvasMetrics = HomeHeroCoverWallMetrics(viewportWidth: canvas)
            XCTAssertEqual(width(of: card(canvasMetrics), in: available), available, accuracy: 0.5, "\(canvas)")
            XCTAssertEqual(width(of: card(canvasMetrics), in: 4000), canvasMetrics.cardWidth + 40, accuracy: 0.5)

            // 编辑页按编辑框里面的宽度算,正好放下;占位和卡片同一个外框。
            let editorMetrics = HomeHeroCoverWallMetrics(viewportWidth: available)
            XCTAssertEqual(width(of: card(editorMetrics), in: available), available, accuracy: 0.5)
            XCTAssertEqual(width(of: HomeHeroCoverWallSkeleton(metrics: editorMetrics), in: available), available, accuracy: 0.5)
            XCTAssertLessThanOrEqual(width(of: HomeHeroCoverWallSkeleton(metrics: canvasMetrics), in: available), available + 0.5)
        }
    }

    /// 滚到第几张是拿滚动位置除以这个距离算的:画布刚建出来还极窄时它也不能是零。
    func testCarouselStepIsNeverZero() {
        for width in stride(from: CGFloat(0), through: 1_400, by: 1) {
            for height in [nil, CGFloat(0), 200, 390] {
                let metrics = HomeHeroCarouselMetrics(viewportWidth: width, compactCanvasHeight: height)
                XCTAssertGreaterThanOrEqual(metrics.step, 1, "width \(width), height \(String(describing: height))")
                XCTAssertGreaterThanOrEqual(metrics.cardSide, 0)
            }
        }
        XCTAssertEqual(HomeHeroCarouselMetrics(viewportWidth: 390).step, 109)
    }

    /// 歌曲集合卡「自动」铺四格;「首曲封面」只铺这一组第一首的封面;推荐专辑卡只有选了四格拼贴才拼。
    func testFirstSongCoverShowsOnlyTheFirstSongsArtwork() throws {
        XCTAssertEqual(HomeHeroCoverStyle.automatic.artworkCount(isSongCollection: true), 4)
        XCTAssertEqual(HomeHeroCoverStyle.firstSong.artworkCount(isSongCollection: true), 1)
        XCTAssertEqual(HomeHeroCoverStyle.collage.artworkCount(isSongCollection: true), 4)
        XCTAssertEqual(HomeHeroCoverStyle.automatic.artworkCount(isSongCollection: false), 1)
        XCTAssertEqual(HomeHeroCoverStyle.firstSong.artworkCount(isSongCollection: false), 1)
        XCTAssertEqual(HomeHeroCoverStyle.collage.artworkCount(isSongCollection: false), 4)
        XCTAssertEqual(HomeHeroCoverStyle.allCases, [.automatic, .firstSong, .collage, .photo, .hidden])

        // 已经存下的选项照旧读得回来,新选项存得住。
        for raw in ["automatic", "collage", "photo", "hidden"] {
            XCTAssertEqual(HomeHeroCoverStyle(rawValue: raw)?.rawValue, raw)
        }
        var appearances = HomeHeroCardAppearances()
        appearances.medium.cover = .firstSong
        let data = try PropertyListEncoder().encode(appearances)
        let restored = try PropertyListDecoder().decode(HomeHeroCardAppearances.self, from: data)
        XCTAssertEqual(restored.medium.cover, .firstSong)
        XCTAssertEqual(restored.large.cover, .automatic)
    }

    /// 首页画布量的是滚动区的宽度。滚动区里哪块内容按画布算宽度、又比给它的地方宽(1.15.0(139) 的编辑页封面墙),
    /// 量到的画布就跟着变宽,一圈圈撑到上限。整页内容的外框把这一圈断开:画布停在窗口宽度,量几次就稳住。
    func testOverflowingHomeContentDoesNotWidenTheMeasuredCanvas() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        func settledCanvas(_ card: HomeCanvasLoopHarness.Card, clampsContent: Bool) async throws -> HomeCanvasLoopProbe {
            let probe = HomeCanvasLoopProbe()
            window.rootViewController = UIHostingController(
                rootView: HomeCanvasLoopHarness(card: card, clampsContent: clampsContent, probe: probe)
            )
            var last = -1, stableRounds = 0
            for _ in 0..<150 where stableRounds < 8 {
                try await Task.sleep(for: .milliseconds(20))
                stableRounds = probe.measurements == last ? stableRounds + 1 : 0
                last = probe.measurements
            }
            return probe
        }

        // 封面墙按整块画布定宽、放进编辑框(139 的写法):没有外框时画布一圈圈变宽,说明这个测法量得出那一圈。
        let unclamped = try await settledCanvas(.fixedToCanvas, clampsContent: false)
        XCTAssertGreaterThan(unclamped.canvasWidth, 390 + 2 * HomeEditorBlockMetrics.horizontalInset)

        // 同样溢出,套上整页内容的外框:画布就是窗口宽度,几次之内稳住。
        let clamped = try await settledCanvas(.fixedToCanvas, clampsContent: true)
        XCTAssertEqual(clamped.canvasWidth, 390, accuracy: 0.5)
        XCTAssertLessThanOrEqual(clamped.measurements, 5)

        // 现在的封面墙按编辑框里面的宽度排、跟着给它的宽度变窄,有没有外框画布都不动。
        for clampsContent in [false, true] {
            let probe = try await settledCanvas(.editorFitted, clampsContent: clampsContent)
            XCTAssertEqual(probe.canvasWidth, 390, accuracy: 0.5, "\(clampsContent)")
            XCTAssertLessThanOrEqual(probe.measurements, 5, "\(clampsContent)")
        }
    }

    /// 和封面墙同样的结构:比卡片宽的斜封面层套在卡片外框里,左右再留 20 点。
    private func card(_ metrics: HomeHeroCoverWallMetrics) -> some View {
        Rectangle()
            .frame(width: metrics.contentWidth, height: metrics.contentHeight)
            .rotationEffect(.degrees(-HomeHeroCoverWallMetrics.tiltDegrees))
            .homeHeroCoverWallCardFrame(metrics)
            .padding(.horizontal, 20)
    }

    private func width(of view: some View, in available: CGFloat) -> CGFloat {
        UIHostingController(rootView: view)
            .sizeThatFits(in: CGSize(width: available, height: .greatestFiniteMagnitude))
            .width
    }
}

@MainActor @Observable
private final class HomeCanvasLoopProbe {
    var canvasWidth: CGFloat = 0
    var measurements = 0
}

/// 首页量画布的那一圈:滚动区的宽度记下来,顶上的封面墙按它定尺寸,放进编辑框(左右各缩进一点)。
private struct HomeCanvasLoopHarness: View {
    enum Card {
        /// 按整块画布定宽、写死宽度(1.15.0(139))。
        case fixedToCanvas
        /// 按编辑框里面的宽度排、给它的地方更窄时跟着变窄(现在的首页)。
        case editorFitted
    }

    let card: Card
    let clampsContent: Bool
    @Bindable var probe: HomeCanvasLoopProbe

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if clampsContent {
                    editorBlock.homeCanvasContentFrame()
                } else {
                    editorBlock.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            probe.canvasWidth = width
            probe.measurements += 1
        }
    }

    private var editorBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch card {
            case .fixedToCanvas:
                let metrics = HomeHeroCoverWallMetrics(viewportWidth: probe.canvasWidth)
                Rectangle()
                    .frame(width: metrics.cardWidth, height: metrics.cardHeight)
                    .padding(.horizontal, 20)
            case .editorFitted:
                HomeHeroCoverWallSkeleton(metrics: HomeHeroCoverWallMetrics(
                    viewportWidth: HomeEditorBlockMetrics.contentWidth(canvasWidth: probe.canvasWidth, editorMode: true)
                ))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, HomeEditorBlockMetrics.horizontalInset)
    }
}
#endif
