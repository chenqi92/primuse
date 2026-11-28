import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// U10:Mac 的「音乐源」页、单个源那一页、工具与规则编辑器改成读目录之后,模型真放掉、这次启动没装模型时
/// 各自读的那几样与模型在内存里时相同,不装、不读整库数组:
/// - 概览页的专辑数、艺人数(`sourceAlbumAndArtistCounts`);
/// - 本机占用(离线下载从目录对,`SourcePageCatalog.storageUsage`);
/// - 单个源那一页的歌(歌曲页按源列:`SongListView` 的源范围,目录排序);
/// - 规则编辑器的预览(`SmartPlaylistEngine.preview`):目录答;目录读不了时装回模型再算,不拿空数组算成 0 首。
/// 文件页、元数据状态页、设备互传还要整库数组,各自占用(这里测显示规则与占用)。
@MainActor
final class SourcePagesCatalogTests: LibraryReadyCatalogFixture {
    /// 内存那一侧的专辑数、艺人数(概览页原来的算法)。
    private func memoryCounts(_ library: MusicLibrary, _ sourceID: String) -> (albums: Int, artists: Int) {
        let songs = library.visibleSongs(forSourceID: sourceID)
        return (Set(songs.compactMap(\.albumID)).count, Set(songs.compactMap(\.artistID)).count)
    }

    /// 单个源那一页的范围(同 `SongListView.catalogBaseScope` 对一个非 Audiobookshelf 的源)。
    private func sourceScope(_ sourceID: String) -> LibrarySongScope {
        LibrarySongScope(kinds: [.music, .collectionOnly], sourceID: sourceID)
    }

    private static let orders: [LibrarySongSortOrder] = [.title, .titleDescending, .duration, .dateAdded]

    private struct Expected {
        var counts: [String: (albums: Int, artists: Int)] = [:]
        var sourceLists: [LibrarySongSortOrder: [String]] = [:]
        var storage: [String: SourceManager.SourceStorageUsage?] = [:]
    }

    private var sourceIDs: [String] { [Self.sourceA, Self.sourceB, "no-such-source"] }

    private func expected(_ library: MusicLibrary, manager: SourceManager) async throws -> Expected {
        var expected = Expected()
        for sourceID in sourceIDs { expected.counts[sourceID] = memoryCounts(library, sourceID) }
        XCTAssertGreaterThan(expected.counts[Self.sourceA]?.albums ?? 0, 1)
        XCTAssertEqual(expected.counts[Self.sourceB]?.albums, 0, "a disabled source has no visible songs")
        // 单个源那一页的歌:这个源的可见歌曲去掉有声与环境音,按页面的排序。
        let nonMusic = library.nonMusicSongIDs
        let songs = library.visibleSongs(forSourceID: Self.sourceA).filter { !nonMusic.contains($0.id) }
        XCTAssertFalse(songs.isEmpty)
        XCTAssertLessThan(songs.count, library.visibleSongs(forSourceID: Self.sourceA).count, "spoken word and ambient are left out")
        for order in Self.orders {
            expected.sourceLists[order] = SongListSnapshotBuilder.build(songs: songs, order: order, sortValues: .empty).orderedSongIDs
        }
        for sourceID in sourceIDs {
            let usage = await SourcePageCatalog.storageUsage(sourceID: sourceID, library: library, sourceManager: manager)
            XCTAssertNotNil(usage, "loaded: \(sourceID) storage is measured")
            expected.storage[sourceID] = usage
        }
        return expected
    }

    private func assertPages(
        _ library: MusicLibrary, _ expected: Expected, manager: SourceManager, _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for sourceID in sourceIDs {
            let counts = await SourcePageCatalog.albumAndArtistCounts(sourceID: sourceID, library: library)
            XCTAssertEqual(counts?.albums, expected.counts[sourceID]?.albums, "\(step): \(sourceID) albums", file: file, line: line)
            XCTAssertEqual(counts?.artists, expected.counts[sourceID]?.artists, "\(step): \(sourceID) artists", file: file, line: line)
            let usage = await SourcePageCatalog.storageUsage(sourceID: sourceID, library: library, sourceManager: manager)
            XCTAssertNotNil(usage, "\(step): \(sourceID) storage is measured", file: file, line: line)
            XCTAssertEqual(usage?.offlineDownloadSongCount, expected.storage[sourceID]??.offlineDownloadSongCount,
                           "\(step): \(sourceID) offline songs", file: file, line: line)
            XCTAssertEqual(usage?.offlineDownloadBytes, expected.storage[sourceID]??.offlineDownloadBytes,
                           "\(step): \(sourceID) offline bytes", file: file, line: line)
        }
        let hidden = await SourcePageCatalog.storageSongs(sourceID: Self.sourceB, library: library, sourceManager: manager)
        XCTAssertEqual(hidden?.count, 0, "\(step): a disabled source counts no downloads", file: file, line: line)

        let host = try XCTUnwrap(library.catalogHost)
        for order in Self.orders {
            let scope = sourceScope(Self.sourceA)
            let list = SongListCatalogList()
            let ready = await list.prepare(key: SongListCatalogList.Key(order: order, scope: scope, baseScope: scope), host: host)
            XCTAssertTrue(ready, "\(step): \(order)", file: file, line: line)
            let ids = await list.orderedSongIDs()
            XCTAssertEqual(ids, expected.sourceLists[order], "\(step): the source page in \(order) order", file: file, line: line)
            list.reset()
        }
    }

