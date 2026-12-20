import Foundation
import XCTest
import PrimuseKit
@testable import Primuse
#if os(macOS)
import AppKit
import SwiftUI
import Vision
#endif

@MainActor
final class AppleMusicLibraryInsightTests: XCTestCase {
    private let subject = LibraryInsightSubject.artist(name: "Paper Lantern", genres: [], albums: [], tracks: [])
    private let sourceURL = URL(string: "https://music.apple.com/us/artist/paper-lantern/123")!

    func testFullEditorialNotesWinAndMarkupIsDecoded() throws {
        let draft = try XCTUnwrap(AppleMusicCatalogNeighbors.artistInsightDraft(
            standard: "<p>A <b>fictional</b> band &amp; friends.</p><p>The band&apos;s second chapter.<br>New songs.</p>",
            short: "Short version", genres: ["Pop", "Pop"], url: sourceURL))
        XCTAssertEqual(draft.summary, "A fictional band & friends.\n\nThe band's second chapter.\nNew songs.")
        XCTAssertEqual(draft.tags, ["Pop"])
        XCTAssertEqual(draft.sourceLabel, "Apple Music")
        XCTAssertEqual(draft.sourceURL, sourceURL)
    }

    func testBlankFullNotesFallBackToShortButGenresAloneAreNotAnIntro() throws {
        let draft = try XCTUnwrap(AppleMusicCatalogNeighbors.artistInsightDraft(
            standard: "<p>&nbsp;</p>", short: "A fictional artist.", genres: [], url: nil))
        XCTAssertEqual(draft.summary, "A fictional artist.")
        XCTAssertNil(AppleMusicCatalogNeighbors.artistInsightDraft(
            standard: nil, short: "<br>", genres: ["Pop"], url: sourceURL))
    }

