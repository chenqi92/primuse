#if os(tvOS)
import Foundation
import PrimuseKit
import UIKit
import XCTest
@testable import PrimuseTV

/// 资料库海报墙:默认一行六张、整屏宽下一格多宽、封面文字怎么摆、换分类时忘掉哪一面墙记住的卡片。
@MainActor
final class TVLibraryWallMetricsTests: XCTestCase {
    func testWallsDefaultToSixPerRow() {
        XCTAssertEqual(TVBrowseGridMetrics.music.columns, 6)
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 6).gap, 24)
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 7).gap, 24)
        // 选过四、五张的人照旧是原来的缝。
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 4).gap, 28)
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 5).gap, 28)
        // 存的值不在可选范围里(手改过、以后删掉的档)按默认的六张。
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 3).columns, 6)
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 0).columns, 6)
    }

    func testFullScreenWidthGivesWiderCells() {
        // 资料库左右不让安全区:整屏 1920 宽,页面两边各 80,网格两边各 14,字母栏连空隙 68。
        let indexBar = TVLetterIndexBar.width + 16
        let six = TVBrowseGridMetrics.music(columns: 6)
        XCTAssertEqual(six.cellWidth(pageWidth: 1920 - indexBar), 1544.0 / 6, accuracy: 0.01)
        XCTAssertEqual(six.cellWidth(pageWidth: 1920), 1612.0 / 6, accuracy: 0.01)
        // 原来在安全区里排(页面 1760 宽)、默认四张时一格 355。
        XCTAssertEqual(TVBrowseGridMetrics.music(columns: 4).cellWidth(pageWidth: 1760 - indexBar), 355, accuracy: 0.01)
    }

    func testWallCaptionFollowsCoverTitleSetting() {
        XCTAssertEqual(TVAlbumCardCaptionStyle(wallMode: .onFocus), .onFocus)
        XCTAssertEqual(TVAlbumCardCaptionStyle(wallMode: .always), .singleLine)
        XCTAssertEqual(TVAlbumCardCaptionStyle(wallMode: .resolved("")), .singleLine)
    }

    func testPagesFitAllRowsAndKeepColumnPreferences() {
        for height: CGFloat in [620, 820, 934] {
            for columns in TVBrowseGridMetrics.musicColumnOptions {
                let size = CGSize(width: 1732, height: height)
                let plan = TVAlbumPagePlan(size: size, metrics: .music(columns: columns), count: 20_000)
                let available = height - TVAlbumPagePlan.navigationHeight - TVAlbumPagePlan.navigationGap
                    - TVAlbumPagePlan.bottomInset
                XCTAssertEqual(plan.columns, columns)
                XCTAssertLessThanOrEqual(CGFloat(plan.rows) * (plan.side + plan.gap) - plan.gap, available)
                XCTAssertLessThanOrEqual(CGFloat(columns) * (plan.side + plan.gap) - plan.gap, size.width)
                if columns == 6 && height >= 820 { XCTAssertEqual(plan.capacity, 18) }
            }
        }
    }

    func testPageEdgesTrackRowAndClampPartialLastPage() {
        let size = CGSize(width: 1732, height: 862)
        let plan = TVAlbumPagePlan(size: size, metrics: .music, count: 43)
        XCTAssertEqual(plan.pageCount, 3)
        XCTAssertEqual(plan.crossing(from: 11, forward: true), 24)
        XCTAssertEqual(plan.crossing(from: 24, forward: false), 11)
        XCTAssertEqual(plan.crossing(from: 35, forward: true), 42)
        XCTAssertEqual(plan.crossing(from: 42, forward: false), 29)
        XCTAssertNil(plan.crossing(from: 42, forward: true))
        XCTAssertNil(plan.crossing(from: 0, forward: false))
        XCTAssertEqual(plan.range(2), 36..<43)
        XCTAssertEqual(plan.range(plan.page(containing: 23)), 18..<36)
        XCTAssertEqual(plan.page(containing: 1000), 2)
        XCTAssertTrue(plan.range(-1).isEmpty)
        XCTAssertTrue(plan.range(3).isEmpty)
        let empty = TVAlbumPagePlan(size: size, metrics: .music, count: 0)
        XCTAssertEqual(empty.pageCount, 0)
        XCTAssertTrue(empty.range(0).isEmpty)
        XCTAssertNil(empty.crossing(from: 0, forward: true))
    }

    func testLetterJumpsAndLargeWallsStayWithinOnePage() {
        let plan = TVAlbumPagePlan(size: CGSize(width: 1732, height: 862), metrics: .music, count: 500_007)
        for anchor in [0, 17, 18, 37, 1_223, 50_041, 500_006] {
            let page = plan.page(containing: anchor)
            let indices = plan.range(page)
            XCTAssertTrue(indices.contains(anchor))
            XCTAssertLessThanOrEqual(indices.count, 18)
            if page > 0 { XCTAssertEqual(plan.range(page - 1).upperBound, indices.lowerBound) }
            if page + 1 < plan.pageCount { XCTAssertEqual(plan.range(page + 1).lowerBound, indices.upperBound) }
        }
    }

    func testPreloadDropsDistantPagesAndBoundsDecodedImages() {
        for columns in TVBrowseGridMetrics.musicColumnOptions {
            let size = CGSize(width: 1732, height: 862)
            let plan = TVAlbumPagePlan(size: size, metrics: .music(columns: columns), count: 50_002)
            XCTAssertEqual(plan.window(around: 0), 0..<2)
            XCTAssertEqual(plan.window(around: 100), 99..<102)
            XCTAssertEqual(plan.window(around: plan.pageCount - 1), (plan.pageCount - 2)..<plan.pageCount)
            let pixels = plan.thumbnailPixels
            XCTAssertLessThanOrEqual(pixels, 480)
            XCTAssertLessThanOrEqual(pixels * pixels * 4 * 3 * plan.capacity, 28 * 1024 * 1024)
        }
    }

    func testWallThumbnailsRespectDecodeLimit() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
        }
        let data = try XCTUnwrap(image.jpegData(compressionQuality: 0.7))
        let plan = TVAlbumPagePlan(size: CGSize(width: 1732, height: 862), metrics: .music, count: 1000)
        let thumbnail = await TVArtworkLoader.decodeThumbnail(data, maximumPixelSize: plan.thumbnailPixels)
        let decoded = try XCTUnwrap(thumbnail)
        XCTAssertEqual(decoded.width, plan.thumbnailPixels)
        XCTAssertEqual(decoded.height, plan.thumbnailPixels * 2 / 3, accuracy: 1)
    }

    func testSwitchingCategoryForgetsOnlyThatWallsCard() {
        let memory = TVLibraryBrowseMemory()
        memory.albumID = "album-1"
        memory.albumIndex = 40
        memory.artistID = "artist-1"
        memory.artistIndex = 3
        memory.songID = "song-1"
        memory.songIndex = 120
        memory.musicVideoSongID = "mv-1"
        memory.musicVideoSongIndex = 2
        memory.genreID = "genre-1"

        memory.forgetAnchor(for: .artists)
        XCTAssertNil(memory.artistID)
        XCTAssertNil(memory.artistIndex)
        XCTAssertEqual(memory.albumID, "album-1")
        XCTAssertEqual(memory.songID, "song-1")

        // 年份墙和专辑墙记的是同一张专辑。
        memory.forgetAnchor(for: .years)
        XCTAssertNil(memory.albumID)
        XCTAssertNil(memory.albumIndex)

        // 文件夹停在哪一层、推荐和排行都不是记住的卡片,不动别的墙。
        for filter in [TVLibraryFilter.folders, .recommendations, .ranking] {
            memory.forgetAnchor(for: filter)
        }
        XCTAssertEqual(memory.songID, "song-1")
        XCTAssertEqual(memory.musicVideoSongID, "mv-1")
        XCTAssertEqual(memory.genreID, "genre-1")

        memory.forgetAnchor(for: .songs)
        memory.forgetAnchor(for: .musicVideos)
        memory.forgetAnchor(for: .genres)
        XCTAssertNil(memory.songID)
        XCTAssertNil(memory.songIndex)
        XCTAssertNil(memory.musicVideoSongID)
        XCTAssertNil(memory.musicVideoSongIndex)
        XCTAssertNil(memory.genreID)
    }
}
#endif
