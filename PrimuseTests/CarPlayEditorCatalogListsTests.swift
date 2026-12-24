import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U11:手机上 CarPlay 编辑器(设置 → CarPlay)在歌曲模型不在内存里时 ——「添加内容」的歌与专辑候选(整份、按查找词筛)、
/// 预览里「歌曲」「专辑」「艺人」分页的前几项、艺人 / 歌单 / 专辑 / 文件夹那一页的歌、搜索结果 —— 从曲库目录取,
/// 与模型在内存里时那份整库投影(`CarPlayEditorCatalog.project`)逐项相同,不装模型、不读整库数组;还没答出时是 nil
/// (预览转圈),目录读不了时不去读。真放掉之后与这次启动没装模型时都一样。
@MainActor
final class CarPlayEditorCatalogListsTests: LibraryReadyCatalogFixture {
    #if os(iOS)
    private static let pickerQueries = ["", "track", "BLUE", "  apple ", "2", "zz-none"]
    private static let searches = ["blue", "ADA", "track", "Nina", "zz-none"]

    private func describe(_ items: [CarPlayHomeItem]?) -> [String]? {
        items?.map { item in
            "\(item.id)|\(item.title)|\(item.subtitle ?? "-")|\(item.symbol)|\(item.artwork?.cacheIdentity ?? "-")"
                + "|\(item.enabled)|\(item.target)"
        }
    }

    private func describe(_ items: [CarPlayLayoutItem]) -> [String] {
        items.map { "\($0.id)|\($0.kind.rawValue)|\($0.targetID)|\($0.title)" }
    }

    private func describe(_ artists: [Artist]?) -> [String]? {
        artists?.map { "\($0.id)|\($0.name)|\($0.albumCount)|\($0.songCount)" }
    }

    private struct Expected {
        var picker: [String: [String]] = [:]
        var preview: [CarPlayEditorPreviewLists.Request: [String]] = [:]
        var artists: [String] = []
    }

    /// 模型在内存里时那份投影里,编辑器各处读到的(同 `CarPlayContentPicker.search`、`CarPlayEditorCanvas` 的写法)。
    private func expected(_ library: MusicLibrary, playlistID: String, folderIDs: [String]) throws -> Expected {
        let snapshot = CarPlayEditorCatalog.project(CarPlayEditorCatalog.memoryInput(
            library, wanted: [], now: Date(), intelligentOrder: [], recentIDs: [], intents: []
        ))
        var expected = Expected()
        for kind in [CarPlayLayoutItem.Kind.song, .album] {
            for raw in Self.pickerQueries {
                let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let items = (snapshot.searchItems[kind] ?? []).filter { query.isEmpty || $0.title.localizedStandardContains(query) }
                expected.picker["\(kind.rawValue)/\(query)"] = describe(items)
            }
        }
        XCTAssertGreaterThan(expected.picker["song/"]?.count ?? 0, 10)
        expected.preview[.songs] = describe(Array((snapshot.entries[.song] ?? []).prefix(60)))
        expected.preview[.albums] = describe(Array((snapshot.entries[.album] ?? []).prefix(60)))
        expected.artists = describe(Array(snapshot.artists.prefix(60))) ?? []
        XCTAssertGreaterThan(expected.artists.count, 3)
        for artist in snapshot.artists {
            expected.preview[.artistSongs(artist.id)] = describe(Array(
                (snapshot.artistSongs[artist.id] ?? []).lazy.compactMap { snapshot.lookup[.song]?[$0] }.prefix(60)
            ))
        }
        let members = library.rawSongIDs(forPlaylist: playlistID)
        expected.preview[.playlistSongs(playlistID, members: members)] = describe(snapshot.detail(for: CarPlayHomeItem(
            id: playlistID, title: "-", target: .playlist(playlistID, directly: false)
        )))
        for album in snapshot.entries[.album] ?? [] {
            guard case .album(let id, _) = album.target else { continue }
            expected.preview[.albumSongs(id)] = describe(snapshot.detail(for: album))
        }
        expected.preview[.folderSongs(folderIDs)] = describe(Array(folderIDs.lazy.compactMap { snapshot.lookup[.song]?[$0] }.prefix(30)))
        for query in Self.searches {
            expected.preview[.search(query)] = describe(Array((snapshot.entries[.song] ?? []).lazy.filter {
                $0.title.localizedStandardContains(query) || ($0.subtitle?.localizedStandardContains(query) ?? false)
            }.prefix(60)))
        }
        return expected
    }

