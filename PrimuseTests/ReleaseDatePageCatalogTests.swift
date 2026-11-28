import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// U10:资料库「发行日期」页从曲库目录列 —— 专辑先后、年代、年份、各级计数与分布图,与模型在内存里时
/// `ReleaseDateBrowseLayoutBuilder.layout(albums: visibleAlbums, …)`(页面 `ReleaseDateLayoutCache` 用的那一份)逐项相同;
/// 「在本页里找」与 `filtered` 相同;模型真放掉之后、这次启动根本没装模型时都答,不装、不读整库数组。
@MainActor
final class ReleaseDatePageCatalogTests: LibraryReadyCatalogFixture {
    private static let currentYear = Calendar.current.component(.year, from: Date())

    /// 夹具之外加的专辑:同年不同艺人(大小写只差一个字母)、「更早」、没有年份、两位数年份、明年、写成日期串、
    /// 没有艺术家(占位名排在同一年的最后)、停用源里的一张(不可见)。
    static func releaseFixture(prefix: String) -> [Song] {
        var songs = catalogFixture(prefix: prefix)
        func add(_ id: String, album: String, artist: String?, year: Int?, source: String = sourceA) {
            var song = Song(
                id: "\(prefix)-rd-\(id)", title: "Track \(id)", albumTitle: album, artistName: artist, albumArtistName: artist,
                trackNumber: 1, discNumber: 1, duration: 200 + Double(songs.count), fileFormat: .flac,
                filePath: "/Music/Release/\(id).flac", sourceID: source, genre: "Pop", year: year
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_300_000 + Double(songs.count))
            songs.append(song)
        }
        add("same-a", album: "Same Year A", artist: "Zed", year: 2001)
        add("same-b", album: "Same Year B", artist: "zed", year: 2001)
        add("same-c", album: "Same Year C", artist: "Alpha", year: 2001)
        add("old", album: "Old Record", artist: "Elder", year: 1958)
        add("older", album: "Older Record", artist: "Elder", year: 1931)
        add("none", album: "No Year", artist: "Quiet", year: nil)
        add("two-digit", album: "Two Digit", artist: "Quiet", year: 87)
        add("next-year", album: "Next Year", artist: "Soon", year: currentYear + 1)
        add("date-string", album: "Date String", artist: "Soon", year: 20150101)
        add("nobody", album: "Nobody's", artist: nil, year: 2001)
        add("sixties", album: "Sixties", artist: "Beat", year: 1966)
        add("hidden", album: "Hidden Year", artist: "Ghost", year: 1977, source: sourceB)
        return songs
    }

    private struct Expected {
        let layout: ReleaseDateBrowseLayout

        var ids: [String] { layout.decades.flatMap { $0.years.flatMap { $0.albums.map(\.id) } } }
    }

    private func expected(_ library: MusicLibrary) -> Expected {
        Expected(layout: ReleaseDateBrowseLayoutBuilder.layout(
            albums: library.visibleAlbums, currentYear: Self.currentYear,
            unknownArtistName: String(localized: "unknown_artist")
        ))
    }

    private func query(find: String) -> ReleaseDateCatalogQuery {
        ReleaseDateCatalogQuery(
            unknownArtistName: String(localized: "unknown_artist"), currentYear: Self.currentYear,
            find: LibraryFindPolicy.query(find)
        )
    }

    private func catalogPage(_ library: MusicLibrary, find: String) async throws -> (albums: [Album], rows: LibraryListRows) {
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let query = query(find: find)
        let rows = try await reader.read { try query.fetchRows($0) }
        let ids = Array(rows.ids)
        let cache = reader.rowCache
        let items = try await reader.read { try query.materialize(ids, catalog: $0, rowCache: cache) }
        XCTAssertEqual(items.count, ids.count, "every key materializes")
        return (ids.compactMap { items[$0] }, rows)
    }

