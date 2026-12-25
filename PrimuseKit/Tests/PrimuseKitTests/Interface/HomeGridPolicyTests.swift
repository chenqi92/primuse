import Foundation
import Testing
@testable import PrimuseKit

/// 首页网格按真正拿到的宽度分列。Duo 内屏横握按画面推算 951×669，滚动区扣掉系统竖栏剩 867；另一份按官方像素推算是
/// 890×626，剩 806。区块自己左右各留 20。
@Suite("首页网格的列数")
struct HomeGridPolicyTests {
    private static let fullRows: [Double] = [867 - 40, 806 - 40]
    private static let halfColumns: [Double] = [867 / 2 - 40, 806 / 2 - 40, 951 / 2 - 40]
    private static let phoneWidths: [Double] = [280, 335, 350, 353, 362, 374, 390, 400, 426]

    private func tracks(_ section: HomeSectionKind, _ canvas: HomeGridCanvas, cover: Double = 140) -> HomeGridTracks {
        HomeGridPolicy.tracks(for: section, on: canvas, coverWidth: cover)
    }

    private func columns(_ section: HomeSectionKind, _ canvas: HomeGridCanvas, width: Double) -> Int {
        tracks(section, canvas).columnCount(width: width)
    }

    /// MSG-203：展开的 iPhone Duo 上「最近添加」占到整行，却只排两列，一张封面四百多点。
    @Test("Duo 内屏上占整行的专辑排四五列，一张封面和手机上差不多大")
    func fullRowAlbumsOnTheUnfoldedPhone() {
        #expect(columns(.recentlyAdded, .wide, width: 827) == 5)
        #expect(columns(.recentlyAdded, .wide, width: 766) == 4)
        let phoneCover = tracks(.recentlyAdded, .narrow).cellWidth(width: 440 - 40)
        for width in Self.fullRows {
            let cover = tracks(.recentlyAdded, .wide).cellWidth(width: width)
            #expect(cover >= 150)
            #expect(cover <= phoneCover, "展开后封面不该比手机上还大：\(cover)")
        }
    }

    @Test("占整行时每一种网格的格子都不超过手机上的那么大")
    func everyFullRowGridKeepsPhoneSizedCells() {
        let sections: [HomeSectionKind] = [.recentlyAdded, .recentlyAddedSongs, .musicVideos, .quickAccess]
        for section in sections {
            let phone = tracks(section, .narrow).cellWidth(width: 466 - 40)
            for width in Self.fullRows {
                let cell = tracks(section, .wide).cellWidth(width: width)
                #expect(cell <= phone, "\(section) 整行 \(width)：\(cell) 比外屏的 \(phone) 还大")
                let unfolded = columns(section, .wide, width: width)
                let folded = columns(section, .narrow, width: 426)
                #expect(unfolded >= folded + 2, "\(section) 整行 \(width) 只排了 \(unfolded) 列")
            }
        }
    }

    @Test("半栏里的列数和手机上一样")
    func halfColumnsMatchThePhone() {
        for width in Self.halfColumns {
            #expect(columns(.recentlyAdded, .wide, width: width) == 2)
            #expect(columns(.recentlyAddedSongs, .wide, width: width) == 3)
            #expect(columns(.musicVideos, .wide, width: width) == 2)
        }
        // 收藏的网格外面还有一圈 14 点的底板：393.5 和 363 里各剩这么宽。
        #expect(columns(.quickAccess, .wide, width: 365.5) == 3)
        #expect(columns(.quickAccess, .wide, width: 335) == 3)
    }

    @Test("手机竖着拿和 Duo 外屏上固定列数，和以前一样")
    func narrowPhonesKeepTheirColumns() {
        for width in Self.phoneWidths {
            #expect(columns(.recentlyAdded, .narrow, width: width) == 2)
            #expect(columns(.recentlyAddedSongs, .narrow, width: width) == 3)
            #expect(columns(.musicVideos, .narrow, width: width) == 2)
            #expect(columns(.quickAccess, .narrow, width: width) == 3)
        }
        #expect(tracks(.recentlyAdded, .narrow) == HomeGridTracks(rule: .fixed(2), spacing: 16, fillsLastRow: false))
        #expect(tracks(.recentlyAddedSongs, .narrow) == HomeGridTracks(rule: .fixed(3), spacing: 12, fillsLastRow: false))
        #expect(tracks(.musicVideos, .narrow) == HomeGridTracks(rule: .fixed(2), spacing: 12, fillsLastRow: false))
        #expect(tracks(.quickAccess, .narrow) == HomeGridTracks(rule: .fixed(3), spacing: 10, fillsLastRow: false))
        // 艺人、歌单本来就按格子大小排，手机上也是。
        #expect(tracks(.topArtists, .narrow) == HomeGridTracks(rule: .fitting(minimum: 92), spacing: 14, fillsLastRow: false))
        #expect(tracks(.playlists, .narrow, cover: 140) == HomeGridTracks(rule: .fitting(minimum: 140), spacing: 16, fillsLastRow: false))
    }

