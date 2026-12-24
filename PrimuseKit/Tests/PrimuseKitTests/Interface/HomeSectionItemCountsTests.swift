import Foundation
import Testing
@testable import PrimuseKit

/// 首页各区块摆几项，编辑条上写几，加减从几起步。
@Suite("首页区块的条目数")
struct HomeSectionItemCountsTests {
    private static let grids: [HomeSectionKind] = [
        .recentlyAdded, .recentlyAddedSongs, .playlists, .topArtists, .quickAccess, .musicVideos,
    ]

    private func automatic(
        _ section: HomeSectionKind, _ canvas: HomeGridCanvas, width: Double, style: HomeSectionLayoutStyle = .grid
    ) -> Int {
        HomeGridPolicy.automaticItemCount(for: section, style: style, on: canvas, gridWidth: width, coverWidth: 140)
    }

    @Test("没调过时按此刻的样式取默认值，iPad 多摆几项")
    func defaultsFollowTheStyle() {
        func counts(_ section: HomeSectionKind, _ style: HomeSectionLayoutStyle) -> [Int] {
            [false, true].map { HomeSectionLayoutPolicy.defaultItemCount(for: section, style: style, usesPadMetrics: $0) }
        }
        #expect(counts(.recentlyAdded, .grid) == [6, 12])
        #expect(counts(.recentlyAdded, .carousel) == [12, 16])
        #expect(counts(.recentlyAdded, .list) == [6, 8])
        #expect(counts(.playlists, .list) == [4, 5])
        #expect(counts(.playlists, .carousel) == [12, 16])
        #expect(counts(.playlists, .grid) == [6, 12])
        #expect(counts(.recentlyAddedSongs, .list) == [6, 8])
        #expect(counts(.recentlyAddedSongs, .carousel) == [12, 12])
        #expect(counts(.recentlyAddedSongs, .grid) == [9, 12])
        #expect(counts(.topArtists, .carousel) == [8, 16])
        #expect(counts(.topArtists, .grid) == [8, 16])
        #expect(counts(.continueListening, .list) == [5, 8])
        #expect(counts(.continueListening, .carousel) == [12, 12])
        #expect(counts(.forYou, .list) == [5, 8])
        #expect(counts(.quickAccess, .grid) == [9, 9])
        #expect(counts(.musicVideos, .carousel) == [10, 10])
        #expect(counts(.startListening, .grid) == [6, 6])
    }

    @Test("宽画布上编辑条写的数就是网格补满以后摆的数")
    func editorCountMatchesTheGrid() throws {
        // Duo 内屏整行、半栏，收藏里面还扣掉一圈底板。
        #expect(automatic(.recentlyAdded, .wide, width: 827) == 10)
        #expect(automatic(.recentlyAdded, .wide, width: 393.5) == 6)
        #expect(automatic(.recentlyAddedSongs, .wide, width: 827) == 12)
        #expect(automatic(.musicVideos, .wide, width: 827) == 12)
        #expect(automatic(.quickAccess, .wide, width: 799) == 14)
        #expect(automatic(.quickAccess, .wide, width: 365.5) == 9)
        // iPad 上专辑以前写的是 6，摆的是 12。
        #expect(automatic(.recentlyAdded, .pad, width: 1140) == 12)
        #expect(automatic(.quickAccess, .pad, width: 1112) == 14)
        #expect(automatic(.quickAccess, .pad, width: 369) == 9)
        for section in Self.grids {
            // 首页快照最多就取到条目数的上限。
            let pool = try #require(HomeSectionLayoutPolicy.itemCountRange(for: section)).upperBound
            for canvas in HomeGridCanvas.allCases {
                for width in [335.0, 363, 393.5, 426, 550, 734, 766, 827, 988, 1140] {
                    let base = HomeSectionLayoutPolicy.defaultItemCount(for: section, style: .grid, usesPadMetrics: canvas == .pad)
                    let shown = HomeGridPolicy.tracks(for: section, on: canvas, coverWidth: 140)
                        .itemCount(chosen: nil, base: base, width: width, available: pool)
                    #expect(automatic(section, canvas, width: width) == shown, "\(section) \(canvas) \(width)")
                }
            }
        }
        // 艺术家画成人像卡片时一行少几张，补满的数跟着卡片的列数算。
        func artistCards(_ canvas: HomeGridCanvas, _ width: Double) -> Int {
            HomeGridPolicy.automaticItemCount(
                for: .topArtists, style: .grid, on: canvas, gridWidth: width, coverWidth: 140, artistStyle: .portraitCard
            )
        }
        #expect(artistCards(.wide, 827) == 12)
        #expect(artistCards(.pad, 1140) == 16)
        #expect(artistCards(.narrow, 353) == 8)
        // 补行补不到上限以外去：一行十二位艺人，两行本来是二十四位。
        #expect(automatic(.topArtists, .pad, width: 1336) == 20)
    }

