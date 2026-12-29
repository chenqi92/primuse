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

    /// 标签里读出来的时长可能是离谱的数：「当前」那一项不显示时长，不能在换算成毫秒时闪退。
    func testContextLeavesOutADurationThatDoesNotFit() {
        var song = song
        XCTAssertEqual(ScrapeReviewContext(song: song).durationMs, 180_000)
        for duration in [1e30, .infinity, .nan, 0] {
            song.duration = duration
            XCTAssertNil(ScrapeReviewContext(song: song).durationMs)
        }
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

    func testCandidateGroupingUsesActualIdentityAndAppliesWithoutDiscardingUnrelatedFields() throws {
        let alt = ScraperSourceConfig(id: "apple-alt", type: .itunes, isEnabled: true, priority: 1)
        let settings = ScraperSettings(sources: [apple, alt])
        let session = ScrapeReviewSession(manager: ScraperManager(), settings: settings, title: "Copper Sky", artist: "North Quay")
        let candA = ScrapeReviewCandidate(
            config: apple,
            item: .init(externalId: "1", source: .itunes, title: "Copper Sky", artist: "North Quay", album: "Harbor Sessions", durationMs: 180_000),
            hasDetail: false
        )
        let candB = ScrapeReviewCandidate(
            config: alt,
            item: .init(externalId: "2", source: .itunes, title: "Copper Sky", artist: "North Quay", album: "Quay Anthology", durationMs: 182_000),
            hasDetail: false
        )
        let candC = ScrapeReviewCandidate(
            config: apple,
            item: .init(externalId: "3", source: .itunes, title: "Copper Sky (Live)", artist: "North Quay", album: "Paper Roads", durationMs: 195_000),
            hasDetail: false
        )
        let coverA = "https://art.example/a.png"
        let coverB = "https://art.example/b.png"
        let pngA = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let pngB = Data([0x89, 0x50, 0x4E, 0x47, 0x02])

        var catalog = ScrapeReviewCatalog()
        catalog.session = session
        catalog.addText("Copper Sky", field: .title, source: apple.displayName, candidate: candA)
        catalog.addText("Harbor Sessions", field: .album, source: apple.displayName, candidate: candA)
        catalog.addText("2016", field: .year, source: apple.displayName, candidate: candA)
        catalog.addCover(coverA, config: apple, data: pngA, candidate: candA)
        catalog.recommended[.album] = "Harbor Sessions"
        catalog.recommended[.year] = "2016"

        // Second candidate shares identical title (deduplicated in catalog.options[.title]) but has distinct identity.
        catalog.addText("Copper Sky", field: .title, source: alt.displayName, candidate: candB)
        catalog.addText("Quay Anthology", field: .album, source: alt.displayName, candidate: candB)
        catalog.addText("2018", field: .year, source: alt.displayName, candidate: candB)

        // Third candidate from same source as A with different externalId and an original-matching album.
        catalog.addText("Copper Sky (Live)", field: .title, source: apple.displayName, candidate: candC)
        catalog.addText("Paper Roads", field: .album, source: apple.displayName, candidate: candC)

        // Non-candidate options: local genre + lyrics.
        catalog.addText("Folk", field: .genre, source: nil)
        catalog.recommended[.genre] = "Folk"
        let lyricLines = LyricsContentParser.parseText("[00:01.00]Copper sky\n[00:04.00]Over the quay")
        catalog.addLyrics(lyricLines, source: "Lyrics Server", raw: "[00:01.00]Copper sky\n[00:04.00]Over the quay")
        let lyricsID = try XCTUnwrap(catalog.options[.lyrics]?.first?.id)
        catalog.recommended[.lyrics] = lyricsID

        let request = settings.reviewFields(for: song, parts: .all)
        var merged = ScrapeReviewCatalog()
        merged.session = session
        merged.absorb(catalog)
        var draft = ScrapeReviewDraft(song: song, catalog: merged, request: request, defaults: request)

        XCTAssertEqual(draft.candidateItems.map(\.id), ["apple|1", "apple-alt|2", "apple|3"])
        XCTAssertEqual(draft.candidateItem(id: candB.id)?.optionIDs[.title], "Copper Sky")
        XCTAssertEqual(draft.matchingCandidateID(), candA.id)
        XCTAssertFalse(draft.isEdited, "Inspecting candidates never makes unsolicited edits")

        // Selecting candB applies its album/year without discarding cover, non-candidate genre, or lyrics.
        draft.applyCandidate(candB.id)
        XCTAssertEqual(draft.selected[.album], "Quay Anthology")
        XCTAssertEqual(draft.selected[.year], "2018")
        XCTAssertEqual(draft.selected[.cover], coverA)
        XCTAssertEqual(draft.selected[.genre], "Folk")
        XCTAssertEqual(draft.selected[.lyrics], lyricsID)
        XCTAssertEqual(draft.matchingCandidateID(), candB.id)

        // Simulate user manually clearing year while detail for candB arrives with cover + genre + upgraded year.
        draft.select(nil, for: .year)
        catalog.recommended[.year] = "2021"
        catalog.recommended[.album] = "Harbor Sessions"
        draft.absorb(catalog)
        XCTAssertNil(draft.selected[.year])
        XCTAssertEqual(draft.selected[.album], "Quay Anthology")
        var candBDetail = candB
        candBDetail.hasDetail = true
        var more = ScrapeReviewCatalog()
        more.addText("2019", field: .year, source: alt.displayName, candidate: candBDetail)
        more.addText("Chamber Folk", field: .genre, source: alt.displayName, candidate: candBDetail)
        more.addCover(coverB, config: alt, data: pngB, candidate: candBDetail)
        draft.merge(more, from: session)

        XCTAssertEqual(draft.selected[.cover], coverB)
        XCTAssertEqual(draft.selected[.genre], "Chamber Folk")
        XCTAssertNil(draft.selected[.year], "Manual override must not be overwritten by late detail")
        XCTAssertEqual(draft.selected[.lyrics], lyricsID)
        XCTAssertEqual(draft.candidateItem(id: candB.id)?.candidate.hasDetail, true)

        // Selecting candC applies its title and resets album to nil because candC's album matches song.albumTitle.
        draft.applyCandidate(candC.id)
        XCTAssertEqual(draft.selected[.title], "Copper Sky (Live)")
        XCTAssertNil(draft.selected[.album])
        XCTAssertEqual(draft.selected[.lyrics], lyricsID)
        XCTAssertEqual(draft.defaultOption(for: .cover, preferringCandidate: candA.id)?.id, coverA)
        XCTAssertEqual(draft.defaultOption(for: .lyrics, preferringCandidate: candC.id)?.id, lyricsID)
    }
}

