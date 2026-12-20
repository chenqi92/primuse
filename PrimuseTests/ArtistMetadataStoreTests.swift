import Foundation
import ImageIO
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
                    isNetworkUnavailable: false
                )
            }
        )

        let fetched = await store.fetchProfile(artistName: "Glass Trio", albums: [])
        XCTAssertFalse(fetched)
        XCTAssertNil(store.record(forArtistName: "Glass Trio"))
        XCTAssertNil(store.failure(forArtistName: "Glass Trio"))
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
                    return (Data(#"{"artists":[{"id":"\#(mbid)","name":"Orbit Window"}]}"#.utf8), Self.response(url: url))
                }
                if url.host == "musicbrainz.org", path == "ws/2/artist/\(mbid)" {
                    return (Data(#"{"id":"\#(mbid)","name":"Orbit Window","type":"Group"}"#.utf8), Self.response(url: url))
                }
                return (Data("{}".utf8), Self.response(url: url))
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
        let store = ArtistMetadataStore(storageURL: nil, client: client)

        for gate in [
            ArtistMetadataPolicy.fetchGate(isFeatureEnabled: false, isOfflineMode: false, isNetworkUnavailable: false),
            ArtistMetadataPolicy.fetchGate(isFeatureEnabled: true, isOfflineMode: true, isNetworkUnavailable: false),
            ArtistMetadataPolicy.fetchGate(isFeatureEnabled: true, isOfflineMode: false, isNetworkUnavailable: true),
        ] {
            let ok = await store.fetchProfile(
                artistName: "Orbit Window",
                albums: [],
                gate: gate
            )
            XCTAssertFalse(ok)
            if gate != .blocked(.disabled) {
                XCTAssertNotNil(store.failure(forArtistName: "Orbit Window"))
            }
            XCTAssertEqual(store.retryAfterCount, 0, "Network policy blocks must not arm a retry cooldown")
        }
        let blockedURLs = await counter.urls
        XCTAssertTrue(blockedURLs.isEmpty)

        // A manual fetch proceeds when enabled and online; Low Data Mode does not block it.
        let lowDataGate = ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true,
            isOfflineMode: false,
            isNetworkUnavailable: false
        )
        XCTAssertEqual(lowDataGate, .allowed)
        let fetched = await store.fetchProfile(
            artistName: "Orbit Window",
            albums: [],
            gate: lowDataGate
        )
        XCTAssertTrue(fetched)
        XCTAssertEqual(store.record(forArtistName: "Orbit Window")?.musicBrainzID, mbid)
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
            makeSong("s1", "Glass Trio", "A", "Rock"),
            makeSong("s2", "Kieran Vale", "A", "Rock"),
            makeSong("s3", "Tösta", "A", "Electronic"),
            makeSong("s4", "Hidden Member", "B", "Rock"),
            makeSong("s5", "Podcast Member", "A", "Podcast"),
            makeSong("s6", "Various Artists", "A", "Rock"),
        ])
        try setupCatalog.setSourceEnabled(false, sourceID: "B")
        let seed = try XCTUnwrap(try setupCatalog.visibleArtist(
            id: LibraryGroupingReference.hashID(ArtistIdentityPolicy.groupingKey("Glass Trio"))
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
                "Glass Trio",
                "  kieran   vale  ",
                "TOSTA",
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
            ArtistIdentityPolicy.groupingKey("Kieran Vale"),
            ArtistIdentityPolicy.groupingKey("Tösta"),
        ])
        XCTAssertEqual(resolved[ArtistIdentityPolicy.groupingKey("Kieran Vale")]?.name, "Kieran Vale")
        XCTAssertEqual(resolved[ArtistIdentityPolicy.groupingKey("tosta")]?.name, "Tösta")
        XCTAssertNil(resolved[ArtistIdentityPolicy.groupingKey("Glass Trio")])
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
                      {"id":"\(usMBID)","name":"Glass Trio"},
                      {"id":"\(ukMBID)","name":"Glass Trio","disambiguation":"UK band"}
                    ]}
                    """
                    return (Data(body.utf8), Self.response(url: url))
                }
                if url.host == "musicbrainz.org", path == "ws/2/release-group" {
                    XCTAssertTrue(query.contains("Lanternfall"))
                    let body = """
                    {"release-groups":[
                      {"id":"g1","title":"Lanternfall","artist-credit":[
                        {"name":"Glass Trio","artist":{"id":"\(usMBID)","name":"Glass Trio"}}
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
                      "name":"Glass Trio",
                      "type":"Group",
                      "country":"US",
                      "begin-area":{"name":"Aberdeen"},
                      "area":{"name":"United States"},
                      "life-span":{"begin":"1987","end":"1994","ended":true},
                      "relations":[
                        {"type":"member of band","direction":"backward","ended":true,"attributes":["vocals"],
                         "artist":{"id":"aaaa1111-1111-1111-1111-111111111111","name":"Kieran Vale"}},
                        {"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q11649"}},
                        {"type":"official homepage","url":{"resource":"https://www.glasstrio.example"}},
                        {"type":"bandcamp","url":{"resource":"https://glasstrio.bandcamp.com"}},
                        {"type":"discogs","url":{"resource":"https://www.discogs.com/artist/125246"}}
                      ]
                    }
                    """
                    return (Data(body.utf8), Self.response(url: url))
                }
                if url.host == "www.wikidata.org" {
                    let body = """
                    {"entities":{"Q11649":{"sitelinks":{"enwiki":{"title":"Glass Trio (band)"}}}}}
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
            artistName: "Glass Trio",
            albums: [.init(title: "Lanternfall", year: 1991)]
        )
        XCTAssertTrue(ok)
        let record = try XCTUnwrap(store.record(forArtistName: "Glass Trio"))
        XCTAssertEqual(record.musicBrainzID, usMBID)
        XCTAssertEqual(record.origin, "Aberdeen, United States")
        XCTAssertEqual(record.members.map(\.name), ["Kieran Vale"])
        XCTAssertEqual(
            Set(record.links.map(\.kind)),
            [.officialHomepage, .wikipedia, .wikidata, .musicBrainz, .discogs]
        )
        XCTAssertFalse(record.links.contains { $0.url.absoluteString.contains("bandcamp.com") })

        await store.waitForPersistence()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageURL.path))

        let reloaded = ArtistMetadataStore(storageURL: storageURL, client: client)
        XCTAssertFalse(reloaded.hasLoadedDiskCache, "init must not synchronously load disk cache on MainActor")
        XCTAssertNil(reloaded.record(forArtistName: "Glass Trio"))
        await reloaded.ensureLoaded()
        XCTAssertTrue(reloaded.hasLoadedDiskCache)
        XCTAssertEqual(reloaded.record(forArtistName: "Glass Trio")?.musicBrainzID, usMBID)
    }

    func testDiskCacheLoadsOffMainActorAndPreservesNewerInMemoryRecords() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("artist-metadata.json")

        let unknownArtist = String(localized: "unknown_artist")
        let glassTrioID = LibraryInsightSubject.artist(name: "Glass Trio", genres: [], albums: [], tracks: [])
            .recordID(unknownArtistName: unknownArtist)
        let orbitWindowID = LibraryInsightSubject.artist(name: "Orbit Window", genres: [], albums: [], tracks: [])
            .recordID(unknownArtistName: unknownArtist)
        let stale = ArtistMetadataRecord(
            id: glassTrioID,
            artistName: "Glass Trio",
            musicBrainzID: "11111111-1111-1111-1111-111111111111",
            origin: "Old Origin",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let other = ArtistMetadataRecord(
            id: orbitWindowID,
            artistName: "Orbit Window",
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
            id: store.recordID(forArtistName: "Glass Trio"),
            artistName: "Glass Trio",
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
        XCTAssertEqual(store.record(forArtistName: "Glass Trio")?.origin, "Aberdeen")
        XCTAssertEqual(store.record(forArtistName: "Orbit Window")?.origin, "Oxford")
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

    // MARK: - Commons portrait

    private nonisolated static let portraitThumb =
        "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Sample_portrait.jpg/500px-Sample_portrait.jpg"

    func testManualFetchAttachesCommonsPortraitAndKeepsItWhenWikimediaIsUnavailable() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mode = FixtureMode(WikimediaFixture.portrait)
        let counter = RequestCounter()
        let imageRequests = RequestCounter()
        let png = try Self.syntheticPNG(width: 1_200, height: 900)
        let portraitLoader = ArtistCommonsPortraitLoader(cacheDirectory: dir, loader: { request in
            let url = try XCTUnwrap(request.url)
            await imageRequests.record(url)
            return (png, Self.response(url: url, headers: ["Content-Type": "image/png"]))
        })
        let store = ArtistMetadataStore(
            storageURL: nil,
            client: Self.wikimediaClient(mode: mode, counter: counter),
            fetchGateProvider: { .allowed },
            portraitLoader: portraitLoader
        )

        let blocked = await store.fetchProfile(artistName: "Lumen Harbor", albums: [], gate: .blocked(.offlineMode))
        XCTAssertFalse(blocked)
        let blockedRequests = await counter.urls
        let blockedImages = await imageRequests.urls
        XCTAssertTrue(blockedRequests.isEmpty && blockedImages.isEmpty, "Fetch gates must also block portrait downloads")

        let fetched = await store.fetchProfile(artistName: "Lumen Harbor", albums: [])
        XCTAssertTrue(fetched)
        let record = try XCTUnwrap(store.record(forArtistName: "Lumen Harbor"))
        let portrait = try XCTUnwrap(record.portrait)
        XCTAssertEqual(portrait.author, "Sample Photographer")
        XCTAssertEqual(portrait.licenseName, "CC BY-SA 4.0")
        XCTAssertTrue(record.links.contains { $0.kind == .wikipedia })
        let wikidataRequests = await counter.urls.filter { $0.host == "www.wikidata.org" }
        XCTAssertEqual(wikidataRequests.count, 1, "Sitelinks and the image claim must come from one entity request")
        let downloaded = await imageRequests.urls
        XCTAssertEqual(downloaded.map(\.absoluteString), [Self.portraitThumb])
        let cachedImage = await portraitLoader.cachedImage(for: portrait)
        let image = try XCTUnwrap(cachedImage)
        XCTAssertLessThanOrEqual(max(image.cgImage.width, image.cgImage.height), ArtistCommonsPortraitPolicy.maxDecodedPixelSize)

        for failing in [WikimediaFixture.commonsUnavailable, .entityUnavailable] {
            await mode.set(failing)
            let refreshed = await store.fetchProfile(artistName: "Lumen Harbor", albums: [], forceRefresh: true)
            XCTAssertTrue(refreshed)
            let kept = try XCTUnwrap(store.record(forArtistName: "Lumen Harbor"))
            XCTAssertEqual(kept.portrait, portrait, "A transient Wikimedia failure must not erase the portrait (\(failing))")
            XCTAssertTrue(kept.links.contains { $0.kind == .wikipedia })
        }
        let downloadsAfterRefresh = await imageRequests.urls
        XCTAssertEqual(downloadsAfterRefresh.count, 1, "Reading or refreshing a cached portrait must not download it again")

        await mode.set(.noImage)
        _ = await store.fetchProfile(artistName: "Lumen Harbor", albums: [], forceRefresh: true)
        XCTAssertNil(try XCTUnwrap(store.record(forArtistName: "Lumen Harbor")).portrait, "A removed image claim clears the portrait")
    }

    func testCommonsPortraitRejectsNonFreeLicenseAndOffHostImageWithoutDownloading() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mode = FixtureMode(WikimediaFixture.nonCommercial)
        let imageRequests = RequestCounter()
        let store = ArtistMetadataStore(
            storageURL: nil,
            client: Self.wikimediaClient(mode: mode, counter: RequestCounter()),
            fetchGateProvider: { .allowed },
            portraitLoader: ArtistCommonsPortraitLoader(cacheDirectory: dir, loader: { request in
                await imageRequests.record(request.url)
                return (Data(), Self.response(url: try XCTUnwrap(request.url)))
            })
        )
        for rejected in [WikimediaFixture.nonCommercial, .offHostImage] {
            await mode.set(rejected)
            let fetched = await store.fetchProfile(artistName: "Lumen Harbor", albums: [], forceRefresh: true)
            XCTAssertTrue(fetched, "The rest of the profile is still saved (\(rejected))")
            XCTAssertNil(store.record(forArtistName: "Lumen Harbor")?.portrait)
        }
        let images = await imageRequests.urls
        XCTAssertTrue(images.isEmpty)
    }

    func testPortraitLoaderOnlyCachesVerifiedBoundedImages() async throws {
        let dir = try Self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = try Self.syntheticPNG(width: 1_200, height: 900)
        let tooLarge = try Self.syntheticPNG(width: ArtistCommonsPortraitPolicy.maxSourcePixelDimension + 1, height: 1)
        let fixture = FixtureMode(PortraitImageFixture.redirected)
        let requests = RequestCounter()
        let loader = ArtistCommonsPortraitLoader(cacheDirectory: dir, loader: { request in
            let url = try XCTUnwrap(request.url)
            await requests.record(url)
            let image = ["Content-Type": "image/png"]
            switch await fixture.value {
            case .redirected: return (png, Self.response(url: try XCTUnwrap(URL(string: "https://images.example/p.png")), headers: image))
            case .html: return (png, Self.response(url: url, headers: ["Content-Type": "text/html"]))
            case .oversized: return (Data(count: ArtistCommonsPortraitPolicy.maxImageBytes + 1), Self.response(url: url, headers: image))
            case .notFound: return (png, Self.response(url: url, status: 404, headers: image))
            case .garbage: return (Data("not an image".utf8), Self.response(url: url, headers: image))
            case .hugeDimensions: return (tooLarge, Self.response(url: url, headers: image))
            case .valid: return (png, Self.response(url: url, headers: image))
            }
        })
        let portrait = Self.samplePortrait(imageURL: Self.portraitThumb)
        for rejected in [PortraitImageFixture.redirected, .html, .oversized, .notFound, .garbage, .hugeDimensions] {
            await fixture.set(rejected)
            let cachedOK = await loader.prefetch(portrait)
            let cached = await loader.cachedImage(for: portrait)
            XCTAssertFalse(cachedOK, "\(rejected)")
            XCTAssertNil(cached, "\(rejected)")
        }
        let requestCount = await requests.urls.count
        let offHostOK = await loader.prefetch(Self.samplePortrait(imageURL: "https://images.example/wikipedia/commons/a/ab/P.jpg"))
        XCTAssertFalse(offHostOK)
        let requestCountAfterOffHost = await requests.urls.count
        XCTAssertEqual(requestCountAfterOffHost, requestCount, "Off-host portraits must never be requested")

        await fixture.set(.valid)
        let validOK = await loader.prefetch(portrait)
        XCTAssertTrue(validOK)
        let cachedValid = await loader.cachedImage(for: portrait)
        let image = try XCTUnwrap(cachedValid)
        XCTAssertEqual(image.sourceURL, portrait.imageURL)
        XCTAssertLessThanOrEqual(max(image.cgImage.width, image.cgImage.height), ArtistCommonsPortraitPolicy.maxDecodedPixelSize)
    }

    private nonisolated static func samplePortrait(imageURL: String) -> ArtistCommonsPortrait {
        ArtistCommonsPortrait(
            fileTitle: "File:Sample portrait.jpg",
            imageURL: URL(string: imageURL)!,
            descriptionURL: URL(string: "https://commons.wikimedia.org/wiki/File:Sample_portrait.jpg")!,
            author: "Sample Photographer",
            licenseName: "CC BY-SA 4.0",
            licenseURL: URL(string: "https://creativecommons.org/licenses/by-sa/4.0")
        )
    }

    private nonisolated static func syntheticPNG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        guard CGImageDestinationFinalize(destination) else { throw URLError(.cannotDecodeContentData) }
        return output as Data
    }

    private nonisolated static func commonsImageInfo(
        license: String = "cc-by-sa-4.0",
        shortName: String = "CC BY-SA 4.0",
        licenseURL: String = "https://creativecommons.org/licenses/by-sa/4.0",
        thumbURL: String = ArtistMetadataStoreTests.portraitThumb
    ) -> Data {
        Data("""
        {"query":{"pages":[{"title":"File:Sample portrait.jpg","imageinfo":[{
          "thumburl":"\(thumbURL)",
          "descriptionurl":"https://commons.wikimedia.org/wiki/File:Sample_portrait.jpg",
          "extmetadata":{"License":{"value":"\(license)"},"LicenseShortName":{"value":"\(shortName)"},
            "LicenseUrl":{"value":"\(licenseURL)"},"Artist":{"value":"<b>Sample Photographer</b>"}}
        }]}]}}
        """.utf8)
    }

    private nonisolated static func wikimediaClient(
        mode: FixtureMode<WikimediaFixture>,
        counter: RequestCounter
    ) -> ArtistMetadataClient {
        let mbid = "44444444-4444-4444-4444-444444444444"
        let clock = InstantTestClock()
        return ArtistMetadataClient(
            loader: { request in
                let url = try XCTUnwrap(request.url)
                await counter.record(url)
                let fixture = await mode.value
                let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                switch url.host ?? "" {
                case "musicbrainz.org" where path == "ws/2/artist":
                    return (Data(#"{"artists":[{"id":"\#(mbid)","name":"Lumen Harbor"}]}"#.utf8), Self.response(url: url))
                case "musicbrainz.org" where path == "ws/2/artist/\(mbid)":
                    let body = #"{"id":"\#(mbid)","name":"Lumen Harbor","type":"Group","relations":[{"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q4242"}}]}"#
                    return (Data(body.utf8), Self.response(url: url))
                case "www.wikidata.org":
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    XCTAssertEqual(query.first(where: { $0.name == "props" })?.value, "sitelinks|claims")
                    if fixture == .entityUnavailable { return (Data(), Self.response(url: url, status: 503)) }
                    let claims = fixture == .noImage ? "{}"
                        : #"{"P18":[{"rank":"normal","mainsnak":{"snaktype":"value","datavalue":{"type":"string","value":"Sample portrait.jpg"}}}]}"#
                    let body = #"{"entities":{"Q4242":{"sitelinks":{"enwiki":{"title":"Lumen Harbor"}},"claims":\#(claims)}}}"#
                    return (Data(body.utf8), Self.response(url: url))
                case "commons.wikimedia.org":
                    if fixture == .commonsUnavailable { return (Data(), Self.response(url: url, status: 503)) }
                    let info = switch fixture {
                    case .nonCommercial: Self.commonsImageInfo(license: "cc-by-nc-sa-4.0", shortName: "CC BY-NC-SA 4.0",
                                                               licenseURL: "https://creativecommons.org/licenses/by-nc-sa/4.0")
                    case .offHostImage: Self.commonsImageInfo(thumbURL: "https://images.example/wikipedia/commons/a/ab/P.jpg")
                    default: Self.commonsImageInfo()
                    }
                    return (info, Self.response(url: url))
                default:
                    XCTFail("Unexpected URL: \(url)")
                    return (Data(), Self.response(url: url, status: 404))
                }
            },
            quotaRegistry: RequestQuotaRegistry(timing: clock.timing)
        )
    }
}

private enum WikimediaFixture: Sendable { case portrait, commonsUnavailable, entityUnavailable, noImage, nonCommercial, offHostImage }
private enum PortraitImageFixture: Sendable { case redirected, html, oversized, notFound, garbage, hugeDimensions, valid }

private actor FixtureMode<Value: Sendable> {
    private(set) var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ newValue: Value) { value = newValue }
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