    private func sourceManager(for library: MusicLibrary) -> SourceManager {
        let manager = SourceManager(sourcesProvider: { [] })
        manager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        return manager
    }

    func testSourcePagesFromTheCatalogEqualTheModel() async throws {
        let prefix = "source-pages"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let manager = sourceManager(for: library)
        let expected = try await expected(library, manager: manager)
        try await assertPages(library, expected, manager: manager, "loaded")

        let before = try await releaseForReal(library)
        try await assertPages(library, expected, manager: manager, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:答不出(nil,页面留着上一份),不是 0 首、0 张。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let counts = await SourcePageCatalog.albumAndArtistCounts(sourceID: Self.sourceA, library: library)
        XCTAssertNil(counts, "cannot answer: no counts")
        let usage = await SourcePageCatalog.storageUsage(sourceID: Self.sourceA, library: library, sourceManager: manager)
        XCTAssertNil(usage, "cannot answer: storage is not measured")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable")
    }

    func testSourcePagesAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let wait = MusicLibrary.unloadedLaunchCatalogWait
        MusicLibrary.unloadedLaunchCatalogWait = .seconds(10)
        defer { MusicLibrary.unloadedLaunchCatalogWait = wait }
        let name = "source-pages-unloaded"
        let (source, storage) = try await launchFixture(name, songs: Self.fixture(prefix: name))
        let expected = try await expected(source, manager: sourceManager(for: source))
        let library = await launch(try copyOfDirectory(storage, "\(name)-launch"), unloaded: true)
        XCTAssertEqual(library.songModelLaunch, "unloaded")
        try await waitUntilUsable(library)
        try await waitUntil("\(name): catalog readable") { library.readableCatalogReader != nil }
        let stats = library.songModelResidencyStatistics
        try await assertPages(library, expected, manager: sourceManager(for: library), "unloaded launch")
        assertNoLoadAndNoArrayRead(library, since: stats, "unloaded launch")
    }

    /// 规则编辑器的预览:模型在内存里与放掉之后(目录答)相同,不装、不读整库数组;目录停掉以后放掉的库先占用、装回模型
    /// 再算(一次装载,`.userAction`),结果仍相同 —— 以前读到的是空数组,预览是 0 首。预览的重算标记:模型在内存里时同以前。
    func testRuleEditorPreviewAnswersWhileReleasedAndHoldsWhenTheCatalogCannot() async throws {
        let prefix = "editor-preview"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        XCTAssertEqual(SmartPlaylistPreviewRevision.librarySongs(library), library.songMutationGenerationForMaintenance,
                       "loaded: the editor re-previews on the same signal as before")
        let smart = SmartPlaylist(
            id: "draft-preview", name: "Draft",
            ruleGroups: [SmartPlaylistRuleGroup(
                rules: [SmartPlaylistRule(field: .genre, op: .contains, value: "pop")], combinator: .and, isExcluded: false
            )],
            groupCombinator: .and, limit: nil, sortField: .title, sortDirection: .ascending
        )
        let history = PlayHistoryStore.shared
        let loaded = await SmartPlaylistEngine.preview(for: smart, in: library, history: history)
        XCTAssertGreaterThan(loaded.count, 2)

        let before = try await releaseForReal(library)
        let released = await SmartPlaylistEngine.preview(for: smart, in: library, history: history)
        XCTAssertEqual(released.count, loaded.count)
        XCTAssertEqual(released.totalDuration, loaded.totalDuration, accuracy: 0.001)
        XCTAssertEqual(released.sourceCount, loaded.sourceCount)
        XCTAssertEqual(released.previewCovers.map(\.id), loaded.previewCovers.map(\.id))
        assertNoLoadAndNoArrayRead(library, since: before, "preview while released")

        // 目录读不了:不拿空数组,先装回模型。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        XCTAssertFalse(SmartPlaylistEngine.matchesOnCatalog(smart, in: library))
        let fallback = await SmartPlaylistEngine.preview(for: smart, in: library, history: history)
        XCTAssertEqual(fallback.count, loaded.count, "the same preview after loading, not an empty one")
        XCTAssertEqual(library.songModelResidencyStatistics.loads, before.loads + 1)
    }

    /// 显示规则:音乐源、单个源、工具(歌词转换、重复歌曲、缓存同步)、规则编辑器随可用就画、不占用;设备互传还要
    /// 整库数组(加载、占用);文件页、元数据状态页在页内自己占用。
    func testSourcePagesToolsAndEditorsReadiness() {
        for kind in [MacPageKind.sources, .source, .tool, .smartPlaylistEditor] {
            XCTAssertEqual(kind.readiness, .catalog, "\(kind)")
            XCTAssertTrue(MacPageKind.showsContent(kind.readiness, isUsable: true, isReady: false), "\(kind)")
        }
        XCTAssertEqual(MacPageKind.transferTool.readiness, .legacy)
        XCTAssertFalse(MacPageKind.showsContent(MacPageKind.transferTool.readiness, isUsable: true, isReady: false))
        XCTAssertTrue(MacPageKind.smartPlaylistEditor.keepsInputOnRelease, "the editors keep what the user typed")
        XCTAssertFalse(MacPageKind.transferTool.keepsInputOnRelease)
    }
}