    func testFailedOrEmptyFetchPreservesExistingIntro() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let lookups: [@Sendable (String) async throws -> LibraryInsightImportedDraft?] = [
            { _ in nil },
            { _ in throw URLError(.notConnectedToInternet) },
            { _ in throw AppleMusicCatalogNeighbors.ArtistInsightError.authorizationRequired }
        ]
        for lookup in lookups {
            let store = LibraryInsightStore(isAppleMusicContent: { _, _ in true }, appleMusicLookup: lookup)
            store.saveEdit(subject, summary: "My introduction", tags: ["Jazz"], aiDraft: nil, library: library)
            let before = store.record(for: subject, in: library)
            let saved = await store.fetchAppleMusic(subject, library: library)
            XCTAssertFalse(saved)
            XCTAssertEqual(store.record(for: subject, in: library), before)
            XCTAssertNotNil(store.importFailure(for: subject))
            XCTAssertFalse(store.isGenerating(subject))
            XCTAssertFalse(store.isFetchingImport(subject))
        }
        _ = await library.persistNowAndWait()
    }

    func testImportedIntroPersistsWithAppleMusicSourceAndRetainsEditedAttribution() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let draft = LibraryInsightImportedDraft(summary: "An original artist introduction.", tags: ["Pop"],
                                               sourceLabel: "Apple Music", sourceURL: sourceURL)
        let store = LibraryInsightStore(isAppleMusicContent: { _, _ in true }, appleMusicLookup: { _ in draft })
        let saved = await store.fetchAppleMusic(subject, library: library)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(store.record(for: subject, in: library))
        XCTAssertEqual(record.summary, draft.summary)
        XCTAssertEqual(record.importedFrom, "Apple Music")
        XCTAssertEqual(record.importedURL, sourceURL)
        XCTAssertFalse(record.isUserEdited)
        XCTAssertTrue(LibraryInsightStore.footer(for: record).contains("Apple Music"))
        _ = await library.persistNowAndWait()
        let reopened = MusicLibrary(storageDirectory: directory)
        let persisted = try XCTUnwrap(store.record(for: subject, in: reopened))
        XCTAssertEqual(persisted.updatedAt.timeIntervalSince1970, record.updatedAt.timeIntervalSince1970, accuracy: 1)
        var expected = record
        expected.updatedAt = persisted.updatedAt
        XCTAssertEqual(persisted, expected)
        store.saveEdit(subject, summary: "Edited introduction.", tags: [], aiDraft: nil, library: library)
        let edited = try XCTUnwrap(store.record(for: subject, in: library))
        XCTAssertTrue(edited.isUserEdited)
        XCTAssertTrue(LibraryInsightStore.footer(for: edited).contains("Apple Music"))
        _ = await library.persistNowAndWait()
    }

    func testManualEditDuringFetchWinsOverImportedResult() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let subject = subject
        let store = LibraryInsightStore(isAppleMusicContent: { _, _ in true }, appleMusicLookup: { _ in
            await MainActor.run {
                LibraryInsightStore.shared.saveEdit(subject, summary: "New manual edit", tags: [], aiDraft: nil, library: library)
            }
            return LibraryInsightImportedDraft(summary: "Stale imported text", tags: [], sourceLabel: "Apple Music")
        })
        let saved = await store.fetchAppleMusic(subject, library: library)
        XCTAssertFalse(saved)
        XCTAssertEqual(store.record(for: subject, in: library)?.summary, "New manual edit")
        _ = await library.persistNowAndWait()
    }

    func testCancellationReleasesBusyStateAndPreventsConcurrentImports() async throws {
        let store = LibraryInsightStore(isAppleMusicContent: { _, _ in true }, appleMusicLookup: { _ in
            try await Task.sleep(for: .seconds(30))
            return LibraryInsightImportedDraft(summary: "Cancelled result", tags: [], sourceLabel: "Apple Music")
        })
        let subject = subject
        let library = MusicLibrary(storageDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let task = Task { await store.appleMusicDraft(for: subject, library: library) }
        for _ in 0..<100 where !store.isFetchingImport(subject) { await Task.yield() }
        XCTAssertTrue(store.isFetchingImport(subject))
        XCTAssertFalse(store.beginBatchGeneration(subject))
        let duplicate = await store.appleMusicDraft(for: subject, library: library)
        XCTAssertNil(duplicate)
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        XCTAssertNil(store.importFailure(for: subject))
        XCTAssertFalse(store.isGenerating(subject))
        XCTAssertFalse(store.isFetchingImport(subject))
    }

    func testAlbumAndPlaceholderArtistDoNotStartLookup() async {
        let store = LibraryInsightStore(isAppleMusicContent: { _, _ in true }, appleMusicLookup: { _ in
            XCTFail("Unsupported subjects must not start a catalog request")
            return nil
        })
        let library = MusicLibrary(storageDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let album = await store.appleMusicDraft(
            for: .album(title: "Album", artist: "Artist", year: nil, genres: [], tracks: []), library: library)
        let unknown = await store.appleMusicDraft(for: .artist(name: " ", genres: [], albums: [], tracks: []), library: library)
        XCTAssertNil(album)
        XCTAssertNil(unknown)
    }
}

final class LastFmSimilarQuotaTests: XCTestCase {
    private var insightSubject: LibraryInsightSubject {
        .album(title: "A & B", artist: "Artist + Band", year: nil, genres: [], tracks: [])
    }

    #if os(macOS)
    @MainActor
    func testIntroEditorOffersAIFillSetupWithoutAConfiguredService() async throws {
        let (library, intelligence, _) = try makeInsightUIContext()
        XCTAssertFalse(intelligence.isLibraryInsightAvailable)
        XCTAssertFalse(intelligence.libraryInsightNeedsRemoteConsent)
        for subject in [insightSubject, .artist(name: "Artist", genres: [], albums: [], tracks: [])] {
            let view = LibraryInsightEditorSheet(subject: subject, details: { subject }, record: nil) {}
                .environment(library)
                .environment(intelligence)
            let text = try await insightText(in: view)
            XCTAssertTrue(text.contains(withoutSpaces(String(localized: "library_insight_ai_fill"))), text)
            XCTAssertTrue(text.contains(withoutSpaces(String(localized: "library_insight_lastfm_fetch"))), text)
            XCTAssertNil(LibraryInsightStore.shared.record(for: subject, in: library))
        }
    }

    @MainActor
    func testEmptyOrFailedLastFmFetchRetainsAIActionForAlbumsAndArtists() async throws {
        let (library, intelligence, directory) = try makeInsightUIContext()
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let manager = SourceManager(sourcesProvider: { [] })
        for subject in [insightSubject, .artist(name: "Artist", genres: [], albums: [], tracks: [])] {
            for status in [200, 503] {
                let fixture = SimilarFixture(status: status, body: status == 200
                    ? #"{"error":6,"message":"Not found"}"# : "{}")
                let store = LibraryInsightStore(lastFm: fixture.api())
                let saved = await store.fetchLastFm(subject, library: library)
                XCTAssertFalse(saved)
                XCTAssertEqual(store.lastFmFailure(for: subject), status == 200
                    ? String(localized: "library_insight_lastfm_empty")
                    : String(localized: "library_insight_lastfm_failed"))
                let view = LibraryInsightSynopsis(subject: subject, details: { subject }, songs: { [] }, store: store)
                    .padding(16)
                    .background(Color.black)
                    .environment(library)
                    .environment(intelligence)
                    .environment(sources)
                    .environment(manager)
                let text = try await insightText(in: view, width: 320)
                XCTAssertTrue(text.contains(withoutSpaces(String(localized: "library_insight_generate"))), text)
                XCTAssertTrue(text.contains(withoutSpaces(String(localized: "library_insight_lastfm_fetch"))), text)
                XCTAssertNil(store.record(for: subject, in: library))
            }
        }
    }

    @MainActor
    private func makeInsightUIContext() throws -> (MusicLibrary, MusicIntelligenceService, URL) {
        let suite = "LibraryInsightUI.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let settings = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        let intelligence = MusicIntelligenceService(settingsStore: settings, recommendationReuseDefaults: defaults)
        let library = MusicLibrary(storageDirectory: directory)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return (library, intelligence, directory)
    }

    @MainActor
    private func insightText(in view: some View, width: CGFloat = 800) async throws -> String {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let screenshot = NSImage(size: host.bounds.size)
        screenshot.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = "Introduction actions"
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        return withoutSpaces((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined())
    }

    private func withoutSpaces(_ text: String) -> String { text.filter { !$0.isWhitespace } }
    #endif

    func testInsightUsesAlbumAndArtistAndFallsBackToEnglishOnlyForMissingText() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"album":{"wiki":{"content":""}}}"#,
                                     englishBody: #"{"album":{"wiki":{"content":"English description"}}}"#)
        let result = try await fixture.api().libraryInsight(for: insightSubject, languageCode: "zh-Hans")
        XCTAssertEqual(result?.summary, "English description")
        let queries = fixture.requests.map { request in
            Dictionary(uniqueKeysWithValues: URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
        }
        XCTAssertEqual(queries.map { $0["lang"] }, ["zh", "en"])
        XCTAssertEqual(queries.first?["method"], "album.getInfo")
        XCTAssertEqual(queries.first?["album"], "A & B")
        XCTAssertEqual(queries.first?["artist"], "Artist + Band")
        XCTAssertNil(queries.first?["sk"])
    }

    func testInsightWithLocalizedTextDoesNotFetchEnglish() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"artist":{"bio":{"content":"本地语言简介"}}}"#)
        let subject = LibraryInsightSubject.artist(name: "Artist", genres: [], albums: [], tracks: [])
        let result = try await fixture.api().libraryInsight(for: subject, languageCode: "zh-Hans")
        XCTAssertEqual(result?.summary, "本地语言简介")
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testInsightMissingEntryIsNotAnErrorAndDoesNotRetryInAnotherLanguage() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"error":6,"message":"Album not found"}"#)
        let result = try await fixture.api().libraryInsight(for: insightSubject, languageCode: "zh-Hans")
        XCTAssertNil(result)
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testInsightAndRecommendationsShareTheAPIKeyCooldown() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"error":29,"message":"Rate limit exceeded"}"#)
        do {
            _ = try await fixture.api().libraryInsight(for: insightSubject, languageCode: "zh-Hans")
            XCTFail("Expected a quota failure")
        } catch LastFmSimilarAPI.SimilarError.api(let code, _, _) { XCTAssertEqual(code, 29) }
        _ = try? await fixture.api().similarTracks(artist: "Artist", track: "Track")
        XCTAssertEqual(fixture.requests.count, 1)
    }

    @MainActor
    func testFailedInsightFetchKeepsExistingRecordAndSuccessfulFetchPersistsAsImported() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let empty = SimilarFixture(status: 200, body: #"{"album":{"tags":{"tag":[{"name":"Rock"}]}}}"#)
        let store = LibraryInsightStore(lastFm: empty.api())
        store.saveEdit(insightSubject, summary: "My introduction", tags: ["Jazz"], aiDraft: nil, library: library)
        let before = store.record(for: insightSubject, in: library)
        let savedEmpty = await store.fetchLastFm(insightSubject, library: library)
        XCTAssertFalse(savedEmpty)
        XCTAssertEqual(store.record(for: insightSubject, in: library), before)
        XCTAssertNotNil(store.lastFmFailure(for: insightSubject))

        let success = SimilarFixture(status: 200, body: #"{"album":{"wiki":{"content":"Imported introduction"},"tags":{"tag":[{"name":"Pop"}]}}}"#)
        let importing = LibraryInsightStore(lastFm: success.api())
        let saved = await importing.fetchLastFm(insightSubject, library: library)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(importing.record(for: insightSubject, in: library))
        XCTAssertEqual(record.summary, "Imported introduction")
        XCTAssertEqual(record.importedFrom, "Last.fm")
        XCTAssertNotNil(record.importedURL)
        XCTAssertFalse(record.isUserEdited)
        XCTAssertNil(record.aiProviderName)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Could not persist") }
        let reopened = MusicLibrary(storageDirectory: directory)
        let persisted = try XCTUnwrap(importing.record(for: insightSubject, in: reopened))
        XCTAssertEqual(persisted.summary, record.summary)
        XCTAssertEqual(persisted.tags, record.tags)
        XCTAssertEqual(persisted.importedFrom, record.importedFrom)
        XCTAssertEqual(persisted.importedURL, record.importedURL)
        XCTAssertFalse(persisted.isUserEdited)
    }

    @MainActor
    func testInsightResponseDoesNotOverwriteAnEditMadeDuringTheRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let subject = insightSubject
        let fixture = SimilarFixture(
            status: 200, body: #"{"album":{"wiki":{"content":"Fetched description"}}}"#,
            beforeReply: { @MainActor in
                LibraryInsightStore().saveEdit(subject, summary: "New manual edit", tags: [], aiDraft: nil, library: library)
            }
        )
        let store = LibraryInsightStore(lastFm: fixture.api())
        let saved = await store.fetchLastFm(subject, library: library)
        XCTAssertFalse(saved)
        XCTAssertEqual(store.record(for: subject, in: library)?.summary, "New manual edit")
        XCTAssertEqual(store.record(for: subject, in: library)?.isUserEdited, true)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Could not persist") }
    }

    @MainActor
    func testCancelledInsightFetchDoesNotSaveOrLeaveTheSubjectBusy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let fixture = SimilarFixture(status: 0)
        let store = LibraryInsightStore(lastFm: fixture.api())
        let subject = insightSubject
        let task = Task { await store.fetchLastFm(subject, library: library) }
        for _ in 0..<200 {
            if !fixture.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(store.isFetchingLastFm(subject))
        XCTAssertFalse(store.beginBatchGeneration(subject))
        task.cancel()
        let saved = await task.value
        XCTAssertFalse(saved)
        XCTAssertNil(store.record(for: subject, in: library))
        XCTAssertNil(store.lastFmFailure(for: subject))
        XCTAssertFalse(store.isGenerating(subject))
        XCTAssertFalse(store.isFetchingLastFm(subject))
    }

    func testBusinessRateLimitIsNotCachedAsEmptyRecommendations() async throws {
        for status in [200, 400, 403, 503] {
            let fixture = SimilarFixture(status: status, body: #"{"error":29,"message":"Rate limit exceeded"}"#)
            let service = fixture.service()
            for _ in 0..<2 {
                do { _ = try await service.fetchSimilar(to: seed, library: []); XCTFail("A business failure is not a successful empty list") }
                catch { }
            }
            XCTAssertEqual(fixture.requests.count, 1, "HTTP \(status): track and artist lookups share a business cooldown")
        }
    }

    func testHTTPThrottleDoesNotFallBackToArtist() async throws {
        let fixture = SimilarFixture(status: 429, headers: ["Retry-After": "3600"])
        do { _ = try await fixture.service().fetchSimilar(to: seed, library: []); XCTFail("Expected throttling") }
        catch { }
        XCTAssertEqual(fixture.requests.count, 1, "Fallback must not spend a cooling quota")
    }

    func testHTTPStatusAndFullDateCooldownArePreservedAcrossServices() async throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        for status in [429, 503] {
            let fixture = SimilarFixture(status: status, headers: ["Retry-After": formatter.string(from: Date().addingTimeInterval(172800))])
            for _ in 0..<2 {
                do { _ = try await fixture.service().fetchSimilar(to: seed, library: []); XCTFail("Expected throttle") }
                catch let failure as HTTPResponseFailure {
                    XCTAssertEqual(failure.statusCode, status)
                    XCTAssertGreaterThan(failure.retryAfter ?? 0, 172790)
                }
            }
            XCTAssertEqual(fixture.requests.count, 1)
        }
    }

    func testBusinessQuotaOnHTTP400SharesTheCooldown() async throws {
        let fixture = SimilarFixture(status: 400, body: #"{"error":29,"message":"Rate limit exceeded"}"#)
        do { _ = try await fixture.api().similarTracks(artist: "Artist", track: "Seed"); XCTFail("Expected the business quota") }
        catch LastFmSimilarAPI.SimilarError.api(let code, _, let response) {
            XCTAssertEqual(code, 29)
            XCTAssertEqual(response.statusCode, 400)
            XCTAssertTrue(response.isRateLimitFailure)
            XCTAssertGreaterThan(response.retryAfter ?? 0, 0)
        }
        do { _ = try await fixture.api().similarArtistTracks(artist: "Artist"); XCTFail("Artist fallback bypassed the quota") }
        catch let failure as HTTPResponseFailure { XCTAssertTrue(failure.isRateLimitFailure) }
        catch LastFmSimilarAPI.SimilarError.api(let code, _, _) { XCTAssertEqual(code, 29) }
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testTrackAndArtistClientsSpendTheSameAPIKeyQuota() async throws {
        let fixture = SimilarFixture(status: 429, headers: ["Retry-After": "3600"])
        _ = try? await fixture.api().similarTracks(artist: "Artist", track: "Seed")
        do { _ = try await fixture.api().similarArtistTracks(artist: "Artist"); XCTFail("Artist lookup must share the track cooldown") }
        catch let failure as HTTPResponseFailure { XCTAssertGreaterThan(failure.retryAfter ?? 0, 3590) }
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testBusinessErrorRetainsCodeMessageAndHTTPResponse() async throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        for status in [200, 400, 503] {
            for header in [nil, "86400", formatter.string(from: Date().addingTimeInterval(86400))] as [String?] {
                let fixture = SimilarFixture(status: status, headers: header.map { ["Retry-After": $0] } ?? [:],
                    body: #"{"error":29,"message":"Rate limit exceeded"}"#)
                do { _ = try await fixture.api().similarTracks(artist: "Artist", track: "Seed"); XCTFail("Expected business error") }
                catch LastFmSimilarAPI.SimilarError.api(let code, let message, let response) {
                    XCTAssertEqual(code, 29); XCTAssertEqual(message, "Rate limit exceeded")
                    XCTAssertEqual(response.statusCode, status); XCTAssertTrue(response.isRateLimited)
                    XCTAssertGreaterThan(response.retryAfter ?? 0, header == nil ? 0 : 86390)
                }
                do { _ = try await fixture.api().similarArtistTracks(artist: "Artist"); XCTFail("Artist bypassed the same API-key quota") }
                catch let failure as HTTPResponseFailure { XCTAssertTrue(failure.isRateLimited) }
                catch LastFmSimilarAPI.SimilarError.api(_, _, let response) { XCTAssertTrue(response.isRateLimited) }
                XCTAssertEqual(fixture.requests.count, 1)
                // The common admission boundary used by other Last.fm features
                // must see the recommendation-established application-key quota.
                let quota = RequestQuota(service: .lastFM,
                    url: URL(string: "https://ws.audioscrobbler.com/2.0/")!, account: .init(stableID: fixture.key))!
                do {
                    _ = try await fixture.registry.execute(for: quota, replay: .never, operation: {
                        XCTFail("Another Last.fm entry bypassed recommendation cooldown"); return true
                    })
                } catch let failure as HTTPResponseFailure { XCTAssertTrue(failure.isRateLimited) }
            }
        }
    }

    func testNonQuotaBusinessErrorsKeepTheirCodeWithoutInventingCooldown() async throws {
        let fixture = SimilarFixture(status: 400, body: #"{"error":6,"message":"Invalid parameters"}"#)
        for _ in 0..<2 {
            do { _ = try await fixture.api().similarTracks(artist: "Artist", track: "Seed"); XCTFail("Expected business rejection") }
            catch LastFmSimilarAPI.SimilarError.api(let code, _, let response) {
                XCTAssertEqual(code, 6); XCTAssertEqual(response.statusCode, 400)
                XCTAssertFalse(response.isRateLimitFailure); XCTAssertNil(response.retryAfter)
            }
        }
        XCTAssertEqual(fixture.requests.count, 2)
    }

    func testSuccessfulEmptyResponsesAreCachedAfterArtistFallback() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"similartracks":{"track":[]},"similarartists":{"artist":[]}}"#)
        let service = fixture.service()
        for _ in 0..<2 {
            let result = try await service.fetchSimilar(to: seed, library: [])
            XCTAssertTrue(result.isEmpty)
        }
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertTrue(fixture.requests[1].url!.absoluteString.contains("artist.getSimilar"))
    }

    func testValidCandidatesAndMatchingArePreserved() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"similartracks":{"track":[{"name":"Result","artist":{"name":"Artist"},"match":"0.9","url":"https://www.last.fm/music/fixture"}]}}"#)
        var song = seed; song.id = "result"; song.title = "Result"
        let service = fixture.service()
        let result = try await service.fetchSimilar(to: seed, library: [song])
        XCTAssertEqual(result.first?.librarySong?.id, "result")
        XCTAssertEqual(result.first?.match, 0.9)
        _ = try await service.fetchSimilar(to: seed, library: [song])
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testMalformedAndPermanentBusinessFailuresAreNotCached() async throws {
        for body in ["{}", #"{"error":6,"message":"Invalid parameters"}"#] {
            let fixture = SimilarFixture(status: 200, body: body)
            let service = fixture.service()
            for _ in 0..<2 {
                do { _ = try await service.fetchSimilar(to: seed, library: []); XCTFail("Failure must not become empty content") }
                catch { }
            }
            XCTAssertEqual(fixture.requests.count, 4)
            XCTAssertEqual(fixture.requests.map { $0.url!.absoluteString.contains("track.getSimilar") }, [true, false, true, false])
        }
    }

    func testUnknownTrackStillFallsBackToSimilarArtists() async throws {
        let fixture = SimilarFixture(
            status: 200,
            body: #"{"error":6,"message":"Track not found"}"#,
            artistBody: #"{"similarartists":{"artist":[{"name":"Neighbour","match":"0.8"}]}}"#
        )
        let service = fixture.service()
        for _ in 0..<2 {
            let result = try await service.fetchSimilar(to: seed, library: [], includeUnmatched: true)
            XCTAssertEqual(result.map(\.artist), ["Neighbour"])
        }
        XCTAssertEqual(fixture.requests.count, 2, "The artist result is cached like any successful lookup")
        XCTAssertTrue(fixture.requests[1].url!.absoluteString.contains("artist.getSimilar"))
    }

    func testFailedArtistFallbackDoesNotCacheAnEmptyTrackResult() async throws {
        let fixture = SimilarFixture(status: 200, body: #"{"similartracks":{"track":[]}}"#)
        let service = fixture.service()
        for _ in 0..<2 {
            do { _ = try await service.fetchSimilar(to: seed, library: []); XCTFail("Malformed artist response must remain a failure") }
            catch { }
        }
        XCTAssertEqual(fixture.requests.count, 4)
    }

    func testDifferentAPIKeysKeepIndependentQuotas() async throws {
        for status in [429, 400] {
            let registry = RequestQuotaRegistry()
            let first = SimilarFixture(status: status, headers: ["Retry-After": "3600"],
                body: #"{"error":29}"#, registry: registry)
            let second = SimilarFixture(status: 200, body: #"{"similartracks":{"track":[]},"similarartists":{"artist":[]}}"#, registry: registry)
            _ = try? await first.service().fetchSimilar(to: seed, library: [])
            let result = try await second.service().fetchSimilar(to: seed, library: [])
            XCTAssertTrue(result.isEmpty); XCTAssertEqual(second.requests.count, 2)
        }
    }

    func testCancelledRequestDoesNotStartFallback() async throws {
        let fixture = SimilarFixture(status: 0)
        let service = fixture.service()
        let seed = seed
        let done = expectation(description: "Cancelled promptly")
        let task = Task {
            defer { done.fulfill() }
            do { _ = try await service.fetchSimilar(to: seed, library: []); XCTFail("Expected cancellation") }
            catch is CancellationError { }
            catch { XCTFail("Cancellation lost: \(error)") }
        }
        for _ in 0..<200 {
            if !fixture.requests.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(fixture.requests.count, 1)
        task.cancel()
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(fixture.requests.count, 1)
    }

    func testProRefusalStopsReadMethodsWithoutHoldingScrobblesAndRetriesLater() async throws {
        let bodies = [(200, #"{"error":33,"message":"This method requires Last.fm Pro"}"#), (403, #"{"error":33}"#),
                      (400, #"{"error":26,"message":"A Last.fm Pro subscription is required"}"#)]
        for (status, body) in bodies {
            let clock = ProGateClock()
            let gate = LastFmProGate(now: { clock.now })
            let fixture = SimilarFixture(status: status, body: body, proGate: gate)
            do { _ = try await fixture.service().fetchSimilar(to: seed, library: []); XCTFail("HTTP \(status): expected a Pro refusal") }
            catch LastFmSimilarAPI.SimilarError.proRequired(let usesOwnKey) { XCTAssertTrue(usesOwnKey) }
            XCTAssertEqual(fixture.requests.count, 1, "HTTP \(status): a Pro refusal must not fall back to similar artists")
            do { _ = try await fixture.api().libraryInsight(for: insightSubject, languageCode: "zh-Hans"); XCTFail("Insight bypassed the refusal") }
            catch LastFmSimilarAPI.SimilarError.proRequired { }
            XCTAssertEqual(fixture.requests.count, 1, "Other read methods of the same key wait for the retry interval")
            // Scrobbling shares the application-key quota and stays free, so no shared cooldown is set.
            let quota = RequestQuota(service: .lastFM,
                url: URL(string: "https://ws.audioscrobbler.com/2.0/")!, account: .init(stableID: fixture.key))!
            let cooling = await fixture.registry.isCoolingDown(for: quota)
            XCTAssertFalse(cooling)
            let other = SimilarFixture(status: 200, body: #"{"similarartists":{"artist":[]}}"#, proGate: gate)
            _ = try await other.api().similarArtistTracks(artist: "Artist")
            XCTAssertEqual(other.requests.count, 1, "Another API key is not refused")
            clock.advance(LastFmProGate.retryInterval + 1)
            _ = try? await fixture.api().similarArtistTracks(artist: "Artist")
            XCTAssertEqual(fixture.requests.count, 2, "After the interval the key is tried again, so a Pro upgrade takes effect")
        }
    }

    func testOnlyProRefusalsAreRecognisedAsNeedingPro() {
        XCTAssertTrue(LastFmProGate.isProRequired(code: 33, message: nil))
        XCTAssertTrue(LastFmProGate.isProRequired(code: 26, message: "Requires a PRO subscription"))
        for (code, message) in [(6, "Pro Hits not found"), (10, "Invalid API key - You must be granted a valid key by last.fm"),
                                (29, "Rate limit exceeded"), (16, "There was a temporary error processing your request"),
                                (8, "Operation failed - Most likely the backend service failed. Please try again.")] {
            XCTAssertFalse(LastFmProGate.isProRequired(code: code, message: message), message)
        }
    }

    @MainActor
    func testIntroFetchExplainsAProRefusal() async {
        let fixture = SimilarFixture(status: 200, body: #"{"error":33}"#)
        let store = LibraryInsightStore(lastFm: fixture.api())
        let draft = await store.lastFmDraft(for: insightSubject)
        XCTAssertNil(draft)
        XCTAssertEqual(store.lastFmFailure(for: insightSubject),
                       LastFmSimilarAPI.SimilarError.proRequired(usesOwnKey: true).localizedDescription)
        XCTAssertNotEqual(store.lastFmFailure(for: insightSubject), String(localized: "library_insight_lastfm_failed"))
    }

    private var seed: Song {
        Song(id: "seed", title: "Seed", artistName: "Artist", duration: 1,
             fileFormat: .mp3, filePath: "seed.mp3", sourceID: "fixture", fileSize: 1)
    }
}

private final class SimilarFixture: @unchecked Sendable {
    let key = UUID().uuidString
    let status: Int
    let headers: [String: String]
    let body: Data
    let artistBody: Data?
    let englishBody: Data?
    let beforeReply: (@Sendable () async -> Void)?
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    var requests: [URLRequest] { lock.withLock { recorded } }
    let registry: RequestQuotaRegistry
    let proGate: LastFmProGate
    lazy var session: URLSession = {
        SimilarProtocol.lock.withLock { SimilarProtocol.fixtures[key] = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimilarProtocol.self]
        return URLSession(configuration: config)
    }()
    init(status: Int, headers: [String: String] = [:], body: String = "{}", artistBody: String? = nil, englishBody: String? = nil,
         beforeReply: (@Sendable () async -> Void)? = nil,
         registry: RequestQuotaRegistry = RequestQuotaRegistry(), proGate: LastFmProGate = LastFmProGate()) {
        self.registry = registry
        self.proGate = proGate
        self.status = status; self.headers = headers; self.body = Data(body.utf8)
        self.artistBody = artistBody.map { Data($0.utf8) }
        self.englishBody = englishBody.map { Data($0.utf8) }
        self.beforeReply = beforeReply
    }
    func body(for request: URLRequest) -> Data {
        if let englishBody,
           URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "lang" && $0.value == "en" }) == true {
            return englishBody
        }
        guard let artistBody, request.url!.absoluteString.contains("artist.getSimilar") else { return body }
        return artistBody
    }
    func api() -> LastFmSimilarAPI {
        let key = key
        return LastFmSimilarAPI(apiKey: { key }, session: session, quotaRegistry: registry, proGate: proGate)
    }
    func service() -> SimilarTracksService { SimilarTracksService(api: api()) }
    func record(_ request: URLRequest) { lock.withLock { recorded.append(request) } }
}

private final class ProGateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

private final class SimilarProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixtures: [String: SimilarFixture] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let key = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "api_key" }?.value ?? ""
        guard let fixture = Self.lock.withLock({ Self.fixtures[key] }) else { return }
        fixture.record(request)
        if fixture.status == 0 { return }
        if let beforeReply = fixture.beforeReply {
            Task { @Sendable [self, fixture, beforeReply] in
                await beforeReply()
                reply(with: fixture)
            }
        } else {
            reply(with: fixture)
        }
    }
    private func reply(with fixture: SimilarFixture) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: fixture.status, httpVersion: nil, headerFields: fixture.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.body(for: request))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

@MainActor
final class SongRadioBuilderTests: XCTestCase {
    private static func song(_ id: String) -> Song {
        Song(id: id, title: id, albumTitle: "Compilation", artistName: "Artist",
             duration: 180, fileFormat: .mp3, filePath: "\(id).mp3", sourceID: "server")
    }

    func testFortyEightServerSongsKeepOrderAndBypassEveryOtherProvider() async throws {
        let recommendations = (1...48).map { Self.song("song-\($0)") }
        for source in [SongRadioSource.serverOnly, .serverFirst] {
            let queue = await SongRadioBuilder.build(
                from: Self.song("seed"), source: source, limit: 48, usesLastFm: true,
                server: { recommendations },
                lastFm: { XCTFail("Last.fm should not be queried"); return .init() },
                local: { XCTFail("The local catalog should not be ranked"); return [] },
                lookup: { _ in XCTFail("Unexpected lookup"); return nil }, eligible: { _ in true }
            )
            let radio = try XCTUnwrap(queue)
            XCTAssertEqual(radio.songs.map(\.id), ["seed"] + recommendations.map(\.id))
            XCTAssertEqual(radio.context.source, source)
            XCTAssertNil(radio.context.origins["seed"])
            XCTAssertEqual(radio.context.origins.count, 48)
            XCTAssertTrue(radio.context.origins.values.allSatisfy { $0 == .server })
        }
    }

    func testServerOnlyNeverPadsShortOrEmptyResponses() async {
        for ids in [[], ["seed", "a", "a", "disliked", "b", "offline"]] {
            let queue = await SongRadioBuilder.build(
                from: Self.song("seed"), source: .serverOnly, limit: 48, usesLastFm: true,
                server: { ids.map { Self.song($0) } },
                lastFm: { XCTFail("Unexpected fallback"); return .init() },
                local: { XCTFail("Unexpected fallback"); return [] },
                lookup: { _ in nil }, eligible: { !["disliked", "offline"].contains($0.id) }
            )
            XCTAssertEqual(queue?.songs.map(\.id), ids.isEmpty ? nil : ["seed", "a", "b"])
        }
    }

    func testServerFirstOnlyFillsTheMissingPlayableSlots() async throws {
        let queue = await SongRadioBuilder.build(
            from: Self.song("seed"), source: .serverFirst, limit: 4, usesLastFm: true,
            server: { ["a", "a", "blocked", "b"].map { Self.song($0) } },
            lastFm: { .init(trackSongIDs: ["a", "missing", "c"], artistSongIDs: ["e"]) },
            local: { [Self.song("b"), Self.song("d")] },
            lookup: { $0 == "missing" ? nil : Self.song($0) }, eligible: { $0.id != "blocked" }
        )
        let radio = try XCTUnwrap(queue)
        XCTAssertEqual(radio.songs.map(\.id), ["seed", "a", "b", "c", "d"])
        XCTAssertEqual(radio.context.origins, ["a": .server, "b": .server, "c": .lastFm, "d": .local])
    }

    func testDisablingLastFmStillAllowsLocalRecommendations() async {
        for mode in [SongRadioSource.automatic, .serverFirst] {
            let queue = await SongRadioBuilder.build(
                from: Self.song("seed"), source: mode, limit: 48, usesLastFm: false,
                server: { [] }, lastFm: { XCTFail("Last.fm was disabled"); return .init() },
                local: { [Self.song("a"), Self.song("b")] }, lookup: { _ in nil }, eligible: { _ in true }
            )
            XCTAssertEqual(queue?.songs.map(\.id), ["seed", "a", "b"])
            XCTAssertEqual(queue?.context.origins, ["a": .local, "b": .local])
        }
    }

    func testAutomaticInterleavesAllChannelsAndAttributesSharedSongsToThePickingChannel() async throws {
        let queue = await SongRadioBuilder.build(
            from: Self.song("seed"), source: .automatic, limit: 5, usesLastFm: true,
            server: { [Self.song("a"), Self.song("shared"), Self.song("extra")] },
            lastFm: { .init(trackSongIDs: ["shared"], artistSongIDs: ["artist"]) },
            local: { [Self.song("local")] },
            lookup: { Self.song($0) }, eligible: { _ in true }
        )
        let radio = try XCTUnwrap(queue)
        XCTAssertEqual(radio.songs.map(\.id), ["seed", "a", "shared", "local", "artist"])
        XCTAssertEqual(radio.context.origins, ["a": .server, "shared": .lastFm, "local": .local, "artist": .lastFm])
    }
}

extension SongRadioBuilderTests {
    func testNavidromeRadioFollowsServerOrderInsteadOfCatalogOrder() async throws {
        let host = "radio-\(UUID().uuidString.lowercased()).invalid"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: host))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SongRadioNavidromeProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: host)
            try? FileManager.default.removeItem(at: directory)
        }
        let connector = SubsonicSource(
            sourceID: host, sourceType: .navidrome, host: host, port: nil, useSsl: true,
            basePath: nil, username: "fixture", password: "fixture", session: session
        )
        let source = MusicSource(id: host, name: "Fixture", type: .navidrome, host: host)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: directory, catalogMirroring: .automatic)
        let songs = (0...49).map { i in
            Song(id: "local-\(i)", title: "Track \(i)", albumTitle: "Compilation", artistName: "Artist",
                 duration: 180, fileFormat: .mp3, filePath: "/songs/remote-\(i).mp3", sourceID: host)
        }
        library.addSongs(songs, affectedSourceIDs: [host])
        await library.waitForPendingIndex()

        for mode in [SongRadioSource.serverOnly, .serverFirst] {
            defaults.set(mode.rawValue, forKey: SongRadioSource.defaultsKey)
            let result = await SongRadioBuilder.queue(from: songs[0], in: library, manager: manager, defaults: defaults)
            let radio = try XCTUnwrap(result)
            XCTAssertEqual(radio.songs.map(\.id), ["local-0"] + (1...48).reversed().map { "local-\($0)" })
            XCTAssertEqual(radio.context.source, mode)
            XCTAssertEqual(radio.context.origins.count, 48)
            XCTAssertTrue(radio.context.origins.values.allSatisfy { $0 == .server })
        }
    }
}

private final class SongRadioNavidromeProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body: String
        switch url.path {
        case "/rest/ping.view":
            body = #"{"status":"ok","type":"navidrome","openSubsonic":true}"#
        case "/rest/getSimilarSongs2.view":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(query.contains(.init(name: "id", value: "remote-0")))
            XCTAssertTrue(query.contains(.init(name: "count", value: "48")))
            let songs = (1...48).reversed().map { #"{"id":"remote-\#($0)"}"# }.joined(separator: ",")
            body = #"{"status":"ok","similarSongs2":{"song":[\#(songs)]}}"#
        default:
            XCTFail("Unexpected radio endpoint \(url.path)")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"subsonic-response":\#(body)}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