@MainActor
private final class ShownTitleCounts {
    var counts: [Int] = []
}

@MainActor
final class ScrapeMediaServerWritebackTests: XCTestCase {
    @MainActor
    private final class Server {
        var states: [ScrapeWritebackCenter.StepState] = []
        var uploads: [Data?] = []
        var sawCancellation = false

        func run(
            _ response: MediaServerWritebackResult,
            cover: Data = Data([1, 2, 3]),
            fields: Set<TagMetadataWritebackField> = [.cover],
            waitFor: AsyncStream<Void>? = nil
        ) async {
            let request = ScrapeMediaServerWriteback(sourceType: .jellyfin, fields: fields, cover: cover)
            await ScrapeWritebackCenter.writeMediaServer(request, state: { states.append($0) }) { payload in
                await self.send(payload, waitFor: waitFor)
                return response
            }
        }

        private func send(_ payload: Data?, waitFor: AsyncStream<Void>?) async {
            uploads.append(payload)
            if let waitFor { for await _ in waitFor {} }
            sawCancellation = Task.isCancelled
        }
    }

    func testSlowUploadWaitsForConfirmationAndCancellationRejectsLateSuccess() async {
        for cancel in [false, true] {
            let server = Server()
            let gate = AsyncStream<Void>.makeStream()
            let task = Task { await server.run(.init(coverWritten: true), waitFor: gate.stream) }
            let deadline = ContinuousClock.now + .seconds(2)
            while server.uploads.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(server.states, [.running])
            XCTAssertEqual(server.uploads, [Data([1, 2, 3])])
            if cancel { task.cancel() }
            gate.continuation.finish()
            await task.value
            XCTAssertEqual(server.sawCancellation, cancel)
            XCTAssertEqual(server.states.count, 2)
            XCTAssertEqual(server.states.last?.isSettled, true)
            XCTAssertEqual(server.states.last?.hasFailure, cancel)
            if !cancel { XCTAssertEqual(server.states.last, .done) }
            XCTAssertEqual(server.uploads.count, 1)
        }
    }

