import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 结果页这类有人等着的刮削：同一段里几个源同时问，结算仍按用户排的顺序，结果和一个个问时一样；
/// 一个源超过时限只算它这次没赶上；关掉页面全部取消；批量刮削仍一次只问一个源。
final class ScrapeStageConcurrencyTests: XCTestCase {
    private static let lineA = "[00:01.00]Harbor line\n[00:04.00]Over the quay"
    private static let lineB = "[00:01.00]Quiet tide\n[00:04.00]Under the pier"
    private static let word = "[00:01.00]<00:01.00>Cop<00:01.50>per <00:02.00>sky"

    private func source(_ id: String, _ type: MusicScraperType = .lrclib, priority: Int) -> ScraperSourceConfig {
        ScraperSourceConfig(id: id, type: type, isEnabled: true, priority: priority)
    }

    private func lyrics(_ manager: ScraperManager, _ settings: ScraperSettings, review: Bool,
                        requests: ScrapeRequestMemo) async -> ScrapeResult {
        await manager.scrapeMetadata(title: "Copper Sky", artist: "North Quay", album: nil, duration: 180,
                                     needs: .init(metadata: false, cover: false, lyrics: true), settings: settings,
                                     collectingReview: review, requests: requests)
    }

    private func lyricIDs(_ result: ScrapeResult) -> [String] { result.review.options[.lyrics]?.map(\.id) ?? [] }

    func testReviewAsksLyricsSourcesTogetherButSettlesLikeTheSerialRun() async {
        func run(_ requests: ScrapeRequestMemo) async -> (ScrapeResult, Int) {
            let flight = InFlightCounter()
            let stubs = [
                "a": TimedLyricsStub(lrc: Self.lineA, delay: .milliseconds(300), flight: flight),
                "b": TimedLyricsStub(lrc: Self.word, delay: .milliseconds(50), flight: flight),
                "c": TimedLyricsStub(lrc: nil, delay: .milliseconds(50), flight: flight),
                "d": TimedLyricsStub(lrc: Self.lineB, delay: .milliseconds(50), flight: flight),
            ]
            let manager = ScraperManager(scraperFactory: { stubs[$0.id]! })
            let settings = ScraperSettings(sources: ["a", "b", "c", "d"].enumerated().map { source($1, priority: $0) })
            let result = await lyrics(manager, settings, review: true, requests: requests)
            requests.cancelAll()
            return (result, await flight.peak)
        }
        let (serial, serialPeak) = await run(ScrapeRequestMemo())
        let (together, togetherPeak) = await run(ScrapeRequestMemo(width: 3, sourceBudget: .seconds(5)))
        XCTAssertEqual(serialPeak, 1)
        XCTAssertEqual(togetherPeak, 3, "The first source and the next two are asked at once")
        XCTAssertEqual(together.lyrics?.map(\.text), serial.lyrics?.map(\.text))
        XCTAssertTrue(together.lyrics?.contains(where: \.isWordLevel) ?? false, "The word-timed source after a line-timed one wins")
        XCTAssertEqual(lyricIDs(together), lyricIDs(serial), "Options are listed in the user's source order")
        XCTAssertEqual(together.review.recommended[.lyrics], serial.review.recommended[.lyrics])
        XCTAssertEqual(lyricIDs(serial).count, 3)
    }

