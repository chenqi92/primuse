import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U11:音乐源卡片「全部下载」在歌曲模型不在内存里时(真放掉、这次启动没装)从曲库目录取 ——
/// 按钮显示与否(有没有可播的歌)、确认框的估算、要下的歌(同一批、同一个先后、同样的排除)与模型在内存里时相同,
/// 歌按页取;目录答不出时不弹框、什么都不下(不是「0 首」)。按页下载与整份数组下载的结果相同(跨页、熔断、跳过)。
@MainActor
final class SourceOfflineCacheCatalogTests: LibraryReadyCatalogFixture {
    private var pageSize = 0
    private var retries = 0
    private var retryDelay: Duration = .zero

    override func setUp() async throws {
        try await super.setUp()
        pageSize = OfflineSourceCachePages.pageSize
        retries = OfflineSourceCachePageFeed.pageRetries
        retryDelay = OfflineSourceCachePageFeed.pageRetryDelay
        // 一页 4 首:夹具里的源要跨好几页。
        OfflineSourceCachePages.pageSize = 4
        OfflineSourceCachePageFeed.pageRetries = 0
        OfflineSourceCachePageFeed.pageRetryDelay = .milliseconds(10)
    }

    override func tearDown() async throws {
        OfflineSourceCachePages.pageSize = pageSize
        OfflineSourceCachePageFeed.pageRetries = retries
        OfflineSourceCachePageFeed.pageRetryDelay = retryDelay
        try await super.tearDown()
    }

    /// 源 A 里一首不能放的(没有路径、没有时长):要下的歌里没有它。
    private static func unplayable(_ prefix: String) -> Song {
        Song(id: "\(prefix)-unplayable", title: "No File", duration: 0, fileFormat: .flac, filePath: "", sourceID: sourceA)
    }

    private struct Expected {
        var songs: [Song]
        var estimate: SourceManager.OfflineSourceCacheEstimate
        var tally: OfflineSourceCacheTally
        var playableSources: Set<String>
    }

    private func expected(_ library: MusicLibrary, manager: SourceManager) async throws -> Expected {
        let playable = library.playableSongs(forSourceID: Self.sourceA)
        let songs = SourceManager.offlineBatchCandidates(playable)
        XCTAssertGreaterThan(songs.count, OfflineSourceCachePages.pageSize * 2, "several pages")
        XCTAssertFalse(songs.contains { $0.filePath.isEmpty }, "the unplayable song is left out")
        guard case .catalog(let sourceID) = SourceCacheSongs.forSource(Self.sourceA, library: library) else {
            XCTFail("single-track: source cache songs come from the catalog")
            throw CancellationError()
        }
        XCTAssertEqual(sourceID, Self.sourceA)
        let estimate = await manager.offlineSourceCacheEstimate(for: playable)
        XCTAssertEqual(estimate.totalCount, songs.count)
        return Expected(
            songs: songs, estimate: estimate, tally: OfflineSourceCacheTally(sizes: songs.map(\.fileSize)),
            playableSources: library.sourceIDsWithPlayableSongs
        )
    }

    private func assertFromTheCatalog(
        _ library: MusicLibrary, _ expected: Expected, manager: SourceManager, _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let asked = SourceCacheSongs.forSource(Self.sourceA, library: library)
        guard case .catalog(let sourceID) = asked else {
            XCTFail("\(step): the source is asked from the catalog", file: file, line: line)
            return
        }
        XCTAssertEqual(sourceID, Self.sourceA, file: file, line: line)
        let prepared = await asked.prepared(library: library, sourceManager: manager)
        guard let prepared, case .pages(let pages, let tally) = prepared.songs else {
            XCTFail("\(step): the catalog answers", file: file, line: line)
            return
        }
        XCTAssertEqual(prepared.estimate, expected.estimate, "\(step): the confirmation's numbers", file: file, line: line)
        XCTAssertEqual(tally, expected.tally, "\(step): the card's starting point", file: file, line: line)
        XCTAssertEqual(pages.rowids.count, expected.songs.count, "\(step): planned rows", file: file, line: line)
        XCTAssertGreaterThan(pages.pageCount, 2, file: file, line: line)

        let feed = OfflineSourceCachePageFeed(pages: pages)
        var fed: [Song] = []
        let counter = PageCounter()
        while let song = await feed.next(onPage: { songs in counter.record(songs.count) }) {
            fed.append(song)
        }
        XCTAssertEqual(fed.map(\.id), expected.songs.map(\.id), "\(step): same songs, same order", file: file, line: line)
        XCTAssertEqual(fed, expected.songs, "\(step): same song values", file: file, line: line)
        XCTAssertEqual(counter.pages, pages.pageCount, file: file, line: line)
        XCTAssertLessThanOrEqual(counter.largest, OfflineSourceCachePages.pageSize, "at most one page in memory", file: file, line: line)
        XCTAssertEqual(feed.vanished, 0, file: file, line: line)

        let sources = SourceCachePlayableSources()
        XCTAssertTrue(sources.hasPlayableSongs(Self.sourceB, library: library), "\(step): not answered yet: the button stays")
        await sources.waitForAnswer()
        for id in [Self.sourceA, Self.sourceB, "no-such-source"] {
            XCTAssertEqual(sources.hasPlayableSongs(id, library: library), expected.playableSources.contains(id),
                           "\(step): \(id) button", file: file, line: line)
        }
    }

