#if os(tvOS)
import Foundation
import PrimuseKit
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