    @Test("iPad 与手机横屏原来就按宽度排的，格子大小不变")
    func existingAdaptiveSizesStay() {
        #expect(tracks(.recentlyAdded, .pad).rule == .fitting(minimum: 150))
        #expect(tracks(.recentlyAddedSongs, .pad).rule == .fitting(minimum: 130))
        #expect(tracks(.musicVideos, .pad).rule == .fitting(minimum: 220))
        #expect(tracks(.recentlyAdded, .compactHeight).rule == .fitting(minimum: 120))
        #expect(tracks(.recentlyAddedSongs, .compactHeight).rule == .fitting(minimum: 110))
    }

    /// 以前 iPad 上收藏固定三列，整行时每格两三百点里放一个 52 点的图标；照手机那样一格一百点又会把名字截断。
    @Test("iPad 上收藏按宽度多排几列，每格放得下名字；半栏再窄也不比以前的三列少")
    func favouritesOnThePad() {
        // 11 寸竖屏、横屏，13 寸横屏，占整行：扣掉留白和底板剩这么宽。
        let expected: [(width: Double, columns: Int)] = [(766, 4), (1112, 7), (1126, 7), (1308, 8)]
        for row in expected {
            #expect(columns(.quickAccess, .pad, width: row.width) == row.columns)
            #expect(tracks(.quickAccess, .pad).cellWidth(width: row.width) >= 150)
        }
        // 横屏开着侧边栏时半栏只剩这么宽，mini 上是 338。
        for width in [338.0, 369, 460, 529] {
            #expect(columns(.quickAccess, .pad, width: width) == 3)
        }
        // 手机横屏和 Duo 内屏的一格仍和手机上差不多宽。
        #expect(tracks(.quickAccess, .wide).rule == .fitting(minimum: 100))
        #expect(tracks(.quickAccess, .compactHeight).rule == .fitting(minimum: 100))
        // 别的网格没有这条下限：窄了照样少排一列。
        #expect(columns(.recentlyAdded, .pad, width: 300) == 1)
    }

    @Test("自由排版的网格：手机照选的列数排，更宽的画布跟着宽度走")
    func freeformGrids() throws {
        func columns(_ style: HomeFreeformDisplayStyle, _ picked: Int, _ canvas: HomeGridCanvas, _ width: Double) throws -> Int {
            try #require(HomeGridPolicy.tracks(for: style, columns: picked, on: canvas)).columnCount(width: width)
        }
        for width in Self.phoneWidths {
            #expect(try columns(.coverGrid, 2, .narrow, width) == 2)
            #expect(try columns(.coverGrid, 3, .narrow, width) == 3)
            #expect(try columns(.colorBlocks, 2, .narrow, width) == 2)
            #expect(try columns(.colorBlocks, 3, .narrow, width) == 3)
            #expect(try columns(.compactCards, 1, .narrow, width) == 1)
            #expect(try columns(.compactCards, 2, .narrow, width) == 2)
        }
        // 半栏里和手机上选的一样多。
        for width in Self.halfColumns {
            #expect(try columns(.coverGrid, 2, .wide, width) == 2)
            #expect(try columns(.coverGrid, 3, .wide, width) == 3)
            #expect(try columns(.colorBlocks, 2, .wide, width) == 2)
            #expect(try columns(.colorBlocks, 3, .wide, width) == 3)
            #expect(try columns(.compactCards, 1, .wide, width) == 1)
            #expect(try columns(.compactCards, 2, .wide, width) == 2)
        }
        for width in Self.fullRows {
            #expect(try columns(.coverGrid, 2, .wide, width) == 4)
            #expect(try columns(.coverGrid, 3, .wide, width) == 6)
            #expect(try columns(.colorBlocks, 2, .wide, width) == 4)
            #expect(try columns(.compactCards, 1, .wide, width) == 2)
            #expect(try columns(.compactCards, 2, .wide, width) == 4)
        }
        // 选多一列的，每一种画布上都不会反而排得更疏。
        for canvas in HomeGridCanvas.allCases {
            for style in [HomeFreeformDisplayStyle.coverGrid, .colorBlocks] {
                for width in Self.fullRows + Self.halfColumns + [1140] {
                    #expect(try columns(style, 3, canvas, width) >= columns(style, 2, canvas, width))
                }
            }
        }
        for style in [HomeFreeformDisplayStyle.verticalList, .horizontalList, .coverCarousel, .heroBanner, .collageCard] {
            #expect(HomeGridPolicy.tracks(for: style, columns: 2, on: .wide) == nil)
        }
    }

