import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 结果页边搜边显示：先到的结果先摆出来，后到的并进去；用户挑过的不动，没挑过的跟着推荐走，
/// 搜完的整份定下推荐；不是这次搜索的结果不并；中间来得太密的只取最新一份。
final class ScrapeReviewStreamingTests: XCTestCase {
    private let apple = ScraperSourceConfig(id: "apple", type: .itunes, isEnabled: true, priority: 0)
    private let artwork = "https://art.example/front.png"

    private var song: Song {
        Song(id: "review-stream", title: "Copper Sky", albumTitle: "Paper Roads", artistName: "North Quay",
             duration: 180, fileFormat: .flac, filePath: "song.flac", sourceID: "test")
    }

    private func snapshot(_ session: ScrapeReviewSession, coverData: Data? = nil,
                          _ texts: [(ScrapeField, String, Bool)]) -> ScrapeReviewCatalog {
        var catalog = ScrapeReviewCatalog()
        catalog.session = session
        for (field, value, recommended) in texts {
            catalog.addText(value, field: field, source: "Apple Music")
            if recommended { catalog.recommended[field] = value }
        }
        catalog.addCover(artwork, config: apple, data: coverData)
        return catalog
    }

    func testLaterResultsKeepTheUsersChoiceAndMoveOnlyUneditedPicks() throws {
        let settings = ScraperSettings(sources: [apple])
        let session = ScrapeReviewSession(manager: ScraperManager(), settings: settings, title: "Copper Sky", artist: "North Quay")
        let request = settings.reviewFields(for: song, parts: .all)
        let first = snapshot(session, [(.album, "Harbor Sessions", true), (.year, "2016", true)])
        var draft = ScrapeReviewDraft(song: song, catalog: first, request: request, defaults: request)
        XCTAssertEqual(draft.selected[.album], "Harbor Sessions")
        XCTAssertEqual(draft.selected[.year], "2016")
        XCTAssertNil(draft.selected[.cover], "A cover without a downloaded image is not recommended yet")
        draft.select(nil, for: .year)
        XCTAssertTrue(draft.isEdited(.year))

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let second = snapshot(session, coverData: png, [(.album, "Harbor Sessions", false), (.album, "Quay Anthology", true),
                                                         (.year, "2016", false), (.year, "2018", true), (.genre, "Chamber folk", true)])
        draft.absorb(second)
        XCTAssertEqual(draft.selected[.album], "Quay Anthology", "An untouched field follows the newer recommendation")
        XCTAssertNil(draft.selected[.year], "A field the user changed is never overridden")
        XCTAssertEqual(draft.selected[.genre], "Chamber folk", "A field that just appeared gets its default pick")
        XCTAssertTrue(draft.fields.contains(.genre))
        XCTAssertEqual(draft.selected[.cover], artwork)
        guard case .cover(let cover)? = draft.choice(for: .cover)?.value else { return XCTFail("Missing artwork") }
        XCTAssertEqual(cover.data, png, "The same artwork arriving with its image replaces the bare address")
        XCTAssertFalse(draft.isEdited(.album))
        XCTAssertTrue(draft.isEdited, "Only the user's own change counts as an edit")
        XCTAssertEqual(draft.choices(for: .album).map(\.id), ["Quay Anthology", "Harbor Sessions"])

        let final = snapshot(session, coverData: png, [(.album, "Harbor Sessions", true), (.album, "Quay Anthology", false),
                                                        (.year, "2018", true), (.genre, "Chamber folk", true)])
        draft.absorb(final)
        XCTAssertEqual(draft.selected[.album], "Harbor Sessions", "The finished search settles the recommendation")
        XCTAssertNil(draft.selected[.year])

        let other = ScrapeReviewSession(manager: ScraperManager(), settings: settings, title: "Copper Sky", artist: nil)
        draft.absorb(snapshot(other, [(.title, "Elsewhere", true)]))
        XCTAssertFalse(draft.fields.contains(.title), "Results of another search are not merged")
    }

