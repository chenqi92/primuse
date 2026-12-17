import Foundation
import Testing
@testable import PrimuseKit

@Suite("Release-date browsing groups albums by decade, then year, then artist")
struct ReleaseDateBrowseLayoutTests {
    private let currentYear = 2026

    @Test("Decades run newest first, then earlier, then unknown; years newest first inside a decade")
    func decadeAndYearOrder() {
        let albums = [
            album("arvessa-2", "Second Sample", "Arvessa", 2015),
            album("chen-1", "纸船集", "陈试声", 2001),
            album("birch", "Park Sample", "Birch Sample", 1994),
            album("arvessa-1", "First Sample", "Arvessa", 2011),
            album("chen-2", "某张专辑", "陈试声", 2003),
            album("miles", "Mostly Blue Sample", "Miles Sample", 1959),
            album("demo", "Demo", "Band", nil),
            album("quartet", "Orbit Window", "The Mock Quartet", 1969),
            album("nora", "Sample Days", "Nora Sample", 2014),
        ]
        let layout = ReleaseDateBrowseLayoutBuilder.layout(albums: albums, currentYear: currentYear)

        #expect(layout.decades.map(\.era) == [
            .decade(2010), .decade(2000), .decade(1990), .decade(1960), .earlier, .unknown,
        ])
        let tens = layout.decades[0]
        #expect(tens.years.map(\.year) == [2015, 2014, 2011])
        #expect(tens.albumCount == 3)
        #expect(layout.decades[1].years.map(\.year) == [2003, 2001])
        #expect(layout.decades[4].years.flatMap { $0.albums.map(\.id) } == ["miles"])
        #expect(layout.decades[5].years.map(\.year) == [nil])
        #expect(layout.decades[5].years[0].albums.map(\.id) == ["demo"])
        #expect(layout.albumCount == albums.count)
    }

    @Test("Inside one year albums follow the artist order of the album wall")
    func sameYearSortsByArtist() {
        let albums = [
            album("z", "Zeta", "陈试声", 2003),
            album("a", "Alpha", "Arvessa", 2003),
            album("b", "Beta", "Beacon Sample", 2003),
            album("u", "Untitled", "Unknown Artist", 2003),
        ]
        let layout = ReleaseDateBrowseLayoutBuilder.layout(
            albums: albums, currentYear: currentYear, unknownArtistName: "Unknown Artist"
        )
        #expect(layout.decades.count == 1)
        #expect(layout.decades[0].years[0].albums.map(\.id) == ["a", "b", "z", "u"])
    }

    @Test("Implausible years count as unknown")
    func implausibleYears() {
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 98, currentYear: currentYear) == .unknown)
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 0, currentYear: currentYear) == .unknown)
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 20150101, currentYear: currentYear) == .unknown)
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: nil, currentYear: currentYear) == .unknown)
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 2027, currentYear: currentYear) == .decade(2020))
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 2028, currentYear: currentYear) == .unknown)
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 1960, currentYear: currentYear) == .decade(1960))
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 1959, currentYear: currentYear) == .earlier)
        #expect(ReleaseDateBrowseLayoutBuilder.era(for: 1685, currentYear: currentYear) == .earlier)
    }

    @Test("The chart runs oldest to newest and keeps empty decades in between as zero bars")
    func chartKeepsTheTimeline() {
        let albums = [
            album("a", "A", "X", 1975),
            album("b", "B", "X", 1977),
            album("c", "C", "X", 2012),
            album("d", "D", "X", 1955),
            album("e", "E", "X", nil),
        ]
        let layout = ReleaseDateBrowseLayoutBuilder.layout(albums: albums, currentYear: currentYear)
        #expect(layout.chartBars == [
            .init(era: .earlier, albumCount: 1),
            .init(era: .decade(1970), albumCount: 2),
            .init(era: .decade(1980), albumCount: 0),
            .init(era: .decade(1990), albumCount: 0),
            .init(era: .decade(2000), albumCount: 0),
            .init(era: .decade(2010), albumCount: 1),
            .init(era: .unknown, albumCount: 1),
        ])
        // The list itself only shows decades that have albums.
        #expect(layout.decades.map(\.era) == [.decade(2010), .decade(1970), .earlier, .unknown])
    }

    @Test("An empty library has nothing to draw")
    func emptyLibrary() {
        let layout = ReleaseDateBrowseLayoutBuilder.layout(albums: [], currentYear: currentYear)
        #expect(layout.decades.isEmpty)
        #expect(layout.chartBars.isEmpty)
        #expect(layout.albumCount == 0)
    }

    @Test("A library without any years is one unknown group")
    func onlyUnknown() {
        let layout = ReleaseDateBrowseLayoutBuilder.layout(
            albums: [album("a", "A", "X", nil), album("b", "B", "Y", 0)],
            currentYear: currentYear
        )
        #expect(layout.decades.map(\.era) == [.unknown])
        #expect(layout.chartBars == [.init(era: .unknown, albumCount: 2)])
    }

    @Test("Filtering keeps order, drops emptied years and decades, and recounts the chart")
    func filteredLayout() {
        let albums = [
            album("arvessa-2", "Second Sample", "Arvessa", 2015),
            album("arvessa-1", "First Sample", "Arvessa", 2011),
            album("chen-1", "纸船集", "陈试声", 2001),
            album("chen-2", "某张专辑", "陈试声", 2003),
            album("birch", "Park Sample", "Birch Sample", 1994),
        ]
        let layout = ReleaseDateBrowseLayoutBuilder.layout(albums: albums, currentYear: currentYear)
        let chen = layout.filtered { $0.artistName == "陈试声" }

        #expect(chen.decades.map(\.era) == [.decade(2000)])
        #expect(chen.decades[0].years.map(\.year) == [2003, 2001])
        #expect(chen.decades[0].albumCount == 2)
        #expect(chen.albumCount == 2)
        #expect(chen.chartBars.map(\.era) == layout.chartBars.map(\.era))
        #expect(chen.chartBars.first { $0.era == .decade(2010) }?.albumCount == 0)
        #expect(chen.chartBars.first { $0.era == .decade(2000) }?.albumCount == 2)

        let none = layout.filtered { _ in false }
        #expect(none.decades.isEmpty)
        #expect(none.albumCount == 0)
    }

    /// U10:目录那一侧只给按艺术家排好的键与各自的像样年份;`releaseDateOrder` 重排、`ReleaseDateBrowseOutline` 分组之后,
    /// 专辑先后、年代、年份、计数与分布图都与 `layout` 一样(随机曲库:同年同艺术家、同音不同字、没有年份、两位数年份、
    /// 「更早」、明年、写成日期串、占位艺术家)。
    @Test("The outline over the artist order matches the layout", arguments: [UInt64(1), 9, 23, 77])
    func outlineMatchesLayout(seed: UInt64) {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        func next(_ bound: Int) -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state % UInt64(bound))
        }
        let artists = ["Arvessa", "arvessa", "陈试声", "Birch Sample", "Unknown Artist", "", "Beacon Sample", "北京", "Ａｒｖｅｓｓａ"]
        let years: [Int?] = [nil, 0, 87, 999, 1000, 1685, 1959, 1960, 1969, 1994, 2003, 2003, 2015, 2026, 2027, 2028, 20150101]
        for count in [0, 1, 7, 160] {
            let albums = (0..<count).map { index in
                album("a\(index)-\(next(5))", "T\(next(9))", artists[next(artists.count)], years[next(years.count)])
            }
            let expected = ReleaseDateBrowseLayoutBuilder.layout(
                albums: albums, currentYear: currentYear, unknownArtistName: "Unknown Artist"
            )
            let artistOrdered = LibraryAlbumBrowseLayoutBuilder.layout(
                albums: albums, order: .artist, unknownArtistName: "Unknown Artist"
            ).items
            let order = ReleaseDateBrowseLayoutBuilder.releaseDateOrder(
                plausibleYears: artistOrdered.map { ReleaseDateBrowseLayoutBuilder.plausibleYear($0.year, currentYear: currentYear) }
            )
            let ordered = order.positions.map { artistOrdered[$0] }
            let outline = ReleaseDateBrowseOutline(sections: order.sections, currentYear: currentYear)
            let context = "seed \(seed) count \(count)"
            assertOutline(outline, ordered: ordered, equals: expected, context)

            // 「在本页里找」:目录那一侧筛掉一部分键再重切分段,与 `filtered` 一样(分布图在找的时候不显示,不比)。
            func isKept(_ album: Album) -> Bool { album.artistName?.lowercased() == "arvessa" || album.year == 2003 }
            let kept = ordered.indices.filter { isKept(ordered[$0]) }
            let filteredOutline = ReleaseDateBrowseOutline(
                sections: LibraryBrowseLayout<Album>.sections(order.sections, keeping: kept), currentYear: currentYear
            )
            let filteredExpected = expected.filtered(isKept)
            #expect(filteredOutline.decades.map(\.era) == filteredExpected.decades.map(\.era), "\(context): find eras")
            #expect(filteredOutline.decades.map(\.albumCount) == filteredExpected.decades.map(\.albumCount),
                    "\(context): find counts")
            #expect(filteredOutline.decades.map { $0.years.map(\.year) } == filteredExpected.decades.map { $0.years.map(\.year) },
                    "\(context): find years")
            #expect(kept.map { ordered[$0].id } == filteredExpected.decades.flatMap { $0.years.flatMap { $0.albums.map(\.id) } },
                    "\(context): find order")
            #expect(filteredOutline.albumCount == filteredExpected.albumCount, "\(context): find total")
        }
        #expect(ReleaseDateBrowseOutline.empty.decades.isEmpty)
        let notYears = [LibraryBrowseSection(bucket: "A", range: 0..<2)]
        #expect(ReleaseDateBrowseOutline(sections: notYears, currentYear: currentYear).albumCount == 0,
                "a section name that is not a year gives an empty outline")
    }

    private func assertOutline(
        _ outline: ReleaseDateBrowseOutline, ordered: [Album], equals expected: ReleaseDateBrowseLayout, _ context: String
    ) {
        let expectedIDs = expected.decades.flatMap { $0.years.flatMap { $0.albums.map(\.id) } }
        #expect(ordered.map(\.id) == expectedIDs, "\(context): order")
        #expect(outline.decades.map(\.era) == expected.decades.map(\.era), "\(context): eras")
        #expect(outline.decades.map(\.albumCount) == expected.decades.map(\.albumCount), "\(context): decade counts")
        #expect(outline.decades.map { $0.years.map(\.year) } == expected.decades.map { $0.years.map(\.year) }, "\(context): years")
        #expect(outline.decades.flatMap { $0.years.map(\.id) } == expected.decades.flatMap { $0.years.map(\.id) }, "\(context): ids")
        #expect(outline.decades.flatMap { $0.years.map { $0.range.map { ordered[$0].id } } }
                == expected.decades.flatMap { $0.years.map { $0.albums.map(\.id) } }, "\(context): albums per year")
        #expect(outline.chartBars == expected.chartBars, "\(context): chart")
        #expect(outline.albumCount == expected.albumCount, "\(context): total")
    }

    private func album(_ id: String, _ title: String, _ artist: String, _ year: Int?) -> Album {
        Album(id: id, title: title, artistName: artist, year: year)
    }
}
