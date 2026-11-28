import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U11:「编辑收藏」的专辑、艺人候选在歌曲模型不在内存里时从曲库目录分页列 —— 去掉已收藏的、按搜索词筛之后,
/// 与模型在内存里时 `buildFavoriteCollectionEditorContent` 对 `visibleAlbums` / `visibleArtists` 筛出来的逐项相同
/// (先后、字段),不装模型、不读整库数组;目录读不了时不从目录列(页面照旧占用模型,装回来再列)。
/// 真放掉之后与这次启动没装模型时都一样。
@MainActor
final class FavoriteEditorCandidatesCatalogTests: LibraryReadyCatalogFixture {
    private static let queries = ["", "blue", "ADA", "  mix ", "Various", "zz-none"]

    private func describe(_ albums: [Album]) -> [String] {
        albums.map { "\($0.id)|\($0.title)|\($0.artistName ?? "-")|\($0.songCount)" }
    }

    private func describe(_ artists: [Artist]) -> [String] {
        artists.map { "\($0.id)|\($0.name)|\($0.albumCount)" }
    }

    /// 已收藏:「我喜欢」、一张专辑、一位艺人、一张库里没有的专辑。
    private func pins(_ library: MusicLibrary) throws -> [QuickAccessPinReference] {
        let blue = try XCTUnwrap(library.visibleAlbums.first { $0.title == "Blue Room" })
        let ada = try XCTUnwrap(library.visibleArtists.first { $0.name == "Ada" })
        return [
            FavoriteCollectionStore.anchor,
            QuickAccessPinReference(kind: .album, itemID: blue.id),
            QuickAccessPinReference(kind: .artist, itemID: ada.id),
            QuickAccessPinReference(kind: .album, itemID: "ghost-album"),
        ]
    }

    private func expected(_ library: MusicLibrary, pins: [QuickAccessPinReference]) -> [String: (albums: [String], artists: [String])] {
        var expected: [String: (albums: [String], artists: [String])] = [:]
        for query in Self.queries {
            let content = buildFavoriteCollectionEditorContent(
                pins: pins, albums: library.visibleAlbums, artists: library.visibleArtists,
                playlists: [], playlistSongCounts: [:], query: query
            )
            expected[query] = (describe(content.albums), describe(content.artists))
        }
        XCTAssertGreaterThan(expected[""]?.albums.count ?? 0, 3)
        XCTAssertLessThan(expected[""]?.albums.count ?? 0, library.visibleAlbums.count, "the pinned album is left out")
        return expected
    }

    private func assertFromTheCatalog(
        _ library: MusicLibrary, pins: [QuickAccessPinReference],
        _ expected: [String: (albums: [String], artists: [String])], _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let host = try XCTUnwrap(library.catalogHost)
        let albumIDs = Set(pins.filter { $0.kind == .album }.map(\.itemID))
        let artistIDs = Set(pins.filter { $0.kind == .artist }.map(\.itemID))
        for query in Self.queries {
            let albums = FavoriteCandidateCatalogQuery(kind: .albums, pinnedIDs: albumIDs, query: query)
            let artists = FavoriteCandidateCatalogQuery(kind: .artists, pinnedIDs: artistIDs, query: query)
            let rowCache = host.reader.rowCache
            let candidates = try await host.reader.read { catalog -> [FavoriteCandidate] in
                var result: [FavoriteCandidate] = []
                for candidateQuery in [albums, artists] {
                    let rows = Array(try candidateQuery.fetchRows(catalog).ids)
                    let byRow = try candidateQuery.materialize(rows, catalog: catalog, rowCache: rowCache)
                    result += rows.compactMap { byRow[$0] }
                }
                return result
            }
            let catalogAlbums = candidates.compactMap { if case .album(let album) = $0 { album } else { nil } }
            let catalogArtists = candidates.compactMap { if case .artist(let artist) = $0 { artist } else { nil } }
            XCTAssertEqual(describe(catalogAlbums), expected[query]?.albums, "\(step): albums '\(query)'", file: file, line: line)
            XCTAssertEqual(describe(catalogArtists), expected[query]?.artists, "\(step): artists '\(query)'", file: file, line: line)
        }

        // 页面用的那两份列表。
        let candidates = FavoriteCatalogCandidates()
        XCTAssertTrue(candidates.answers(library), "\(step): the catalog answers, no hold", file: file, line: line)
        XCTAssertTrue(candidates.update(pins: pins, query: "", library: library), file: file, line: line)
        try await waitUntil("\(step): candidate lists", file: file, line: line) { !candidates.isPending }
        XCTAssertEqual(candidates.albums.model?.count, expected[""]?.albums.count, file: file, line: line)
        XCTAssertEqual(candidates.artists.model?.count, expected[""]?.artists.count, file: file, line: line)
        if let model = candidates.albums.model, model.count > 0, case .album(let first)? = await model.waitForItem(at: 0) {
            XCTAssertEqual(describe([first]).first, expected[""]?.albums.first, file: file, line: line)
        } else {
            XCTFail("\(step): the first album row", file: file, line: line)
        }
        candidates.albums.reset()
        candidates.artists.reset()
    }

    func testFavoriteEditorCandidatesFromTheCatalogEqualTheModel() async throws {
        let prefix = "fav-editor"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let pins = try pins(library)
        let expected = expected(library, pins: pins)
        XCTAssertFalse(FavoriteCatalogCandidates().answers(library), "loaded: the arrays answer as before")

        let before = try await releaseForReal(library)
        try await assertFromTheCatalog(library, pins: pins, expected, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:不从目录列(页面照旧占用模型)。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let blind = FavoriteCatalogCandidates()
        XCTAssertFalse(blind.answers(library))
        XCTAssertFalse(blind.update(pins: pins, query: "", library: library), "cannot answer: the page holds the model")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable")
    }

    func testFavoriteEditorCandidatesAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("fav-editor-unloaded")
        let pins = try pins(unloaded.source)
        let expected = expected(unloaded.source, pins: pins)
        let stats = unloaded.library.songModelResidencyStatistics
        try await assertFromTheCatalog(unloaded.library, pins: pins, expected, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }
}
