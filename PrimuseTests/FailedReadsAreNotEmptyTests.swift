import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 读不出来不是「没有」:专辑页读目录失败会重读、用完了给重试(不是一直转圈,也不说「没有专辑」);
/// 要先读曲库的动作读失败时告诉用户;搜索兜底读目录而不是拿一份空快照;智能歌单算不出来不记成空;
/// 手动发行类别读不到歌时不写。
@MainActor
final class FailedReadsAreNotEmptyTests: XCTestCase {
    private final class CatalogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var catalog: LibraryCatalog?

        func get() -> LibraryCatalog? {
            lock.lock()
            defer { lock.unlock() }
            return catalog
        }

        func set(_ catalog: LibraryCatalog?) {
            lock.lock()
            defer { lock.unlock() }
            self.catalog = catalog
        }
    }

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FailedReads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCatalog(songs: Int = 5) throws -> LibraryCatalog {
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
        _ = try catalog.apply(upserts: LibraryCatalogMirrorTests.makeSongs(songs))
        try catalog.setGroupingConfiguration(LibraryCatalogMirrorTests.defaultInputs.grouping)
        try catalog.markAuthoritative(minimumSongsContentRevision: try catalog.songsContentRevision())
        return catalog
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private typealias SongList = LibraryCatalogBrowseList<LibrarySongListQuery, String>
    private var query: LibrarySongListQuery { LibrarySongListQuery(.sorted(.title, .visibleMusic)) }

    // MARK: F1: album grid list

    func testFailedReadRetriesByItselfAndRecoversWhenTheCatalogCanAnswer() async throws {
        let box = CatalogBox()
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = SongList(retryDelays: [.milliseconds(200), .milliseconds(200)])
        list.update("k", reader: reader, revisions: nil, query: query)
        await waitUntil { list.failedKey == "k" }
        XCTAssertEqual(list.failedKey, "k")
        XCTAssertNil(list.model, "a failed read has no list to show")
        XCTAssertFalse(list.hasGivenUp, "the first failures are retried, not final")

        box.set(try makeCatalog())
        await waitUntil { list.model != nil }
        XCTAssertNotNil(list.model, "the retry reads the catalog once it can answer")
        XCTAssertNil(list.failedKey)
        XCTAssertEqual(list.failureCount, 0)
        XCTAssertEqual(list.model?.count, 5)
    }

    func testAutomaticRetriesAreBoundedAndManualRetryReadsAgain() async throws {
        let box = CatalogBox()
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = SongList(retryDelays: [.milliseconds(10), .milliseconds(10)])
        list.update("k", reader: reader, revisions: nil, query: query)
        await waitUntil { list.hasGivenUp }
        XCTAssertTrue(list.hasGivenUp)
        XCTAssertEqual(list.failureCount, 3, "one read plus the two automatic retries")
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(list.failureCount, 3, "no further automatic reads once it gave up")

        box.set(try makeCatalog())
        list.retry()
        await waitUntil { list.model != nil }
        XCTAssertEqual(list.model?.count, 5)
        XCTAssertFalse(list.hasGivenUp)
        XCTAssertNil(list.failedKey)
    }

    func testAnOldFailureDoesNotBlockReadingThatKeyAgainLater() async throws {
        let box = CatalogBox()
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = SongList()
        list.update("a", reader: reader, revisions: nil, query: query)
        await waitUntil { list.failedKey == "a" }
        XCTAssertEqual(list.failedKey, "a")

        box.set(try makeCatalog())
        list.update("b", reader: reader, revisions: nil, query: query)
        await waitUntil { list.key == "b" }
        XCTAssertEqual(list.key, "b")
        XCTAssertNil(list.failedKey, "a different request supersedes the old failure")

        list.update("a", reader: reader, revisions: nil, query: query)
        await waitUntil { list.key == "a" }
        XCTAssertEqual(list.key, "a", "the key that failed before can be read once the catalog answers")
    }

    func testAlbumPageSaysEmptyOnlyWhenTheCatalogSaidZero() {
        typealias Key = AlbumGridCatalogKey
        XCTAssertTrue(Key.libraryHasNoAlbums(readableCount: 0, hasCatalog: true, listCount: nil))
        XCTAssertFalse(Key.libraryHasNoAlbums(readableCount: 12, hasCatalog: true, listCount: 0))
        XCTAssertFalse(Key.libraryHasNoAlbums(readableCount: nil, hasCatalog: true, listCount: nil),
                       "an unreadable catalog is not an empty library")
        XCTAssertTrue(Key.libraryHasNoAlbums(readableCount: nil, hasCatalog: true, listCount: 0))
        XCTAssertFalse(Key.libraryHasNoAlbums(readableCount: nil, hasCatalog: true, listCount: 3))
        XCTAssertTrue(Key.libraryHasNoAlbums(readableCount: nil, hasCatalog: false, listCount: nil))
    }

    // MARK: F4: actions that need the whole list

    func testActionWithoutIDsTellsTheUserInsteadOfDoingNothing() {
        var notified = 0
        var delivered: [[String]] = []
        LibraryReadFailureNotice.deliver(nil, notify: { notified += 1 }) { delivered.append($0) }
        XCTAssertEqual(notified, 1)
        XCTAssertTrue(delivered.isEmpty)

        LibraryReadFailureNotice.deliver([], notify: { notified += 1 }) { delivered.append($0) }
        XCTAssertEqual(notified, 1, "a list that really is empty is not a failure")
        XCTAssertTrue(delivered.isEmpty)

        LibraryReadFailureNotice.deliver(["a", "b"], notify: { notified += 1 }) { delivered.append($0) }
        XCTAssertEqual(notified, 1)
        XCTAssertEqual(delivered, [["a", "b"]])
    }

    // MARK: F6: search fallback

    func testFallbackSearchReadsTheCatalogInBatchesAndMatchesTheInMemoryWorker() async throws {
        let catalog = try makeCatalog(songs: 12)
        let box = CatalogBox()
        box.set(catalog)
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let all = LibraryCatalogMirrorTests.makeSongs(12)
        for query in ["Title 1", "title", "Singer 1", "zz-none"] {
            let expected = LibrarySearchWorker.compute(
                query: query, songs: all, albums: [], cache: LibrarySearchCache(), includeLyrics: false
            )
            let streamed = await LibrarySearchCatalogFallback.compute(
                query: query, songs: [], reader: reader, scope: .everything, albums: [], cache: LibrarySearchCache(),
                includeLyrics: false, batchSize: 2
            )
            XCTAssertEqual(streamed?.songResults.map(\.id), expected.songResults.map(\.id), "query \(query)")
        }
        let limited = await LibrarySearchCatalogFallback.compute(
            query: "Title", songs: [], reader: reader, scope: .everything, albums: [], cache: LibrarySearchCache(),
            includeLyrics: false, songLimit: 3, batchSize: 2
        )
        XCTAssertEqual(limited?.songResults.count, 3, "the limit holds across batches")
    }

    func testFallbackSearchReportsAnUnreadableCatalogInsteadOfNoMatches() async {
        let reader = LibraryCatalogReader(catalog: { nil })
        let streamed = await LibrarySearchCatalogFallback.compute(
            query: "Title", songs: [], reader: reader, scope: .everything, albums: [], cache: LibrarySearchCache()
        )
        XCTAssertNil(streamed, "could not search is not the same as no matches")

        let noReaderNoSongs = await LibrarySearchCatalogFallback.compute(
            query: "Title", songs: [], reader: nil, albums: [], cache: LibrarySearchCache(), emptyMeansUnreadable: true
        )
        XCTAssertNil(noReaderNoSongs)

        let withSongs = await LibrarySearchCatalogFallback.compute(
            query: "Title", songs: LibraryCatalogMirrorTests.makeSongs(3), reader: nil, albums: [],
            cache: LibrarySearchCache(), emptyMeansUnreadable: true
        )
        XCTAssertEqual(withSongs?.songResults.count, 3)
    }

    // MARK: F3: smart playlist evaluation

    func testFailedSmartPlaylistEvaluationIsNotCachedAndKeepsTheLastGoodResult() async throws {
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs(LibraryCatalogMirrorTests.makeSongs(3, prefix: "sp"))
        let smart = SmartPlaylist(name: "All", sortField: .title, sortDirection: .ascending)
        let history = PlayHistoryStore.shared
        var good: [String] = []
        for _ in 0..<200 where good.count != 3 {
            library.smartPlaylistMatchCache.removeAll()
            good = SmartPlaylistEngine.match(smart, in: library, history: history).map(\.id)
            if good.count != 3 { try await Task.sleep(for: .milliseconds(25)) }
        }
        XCTAssertEqual(good.count, 3)
        XCTAssertNotNil(library.smartPlaylistMatchCache[smart.id])

        SmartPlaylistEngine.catalogEvaluationFailsForTesting = true
        defer { SmartPlaylistEngine.catalogEvaluationFailsForTesting = false }
        // 库变了(输入变了)而这次算不出来:给上一份算好的,不记空结果。
        library.addSongs(LibraryCatalogMirrorTests.makeSongs(1, prefix: "later"))
        for _ in 0..<100 where library.musicSongs.count != 4 { try await Task.sleep(for: .milliseconds(10)) }
        let whileFailing = SmartPlaylistEngine.match(smart, in: library, history: history).map(\.id)
        XCTAssertEqual(whileFailing, good, "the last good result stays while the catalog cannot answer")

        library.smartPlaylistMatchCache.removeAll()
        XCTAssertTrue(SmartPlaylistEngine.match(smart, in: library, history: history).isEmpty)
        XCTAssertNil(library.smartPlaylistMatchCache[smart.id], "a failed evaluation must not be cached as empty")

        SmartPlaylistEngine.catalogEvaluationFailsForTesting = false
        let recovered = SmartPlaylistEngine.match(smart, in: library, history: history)
        XCTAssertFalse(recovered.isEmpty, "the next read evaluates again instead of replaying the cached failure")
    }

    // MARK: F12: manual release category

    func testReleaseCategoryIsNotWrittenWhenTheAlbumSongsCouldNotBeRead() throws {
        let suite = "FailedReads.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlbumReleaseCategoryStore(defaults: defaults)
        let album = Album(id: "album-1", title: "Album", artistName: "Artist")
        var notified = 0

        XCTAssertFalse(AlbumReleaseCategoryWriter.set(.live, selected: true, album: album, songs: nil, store: store,
                                                      notify: { notified += 1 }))
        XCTAssertFalse(AlbumReleaseCategoryWriter.setAutomatic(album: album, songs: nil, store: store,
                                                               notify: { notified += 1 }))
        XCTAssertEqual(notified, 2)
        XCTAssertEqual(store.revision, 0, "nothing was written")
        XCTAssertNil(store.override(albumID: album.id))

        let songs = LibraryCatalogMirrorTests.makeSongs(2)
        XCTAssertTrue(AlbumReleaseCategoryWriter.set(.live, selected: true, album: album, songs: songs, store: store,
                                                     notify: { notified += 1 }))
        XCTAssertEqual(notified, 2)
        XCTAssertEqual(store.override(albumID: album.id, songIDs: songs.map(\.id)), [.album, .live], "the automatic category plus the added one")
        XCTAssertNotNil(store.override(albumID: "x", songIDs: [songs[0].id]), "the choice is also kept per song")
    }
}
