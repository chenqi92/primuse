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
#endif