    private func assertFromTheCatalog(
        _ library: MusicLibrary, _ expected: Expected, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let host = try XCTUnwrap(library.catalogHost)
        for kind in [CarPlayLayoutItem.Kind.song, .album] {
            for raw in Self.pickerQueries {
                let query = CarPlayPickerCatalogQuery(kind: kind, query: raw.trimmingCharacters(in: .whitespacesAndNewlines))
                let rowCache = host.reader.rowCache
                let items = try await host.reader.read { catalog -> [CarPlayLayoutItem] in
                    let rows = Array(try query.fetchRows(catalog).ids)
                    let byRow = try query.materialize(rows, catalog: catalog, rowCache: rowCache)
                    return rows.compactMap { byRow[$0] }
                }
                XCTAssertEqual(describe(items), expected.picker["\(kind.rawValue)/\(query.query)"],
                               "\(step): picker \(kind) '\(raw)'", file: file, line: line)
            }
        }
        // 编辑器用的列表(先取好再换上,查找词换了先留着上一份)。
        let list = CarPlayPickerCatalogList()
        list.update(CarPlayPickerCatalogKey(kind: .album, query: ""), host: host, query: CarPlayPickerCatalogQuery(kind: .album, query: ""))
        try await waitUntil("\(step): picker list", file: file, line: line) { list.model != nil }
        XCTAssertEqual(list.model?.count, expected.picker["album/"]?.count, "\(step): picker list count", file: file, line: line)
        list.reset()

        let lists = CarPlayEditorPreviewLists()
        XCTAssertNil(lists.items(.songs, generation: 1, library: library), "\(step): not answered yet (spinner, not empty)")
        for request in expected.preview.keys { _ = lists.items(request, generation: 1, library: library) }
        _ = lists.artists(generation: 1, library: library)
        await lists.waitForAnswers()
        for (request, rows) in expected.preview {
            XCTAssertEqual(describe(lists.items(request, generation: 1, library: library)), rows,
                           "\(step): \(request)", file: file, line: line)
        }
        XCTAssertEqual(describe(lists.artists(generation: 1, library: library)), expected.artists,
                       "\(step): artists", file: file, line: line)
    }

    /// 歌单:可见的两首、停用源里的一首、一个不存在的 id、重复的一首。文件夹那一页:几首可见的、一首停用源的、一个不存在的。
    private func playlist(_ library: MusicLibrary, prefix: String) -> (playlistID: String, folderIDs: [String]) {
        let members = ["comp-2", "blueb-1", "no-such-song", "blue-3", "comp-2", "num-10"].map { "\(prefix)-\($0)" }
        let playlist = library.createPlaylist(name: "Editor", songIDs: members)
        let folder = ["blue-4", "blueb-2", "missing", "blue-1", "rain"].map { "\(prefix)-\($0)" }
        return (playlist.id, folder)
    }

    func testCarPlayEditorListsFromTheCatalogEqualTheProjection() async throws {
        let prefix = "editor-lists"
        let (library, _) = try makeLaunchedTwin(prefix, songs: CarPlayReleasedListsTests.carPlayFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let small = playlist(library, prefix: prefix)
        let expected = try expected(library, playlistID: small.playlistID, folderIDs: small.folderIDs)

        let before = try await releaseForReal(library)
        try await assertFromTheCatalog(library, expected, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:不去读,还没答过的是 nil(转圈),不是空的。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let blind = CarPlayEditorPreviewLists()
        XCTAssertNil(blind.items(.albums, generation: 1, library: library))
        await blind.waitForAnswers()
        XCTAssertNil(blind.items(.albums, generation: 1, library: library), "cannot answer: nil, not empty")
        XCTAssertFalse(FavoriteCatalogCandidates().answers(library))
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable")
    }

    /// 预览的一份没读出来:隔一会儿让页面再要一次,不一直转圈(首页投影的代没变,别的时候不会再问)。
    func testCarPlayEditorPreviewAsksAgainAfterAReadThatFailed() async throws {
        let prefix = "editor-retry"
        let (library, _) = try makeLaunchedTwin(prefix, songs: CarPlayReleasedListsTests.carPlayFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let host = try XCTUnwrap(library.catalogHost)
        // 镜像给不出目录,修订号却已经说可读:这时的读都抛「答不了」。
        host.mirror.setReadable(false)
        defer { host.mirror.setReadable(true) }
        try await waitUntil("the catalog is gone") { !host.revisions.isReadable }
        host.revisions.setReadable(true)

        let lists = CarPlayEditorPreviewLists()
        XCTAssertNil(lists.items(.songs, generation: 1, library: library))
        await lists.waitForAnswers()
        let shown = lists.revision
        XCTAssertNil(lists.items(.songs, generation: 1, library: library), "not read is not \"no songs\"")
        await lists.waitForAnswers()

        host.mirror.setReadable(true)
        try await waitUntil("the preview is redrawn") { lists.revision != shown }
        _ = lists.items(.songs, generation: 1, library: library)
        await lists.waitForAnswers()
        XCTAssertFalse(try XCTUnwrap(lists.items(.songs, generation: 1, library: library)).isEmpty)
    }

    func testCarPlayEditorListsAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let name = "editor-lists-unloaded"
        let unloaded = try await launchWithoutTheSongModel(name)
        let kept = try XCTUnwrap(unloaded.source.allPlaylists.first { $0.name == "Kept" })
        let folder = ["blue-4", "blueb-2", "missing", "blue-1", "rain"].map { "\(name)-\($0)" }
        let expected = try expected(unloaded.source, playlistID: kept.id, folderIDs: folder)
        let stats = TwinBaseline()
        try await assertFromTheCatalog(unloaded.library, expected, "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }
    #endif
}
