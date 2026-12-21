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
