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

    // MARK: 共同的规矩:没读出来就再读,页面走了就停

    func testAReadThatCouldNotAnswerIsRepeatedUntilItDoes() async {
        var reads = 0
        var waits: [Int] = []
        let value = await CatalogRetry.untilAnswered(delay: { failures, _ in waits.append(failures); return .milliseconds(5) }) { () -> [String]? in
            reads += 1
            return reads < 4 ? nil : []
        }
        XCTAssertEqual(value, [], "an empty answer is an answer")
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(waits, [1, 2, 3], "the delay grows with every failed read")
    }

    @MainActor
    private final class Counter {
        var value = 0
        var waits: [Int] = []
    }

    func testAPageThatWentAwayGetsNoAnswerAndReadsAgainWhenItComesBack() async {
        let reads = Counter()
        let left = Task { @MainActor in
            await CatalogRetry.untilAnswered(delay: { _, _ in .seconds(60) }) { () -> Int? in
                reads.value += 1
                return nil
            }
        }
        await waitUntil { reads.value == 1 }
        left.cancel()
        let nothing = await left.value
        XCTAssertNil(nothing)
        XCTAssertEqual(reads.value, 1, "no read after the page is gone")

        // 读完之前页面已经走了:结果不能用(读的可能是别的页面的内容)。
        let late = Task { @MainActor in
            await CatalogRetry.untilAnswered { () -> Int? in
                try? await Task.sleep(for: .seconds(5))
                return 1
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        late.cancel()
        let discarded = await late.value
        XCTAssertNil(discarded)

        let back = await CatalogRetry.untilAnswered { () -> Int? in 7 }
        XCTAssertEqual(back, 7)
    }

    /// 自己跟着目录刷新的首页、计数、流派:没读出来就再刷新,间隔越来越长;页面走了(取消)不再刷新,读到了从头数。
    func testAFailedRefreshIsScheduledAgainUntilThePageLeaves() async {
        let refreshes = Counter()
        let timer = CatalogRetryTimer { failures, _ in refreshes.waits.append(failures); return .milliseconds(10) }
        func refresh() {
            refreshes.value += 1
            if refreshes.value < 3 { timer.failed(cost: .zero, then: refresh) } else { timer.succeeded() }
        }
        timer.failed(cost: .zero, then: refresh)
        await waitUntil { refreshes.value == 3 }
        XCTAssertEqual(refreshes.waits, [1, 2, 3])

        timer.failed(cost: .zero, then: refresh)
        timer.cancel()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(refreshes.value, 3, "the page is gone")
        XCTAssertEqual(refreshes.waits, [1, 2, 3, 1], "a read that worked starts the delays over")
    }

    /// 没读出来的那一次花了多少处理器时间要交给间隔(整库的读隔得久);只是等着的不算。
    func testTheNextAttemptKnowsWhatTheFailedReadCost() async {
        var costs: [Duration] = []
        var reads = 0
        _ = await CatalogRetry.untilAnswered(delay: { _, cost in costs.append(cost); return .milliseconds(1) }) { () -> Int? in
            reads += 1
            guard reads < 3 else { return reads }
            if reads == 1 {
                let until = CatalogRetry.cpuTime() + .milliseconds(120)
                while CatalogRetry.cpuTime() < until {}
            } else {
                try? await Task.sleep(for: .seconds(1))
            }
            return nil
        }
        XCTAssertEqual(costs.count, 2)
        XCTAssertGreaterThanOrEqual(costs.first ?? .zero, .milliseconds(120))
        XCTAssertLessThan(costs.last ?? .seconds(9), .milliseconds(700), "a read that only waited cost next to nothing")
    }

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

    /// 页面上没有重试可点的列表(发行日期、编辑收藏、CarPlay 选内容):没读出来就一直隔一段再读,不停在加载占位上。
    func testAListWithoutARetryButtonKeepsReadingUntilItIsAnswered() async throws {
        let box = CatalogBox()
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = SongList()
        list.update("k", reader: reader, revisions: nil, query: query)
        await waitUntil { list.failedKey == "k" }
        XCTAssertEqual(list.failedKey, "k")
        XCTAssertFalse(list.hasGivenUp, "nobody can tap retry, so it never stops asking")

        box.set(try makeCatalog())
        await waitUntil { list.model != nil }
        XCTAssertEqual(list.model?.count, 5)
        XCTAssertNil(list.failedKey)
        list.reset()
    }

    /// 没读出来就离开了:看不见的时候不重读,回来同一组条件马上再读(不认成「这组条件读过了」)。
    func testAListWithoutARetryButtonStopsReadingWhileItsPageIsAway() async throws {
        let box = CatalogBox()
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = SongList()
        list.update("k", reader: reader, revisions: nil, query: query)
        await waitUntil { list.failedKey == "k" }
        list.pageLeft()
        box.set(try makeCatalog())
        try await Task.sleep(for: .milliseconds(2_500))
        XCTAssertNil(list.model, "nothing is read while the page is not on screen")
        XCTAssertNil(list.failedKey)

        list.update("k", reader: reader, revisions: nil, query: query)
        await waitUntil { list.model != nil }
        XCTAssertEqual(list.model?.count, 5)

        // 还在读的时候离开、离开以后才没读出来:也不再重读。
        let empty = CatalogBox()
        let other = SongList()
        other.update("k", reader: LibraryCatalogReader(catalog: { empty.get() }), revisions: nil, query: query)
        other.pageLeft()
        await waitUntil { other.failureCount == 1 }
        XCTAssertNil(other.failedKey)
        list.reset()
        other.reset()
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

    /// 查找词刚打就清掉:查找的那一份还没读完,已经不要了,读完也不能盖到整份列表上。
    func testGoingBackToTheShownListDropsTheReadThatWasStillRunning() async throws {
        let box = CatalogBox()
        box.set(try makeCatalog())
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = SongList()
        list.update("", reader: reader, revisions: nil, query: query)
        await waitUntil { list.key == "" }
        let whole = try XCTUnwrap(list.model)

        list.update("a", reader: reader, revisions: nil, query: query)
        list.update("", reader: reader, revisions: nil, query: query)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(list.key, "")
        XCTAssertTrue(list.model === whole)

        list.update("a", reader: reader, revisions: nil, query: query)
        await waitUntil { list.key == "a" }
        XCTAssertEqual(list.key, "a", "the same search still works afterwards")
        list.reset()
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

    // MARK: F2-1: artist list

    func testArtistListRetriesAfterAFailedReadAndRecovers() async throws {
        let box = CatalogBox()
        let reader = LibraryCatalogReader(catalog: { box.get() })
        let list = ArtistCatalogList(retryDelays: [.milliseconds(100), .milliseconds(100)])
        let key = ArtistCatalogKey(search: "")
        list.update(key, reader: reader, revisions: nil, query: key.query(readingOrder: true))
        await waitUntil { list.failedKey == key }
        XCTAssertEqual(list.failedKey, key)
        XCTAssertNil(list.model, "a failed read has no artists to show")
        XCTAssertFalse(list.hasGivenUp)

        box.set(try makeCatalog())
        await waitUntil { list.model != nil }
        XCTAssertNotNil(list.model, "the automatic retry reads the catalog once it can answer")
        XCTAssertNil(list.failedKey)
    }

    func testArtistListGivesUpOnlyAfterTheRetriesAndTheTaskKeyIsNotFilteredByTheFailure() async throws {
        let reader = LibraryCatalogReader(catalog: { nil })
        let list = ArtistCatalogList(retryDelays: [.milliseconds(50)])
        let key = ArtistCatalogKey(search: "")
        list.update(key, reader: reader, revisions: nil, query: key.query(readingOrder: true))
        await waitUntil { list.hasGivenUp }
        XCTAssertTrue(list.hasGivenUp, "after the automatic retries the page shows the retry view")
        XCTAssertNil(ArtistCatalogKey.unfailed(key, failed: list.failedKey), "the failed key is not used as the page key")
        XCTAssertEqual(ArtistCatalogKey.unfailed(key, failed: nil), key)
        XCTAssertNil(ArtistCatalogKey.unfailed(nil, failed: key))
        XCTAssertEqual(ArtistCatalogKey.unfailed(ArtistCatalogKey(search: "a"), failed: key), ArtistCatalogKey(search: "a"))
    }

    // MARK: F2-2: smart playlist "could not evaluate"

    private func makeSmartLibrary() async throws -> (MusicLibrary, SmartPlaylist) {
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        library.addSongs(LibraryCatalogMirrorTests.makeSongs(3, prefix: "sp"))
        let smart = SmartPlaylist(name: "All", sortField: .title, sortDirection: .ascending)
        for _ in 0..<200 where SmartPlaylistEngine.match(smart, in: library, history: .shared).count != 3 {
            library.smartPlaylistMatchCache.removeAll()
            try await Task.sleep(for: .milliseconds(25))
        }
        library.smartPlaylistMatchCache.removeAll()
        library.smartPlaylistCatalogMatchCache.removeAll()
        return (library, smart)
    }

    func testSmartPlaylistReportsAnEvaluationFailureInsteadOfAnEmptyList() async throws {
        let (library, smart) = try await makeSmartLibrary()
        let history = PlayHistoryStore.shared
        SmartPlaylistEngine.catalogEvaluationFailsForTesting = true
        defer { SmartPlaylistEngine.catalogEvaluationFailsForTesting = false }

        XCTAssertNil(SmartPlaylistEngine.matchReportingFailure(smart, in: library, history: history))
        let ids = await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: history)
        XCTAssertNil(ids, "could not evaluate is nil, not an empty list")
        let songs = await SmartPlaylistEngine.matchedSongsReportingFailure(smart, in: library, history: history)
        XCTAssertNil(songs)
        let pageIDs = await PlaylistListCatalog.matchedSongIDs(smart, library: library)
        XCTAssertNil(pageIDs, "the playlists page gets nil and tells the user, it does not play nothing")
        let besteffort = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: history)
        XCTAssertTrue(besteffort.isEmpty, "the best-effort entry keeps answering with a list")

        SmartPlaylistEngine.catalogEvaluationFailsForTesting = false
        let recovered = await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: history)
        XCTAssertEqual(recovered?.count, 3, "the next read evaluates again")
    }

    func testSmartPlaylistRetryingReadsAgainAndGivesNilOnlyWhenEveryTryFailed() async throws {
        let (library, smart) = try await makeSmartLibrary()
        let history = PlayHistoryStore.shared
        SmartPlaylistEngine.catalogEvaluationFailsForTesting = true
        defer { SmartPlaylistEngine.catalogEvaluationFailsForTesting = false }

        let none = await SmartPlaylistEngine.matchedSongsRetrying(smart, in: library, history: history, delays: [.milliseconds(10)])
        XCTAssertNil(none)

        let recovery = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            SmartPlaylistEngine.catalogEvaluationFailsForTesting = false
        }
        let songs = await SmartPlaylistEngine.matchedSongsRetrying(
            smart, in: library, history: history, delays: Array(repeating: .milliseconds(100), count: 20)
        )
        await recovery.value
        XCTAssertEqual(songs?.count, 3, "a retry that can answer replaces the failure")
    }

    func testSmartPlaylistDetailKeepsTheLastGoodResultAndExposesTheFailure() async throws {
        let (library, smart) = try await makeSmartLibrary()
        let token = try XCTUnwrap(SmartPlaylistEngine.matchToken(for: smart, in: library, history: .shared))
        let cache = SmartPlaylistMatchedCache()

        cache.storeFailure()
        XCTAssertTrue(cache.showsFailure, "no good result yet: the page shows the retry view, not 'no songs'")
        XCTAssertFalse(cache.hasLoaded)
        cache.clearFailure()
        XCTAssertFalse(cache.showsFailure)

        let good = LibraryCatalogMirrorTests.makeSongs(3, prefix: "keep")
        cache.store(good, for: token)
        cache.storeFailure()
        XCTAssertEqual(cache.songs.map(\.id), good.map(\.id), "the last good result stays")
        XCTAssertTrue(cache.failed)
        XCTAssertFalse(cache.showsFailure, "with a good result the page keeps showing it")
        XCTAssertTrue(cache.holds(token))

        cache.store(good, for: token)
        XCTAssertFalse(cache.failed, "a later success clears the failure")
    }
}
