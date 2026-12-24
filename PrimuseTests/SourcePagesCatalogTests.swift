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
        let songs = library.sourceVisibleSongs(sourceID)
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
        let songs = library.sourceVisibleSongs(Self.sourceA).filter { !nonMusic.contains($0.id) }
        XCTAssertFalse(songs.isEmpty)
        XCTAssertLessThan(songs.count, library.sourceVisibleSongs(Self.sourceA).count, "spoken word and ambient are left out")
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

    #if os(iOS)
    func testSourceOverviewShowsBookAndChapterCountsOnlyForAudiobookSources() async throws {
        let source = MusicSource(name: "Books", type: .audiobookshelf, songCount: 1)
        let book = Song(
            id: "six-chapters", title: "Morning", albumTitle: "Morning", artistName: "Reader",
            duration: 600, fileFormat: .m4a, filePath: "/Books/Morning.m4b", sourceID: source.id,
            genre: "Audiobook", contentMetadata: SongContentMetadata(
                isFileInspectionComplete: true, releaseType: "audiobook", embeddedChapterCount: 6
            )
        )
        let (library, _) = try makeLaunchedTwin("overview", songs: Self.fixture(), extra: [book])
        await library.waitForCatalogMirror()
        let scan = ScanService(fileManager: ScanStateRootFileManager(root: directory))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previous?.makeKey()
        }
        func show(_ source: MusicSource) {
            let metrics = SourceOverviewMetrics(source: source).environment(library).environment(scan)
            window.rootViewController = UIHostingController(rootView: metrics)
            window.makeKeyAndVisible()
        }
        func shows(_ label: String, count: Int? = nil) -> Bool {
            window.layoutIfNeeded()
            return AccessibilityTreeForTests.first(in: window) { element in
                guard let text = element.accessibilityLabel, text.contains(label) else { return false }
                guard let count else { return true }
                return text.contains(count.formatted()) || element.accessibilityValue == count.formatted()
            } != nil
        }

        let books = String(localized: "source_card_metric_books")
        let chapters = String(localized: "chapters_title")
        let musicLabels = [String(localized: "tab_songs"), String(localized: "tab_albums"), String(localized: "tab_artists")]
        show(source)
        try await waitUntil("one book with six embedded chapters") { shows(books, count: 1) && shows(chapters, count: 6) }
        XCTAssertTrue(shows(String(localized: "source_overview_last_scan")))
        for label in musicLabels { XCTAssertFalse(shows(label), label) }

        // 扫描数到的 4 是目录或分页,不写成章数:扫描途中打开也是库里的 6 章。
        scan.scanStates[source.id] = .init(isScanning: true, scannedCount: 4)
        show(source)
        try await waitUntil("a scan keeps the stored total") { shows(books, count: 1) && shows(chapters, count: 6) }
        XCTAssertFalse(shows(chapters, count: 4))

        // 库里还没有这个源的书:头一次扫描途中既不写 0 也不写 4,扫完仍没有才写 0。
        let empty = MusicSource(name: "New Books", type: .audiobookshelf)
        scan.scanStates[empty.id] = .init(isScanning: true, scannedCount: 4)
        show(empty)
        try await waitUntil("a first scan has no total yet") { shows(books) && shows(chapters) }
        XCTAssertFalse(shows(chapters, count: 0))
        XCTAssertFalse(shows(chapters, count: 4))
        scan.scanStates[empty.id] = nil
        try await waitUntil("settled chapter count") { shows(chapters, count: 0) }

        show(MusicSource(id: Self.sourceA, name: "Music", type: .navidrome, songCount: 12))
        try await waitUntil("music overview") { musicLabels.allSatisfy { shows($0) } }
        XCTAssertFalse(shows(books))
        XCTAssertFalse(shows(chapters))
    }
    #endif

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
        let name = "source-pages-unloaded"
        let (source, storage) = try await launchFixture(name, songs: Self.fixture(prefix: name))
        let expected = try await expected(source, manager: sourceManager(for: source))
        let library = await launch(try copyOfDirectory(storage, "\(name)-launch"), unloaded: true)
        try await waitUntilUsable(library)
        try await waitUntil("\(name): catalog readable") { library.readableCatalogReader != nil }
        let stats = TwinBaseline()
        try await assertPages(library, expected, manager: sourceManager(for: library), "unloaded launch")
        assertNoLoadAndNoArrayRead(library, since: stats, "unloaded launch")
    }

    func testRuleEditorPreviewAnswersWhileReleasedAndHoldsWhenTheCatalogCannot() async throws {
        let prefix = "editor-preview"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let initialPreviewRevision = SmartPlaylistPreviewRevision.librarySongs(library)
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
        XCTAssertEqual(SmartPlaylistPreviewRevision.librarySongs(library), initialPreviewRevision)
        assertNoLoadAndNoArrayRead(library, since: before, "preview while released")

        // 目录暂标不可读时:预览等待 caught-up reader 仍算回同一份结果,不退回空数组。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        XCTAssertFalse(SmartPlaylistEngine.matchesOnCatalog(smart, in: library))
        let fallback = await SmartPlaylistEngine.preview(for: smart, in: library, history: history)
        XCTAssertEqual(fallback.count, loaded.count, "the same preview from caught-up catalog, not an empty one")
    }

    /// 显示规则:音乐源、单个源、工具(歌词转换、重复歌曲、缓存同步)、规则编辑器、设备互传(U12)随可用就画、不占用;
    /// 文件页、元数据状态页在页内自己占用。
    func testSourcePagesToolsAndEditorsReadiness() {
        for kind in [MacPageKind.sources, .source, .tool, .smartPlaylistEditor, .transferTool] {
            XCTAssertEqual(kind.readiness, .catalog, "\(kind)")
            XCTAssertTrue(MacPageKind.showsContent(kind.readiness, isUsable: true, isReady: false), "\(kind)")
        }
        XCTAssertTrue(MacPageKind.smartPlaylistEditor.keepsInputOnRelease, "the editors keep what the user typed")
        XCTAssertFalse(MacPageKind.transferTool.keepsInputOnRelease)
    }
}
