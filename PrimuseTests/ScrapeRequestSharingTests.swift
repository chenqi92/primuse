import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 一次刮削里同样的请求只发一次：元数据、封面两段共用一个源的搜索结果，手动歌词候选和自动取词
/// 共用同一个歌词源的结果，取详情和取封面共用同一条查询。失败的不记，下一段照旧重问。
final class ScrapeRequestSharingTests: XCTestCase {
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNYu+MRAARdAkiYxAhaAAAAAElFTkSuQmCC")!
    private let apple = ScraperSourceConfig(id: "apple", type: .itunes, isEnabled: true, priority: 0)

    private func item(_ id: String = "1") -> ScraperSearchItem {
        ScraperSearchItem(externalId: id, source: .itunes, title: "Copper Sky", artist: "North Quay",
                          album: "Paper Roads", durationMs: 180_000)
    }

    func testNumberedDTSUsesTheTitleForSearchOnlyAndNeverAcceptsTheIndexAsAMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // One deflated silent DTS frame (48 kHz stereo, 384 kb/s), without container tags.
        let compressed = try XCTUnwrap(Data(base64Encoded:
            "q//XwPjHRv7DVgdGCwbm9/UP2E7KyfFuu53AAAQKDBDA+G7X09PT9Xa9vvd972bTAAYGudfrYnYWvV639331beNQBiSg4NDIxMIhoMCABeCWY/JUmaQEAVh1IitVQgJAbUhoYmjYqlWrVoyajNNk5v9/0AyoH43/EWQyZvwDAA=="
        ))
        let frame = try (compressed as NSData).decompressed(using: .zlib) as Data
        let audio = frame + frame + frame + frame
        let stub = SharingSearchStub(items: [
            .init(externalId: "index", source: .itunes, title: "02", artist: "错误候选", durationMs: 43),
            .init(externalId: "song", source: .itunes, title: "纸船夜航", artist: "北岸", durationMs: 43),
        ])
        let service = MetadataService(scraperManager: ScraperManager(scraperFactory: { _ in stub }))
        var request = ScrapeFieldRequest()
        request.fields = [.artist]
        func scrape(_ stem: String, bytes: Data) async throws -> MetadataService.SongMetadata {
            let file = directory.appendingPathComponent(stem + ".dts")
            try bytes.write(to: file)
            let song = Song(id: stem, title: "02", fileFormat: .dts, filePath: file.path, sourceID: "local")
            return await service.loadMetadata(
                for: file, trustedSource: false, fallbackTitle: stem, discoverSidecars: false,
                scrapeRequest: request, scraperSettings: ScraperSettings(sources: [apple]), librarySong: song
            )
        }

        let recovered = try await scrape("02.纸船夜航", bytes: audio)
        XCTAssertEqual(recovered.detectedFileSignature, .dts)
        XCTAssertFalse(recovered.hasEmbeddedDescriptiveMetadata)
        XCTAssertEqual(recovered.artist, "北岸")
        XCTAssertEqual(recovered.title, "02.纸船夜航")
        let indexOnly = try await scrape("02", bytes: audio)
        XCTAssertNil(indexOnly.artist)
        let automatic = await stub.queries
        XCTAssertEqual(automatic, ["纸船夜航"])