    func testWordTimedLyricsStopThePickAndLaterSourcesAreCancelled() async throws {
        let first = TimedLyricsStub(lrc: Self.word, delay: .milliseconds(100))
        let second = TimedLyricsStub(lrc: Self.lineA, delay: .seconds(5))
        let third = TimedLyricsStub(lrc: Self.lineB, delay: .seconds(5))
        let stubs = ["a": first, "b": second, "c": third]
        let manager = ScraperManager(scraperFactory: { stubs[$0.id]! })
        let settings = ScraperSettings(sources: ["a", "b", "c"].enumerated().map { source($1, priority: $0) })
        let requests = ScrapeRequestMemo(width: 3, sourceBudget: .seconds(10))
        let started = ContinuousClock.now
        let result = await lyrics(manager, settings, review: false, requests: requests)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "Sources after the word-timed one are not waited for")
        XCTAssertTrue(result.lyrics?.contains(where: \.isWordLevel) ?? false)
        XCTAssertTrue(result.errors.isEmpty)
        requests.cancelAll()
        try await waitUntil {
            let stopped = (await second.cancelled, await third.cancelled)
            return stopped == (1, 1)
        }
    }

    func testPreferredSourceStillEndsThePickWhenAskedTogether() async {
        func run(_ requests: ScrapeRequestMemo) async -> [String]? {
            let server = TimedLyricsStub(type: .lyricsServer, lrc: Self.lineA, delay: .milliseconds(200))
            let word = TimedLyricsStub(lrc: Self.word, delay: .milliseconds(10))
            let manager = ScraperManager(scraperFactory: { $0.type == .lyricsServer ? server : word })
            var settings = ScraperSettings(sources: [source("word", priority: 0), source("server", .lyricsServer, priority: 1)])
            settings.fieldRules[.lyrics].preferredSource = MusicScraperType.lyricsServer.rawValue
            let result = await lyrics(manager, settings, review: false, requests: requests)
            requests.cancelAll()
            return result.lyrics?.map(\.text)
        }
        let serial = await run(ScrapeRequestMemo())
        let together = await run(ScrapeRequestMemo(width: 3, sourceBudget: .seconds(5)))
        XCTAssertEqual(serial, ["Harbor line", "Over the quay"])
        XCTAssertEqual(together, serial, "Lyrics from the preferred source end the pick even when a later source is word-timed")
    }

    func testSlowSourceTimesOutWithoutHoldingTheStageOrOpeningItsCircuit() async throws {
        let slow = TimedLyricsStub(lrc: Self.lineA, delay: .seconds(10))
        let quick = TimedLyricsStub(lrc: Self.lineB, delay: .milliseconds(20))
        let slowSource = source("slow", priority: 0)
        let manager = ScraperManager(scraperFactory: { $0.id == "slow" ? slow : quick })
        let settings = ScraperSettings(sources: [slowSource, source("quick", priority: 1)])
        for attempt in 1...4 {
            let requests = ScrapeRequestMemo(width: 3, sourceBudget: .milliseconds(300))
            let started = ContinuousClock.now
            let result = await lyrics(manager, settings, review: true, requests: requests)
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "A slow source does not hold the stage")
            XCTAssertEqual(result.lyrics?.first?.text, "Quiet tide")
            XCTAssertEqual(result.unavailableSourceIDs[.lyrics], ["slow"], "The miss is reported like an unavailable source")
            XCTAssertEqual(result.errors.count, 1)
            requests.cancelAll()
            let asked = await slow.requests
            XCTAssertEqual(asked, attempt, "A timeout is not a failure of the source; its circuit stays closed")
        }
        let open = await manager.isCircuitOpen(slowSource)
        XCTAssertFalse(open)
        try await waitUntil { await slow.cancelled == 4 }
    }

    func testClosingTheReviewCancelsEveryPendingRequest() async throws {
        let server = TimedLyricsStub(type: .lyricsServer, lrc: Self.lineA, delay: .seconds(10))
        let lrclib = TimedLyricsStub(lrc: Self.lineB, delay: .seconds(10))
        let manager = ScraperManager(scraperFactory: { $0.type == .lyricsServer ? server : lrclib })
        let settings = ScraperSettings(sources: [source("lrclib", priority: 0), source("server", .lyricsServer, priority: 1)])
        let song = Song(id: "review-cancel", title: "Copper Sky", artistName: "North Quay", duration: 180,
                        fileFormat: .flac, filePath: "song.flac", sourceID: "test")
        let review = Task { await manager.review(for: song, query: "Copper Sky North Quay", settings: settings, parts: .lyrics) }
        try await waitUntil { await server.requests >= 1 }
        let started = ContinuousClock.now
        review.cancel()
        let catalog = await review.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertNil(catalog.options[.lyrics])
        try await waitUntil { await server.cancelled >= 1 }
    }

    func testReviewManualCandidatesShareTheLookupStillInFlight() async {
        let server = TimedLyricsStub(type: .lyricsServer, lrc: Self.lineA, delay: .milliseconds(200))
        let manager = ScraperManager(scraperFactory: { _ in server })
        let settings = ScraperSettings(sources: [source("server", .lyricsServer, priority: 0)])
        let song = Song(id: "review-share", title: "Copper Sky", artistName: "North Quay", duration: 180,
                        fileFormat: .flac, filePath: "song.flac", sourceID: "test")
        let catalog = await manager.review(for: song, query: "Copper Sky North Quay", settings: settings, parts: .lyrics)
        XCTAssertEqual(catalog.options[.lyrics]?.count, 1)
        let asked = await server.requests
        XCTAssertEqual(asked, 1, "The manual list and the automatic pick wait for the same request")
    }

    func testBatchScrapingStillAsksOneSourceAtATime() async {
        let flight = InFlightCounter()
        let stubs = (0..<3).map { _ in TimedLyricsStub(lrc: nil, delay: .milliseconds(50), flight: flight) }
        let manager = ScraperManager(scraperFactory: { config in stubs[Int(config.id)!] })
        let settings = ScraperSettings(sources: (0..<3).map { source(String($0), priority: $0) })
        let result = await manager.scrapeMetadata(title: "Copper Sky", artist: "North Quay", album: nil, duration: 180,
                                                  needs: .init(metadata: false, cover: false, lyrics: true), settings: settings)
        XCTAssertNil(result.lyrics)
        let peak = await flight.peak
        XCTAssertEqual(peak, 1)
        for stub in stubs {
            let asked = await stub.requests
            XCTAssertEqual(asked, 1)
        }
    }

    func testReviewMetadataFromSourcesAskedTogetherMatchesTheSerialRun() async {
        func run(_ requests: ScrapeRequestMemo) async -> ScrapeReviewCatalog {
            var slow = ScraperDetail(externalId: "1", source: .itunes, title: "Copper Sky", artist: "North Quay",
                                     album: "Paper Roads", durationMs: 180_000)
            slow.year = 2016
            slow.genres = ["Harbor folk"]
            var quick = ScraperDetail(externalId: "2", source: .musicBrainz, title: "Copper Sky", artist: "North Quay",
                                      album: "Paper Roads", durationMs: 180_500)
            quick.year = 2018
            quick.genres = ["Chamber folk"]
            let stubs: [String: TimedDetailStub] = ["apple": .init(detail: slow, delay: .milliseconds(300)),
                                                    "brainz": .init(detail: quick, delay: .milliseconds(20))]
            let manager = ScraperManager(scraperFactory: { stubs[$0.id]! })
            let settings = ScraperSettings(sources: [source("apple", .itunes, priority: 0), source("brainz", .musicBrainz, priority: 1)])
            let result = await manager.scrapeMetadata(
                title: "Copper Sky", artist: "North Quay", album: "Paper Roads", duration: 180,
                needs: .init(metadata: true, cover: false, lyrics: false, metadataFields: [.title, .artist, .album, .year, .genre]),
                settings: settings, collectingReview: true, requests: requests
            )
            requests.cancelAll()
            return result.review
        }
        let serial = await run(ScrapeRequestMemo())
        let together = await run(ScrapeRequestMemo(width: 3, sourceBudget: .seconds(5)))
        for field in [ScrapeField.title, .artist, .album, .year, .genre] {
            XCTAssertEqual(together.options[field]?.map(\.id), serial.options[field]?.map(\.id), "\(field)")
            XCTAssertEqual(together.recommended[field], serial.recommended[field], "\(field)")
        }
        XCTAssertEqual(serial.options[.genre]?.map(\.id), ["Harbor folk", "Chamber folk"])
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition not met in time") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private actor InFlightCounter {
    private var current = 0
    private(set) var peak = 0
    func enter() { current += 1; peak = max(peak, current) }
    func leave() { current -= 1 }
}

