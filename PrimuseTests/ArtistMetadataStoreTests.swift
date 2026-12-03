import Foundation
import XCTest
import PrimuseKit
@testable import Primuse

@MainActor
final class ArtistMetadataStoreTests: XCTestCase {
    private static func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseArtistMetadataTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "ArtistMetadataStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    private nonisolated static func response(
        url: URL,
        status: Int = 200,
        headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    private nonisolated static func isOnMainThread() -> Bool {
        Thread.isMainThread
    }

    func testScraperSettingsArtistProfilesDefaultsOffAndLegacyBlobsDecodeOff() throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(ScraperSettings().artistProfilesEnabled)
        let store = ScraperSettingsStore(defaults: defaults)
        XCTAssertFalse(store.artistProfilesEnabled)

        store.artistProfilesEnabled = true
        XCTAssertTrue(ScraperSettings.load(defaults: defaults).artistProfilesEnabled)
        store.resetToDefaults()
        XCTAssertFalse(store.artistProfilesEnabled)

        let legacyJSON = Data(#"""
        {"sources":[],"onlyFillMissingFields":true,"autoFetchOnlineLyrics":true}
        """#.utf8)
        let decoded = try JSONDecoder().decode(ScraperSettings.self, from: legacyJSON)
        XCTAssertFalse(decoded.artistProfilesEnabled)
    }

    func testOptInDefaultOffPreventsNetworkCalls() async throws {
        let (defaults, suite) = try Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ScraperSettingsStore(defaults: defaults)
        let counter = RequestCounter()
        let clock = InstantTestClock()
        let client = ArtistMetadataClient(
            loader: { request in
                await counter.record(request.url)
                return (Data("{}".utf8), Self.response(url: try XCTUnwrap(request.url)))
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
        let store = ArtistMetadataStore(
            storageURL: nil,
            client: client,
            fetchGateProvider: {
                ArtistMetadataPolicy.fetchGate(
                    isFeatureEnabled: settings.artistProfilesEnabled,
                    isOfflineMode: false,
                    isNetworkUnavailable: false,
                    isConstrainedNetwork: false
                )
            }
        )

        let fetched = await store.fetchProfile(artistName: "Nirvana", albums: [])
        XCTAssertFalse(fetched)
        XCTAssertNil(store.record(forArtistName: "Nirvana"))
        XCTAssertNil(store.failure(forArtistName: "Nirvana"))
        let recorded = await counter.urls
        XCTAssertTrue(recorded.isEmpty)
    }

    func testNetworkPolicyBlocksOfflineAndUnavailableButAllowsLowDataMode() async throws {
        let mbid = "11111111-1111-1111-1111-111111111111"
        let counter = RequestCounter()
        let clock = InstantTestClock()
        let client = ArtistMetadataClient(
            loader: { request in
                let url = try XCTUnwrap(request.url)
                await counter.record(url)
                let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if url.host == "musicbrainz.org", path == "ws/2/artist" {
                    return (Data(#"{"artists":[{"id":"\#(mbid)","name":"Radiohead"}]}"#.utf8), Self.response(url: url))
                }
                if url.host == "musicbrainz.org", path == "ws/2/artist/\(mbid)" {
                    return (Data(#"{"id":"\#(mbid)","name":"Radiohead","type":"Group"}"#.utf8), Self.response(url: url))
                }
                return (Data("{}".utf8), Self.response(url: url))
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
        let store = ArtistMetadataStore(storageURL: nil, client: client)

        for gate in [
            ArtistMetadataPolicy.fetchGate(isFeatureEnabled: false, isOfflineMode: false, isNetworkUnavailable: false, isConstrainedNetwork: true),
            ArtistMetadataPolicy.fetchGate(isFeatureEnabled: true, isOfflineMode: true, isNetworkUnavailable: false, isConstrainedNetwork: true),
            ArtistMetadataPolicy.fetchGate(isFeatureEnabled: true, isOfflineMode: false, isNetworkUnavailable: true, isConstrainedNetwork: true),
        ] {
            let ok = await store.fetchProfile(
                artistName: "Radiohead",
                albums: [],
                gate: gate
            )
            XCTAssertFalse(ok)
            if gate != .blocked(.disabled) {
                XCTAssertNotNil(store.failure(forArtistName: "Radiohead"))
            }
            XCTAssertEqual(store.retryAfterCount, 0, "Network policy blocks must not arm a retry cooldown")
        }
        let blockedURLs = await counter.urls
        XCTAssertTrue(blockedURLs.isEmpty)

        // Manual fetch in Low Data Mode (isConstrainedNetwork: true) must proceed when enabled and online.
        let lowDataGate = ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true,
            isOfflineMode: false,
            isNetworkUnavailable: false,
            isConstrainedNetwork: true
        )
        XCTAssertEqual(lowDataGate, .allowed)
        let fetched = await store.fetchProfile(
            artistName: "Radiohead",
            albums: [],
            gate: lowDataGate
        )
        XCTAssertTrue(fetched)
        XCTAssertEqual(store.record(forArtistName: "Radiohead")?.musicBrainzID, mbid)
        let fetchedURLs = await counter.urls
        XCTAssertFalse(fetchedURLs.isEmpty)
    }

    func testRelationArtistLookupRunsOffMainInSingleBatchQuery() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let catalogPath = dir.appendingPathComponent("relation-lookup.sqlite").path

        let setupCatalog = try LibraryCatalog(path: catalogPath)
        let makeSong: (String, String, String, String?) -> Song = { id, artist, sourceID, genre in
            Song(
                id: id,
                title: "Track \(id)",
                albumTitle: "Album",
                artistName: artist,
                albumArtistName: artist,
                trackNumber: 1,
                discNumber: 1,
                duration: 180,
                fileFormat: .flac,
                filePath: "/\(sourceID)/\(artist)/\(id).flac",
                sourceID: sourceID,
                genre: genre
            )
        }
        try setupCatalog.apply(upserts: [
            makeSong("s1", "Nirvana", "A", "Rock"),
            makeSong("s2", "Kurt Cobain", "A", "Rock"),
            makeSong("s3", "Björk", "A", "Electronic"),
            makeSong("s4", "Hidden Member", "B", "Rock"),
            makeSong("s5", "Podcast Member", "A", "Podcast"),
            makeSong("s6", "Various Artists", "A", "Rock"),
        ])
        try setupCatalog.setSourceEnabled(false, sourceID: "B")
        let seed = try XCTUnwrap(try setupCatalog.visibleArtist(
            id: LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Nirvana"))
        ))
        setupCatalog.close()

        let trace = SQLThreadTrace()
        LibraryCatalog.setSlowStatementLog(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            trace.record(onMainThread: Self.isOnMainThread(), sql: sql)
        })
        defer { LibraryCatalog.setSlowStatementLog(nil) }

        let tracedCatalog = try LibraryCatalog(path: catalogPath)
        defer { tracedCatalog.close() }
        let reader = LibraryCatalogReader(catalog: { tracedCatalog })
        trace.clear()

        let resolved = await ArtistMetadataSectionView.resolveRelationArtists(
            names: [
                "Nirvana",
                "  kurt   cobain  ",
                "BJORK",
                "Not In Library",
                "Hidden Member",
                "Podcast Member",
                "Various Artists",
            ],
            excludingArtistID: seed.id,
            excludingArtistName: seed.name,
            reader: reader
        )

        XCTAssertEqual(Set(resolved.keys), [
            ArtistIdentityPolicy.groupingKey("Kurt Cobain"),
            ArtistIdentityPolicy.groupingKey("Björk"),
        ])
        XCTAssertEqual(resolved[ArtistIdentityPolicy.groupingKey("Kurt Cobain")]?.name, "Kurt Cobain")
        XCTAssertEqual(resolved[ArtistIdentityPolicy.groupingKey("bjork")]?.name, "Björk")
        XCTAssertNil(resolved[ArtistIdentityPolicy.groupingKey("Nirvana")])
        XCTAssertNil(resolved[ArtistIdentityPolicy.groupingKey("Hidden Member")])
        XCTAssertNil(resolved[ArtistIdentityPolicy.groupingKey("Podcast Member")])
        XCTAssertNil(resolved[ArtistIdentityPolicy.groupingKey("Various Artists")])

        let events = trace.snapshot()
        let batchQueries = events.filter { $0.sql.contains("FROM artistRef r") && $0.sql.contains("JOIN artist a") }
        XCTAssertEqual(batchQueries.count, 1, "All member/member-of names must resolve in one batched query")
        XCTAssertTrue(
            batchQueries.allSatisfy { !$0.onMainThread },
            "Batch artist lookup SQL must execute off the main thread"
        )
    }

    func testOnDemandFetchDisambiguatesOmitsTagsGenresExcludesBandcampAndPersists() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("artist-metadata.json")
        let usMBID = "5b11f4ce-a62d-471e-81fc-a69a8278c7da"
        let ukMBID = "22222222-2222-2222-2222-222222222222"

        let counter = RequestCounter()
        let clock = InstantTestClock()
        let client = ArtistMetadataClient(
            loader: { request in
                let url = try XCTUnwrap(request.url)
                await counter.record(url)
                let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let query = url.query ?? ""
                if url.host == "musicbrainz.org", path == "ws/2/artist" {
                    let body = """
                    {"artists":[
                      {"id":"\(usMBID)","name":"Nirvana"},
                      {"id":"\(ukMBID)","name":"Nirvana","disambiguation":"UK band"}
                    ]}
                    """
                    return (Data(body.utf8), Self.response(url: url))
                }
                if url.host == "musicbrainz.org", path == "ws/2/release-group" {
                    XCTAssertTrue(query.contains("Nevermind"))
                    let body = """
                    {"release-groups":[
                      {"id":"g1","title":"Nevermind","artist-credit":[
                        {"name":"Nirvana","artist":{"id":"\(usMBID)","name":"Nirvana"}}
                      ]}
                    ]}
                    """
                    return (Data(body.utf8), Self.response(url: url))
                }
                if url.host == "musicbrainz.org", path == "ws/2/artist/\(usMBID)" {
                    XCTAssertFalse(query.contains("tags"))
                    XCTAssertFalse(query.contains("genres"))
                    XCTAssertTrue(query.contains("artist-rels"))
                    XCTAssertTrue(query.contains("url-rels"))
                    let body = """
                    {
                      "id":"\(usMBID)",
                      "name":"Nirvana",
                      "type":"Group",
                      "country":"US",
                      "begin-area":{"name":"Aberdeen"},
                      "area":{"name":"United States"},
                      "life-span":{"begin":"1987","end":"1994","ended":true},
                      "relations":[
                        {"type":"member of band","direction":"backward","ended":true,"attributes":["vocals"],
                         "artist":{"id":"aaaa1111-1111-1111-1111-111111111111","name":"Kurt Cobain"}},
                        {"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q11649"}},
                        {"type":"official homepage","url":{"resource":"https://www.nirvana.com"}},
                        {"type":"bandcamp","url":{"resource":"https://nirvana.bandcamp.com"}},
                        {"type":"discogs","url":{"resource":"https://www.discogs.com/artist/125246"}}
                      ]
                    }
                    """
                    return (Data(body.utf8), Self.response(url: url))
                }
                if url.host == "www.wikidata.org" {
                    let body = """
                    {"entities":{"Q11649":{"sitelinks":{"enwiki":{"title":"Nirvana (band)"}}}}}
                    """
                    return (Data(body.utf8), Self.response(url: url))
                }
                XCTFail("Unexpected URL: \(url)")
                return (Data(), Self.response(url: url, status: 404))
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )

        let store = ArtistMetadataStore(
            storageURL: storageURL,
            client: client,
            fetchGateProvider: { .allowed },
            persistDebounce: .zero
        )
        let ok = await store.fetchProfile(
            artistName: "Nirvana",
            albums: [.init(title: "Nevermind", year: 1991)]
        )
        XCTAssertTrue(ok)
        let record = try XCTUnwrap(store.record(forArtistName: "Nirvana"))
        XCTAssertEqual(record.musicBrainzID, usMBID)
        XCTAssertEqual(record.origin, "Aberdeen, United States")
        XCTAssertEqual(record.members.map(\.name), ["Kurt Cobain"])
        XCTAssertEqual(
            Set(record.links.map(\.kind)),
            [.officialHomepage, .wikipedia, .wikidata, .musicBrainz, .discogs]
        )
        XCTAssertFalse(record.links.contains { $0.url.absoluteString.contains("bandcamp.com") })

        await store.waitForPersistence()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageURL.path))

        let reloaded = ArtistMetadataStore(storageURL: storageURL, client: client)
        XCTAssertFalse(reloaded.hasLoadedDiskCache, "init must not synchronously load disk cache on MainActor")
        XCTAssertNil(reloaded.record(forArtistName: "Nirvana"))
        await reloaded.ensureLoaded()
        XCTAssertTrue(reloaded.hasLoadedDiskCache)
        XCTAssertEqual(reloaded.record(forArtistName: "Nirvana")?.musicBrainzID, usMBID)
    }

    func testDiskCacheLoadsOffMainActorAndPreservesNewerInMemoryRecords() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("artist-metadata.json")

        let unknownArtist = String(localized: "unknown_artist")
        let nirvanaID = LibraryInsightSubject.artist(name: "Nirvana", genres: [], albums: [], tracks: [])
            .recordID(unknownArtistName: unknownArtist)
        let radioheadID = LibraryInsightSubject.artist(name: "Radiohead", genres: [], albums: [], tracks: [])
            .recordID(unknownArtistName: unknownArtist)
        let stale = ArtistMetadataRecord(
            id: nirvanaID,
            artistName: "Nirvana",
            musicBrainzID: "11111111-1111-1111-1111-111111111111",
            origin: "Old Origin",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let other = ArtistMetadataRecord(
            id: radioheadID,
            artistName: "Radiohead",
            musicBrainzID: "22222222-2222-2222-2222-222222222222",
            origin: "Oxford",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([stale, other]).write(to: storageURL, options: .atomic)

        let loadThreadState = OffMainRecorder()
        let loadGate = AsyncGate()
        let store = ArtistMetadataStore(
            storageURL: storageURL,
            client: ArtistMetadataClient(loader: { _ in XCTFail("No network expected"); throw URLError(.cancelled) }),
            diskLoader: { url in
                let loaded = await Task.detached(priority: .utility) {
                    let onMain = Self.isOnMainThread()
                    await loadThreadState.record(wasOnMainThread: onMain)
                    return await ArtistMetadataStore.readRecordsFromDisk(at: url)
                }.value
                await loadGate.wait()
                return loaded
            },
            persistDebounce: .zero
        )

        XCTAssertFalse(store.hasLoadedDiskCache)
        let loading = Task { await store.ensureLoaded() }
        let fresher = ArtistMetadataRecord(
            id: store.recordID(forArtistName: "Nirvana"),
            artistName: "Nirvana",
            musicBrainzID: "33333333-3333-3333-3333-333333333333",
            origin: "Aberdeen",
            updatedAt: Date(timeIntervalSince1970: 3_000)
        )
        store.save(fresher)
        await loadGate.open()
        await loading.value

        let ranOnMain = await loadThreadState.wasOnMainThread
        XCTAssertEqual(ranOnMain, false)
        XCTAssertTrue(store.hasLoadedDiskCache)
        XCTAssertEqual(store.record(forArtistName: "Nirvana")?.origin, "Aberdeen")
        XCTAssertEqual(store.record(forArtistName: "Radiohead")?.origin, "Oxford")
    }

    func testUnifiedMusicBrainzQuotaSerializesProfilesAndScraperAndShares503Backoff() async throws {
        let clock = ControlledStoreClock()
        let registry = RequestQuotaRegistry(timing: clock.timing)
        let mbid = "11111111-1111-1111-1111-111111111111"
        let firstGate = HeldHTTPResponse()

        let client = ArtistMetadataClient(
            loader: { request in
                let url = try XCTUnwrap(request.url)
                clock.recordStart(label: "profile:\(url.path)")
                if url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "ws/2/artist" {
                    return try await firstGate.read()
                }
                return (Data(#"{"id":"\#(mbid)","name":"Solo"}"#.utf8), Self.response(url: url))
            },
            quotaRegistry: registry
        )

        let fixtureID = UUID().uuidString
        MockMusicBrainzURLProtocol.handlers.set(id: fixtureID) { request in
            let url = try XCTUnwrap(request.url)
            clock.recordStart(label: "scraper:\(url.path)")
            return (Data(#"{"recordings":[]}"#.utf8), Self.response(url: url))
        }
        defer { MockMusicBrainzURLProtocol.handlers.remove(id: fixtureID) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockMusicBrainzURLProtocol.self]
        config.httpAdditionalHeaders = ["X-MB-Fixture": fixtureID]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let scraper = MusicBrainzScraper(session: session, quotaRegistry: registry)
        let store = ArtistMetadataStore(storageURL: nil, client: client, fetchGateProvider: { .allowed })

        let profileTask = Task {
            await store.fetchProfile(artistName: "Solo", albums: [])
        }
        try await firstGate.waitUntilStarted()

        let scraperTask = Task {
            try await scraper.search(query: "Track", artist: nil, album: nil, limit: 5)
        }
        try await clock.waitForSleep(at: 30, count: 2)
        XCTAssertEqual(clock.starts.count, 1)

        // Respond with HTTP 503 Retry-After: 60 to the profile lookup.
        let artistSearchURL = try XCTUnwrap(WikipediaInsightPolicy.artistSearchURL(name: "Solo"))
        await firstGate.finish((
            Data(),
            Self.response(url: artistSearchURL, status: 503, headers: ["Retry-After": "60"])
        ))

        let profileOK = await profileTask.value
        XCTAssertFalse(profileOK)
        XCTAssertEqual(store.failure(forArtistName: "Solo"), String(localized: "artist_profile_rate_limited"))

        let isCooling = await scraper.isCoolingDown()
        XCTAssertTrue(isCooling, "Profile 503 cooldown must be shared with MusicBrainzScraper")

        do {
            _ = try await scraperTask.value
            XCTFail("MusicBrainzScraper must back off during shared 503 cooldown")
        } catch ScraperError.rateLimited(let delay) {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(delay), 59)
        }
        XCTAssertEqual(clock.starts.count, 1, "Shared 503 backoff must prevent scraper from hitting the network")
    }

    func testFailuresAndRetryAfterDictionariesAreBoundedAtCap() async throws {
        let clock = InstantTestClock()
        let failingClient = ArtistMetadataClient(
            loader: { request in
                (Data(), Self.response(url: try XCTUnwrap(request.url), status: 500))
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
        let store = ArtistMetadataStore(
            storageURL: nil,
            client: failingClient,
            maxDiagnosticEntries: 4,
            fetchGateProvider: { .allowed }
        )

        for index in 0..<10 {
            _ = await store.fetchProfile(artistName: "Failing Artist \(index)", albums: [])
        }
        XCTAssertLessThanOrEqual(store.failures.count, 4)
        XCTAssertLessThanOrEqual(store.retryAfterCount, 4)
        XCTAssertNil(store.failure(forArtistName: "Failing Artist 0"))
        XCTAssertNotNil(store.failure(forArtistName: "Failing Artist 9"))

        let notFoundClient = ArtistMetadataClient(
            loader: { request in
                (Data(#"{"artists":[]}"#.utf8), Self.response(url: try XCTUnwrap(request.url)))
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
        let notFoundStore = ArtistMetadataStore(
            storageURL: nil,
            client: notFoundClient,
            maxDiagnosticEntries: 3,
            fetchGateProvider: { .allowed }
        )
        for index in 0..<8 {
            _ = await notFoundStore.fetchProfile(artistName: "Missing Artist \(index)", albums: [])
        }
        XCTAssertLessThanOrEqual(notFoundStore.notFoundIDs.count, 3)
        XCTAssertLessThanOrEqual(notFoundStore.retryAfterCount, 3)
        XCTAssertEqual(ArtistMetadataStore.defaultMaxDiagnosticEntries, 256)
    }

    func testCancellingFetchCancelsInFlightRequestWithoutRecordingFailureOrCooldown() async throws {
        let gate = HeldHTTPResponse()
        let clock = InstantTestClock()
        let client = ArtistMetadataClient(
            loader: { _ in try await gate.read() },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
        let store = ArtistMetadataStore(storageURL: nil, client: client, fetchGateProvider: { .allowed })

        let task = Task {
            await store.fetchProfile(artistName: "Pending Artist", albums: [])
        }
        try await gate.waitUntilStarted()
        XCTAssertTrue(store.isLoading(artistName: "Pending Artist"))

        task.cancel()
        let ok = await task.value
        XCTAssertFalse(ok)
        let wasCancelled = await gate.wasCancelled
        XCTAssertTrue(wasCancelled)
        XCTAssertFalse(store.isLoading(artistName: "Pending Artist"))
        XCTAssertNil(store.failure(forArtistName: "Pending Artist"))
        XCTAssertFalse(store.hasNotFoundResult(forArtistName: "Pending Artist"))
        XCTAssertEqual(store.retryAfterCount, 0)
    }

    func testWikipediaBioClientUsesUnifiedQuotaAndDoesNotMutateArtistMetadataStore() async throws {
        let mbid = "5b11f4ce-a62d-471e-81fc-a69a8278c7da"
        let clock = InstantTestClock()
        let registry = RequestQuotaRegistry(timing: clock.timing)
        let client = WikipediaInsightClient(
            loader: { request in
                let url = try XCTUnwrap(request.url)
                let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if url.host == "musicbrainz.org", path == "ws/2/artist" {
                    return (Data(#"{"artists":[{"id":"\#(mbid)","name":"Isolated Artist"}]}"#.utf8), Self.response(url: url))
                }
                if url.host == "musicbrainz.org", path == "ws/2/artist/\(mbid)" {
                    return (
                        Data(#"{"relations":[{"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q99"}}]}"#.utf8),
                        Self.response(url: url)
                    )
                }
                if url.host == "www.wikidata.org" {
                    return (
                        Data(#"{"entities":{"Q99":{"sitelinks":{"enwiki":{"title":"Isolated Artist"}}}}}"#.utf8),
                        Self.response(url: url)
                    )
                }
                if url.host == "en.wikipedia.org" {
                    return (
                        Data(#"{"type":"standard","extract":"A short bio.","content_urls":{"desktop":{"page":"https://en.wikipedia.org/wiki/Isolated_Artist"}}}"#.utf8),
                        Self.response(url: url)
                    )
                }
                return (Data(), Self.response(url: url, status: 404))
            },
            quotaRegistry: registry
        )

        let draft = try await client.draft(
            for: .artist(name: "Isolated Artist", genres: [], albums: [], tracks: []),
            languageCode: "en"
        )
        XCTAssertEqual(draft?.summary, "A short bio.")
        XCTAssertNil(ArtistMetadataStore.shared.record(forArtistName: "Isolated Artist"))
    }
}

private actor RequestCounter {
    private(set) var urls: [URL] = []
    func record(_ url: URL?) {
        if let url { urls.append(url) }
    }
}

private actor OffMainRecorder {
    private(set) var wasOnMainThread: Bool?
    func record(wasOnMainThread: Bool) {
        self.wasOnMainThread = wasOnMainThread
    }
}

private final class SQLThreadTrace: @unchecked Sendable {
    struct Entry: Sendable {
        let onMainThread: Bool
        let sql: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(onMainThread: Bool, sql: String) {
        lock.withLock { entries.append(Entry(onMainThread: onMainThread, sql: sql)) }
    }

    func clear() {
        lock.withLock { entries.removeAll() }
    }

    func snapshot() -> [Entry] {
        lock.withLock { entries }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor HeldHTTPResponse {
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var started = false
    private(set) var wasCancelled = false

    func read() async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                started = true
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func waitUntilStarted() async throws {
        for _ in 0..<2000 {
            if started { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }

    func finish(_ value: (Data, URLResponse)) {
        continuation?.resume(returning: value)
        continuation = nil
    }

    private func cancel() {
        wasCancelled = true
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }
}

/// Fast advancing clock for tests that exercise request pacing without waiting in real time,
/// while keeping long request-timeout watchdogs suspended until cancelled.
private final class InstantTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval = 0

    var timing: RequestExecutor.Timing {
        .init(
            now: { self.lock.withLock { self.current } },
            sleep: { interval in
                try Task.checkCancellation()
                if interval >= 15 {
                    try await Task.sleep(for: .seconds(interval))
                    return
                }
                self.lock.withLock { self.current += max(0, interval) }
            }
        )
    }
}

private final class ControlledStoreClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: TimeInterval = 0
    private var recorded: [(TimeInterval, String)] = []
    private var sleepers: [UUID: (TimeInterval, CheckedContinuation<Void, Error>)] = [:]

    var starts: [(TimeInterval, String)] { lock.withLock { recorded } }

    func recordStart(label: String) {
        lock.withLock { recorded.append((instant, label)) }
    }

    func waitForSleep(at deadline: TimeInterval, count: Int = 1) async throws {
        for _ in 0..<2000 {
            if lock.withLock({ sleepers.values.filter { abs($0.0 - deadline) < 0.00001 }.count >= count }) { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }

    private func sleep(_ interval: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { sleepers[id] = (instant + interval, continuation) }
                }
            }
        } onCancel: {
            self.lock.withLock { self.sleepers.removeValue(forKey: id) }?.1.resume(throwing: CancellationError())
        }
    }

    var timing: RequestExecutor.Timing {
        .init(now: { self.lock.withLock { self.instant } }, sleep: { try await self.sleep($0) })
    }
}

private final class MockMusicBrainzURLProtocol: URLProtocol, @unchecked Sendable {
    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: @Sendable (URLRequest) throws -> (Data, URLResponse)] = [:]

        func set(id: String, handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
            lock.withLock { map[id] = handler }
        }

        func get(id: String) -> (@Sendable (URLRequest) throws -> (Data, URLResponse))? {
            lock.withLock { map[id] }
        }

        func remove(id: String) {
            lock.withLock { map[id] = nil }
        }
    }

    static let handlers = Registry()

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-MB-Fixture") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-MB-Fixture"),
              let handler = Self.handlers.get(id: id) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