        // ID3v2.3 TIT2 explicitly names the recording "02".
        let tag = Data([73, 68, 51, 3, 0, 0, 0, 0, 0, 13, 84, 73, 84, 50, 0, 0, 0, 3, 0, 0, 0, 48, 50])
        let tagged = try await scrape("02 - 纸船夜航", bytes: tag + audio)
        XCTAssertEqual(tagged.embeddedTitle, "02")
        let serverSong = Song(id: "remote", title: "02", fileFormat: .dts, filePath: "/items/2.dts", sourceID: "server")
        _ = await service.fillMissingOnline(
            seed: serverSong, title: serverSong.title, request: request, settings: ScraperSettings(sources: [apple])
        )
        let all = await stub.queries
        XCTAssertEqual(all, ["纸船夜航", "02", "02"])
    }

    private func scrapeTagsAndCover(_ stub: SharingSearchStub) async -> ScrapeResult {
        let png = Self.png
        let manager = ScraperManager(scraperFactory: { _ in stub }, imageDownloader: { _, _ in png })
        return await manager.scrapeMetadata(
            title: "Copper Sky", artist: "North Quay", album: "Paper Roads", duration: 180,
            needs: .init(metadata: true, cover: true, lyrics: false, metadataFields: [.title, .artist]),
            settings: ScraperSettings(sources: [apple])
        )
    }

    func testCoverStageReusesTheMetadataSearchOfTheSameSource() async {
        let stub = SharingSearchStub(items: [item()])
        let result = await scrapeTagsAndCover(stub)
        XCTAssertEqual(result.detail?.title, "Copper Sky")
        XCTAssertNotNil(result.coverData)
        let searches = await stub.searches
        XCTAssertEqual(searches, 1, "The cover stage asks the same question the metadata stage already asked")
    }

    func testFailedSearchIsAskedAgainByTheNextStage() async {
        let stub = SharingSearchStub(items: [item()], failingSearches: 1)
        let result = await scrapeTagsAndCover(stub)
        XCTAssertNil(result.detail)
        XCTAssertNotNil(result.coverData, "A failure is not remembered; the cover stage retries the search")
        let searches = await stub.searches
        XCTAssertEqual(searches, 2)
    }

    func testManualCandidatesAndAutomaticLyricsShareTheSameLookup() async {
        let stub = SharingDirectLyricsStub()
        let manager = ScraperManager(scraperFactory: { _ in stub })
        let settings = ScraperSettings(sources: [.init(id: "server", type: .lyricsServer, isEnabled: true, priority: 0)])
        let requests = ScrapeRequestMemo()
        let manual = await manager.manualLyricsCandidates(title: "Copper Sky", artist: "North Quay", album: nil,
                                                          duration: 180, settings: settings, requests: requests)
        let automatic = await manager.scrapeMetadata(
            title: "Copper Sky", artist: "North Quay", album: nil, duration: 180,
            needs: .init(metadata: false, cover: false, lyrics: true), settings: settings,
            collectingReview: true, requests: requests
        )
        XCTAssertEqual(manual.count, 1)
        XCTAssertEqual(automatic.lyrics?.first?.text, "Copper light")
        let lookups = await stub.lookups
        XCTAssertEqual(lookups, 1)
        // 另一次刮削不沿用上一次的结果。
        _ = await manager.scrapeMetadata(title: "Copper Sky", artist: "North Quay", album: nil, duration: 180,
                                         needs: .init(metadata: false, cover: false, lyrics: true), settings: settings)
        let again = await stub.lookups
        XCTAssertEqual(again, 2)
    }

    func testITunesDetailAndArtworkShareOneLookup() async throws {
        let body = Data(#"{"resultCount":1,"results":[{"trackId":7,"artistId":8,"trackName":"Copper Sky","artistName":"North Quay","collectionName":"Paper Roads","trackTimeMillis":180000,"artworkUrl100":"https://art.example/7/100x100bb.jpg"}]}"#.utf8)
        let fixture = SharingHTTPFixture { _ in (200, body) }
        defer { fixture.close() }
        let scraper = ITunesScraper(session: fixture.session, requestExecutor: RequestExecutor())
        let detail = try await scraper.getDetail(externalId: "US:7")
        let covers = try await scraper.getCoverArt(externalId: "US:7")
        XCTAssertEqual(detail?.title, "Copper Sky")
        XCTAssertEqual(covers.first?.coverUrl, "https://art.example/7/600x600bb.jpg")
        XCTAssertEqual(fixture.requests.count, 1)
        _ = try await scraper.getDetail(externalId: "US:8")
        XCTAssertEqual(fixture.requests.count, 2, "Another track is still looked up")
    }

    func testMusicBrainzDetailAndArtworkShareOneRecordingRequest() async throws {
        let body = Data(#"{"id":"rec-1","title":"Copper Sky","length":180000,"artist-credit":[{"name":"North Quay","artist":{"id":"a1","name":"North Quay"}}],"releases":[{"id":"rel-1","title":"Paper Roads","date":"2016-01-01"}],"tags":[{"name":"folk"}]}"#.utf8)
        let fixture = SharingHTTPFixture { _ in (200, body) }
        defer { fixture.close() }
        let scraper = MusicBrainzScraper(session: fixture.session, requestExecutor: RequestExecutor())
        let detail = try await scraper.getDetail(externalId: "rec-1")
        let covers = try await scraper.getCoverArt(externalId: "rec-1")
        XCTAssertEqual(detail?.album, "Paper Roads")
        XCTAssertEqual(covers.first?.coverUrl, "https://coverartarchive.org/release/rel-1/front-500")
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testAMLLManualCandidatesAndAutomaticLookupShareResponses() async {
        let fixture = SharingHTTPFixture { request in
            request.url?.path == "/v1/lyrics/get"
                ? (200, ScrapeRequestSharingTests.amllLyrics(id: 7)) : (200, ScrapeRequestSharingTests.amllSearch(id: 7))
        }
        defer { fixture.close() }
        let amll = AMLLScraper(session: fixture.session, requestExecutor: RequestExecutor())
        let manager = ScraperManager(scraperFactory: { _ in amll })
        let settings = ScraperSettings(sources: [.init(id: "amll", type: .amll, isEnabled: true, priority: 0)])
        let manual = await manager.manualLyricsCandidates(title: "Copper Sky", artist: "North Quay", album: nil,
                                                          duration: 240, settings: settings)
        let automatic = await manager.scrapeMetadata(title: "Copper Sky", artist: "North Quay", album: nil, duration: 240,
                                                     needs: .init(metadata: false, cover: false, lyrics: true), settings: settings)
        XCTAssertEqual(manual.count, 1)
        XCTAssertTrue(automatic.lyrics?.allSatisfy(\.isWordLevel) ?? false)
        XCTAssertEqual(fixture.requests.map(\.url?.path), ["/v1/lyrics/search", "/v1/lyrics/get"])
    }

    func testResponseCacheExpiresKeepsWithinBudgetAndSkipsFailures() async throws {
        let clock = SharingClock()
        let cache = ScraperResponseCache(lifetime: 60, byteLimit: 100, now: { clock.now })
        let first = URL(string: "https://cache.example/a")!
        let second = URL(string: "https://cache.example/b")!
        cache.store(Data(repeating: 1, count: 40), for: first)
        XCTAssertEqual(cache.data(for: first)?.count, 40)
        cache.store(Data(repeating: 2, count: 80), for: second)
        XCTAssertNil(cache.data(for: second), "A single response larger than half the budget is not kept")
        cache.store(Data(repeating: 2, count: 40), for: second)
        cache.store(Data(repeating: 3, count: 40), for: URL(string: "https://cache.example/c")!)
        XCTAssertNil(cache.data(for: first), "The oldest response leaves when the budget is full")
        XCTAssertNotNil(cache.data(for: second))
        clock.advance(by: 61)
        XCTAssertNil(cache.data(for: second), "Responses expire after their lifetime")

        let fixture = SharingHTTPFixture { request in
            request.url?.path == "/missing" ? (500, Data("down".utf8)) : (200, Data("ok".utf8))
        }
        defer { fixture.close() }
        let shared = ScraperResponseCache()
        let ok = URL(string: "https://cache.example/ok")!
        let missing = URL(string: "https://cache.example/missing")!
        for _ in 0..<2 {
            _ = try await ScraperResponseCache.send(ok, session: fixture.session, cache: shared)
            _ = try await ScraperResponseCache.send(missing, session: fixture.session, cache: shared)
        }
        XCTAssertEqual(fixture.requests.map(\.url?.path), ["/ok", "/missing", "/missing"])
    }

    private static func amllSearch(id: Int) -> Data {
        let body: [String: Any] = ["status": 200, "data": ["items": [
            ["id": id, "musicNames": ["Copper Sky"], "artistNames": ["North Quay"], "albumNames": []]
        ], "pagination": ["page": 1, "pageSize": 50, "total": 1, "totalPages": 1, "hasMore": false]]]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    private static func amllLyrics(id: Int) -> Data {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata"><body><div>\
        <p begin="00:10.000" end="00:12.000" ttm:agent="v1"><span begin="00:10.000" end="00:11.000">Cop</span>\
        <span begin="00:11.000" end="00:12.000">per</span></p>\
        <p begin="03:10.000" end="03:20.000" ttm:agent="v1"><span begin="03:10.000" end="03:15.000">sky</span>\
        <span begin="03:15.000" end="03:20.000">line</span></p></div></body></tt>
        """
        let body: [String: Any] = ["status": 200, "data": [
            "id": id, "musicNames": ["Copper Sky"], "artistNames": ["North Quay"], "albumNames": [],
            "lyrics": ttml, "format": "ttml"
        ]]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }
}

/// 元数据、封面都能给的源的替身：记下被搜了几次，可以先让前几次搜索失败。
private actor SharingSearchStub: MusicScraper {
    let type = MusicScraperType.itunes
    private let items: [ScraperSearchItem]
    private var failingSearches: Int
    private(set) var queries: [String] = []
    var searches: Int { queries.count }

    init(items: [ScraperSearchItem], failingSearches: Int = 0) {
        self.items = items
        self.failingSearches = failingSearches
    }

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        queries.append(query)
        if failingSearches > 0 {
            failingSearches -= 1
            throw ScraperError.networkError("fixture offline")
        }
        return .init(items: items, source: type)
    }

    func getDetail(externalId: String) async throws -> ScraperDetail? {
        items.first { $0.externalId == externalId }.map {
            ScraperDetail(externalId: $0.externalId, source: type, title: $0.title, artist: $0.artist,
                          album: $0.album, durationMs: $0.durationMs)
        }
    }

    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] {
        [ScraperCoverResult(source: type, coverUrl: "https://art.example/\(externalId).png")]
    }

    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }
}

/// 直接按歌名取歌词的源的替身，记下被问了几次。
private actor SharingDirectLyricsStub: MusicScraper, DirectLyricsLookup {
    let type = MusicScraperType.lyricsServer
    private(set) var lookups = 0

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        .empty(type)
    }
    func getDetail(externalId: String) async throws -> ScraperDetail? { nil }
    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }

    func fetchLyrics(title: String, artist: String?, album: String?, duration: TimeInterval?) async throws -> ScraperLyricsResult? {
        lookups += 1
        return ScraperLyricsResult(source: type, lrcContent: "[00:01.00]Copper light\n[00:04.00]Over the quay")
    }
}

private final class SharingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval { lock.withLock { value } }
    func advance(by seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private final class SharingHTTPFixture: @unchecked Sendable {
    let session: URLSession
    private let id = UUID().uuidString

    init(reply: @escaping @Sendable (URLRequest) -> (Int, Data)) {
        SharingURLProtocol.register(.init(reply: reply), id: id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SharingURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Sharing-Fixture": id]
        session = URLSession(configuration: configuration)
    }

    var requests: [URLRequest] { SharingURLProtocol.state(id)?.requests ?? [] }

    func close() {
        session.invalidateAndCancel()
        SharingURLProtocol.remove(id: id)
    }
}

private final class SharingURLProtocol: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        let reply: @Sendable (URLRequest) -> (Int, Data)
        private let lock = NSLock()
        private var captured: [URLRequest] = []
        init(reply: @escaping @Sendable (URLRequest) -> (Int, Data)) { self.reply = reply }
        var requests: [URLRequest] { lock.withLock { captured } }
        func record(_ request: URLRequest) { lock.withLock { captured.append(request) } }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: State] = [:]
    static func register(_ state: State, id: String) { lock.withLock { states[id] = state } }
    static func remove(id: String) { _ = lock.withLock { states.removeValue(forKey: id) } }
    static func state(_ id: String) -> State? { lock.withLock { states[id] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let id = request.value(forHTTPHeaderField: "X-Sharing-Fixture"),
              let state = Self.state(id) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        state.record(request)
        let (status, body) = state.reply(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 选中几首、点名换封面：已有的封面换掉，标签不动；同一张专辑只找一张图，几首歌都用它。
@MainActor
final class SelectedCoverReplacementTests: XCTestCase {
    private static let warm = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGM4IScHRwzEcQCxYxBBO0tjggAAAABJRU5ErkJggg==")!
    private static let cool = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGOQszkBRwzEcQDM4xIhBMI9HwAAAABJRU5ErkJggg==")!
    private static let defaultsKeys = [ScraperSettings.defaultsKey, MusicScraperService.sidecarCoverWriteEnabledKey]
    private var previousDefaults: [Any?] = []

    override func setUp() async throws {
        previousDefaults = Self.defaultsKeys.map { UserDefaults.standard.object(forKey: $0) }
        UserDefaults.standard.set(false, forKey: MusicScraperService.sidecarCoverWriteEnabledKey)
        var settings = ScraperSettings.load()
        for index in settings.sources.indices { settings.sources[index].isEnabled = settings.sources[index].type == .itunes }
        settings.onlyFillMissingFields = true
        settings.fieldRules = ScrapeFieldRules()
        // 封面规则设成「只补缺失」也拦不住点名的替换。
        settings.fieldRules[.cover].mode = .fillMissing
        settings.save()
    }

    override func tearDown() async throws {
        for (key, value) in zip(Self.defaultsKeys, previousDefaults) {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        previousDefaults = []
    }

    /// DSF 放在能按范围读的源上：刮削时不去取音频文件。
    private func song(_ title: String, track: Int, sourceID: String) -> Song {
        Song(id: UUID().uuidString, title: title, albumTitle: CoverReplacementProbe.album(of: title), artistName: "Paper Harbor",
             albumArtistName: "Paper Harbor", trackNumber: track, discNumber: 1, duration: 200, fileFormat: .dsf,
             filePath: "/Quiet Windows/\(track).dsf", sourceID: sourceID, genre: "Folk", year: 1999,
             coverArtFileName: "/Quiet Windows/cover.jpg")
    }

    private func makeFixture(
        _ probe: CoverReplacementProbe, titles: [String] = ["Harbor Light", "Paper Moon", "Tin Roof"]
    ) async throws -> (MusicScraperService, MusicLibrary, [Song]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = MusicSource(id: UUID().uuidString, name: "Cover fixture", type: .webdav)
        let pictures = ["https://art.example/Harbor-Light": Self.warm, "https://art.example/Paper-Moon": Self.cool,
                        "https://art.example/Tin-Roof": Self.cool, "https://art.example/Lantern-Street": Self.cool]
        let service = MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [source] }),
            metadataService: MetadataService(scraperManager: ScraperManager(
                scraperFactory: { _ in probe }, imageDownloader: { url, _ in pictures[url] }
            )),
            checkpointDirectory: root.appendingPathComponent("checkpoint"), scrapeRetrySleep: { _ in }
        )
        let songs = titles.enumerated().map { song($1, track: $0 + 1, sourceID: source.id) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        library.addSongs(songs)
        await library.waitForCatalogMirror()
        let stored = try songs.map { try XCTUnwrap(library.storedSong(id: $0.id)) }
        return (service, library, stored)
    }

    func testReplacingTheCoversOfOneAlbumGivesEverySongTheSamePictureAndLeavesTagsAlone() async throws {
        let probe = CoverReplacementProbe()
        let (service, library, songs) = try await makeFixture(probe)
        defer { service.cancel() }
        guard case .started = service.replaceCovers(songs: songs, in: library) else { return XCTFail("not started") }
        await service.waitUntilScrapeIdle()
        await library.waitForCatalogMirror()

        for original in songs {
            let updated = try XCTUnwrap(library.storedSong(id: original.id))
            XCTAssertEqual(StoredArtworkOrigin.resolve(updated.coverArtFileName), .selected)
            let picture = await MetadataAssetStore.shared.coverData(named: updated.coverArtFileName)
            XCTAssertEqual(picture, Self.warm, "every song of the album gets the picture found first")
            XCTAssertEqual([updated.title, updated.albumTitle, updated.artistName, updated.genre, updated.lyricsFileName],
                           [original.title, original.albumTitle, original.artistName, original.genre, original.lyricsFileName])
            XCTAssertEqual(updated.year, original.year)
            XCTAssertEqual(updated.trackNumber, original.trackNumber)
        }
        let queries = await probe.queries
        XCTAssertEqual(queries, ["Harbor Light"], "the album is looked up once")
        XCTAssertEqual(service.lastCompletion?.updatedCount, songs.count)
        XCTAssertEqual(service.lastCompletion?.artworkTotalCount, 0, "the album page follows its songs")
    }

    /// 换到一半离开 App、再回来接着换：同一张专辑剩下的歌用已经换上的那张图，不重新各找各的。
    func testAnInterruptedReplacementKeepsTheAlbumOnOnePicture() async throws {
        let probe = CoverReplacementProbe()
        await probe.hold("Lantern Street")
        let (service, library, songs) = try await makeFixture(
            probe, titles: ["Harbor Light", "Lantern Street", "Paper Moon", "Tin Roof"]
        )
        defer { service.cancel() }
        // 续跑按可见集找断点里的歌。
        await library.waitForPendingIndex()
        guard case .started = service.replaceCovers(songs: songs, in: library) else { return XCTFail("not started") }
        let deadline = ContinuousClock.now + .seconds(30)
        while await probe.queries.last != "Lantern Street", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        service.cancelPreservingCheckpoint(reason: .backgroundTimeExpired)
        await probe.release()

        // 盘上那份断点记着这张专辑用的图；停在第一首之后。
        var checkpoint = try JSONDecoder().decode(
            MusicScraperService.ScrapeCheckpoint.self, from: Data(contentsOf: service.scrapeCheckpointURL)
        )
        XCTAssertEqual(checkpoint.replacedAlbumCovers?.count, 1)
        checkpoint.nextSongIndex = 1
        checkpoint.updatedCount = 1
        service.scrapeCheckpoint = checkpoint
        service.resumePendingScrape(in: library)
        await service.waitUntilScrapeIdle()
        await library.waitForCatalogMirror()

        XCTAssertEqual(service.lastCompletion?.processedSongCount, songs.count)
        let queries = await probe.queries
        XCTAssertEqual(queries.filter { $0 != "Lantern Street" }, ["Harbor Light"], "the album is not looked up again")
        for original in songs.dropFirst(2) {
            let updated = try XCTUnwrap(library.storedSong(id: original.id))
            let picture = await MetadataAssetStore.shared.coverData(named: updated.coverArtFileName)
            XCTAssertEqual(picture, Self.warm, "\(original.title) gets the picture its album already has")
        }
    }

    /// 断点只带最近找到的那些专辑，不跟着选的专辑数变大；别的刮削不带。
    func testTheCheckpointCarriesABoundedNumberOfAlbumPictures() {
        let limit = ReplacedAlbumCovers.maximumSaved
        var covers = ReplacedAlbumCovers(isActive: true)
        for index in 0...limit {
            var row = song("Harbor Light", track: 1, sourceID: "s")
            row.albumID = "album-\(index)"
            row.coverArtFileName = "cover-\(index)"
            XCTAssertTrue(covers.remember(row))
            XCTAssertFalse(covers.remember(row), "the same picture is not news")
        }
        XCTAssertEqual(covers.saved.count, limit)
        XCTAssertNil(covers.saved["album-0"], "the oldest one goes first")
        XCTAssertEqual(covers.saved["album-\(limit)"], "cover-\(limit)")
        XCTAssertEqual(ReplacedAlbumCovers(isActive: true, saved: covers.saved).saved, covers.saved)
        XCTAssertTrue(ReplacedAlbumCovers(isActive: false, saved: covers.saved).saved.isEmpty)
    }

    /// 动手前先问一声：写明真的会换几首，封面写回开着时说明会写进音乐源；服务端曲库的歌不在里面，也说一声。
    func testTheConfirmationCountsOnlyTheSongsThatChangeAndSaysWhenSourceFilesAreWritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = SourcesStore(storageDirectoryURL: root, publishesKeychainOptOuts: false)
        sources.add(MusicSource(id: "files", name: "Files", type: .webdav))
        sources.add(MusicSource(id: "server", name: "Server", type: .navidrome))
        let files = [song("Harbor Light", track: 1, sourceID: "files"), song("Paper Moon", track: 2, sourceID: "files")]
        let served = song("Tin Roof", track: 3, sourceID: "server")
        let replaces = String(format: String(localized: "scrape_replace_covers_message_format"), files.count)
        let writes = String(localized: "scrape_replace_covers_writes_source")
        let skips = String(localized: "scrape_replace_covers_server_songs")
        XCTAssertTrue(replaces.contains("2"))

        let mixed = CoverReplacementRequest(selected: files + [served], in: sources)
        XCTAssertEqual(mixed.songs.map(\.id), files.map(\.id))
        XCTAssertEqual(mixed.message, [replaces, skips].joined(separator: "\n\n"))

        UserDefaults.standard.set(true, forKey: MusicScraperService.sidecarCoverWriteEnabledKey)
        XCTAssertEqual(CoverReplacementRequest(selected: files, in: sources).message, [replaces, writes].joined(separator: "\n\n"))
        let onlyServed = CoverReplacementRequest(selected: [served], in: sources)
        XCTAssertTrue(onlyServed.songs.isEmpty, "nothing to replace, so there is nothing to confirm")
        XCTAssertEqual(onlyServed.message, skips)
        XCTAssertFalse(SongBatchSelectionResolver.canReplaceCovers([served], in: sources))
        XCTAssertTrue(SongBatchSelectionResolver.canReplaceCovers(files + [served], in: sources))
    }

    /// 「只补封面」照旧不动已有的封面，也不再多报一项从来不会去取的歌手照片。
    func testFillingMissingCoversKeepsExistingOnesAndCountsNoArtistPhoto() async throws {
        let probe = CoverReplacementProbe()
        let (service, library, songs) = try await makeFixture(probe)
        defer { service.cancel() }
        guard case .started = service.scrapeMissingMetadata(songs: songs, in: library, parts: .cover) else {
            return XCTFail("not started")
        }
        await service.waitUntilScrapeIdle()
        for original in songs {
            XCTAssertEqual(library.storedSong(id: original.id)?.coverArtFileName, original.coverArtFileName)
        }
        let queries = await probe.queries
        XCTAssertEqual(queries, [])
        XCTAssertEqual(service.lastCompletion?.artworkTotalCount, 0)
        XCTAssertEqual(service.lastCompletion?.artworkUnavailableCount, 0)
        XCTAssertEqual(MusicScraperService.albumArtworkTargets(in: ["album:a", "artist:b"]), ["album:a"],
                       "a checkpoint of an earlier version may still list artists")
    }

    func testOnlyAnExplicitCoverReplacementOverridesTheFillMissingRule() {
        XCTAssertEqual(MusicScraperService.settingsForBatch(parts: .cover, forceRescrape: true).fieldRules[.cover].mode, .overwrite)
        XCTAssertEqual(MusicScraperService.settingsForBatch(parts: .all, forceRescrape: true).fieldRules[.cover].mode, .fillMissing)
        XCTAssertEqual(MusicScraperService.settingsForBatch(parts: .cover, forceRescrape: false).fieldRules[.cover].mode, .fillMissing)
        var settings = ScraperSettings.load()
        settings.fieldRules[.cover].mode = .skip
        settings.save()
        XCTAssertEqual(MusicScraperService.settingsForBatch(parts: .cover, forceRescrape: true).fieldRules[.cover].mode, .skip)
    }

    func testReplacementKeepsTheCurrentCoverWhenOnlyTheFilesOwnPictureTurnsUp() async throws {
        let covers = ReplacedAlbumCovers(isActive: true)
        let own = MusicScraperService.ProcessedResult(song: song("Harbor Light", track: 1, sourceID: "s"), coverData: Self.warm,
                                                      lyricsLines: nil, coverReadFromFile: true)
        XCTAssertNil(covers.keepingCurrentCover(own, presence: .present)?.coverData)
        XCTAssertEqual(covers.keepingCurrentCover(own, presence: .absent)?.coverData, Self.warm, "a song without a cover still gets it")
        XCTAssertEqual(ReplacedAlbumCovers(isActive: false).keepingCurrentCover(own, presence: .present)?.coverData, Self.warm)
    }

    /// 没有专辑名的歌归在同一个「未知专辑」里，各找各的，不互相用。
    func testSongsWithoutAnAlbumDoNotShareAPicture() async throws {
        let stored = await MetadataAssetStore.shared.storeAttributedCover(Self.warm, songID: nil, origin: .selected)
        var first = song("Harbor Light", track: 1, sourceID: "s")
        first.albumID = "album"
        first.coverArtFileName = try XCTUnwrap(stored)
        var second = song("Paper Moon", track: 2, sourceID: "s")
        second.albumID = "album"
        var covers = ReplacedAlbumCovers(isActive: true)
        covers.remember(first)
        let shared = await covers.data(for: second)
        XCTAssertEqual(shared, Self.warm)

        first.albumTitle = nil
        second.albumTitle = nil
        var untitled = ReplacedAlbumCovers(isActive: true)
        untitled.remember(first)
        let none = await untitled.data(for: second)
        XCTAssertNil(none)
    }
}

/// 每首歌都搜得到、各有各的封面的源的替身，记下搜了哪几首。
private actor CoverReplacementProbe: MusicScraper {
    let type = MusicScraperType.itunes
    private(set) var queries: [String] = []
    private var heldTitle: String?

    /// 除了「Lantern Street」，都在同一张专辑里。
    static func album(of title: String) -> String { title == "Lantern Street" ? "Night Ferry" : "Quiet Windows" }

    /// 停在这首的搜索上，直到放行或者搜它的那一轮被停下。
    func hold(_ title: String) { heldTitle = title }
    func release() { heldTitle = nil }

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        queries.append(query)
        while heldTitle == query, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        return .init(items: [.init(externalId: query.replacingOccurrences(of: " ", with: "-"), source: .itunes, title: query,
                                   artist: "Paper Harbor", album: Self.album(of: query), durationMs: 200_000)], source: .itunes)
    }
    func getDetail(externalId: String) async throws -> ScraperDetail? { nil }
    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] {
        [ScraperCoverResult(source: .itunes, coverUrl: "https://art.example/\(externalId)")]
    }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }
}