    private func manager(for library: MusicLibrary) -> SourceManager {
        let manager = SourceManager(sourcesProvider: { [] })
        manager.catalogReaderProvider = { [weak library] in library?.readableCatalogReader }
        return manager
    }

    func testSourceCacheFromTheCatalogEqualsTheModel() async throws {
        let prefix = "source-cache"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.catalogFixture(prefix: prefix), extra: [Self.unplayable(prefix)])
        await assertShadowMatches(library, "fixture")
        let manager = manager(for: library)
        let expected = try await expected(library, manager: manager)
        XCTAssertEqual(expected.playableSources, [Self.sourceA])

        let before = try await releaseForReal(library)
        try await assertFromTheCatalog(library, expected, manager: manager, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "released")

        // 目录读不了:不估、不弹框、不开始下载(不是「0 首」);按钮留着(上一次的答案,没答过时当作有)。
        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        let answered = SourceCachePlayableSources()
        _ = answered.hasPlayableSongs(Self.sourceA, library: library)
        await answered.waitForAnswer()
        revisions.setReadable(false)
        defer { revisions.setReadable(true) }
        let prepared = await SourceCacheSongs.forSource(Self.sourceA, library: library)
            .prepared(library: library, sourceManager: manager)
        XCTAssertNil(prepared, "cannot answer: nothing to confirm")
        XCTAssertTrue(manager.activeOfflineSourceCacheSourceIDs.isEmpty, "no run was started")
        XCTAssertTrue(SourceCachePlayableSources().hasPlayableSongs(Self.sourceA, library: library), "unknown: the button stays")
        XCTAssertTrue(answered.hasPlayableSongs(Self.sourceA, library: library), "the last answer stays")
        assertNoLoadAndNoArrayRead(library, since: before, "released, catalog unreadable")
    }

    /// 上一个曲库还没读完就换了一个:新的那个照样要读,不能一直停在「还没答出」。
    func testSwitchingLibrariesWhileReadingAnswersForTheNewOne() async throws {
        let (first, _) = try makeLaunchedTwin("switch-first", songs: Self.catalogFixture(prefix: "switch-first"))
        let moved = Self.catalogFixture(prefix: "switch-second").map { song -> Song in
            var own = song
            own.sourceID = "switch-second"
            return own
        }
        let (second, _) = try makeLaunchedTwin("switch-second", songs: [], extra: moved)
        let sources = SourceCachePlayableSources()
        _ = sources.hasPlayableSongs(Self.sourceA, library: first)
        _ = sources.hasPlayableSongs("switch-second", library: second)
        XCTAssertNil(sources.sourceIDs, "neither library has answered yet")
        await sources.waitForAnswer()
        XCTAssertEqual(sources.sourceIDs, ["switch-second"])
    }

    func testSourceCacheAfterALaunchThatDidNotLoadTheSongModel() async throws {
        let unloaded = try await launchWithoutTheSongModel("source-cache-unloaded")
        let expected = try await expected(unloaded.source, manager: manager(for: unloaded.source))
        let stats = TwinBaseline()
        try await assertFromTheCatalog(unloaded.library, expected, manager: manager(for: unloaded.library), "unloaded launch")
        assertNoLoadAndNoArrayRead(unloaded.library, since: stats, "unloaded launch")
    }

    /// 按页下载与整份数组下载结果相同:源要求登录(每首都在连接上失败、不重试),连续三首之后熔断停下这个源,
    /// 剩下的(还没读的页也算)记作跳过 —— 两条路径试的首数、失败、跳过、停下的原因都一样;一页 2 首,跨页。
    func testPagedSourceCacheRunEqualsTheArrayRun() async throws {
        OfflineSourceCachePages.pageSize = 2
        let prefix = "source-cache-run"
        // 自己的源 id:同一个 id 在别的用例里配过别的服务器的话,缓存目录一直核对不完,一首都到不了连接,两条路径都是 0 首也算「相同」。
        let sourceID = "\(prefix)-source"
        let fixture = Self.catalogFixture(prefix: prefix).map { song -> Song in
            guard song.sourceID == Self.sourceA else { return song }
            var own = song
            own.sourceID = sourceID
            return own
        }
        let (library, _) = try makeLaunchedTwin(prefix, songs: [], extra: fixture)
        await assertShadowMatches(library, "fixture")
        let songs = SourceManager.offlineBatchCandidates(library.playableSongs(forSourceID: sourceID))
        let source = MusicSource(id: sourceID, name: "Run fixture", type: .webdav, host: "nas.invalid", authType: .none)

        func run(paged: Bool) async throws -> (result: OfflineDownloadBatchResult, attempts: Int) {
            let connector = LoginRequiredConnector(sourceID: sourceID)
            let manager = SourceManager(
                sourcesProvider: { [source] }, songsProvider: { songs }, connectorFactory: { _ in connector }
            )
            defer { manager.deleteSourceCaches(sourceID: sourceID) }
            await manager.ensureOfflineAudioSnapshot(for: songs[0])
            let result: OfflineDownloadBatchResult
            if paged {
                let plan = await OfflineSourceCachePages.plan(sourceID: sourceID, library: library)
                let pages = try XCTUnwrap(plan)
                XCTAssertGreaterThan(pages.pageCount, 3)
                result = await manager.downloadSourceForOffline(
                    sourceID: sourceID, pages: pages, tally: OfflineSourceCacheTally(sizes: songs.map(\.fileSize))
                )
            } else {
                result = await manager.downloadSourceForOffline(sourceID: sourceID, songs: songs)
            }
            XCTAssertTrue(manager.activeOfflineSourceCacheSourceIDs.isEmpty)
            XCTAssertNil(manager.offlineSourceCacheTallies[sourceID], "the run's tally is cleared")
            return (result, await connector.attempts)
        }

        let array = try await run(paged: false)
        let before = try await releaseForReal(library)
        let paged = try await run(paged: true)
        assertNoLoadAndNoArrayRead(library, since: before, "paged run")
        XCTAssertGreaterThanOrEqual(array.attempts, 3, "the songs reached the connection before the run stopped")
        XCTAssertEqual(paged.attempts, array.attempts, "the same songs were tried")
        XCTAssertEqual(paged.result.requestedCount, array.result.requestedCount)
        XCTAssertEqual(paged.result.requestedCount, songs.count)
        XCTAssertEqual(paged.result.completedCount, array.result.completedCount)
        XCTAssertEqual(paged.result.failedCount, array.result.failedCount)
        XCTAssertEqual(paged.result.inProgressCount, array.result.inProgressCount)
        XCTAssertEqual(paged.result.skippedCount, array.result.skippedCount)
        XCTAssertEqual(paged.result.stopReason, array.result.stopReason)
        XCTAssertEqual(paged.result.failureCounts, array.result.failureCounts)
        XCTAssertEqual(paged.result.wasCancelled, array.result.wasCancelled)
        XCTAssertEqual(
            array.result.completedCount + array.result.failedCount + array.result.inProgressCount + array.result.skippedCount,
            songs.count, "every song is accounted for"
        )
    }
}

@MainActor
private final class PageCounter {
    private(set) var pages = 0
    private(set) var largest = 0

    func record(_ count: Int) {
        pages += 1
        largest = max(largest, count)
    }
}

/// 每次连接都答「要登录」的假音乐源:离线下载在连接上失败,不重试,连续几首后熔断。
private actor LoginRequiredConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    private(set) var attempts = 0

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {
        attempts += 1
        throw SourceError.authenticationFailed
    }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { throw SourceError.authenticationFailed }
    func localURL(for path: String) async throws -> URL { throw SourceError.authenticationFailed }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        throw SourceError.authenticationFailed
    }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        throw SourceError.authenticationFailed
    }
}