    func testCancelledBeforeSendNeverStartsAnUpload() async {
        let server = Server()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await server.run(.init(coverWritten: true))
        }
        await task.value
        XCTAssertTrue(server.uploads.isEmpty)
        XCTAssertEqual(server.states.last?.hasFailure, true)
    }

    func testTimeoutAndHTTPFailureSettleOnceAndAllowTheNextExplicitSave() async {
        for reason in ["Cover: " + URLError(.timedOut).localizedDescription, "Cover: HTTP 404"] {
            let server = Server()
            await server.run(.init(errors: [reason]))
            XCTAssertEqual(server.states, [.running, .failed(reason)])
            XCTAssertEqual(server.uploads.count, 1)
            await server.run(.init(fieldResults: [.init(field: .cover, disposition: .written)]))
            XCTAssertEqual(server.states, [.running, .failed(reason), .running, .done])
            XCTAssertEqual(server.uploads.count, 2)
        }
    }

    func testCoverDiagnosticNeverAttributesAnotherFieldsStatusOrIncludesRawText() {
        let timeout = "Cover: " + URLError(.timedOut).localizedDescription
        let result = MediaServerWritebackResult(errors: ["Metadata: HTTP 404", timeout])
        XCTAssertEqual(ScrapeMediaServerWriteback.diagnostic(for: result),
                       "coverError=true reportedTimeout=true http=-")
        let denied = MediaServerWritebackResult(errors: ["Cover: HTTP 403 https://fixture.invalid/private"])
        XCTAssertEqual(ScrapeMediaServerWriteback.diagnostic(for: denied),
                       "coverError=true reportedTimeout=false http=403")
    }

    func testMissingOrContradictedCoverReceiptIsNotSuccess() async {
        let responses: [MediaServerWritebackResult] = [
            .init(), .init(unsupported: ["unavailable"]), .init(metadataWritten: true),
            .init(coverWritten: true, fieldResults: [.init(field: .cover, disposition: .failed("rejected"))]),
            .init(fieldResults: [.init(field: .cover, disposition: .localOnly)])
        ]
        for response in responses {
            let server = Server()
            await server.run(response)
            XCTAssertEqual(server.states.last?.hasFailure, true)
            XCTAssertEqual(server.uploads.count, 1)
        }
        let mixed = Server()
        await mixed.run(.init(metadataWritten: true, fieldResults: [.init(field: .title, disposition: .written)]),
                        fields: [.cover, .title])
        XCTAssertEqual(mixed.states.last?.hasFailure, true)
    }

    func testOnlyACompatibleStillIsSentForAnAnimatedCover() async throws {
        let gif = try XCTUnwrap(Data(base64Encoded: "R0lGODlhAQABAIAAAP8AAAAAACH5BAAKAAAALAAAAAABAAEAAAICRAEAIfkEAAoAAAAsAAAAAAEAAQAAAgJMAQA7"))
        XCTAssertTrue(LibraryArtworkImageProcessor.isAnimatedUpload(gif))
        let server = Server()
        await server.run(.init(coverWritten: true), cover: gif)
        XCTAssertEqual(server.uploads.count, 1)
        let payload = try XCTUnwrap(server.uploads.first ?? nil)
        XCTAssertTrue(LibraryArtworkImageProcessor.isReusablePortableJPEG(payload))
        XCTAssertTrue(LibraryArtworkImageProcessor.isAnimatedUpload(gif))
        XCTAssertEqual(server.states, [.running, .done])
    }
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