    @Test("编辑条上的列数是首页真正排的几列；换哪一档都一样多时不出现")
    func freeformColumnLabel() throws {
        func label(_ style: HomeFreeformDisplayStyle, _ picked: Int, _ canvas: HomeGridCanvas, _ width: Double) -> Int? {
            HomeGridPolicy.shownColumns(for: style, picked: picked, on: canvas, width: width)
        }
        // 手机竖着拿就是选的那个数；Duo 内屏整行里两档分别排四列、六列，以前写的还是「2 列」「3 列」。
        for width in Self.phoneWidths {
            #expect(label(.coverGrid, 2, .narrow, width) == 2)
            #expect(label(.coverGrid, 3, .narrow, width) == 3)
            #expect(label(.compactCards, 1, .narrow, width) == 1)
        }
        #expect(label(.coverGrid, 2, .wide, 827) == 4)
        #expect(label(.coverGrid, 3, .wide, 827) == 6)
        #expect(label(.colorBlocks, 2, .wide, 827) == 4)
        #expect(label(.compactCards, 1, .wide, 827) == 2)
        // 同一块占半栏时又和选的一样多。
        #expect(label(.coverGrid, 2, .wide, 393.5) == 2)
        #expect(label(.compactCards, 1, .wide, 393.5) == 1)
        // 写出来的数和真正排的永远是同一个。
        for canvas in HomeGridCanvas.allCases {
            for style in [HomeFreeformDisplayStyle.coverGrid, .colorBlocks, .compactCards] {
                for width in Self.fullRows + Self.halfColumns + Self.phoneWidths + [550, 780, 1140] {
                    for picked in try #require(HomeFreeformPolicy.columnsRange(for: style)) {
                        guard let shown = label(style, picked, canvas, width) else { continue }
                        let grid = try #require(HomeGridPolicy.tracks(for: style, columns: picked, on: canvas))
                        #expect(shown == grid.columnCount(width: width))
                    }
                }
            }
        }
        // iPad 半栏里两档排出来一样多，点了没有变化，按钮不出现；列表那类样式没有列数。
        for style in [HomeFreeformDisplayStyle.coverGrid, .colorBlocks, .compactCards] {
            #expect(label(style, 2, .pad, 550) == nil)
        }
        #expect(label(.verticalList, 2, .wide, 827) == nil)
        #expect(label(.coverGrid, 2, .wide, 0) == nil)
    }

    @Test("没调过条目数时补满最后一行，行数不变；调过的照调的摆")
    func fillsTheLastRowOnly() {
        let bases: [HomeSectionKind: Int] = [.recentlyAdded: 6, .recentlyAddedSongs: 9, .quickAccess: 9, .topArtists: 8]
        for (section, base) in bases {
            let grid = tracks(section, .wide)
            for width in Self.fullRows + Self.halfColumns {
                let perRow = grid.columnCount(width: width)
                let count = grid.itemCount(chosen: nil, base: base, width: width, available: 60)
                #expect(count >= base)
                #expect(count % perRow == 0, "\(section) 在 \(width) 上最后一行没满：\(count) / \(perRow)")
                let rows = (count + perRow - 1) / perRow
                let baseRows = (base + perRow - 1) / perRow
                #expect(rows == baseRows, "补的是空格子，不能多出一行")
            }
        }
        let albums = tracks(.recentlyAdded, .wide)
        #expect(albums.itemCount(chosen: nil, base: 6, width: 827, available: 60) == 10)
        #expect(albums.itemCount(chosen: nil, base: 6, width: 827, available: 7) == 7)
        #expect(albums.itemCount(chosen: 6, base: 6, width: 827, available: 60) == 6)
        #expect(albums.itemCount(chosen: 24, base: 6, width: 827, available: 11) == 11)
        // 还没量到宽度时先摆默认那几张。
        #expect(albums.itemCount(chosen: nil, base: 6, width: 0, available: 60) == 6)
        #expect(albums.itemCount(chosen: nil, base: 6, width: .nan, available: 60) == 6)
    }

    @Test("手机竖着拿不补行，摆几张和以前一样")
    func narrowPhonesKeepTheirItemCounts() {
        for width in Self.phoneWidths {
            #expect(tracks(.recentlyAdded, .narrow).itemCount(chosen: nil, base: 6, width: width, available: 60) == 6)
            #expect(tracks(.quickAccess, .narrow).itemCount(chosen: nil, base: 9, width: width, available: 60) == 9)
            #expect(tracks(.topArtists, .narrow).itemCount(chosen: nil, base: 8, width: width, available: 60) == 8)
            #expect(tracks(.playlists, .narrow).itemCount(chosen: nil, base: 6, width: width, available: 60) == 6)
        }
    }

    @Test("异常宽度不会算出零列或负数")
    func degenerateWidths() {
        let grid = HomeGridTracks(rule: .fitting(minimum: 150), spacing: 16, fillsLastRow: true)
        let widths: [Double] = [0, -20, 40, .nan, .infinity]
        for width in widths {
            #expect(grid.columnCount(width: width) == 1)
            #expect(grid.cellWidth(width: width) >= 0)
        }
        #expect(grid.columnCount(width: 150) == 1)
        #expect(grid.columnCount(width: 315.9) == 1)
        #expect(grid.columnCount(width: 316) == 2)
        #expect(HomeGridTracks(rule: .fixed(0), spacing: -4, fillsLastRow: false).columnCount(width: 300) == 1)
        let atLeastThree = HomeGridTracks(rule: .fitting(minimum: 150), spacing: 10, fillsLastRow: true, leastColumns: 3)
        for width in widths + [100, 469] {
            #expect(atLeastThree.columnCount(width: width) == 3)
            #expect(atLeastThree.cellWidth(width: width) >= 0)
        }
        #expect(atLeastThree.columnCount(width: 630) == 4)
        #expect(grid.itemCount(chosen: -3, base: 6, width: 400, available: 10) == 0)
        #expect(grid.itemCount(chosen: nil, base: 0, width: 400, available: 10) == 0)
        #expect(grid.itemCount(chosen: nil, base: 6, width: 400, available: 0) == 0)
    }
}