    func testReviewHandsOverGrowingResultsBeforeTheFinishedCatalog() async throws {
        let metadata = StreamingMetadataStub()
        let lyrics = StreamingLyricsStub()
        let manager = ScraperManager(scraperFactory: { config -> any MusicScraper in
            if config.type == .itunes { return metadata }
            return lyrics
        })
        let settings = ScraperSettings(sources: [apple, .init(id: "server", type: .lyricsServer, isEnabled: true, priority: 1)])
        let received = PartialCatalogs()
        let parts: ScrapeParts = [.metadata, .lyrics]
        let final = await manager.review(for: song, query: "Copper Sky North Quay", settings: settings,
                                         parts: parts) { catalog in await received.append(catalog) }
        let partials = await received.catalogs
        XCTAssertEqual(partials.count, 2, "One after the metadata stage, one after each lyrics source")
        XCTAssertNotNil(partials.first?.options[.title])
        XCTAssertNil(partials.first?.options[.lyrics])
        XCTAssertEqual(partials.first?.session?.id, final.session?.id)
        let laters: [ScrapeReviewCatalog] = Array(partials.dropFirst()) + [final]
        for (earlier, later) in zip(partials, laters) {
            for field in ScrapeField.reviewOrder {
                let before: [String] = earlier.options[field]?.map { $0.id } ?? []
                let after: [String] = later.options[field]?.map { $0.id } ?? []
                XCTAssertEqual(Array(after.prefix(before.count)), before, "Options only grow, in the same order")
            }
        }
        XCTAssertNotNil(partials.last?.recommended[.lyrics])
        XCTAssertEqual(final.recommended[.lyrics], partials.last?.recommended[.lyrics])
    }

    @MainActor
    func testPartialResultsShowTheFirstAtOnceThenTheLatestAtMostEveryInterval() async throws {
        let shown = ShownTitleCounts()
        let partials = ScrapeReviewPartials(interval: .milliseconds(150)) { shown.counts.append($0.options[.title]?.count ?? 0) }
        func titles(_ count: Int) -> ScrapeReviewCatalog {
            var catalog = ScrapeReviewCatalog()
            for index in 0..<count { catalog.addText("Copper Sky \(index)", field: .title, source: "Apple Music") }
            return catalog
        }
        partials.receive(titles(0))
        XCTAssertEqual(shown.counts, [], "An empty result is not shown")
        partials.receive(titles(1))
        partials.receive(titles(2))
        partials.receive(titles(3))
        XCTAssertEqual(shown.counts, [1])
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(shown.counts, [1, 3], "Results arriving within the interval collapse into the latest one")
        partials.receive(titles(4))
        partials.finish()
        partials.receive(titles(5))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shown.counts.last, 4)
        XCTAssertTrue(partials.isFinished)
        XCTAssertFalse(shown.counts.contains(5), "Nothing is shown after the search finished")
    }
}

@MainActor
private final class ShownTitleCounts {
    var counts: [Int] = []
}

private actor PartialCatalogs {
    private(set) var catalogs: [ScrapeReviewCatalog] = []
    func append(_ catalog: ScrapeReviewCatalog) { catalogs.append(catalog) }
}

private actor StreamingMetadataStub: MusicScraper {
    let type = MusicScraperType.itunes

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult {
        .init(items: [.init(externalId: "1", source: type, title: "Copper Sky", artist: "North Quay",
                            album: "Paper Roads", durationMs: 180_000)], source: type)
    }

    func getDetail(externalId: String) async throws -> ScraperDetail? {
        var detail = ScraperDetail(externalId: "1", source: type, title: "Copper Sky", artist: "North Quay",
                                   album: "Harbor Sessions", durationMs: 180_000)
        detail.year = 2016
        return detail
    }

    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }
}

private actor StreamingLyricsStub: MusicScraper, DirectLyricsLookup {
    let type = MusicScraperType.lyricsServer

    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult { .empty(type) }
    func getDetail(externalId: String) async throws -> ScraperDetail? { nil }
    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }

    func fetchLyrics(title: String, artist: String?, album: String?, duration: TimeInterval?) async throws -> ScraperLyricsResult? {
        ScraperLyricsResult(source: type, lrcContent: "[00:01.00]Copper light\n[00:04.00]Over the quay")
    }
}