    private func assertPages(
        _ library: MusicLibrary, _ expected: Expected, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let eras = Set(expected.layout.decades.map(\.era))
        XCTAssertTrue(eras.contains(.earlier) && eras.contains(.unknown) && eras.contains(.decade(1960)),
                      "\(step): the fixture spans earlier, a decade and unknown", file: file, line: line)
        // 不找:先后、年代、年份、计数、分布图。
        let page = try await catalogPage(library, find: "")
        let outline = ReleaseDateBrowseOutline(sections: page.rows.browseSections, currentYear: Self.currentYear)
        XCTAssertEqual(page.albums.map(\.id), expected.ids, "\(step): album order", file: file, line: line)
        XCTAssertEqual(page.albums.map(\.title), expected.layout.decades.flatMap { $0.years.flatMap { $0.albums.map(\.title) } },
                       "\(step): album titles", file: file, line: line)
        XCTAssertEqual(outline.decades.map(\.era), expected.layout.decades.map(\.era), "\(step): eras", file: file, line: line)
        XCTAssertEqual(outline.decades.map(\.albumCount), expected.layout.decades.map(\.albumCount),
                       "\(step): decade counts", file: file, line: line)
        XCTAssertEqual(outline.decades.map { $0.years.map(\.year) }, expected.layout.decades.map { $0.years.map(\.year) },
                       "\(step): years", file: file, line: line)
        XCTAssertEqual(outline.decades.flatMap { $0.years.map { $0.range.map { page.albums[$0].id } } },
                       expected.layout.decades.flatMap { $0.years.map { $0.albums.map(\.id) } },
                       "\(step): albums of each year", file: file, line: line)
        XCTAssertEqual(outline.chartBars, expected.layout.chartBars, "\(step): chart", file: file, line: line)
        XCTAssertEqual(outline.albumCount, expected.layout.albumCount, "\(step): total", file: file, line: line)

        // 「在本页里找」:按专辑名、艺术家、年份,同内存那一页的 `filtered`。
        for find in ["zed", "20", "1958", "record", "ＺＥＤ  same", "no such album"] {
            let found = try await catalogPage(library, find: find)
            let foundOutline = ReleaseDateBrowseOutline(sections: found.rows.browseSections, currentYear: Self.currentYear)
            let query = try XCTUnwrap(LibraryFindPolicy.query(find))
            let want = expected.layout.filtered { ReleaseDateCatalogQuery.matches(query, $0) }
            XCTAssertEqual(found.albums.map(\.id), want.decades.flatMap { $0.years.flatMap { $0.albums.map(\.id) } },
                           "\(step): find \(find)", file: file, line: line)
            XCTAssertEqual(foundOutline.decades.map(\.era), want.decades.map(\.era), "\(step): find \(find) eras", file: file, line: line)
            XCTAssertEqual(foundOutline.decades.map(\.albumCount), want.decades.map(\.albumCount),
                           "\(step): find \(find) counts", file: file, line: line)
            XCTAssertEqual(foundOutline.decades.map { $0.years.map(\.year) }, want.decades.map { $0.years.map(\.year) },
                           "\(step): find \(find) years", file: file, line: line)
        }
    }

    func testReleaseDatesFromTheCatalogEqualTheModel() async throws {
        let prefix = "release-dates"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.releaseFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let expected = expected(library)
        XCTAssertFalse(expected.ids.contains("\(prefix)-rd-hidden"), "the disabled source's album is not visible")
        try await assertPages(library, expected, "loaded")

        let before = try await releaseForReal(library)
        try await assertPages(library, expected, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")
    }

    func testReleaseDatesAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let wait = MusicLibrary.unloadedLaunchCatalogWait
        MusicLibrary.unloadedLaunchCatalogWait = .seconds(10)
        defer { MusicLibrary.unloadedLaunchCatalogWait = wait }
        let name = "release-dates-unloaded"
        let (source, storage) = try await launchFixture(name, songs: Self.releaseFixture(prefix: name))
        let library = await launch(try copyOfDirectory(storage, "\(name)-launch"), unloaded: true)
        XCTAssertEqual(library.songModelLaunch, "unloaded")
        try await waitUntilUsable(library)
        try await waitUntil("\(name): catalog readable") { library.readableCatalogReader != nil }
        let stats = library.songModelResidencyStatistics
        XCTAssertEqual(stats.loads, 0)
        try await assertPages(library, expected(source), "unloaded launch")
        assertNoLoadAndNoArrayRead(library, since: stats, "unloaded launch")
    }

    /// 两张表里发行日期页都改成读目录;Mac 侧栏与 iPhone 分类同一个规则。
    func testTheReleaseDatePageReadsTheCatalogOnBothPlatforms() {
        XCTAssertEqual(LibraryReadyContent<EmptyView>.readiness(for: .releaseDate), .catalog)
        XCTAssertEqual(MacPageKind.section(.releaseDate).readiness, .catalog)
        XCTAssertEqual(MacPageKind.section(.releaseDate).readiness, LibraryReadyContent<EmptyView>.readiness(for: .releaseDate))
    }
}