@Suite("Mac 上铺满窗口的封面网格")
struct MacCoverGridPolicyTests {
    /// 窗口宽减去 220 的侧栏和左右各 36 的留白。
    private func content(window: Double) -> Double { window - 220 - 72 }

    @Test("默认大小的窗口里和以前固定的列数一样，窄了少排、宽了多排")
    func columnsFollowTheWindow() {
        let expected: [(window: Double, songs: Int, recentlyAdded: Int)] = [
            (720, 2, 2), (1280, 6, 5), (1512, 7, 7), (1920, 10, 9), (2560, 14, 13),
        ]
        for row in expected {
            let width = content(window: row.window)
            #expect(MacCoverGridPolicy.songs.columnCount(width: width) == row.songs, "\(row.window) 宽的窗口")
            #expect(MacCoverGridPolicy.recentlyAdded.columnCount(width: width) == row.recentlyAdded, "\(row.window) 宽的窗口")
        }
    }

    @Test("哪种窗口里封面都不会挤成小图，也不会越撑越大")
    func coversKeepASensibleSize() {
        for window in stride(from: 720.0, through: 3_440, by: 16) {
            let width = content(window: window)
            let songs = MacCoverGridPolicy.songs.cellWidth(width: width)
            let recent = MacCoverGridPolicy.recentlyAdded.cellWidth(width: width)
            #expect(songs >= 140 && songs <= 220, "\(window)：\(songs)")
            #expect(recent >= 150 && recent <= 240, "\(window)：\(recent)")
        }
    }
}