/// 直接按歌名取歌词的源的替身：等一会儿再答，记下被问和被取消了几次。
private actor TimedLyricsStub: MusicScraper, DirectLyricsLookup {
    let type: MusicScraperType
    private let lrc: String?
    private let delay: Duration
    private let flight: InFlightCounter?
    private(set) var requests = 0
    private(set) var cancelled = 0

    init(type: MusicScraperType = .lrclib, lrc: String?, delay: Duration, flight: InFlightCounter? = nil) {
        self.type = type
        self.lrc = lrc
        self.delay = delay
        self.flight = flight
    }

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult { .empty(type) }
    func getDetail(externalId: String) async throws -> ScraperDetail? { nil }
    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }

    func fetchLyrics(title: String, artist: String?, album: String?, duration: TimeInterval?) async throws -> ScraperLyricsResult? {
        requests += 1
        await flight?.enter()
        do {
            try await Task.sleep(for: delay)
        } catch {
            cancelled += 1
            await flight?.leave()
            throw error
        }
        await flight?.leave()
        return lrc.map { ScraperLyricsResult(source: type, lrcContent: $0) }
    }
}

/// 元数据源的替身：搜到一条、等一会儿给详情。
private actor TimedDetailStub: MusicScraper {
    let type: MusicScraperType
    private let detail: ScraperDetail
    private let delay: Duration

    init(detail: ScraperDetail, delay: Duration) {
        self.type = detail.source
        self.detail = detail
        self.delay = delay
    }

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        try await Task.sleep(for: delay)
        return .init(items: [.init(externalId: detail.externalId, source: type, title: detail.title, artist: detail.artist,
                                   album: detail.album, durationMs: detail.durationMs)], source: type)
    }

    func getDetail(externalId: String) async throws -> ScraperDetail? {
        try await Task.sleep(for: delay)
        return detail
    }

    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }
}