    @Test("手机竖着拿不补行；横排、列表和「开始听」照各自的默认值")
    func countsWithoutFilling() {
        for section in Self.grids {
            let base = HomeSectionLayoutPolicy.defaultItemCount(for: section, style: .grid, usesPadMetrics: false)
            for width in [280.0, 353, 426] {
                #expect(automatic(section, .narrow, width: width) == base)
            }
        }
        #expect(automatic(.recentlyAdded, .wide, width: 827, style: .carousel) == 12)
        #expect(automatic(.recentlyAdded, .wide, width: 827, style: .list) == 6)
        #expect(automatic(.startListening, .wide, width: 827) == 6)
        #expect(automatic(.folders, .wide, width: 827) == 0)
        // 网格还没量到宽度。
        #expect(automatic(.recentlyAdded, .wide, width: 0) == 6)
    }

    @Test("加减从首页此刻摆的那么多项起步，加一项不会反而少几张；加减回去又是自动补满")
    func steppingStartsFromWhatIsShown() {
        var layout = HomeSectionLayoutConfiguration()
        let shown = automatic(.recentlyAdded, .wide, width: 827)
        layout.adjustItemCount(for: .recentlyAdded, by: 1, automatic: shown)
        #expect(layout.itemCount(for: .recentlyAdded) == 11)
        layout.adjustItemCount(for: .recentlyAdded, by: 1, automatic: shown)
        #expect(layout.itemCount(for: .recentlyAdded) == 12)
        layout.adjustItemCount(for: .recentlyAdded, by: -1, automatic: shown)
        layout.adjustItemCount(for: .recentlyAdded, by: -1, automatic: shown)
        #expect(layout.itemCount(for: .recentlyAdded) == nil)
        #expect(layout.itemCounts.isEmpty)
        layout.adjustItemCount(for: .recentlyAdded, by: -1, automatic: shown)
        #expect(layout.itemCount(for: .recentlyAdded) == 9)

        // 调过的数在别的画布上照旧，从它接着加减。
        layout.adjustItemCount(for: .recentlyAdded, by: -1, automatic: 6)
        #expect(layout.itemCount(for: .recentlyAdded) == 8)
        // 到头就停在头上；没有条目数可调的区块不记东西。
        layout.setItemCount(24, for: .recentlyAdded)
        layout.adjustItemCount(for: .recentlyAdded, by: 1, automatic: 6)
        #expect(layout.itemCount(for: .recentlyAdded) == 24)
        layout.setItemCount(4, for: .recentlyAdded)
        layout.adjustItemCount(for: .recentlyAdded, by: -1, automatic: 6)
        #expect(layout.itemCount(for: .recentlyAdded) == 4)
        layout.adjustItemCount(for: .folders, by: 1, automatic: 0)
        #expect(layout.itemCounts[HomeSectionKind.folders.rawValue] == nil)
    }
}
