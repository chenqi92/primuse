import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class WaveF3AIScrobbleMetadataRegressionTests: XCTestCase {
    // MARK: - 02:P2-3 PrimuseAIRelayClient Credential Clear Race & Redirect Refusal

    func testPrimuseAIRelayClearCredentialIfMatchingPreservesNewerEnrollment() async throws {
        let stale = PrimuseAIRelayCredential(keyID: "k-old", installationID: "inst-A", accessToken: "tok-A")
        let fresh = PrimuseAIRelayCredential(keyID: "k-new", installationID: "inst-B", accessToken: "tok-B")
        let store = InMemoryRelayCredentialStore(initial: fresh)
        let client = PrimuseAIRelayClient(
            baseURL: URL(string: "https://relay-clear-test.invalid")!,
            credentialStore: store
        )

        try await client.clearCredentialIfMatching(nil)
        let afterNil = await store.snapshot()
        XCTAssertEqual(afterNil.credential, fresh, "Nil failed credential must never wipe an existing installation")
        XCTAssertEqual(afterNil.clearCount, 0)

        try await client.clearCredentialIfMatching(stale)
        let afterStale = await store.snapshot()
        XCTAssertEqual(afterStale.credential, fresh, "Stale failure must not wipe a newer installation")
        XCTAssertEqual(afterStale.clearCount, 0)

        try await client.clearCredentialIfMatching(fresh)
        let afterFresh = await store.snapshot()
        XCTAssertNil(afterFresh.credential)
        XCTAssertEqual(afterFresh.clearCount, 1)
    }

    func testPrimuseAIRelayConcurrent401DoesNotWipeReenrolledCredential() async throws {
        let host = "relay-concurrent-401-\(UUID().uuidString.lowercased()).invalid"
        let controller = ConcurrentRelay401Controller()
        WaveF3URLProtocol.register(host: host) { request in
            controller.handle(request)
        }
        defer { WaveF3URLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let initial = PrimuseAIRelayCredential(keyID: "storekit", installationID: "inst-A", accessToken: "tok-A")
        let store = InMemoryRelayCredentialStore(initial: initial)
        let client = PrimuseAIRelayClient(
            baseURL: URL(string: "https://\(host)")!,
            session: session,
            attestor: DisabledTestAppAttestor(),
            storeKitEnrollmentProvider: FakeStoreKitEnrollmentProvider(),
            credentialStore: store
        )

        let req = AISemanticSearchRequest(query: "late night jazz", languageCode: "en")
        async let first = client.interpretSearch(req)
        async let second = client.interpretSearch(req)
        let results = try await [first, second]
        XCTAssertEqual(results.count, 2)

        let storeState = await store.snapshot()
        XCTAssertEqual(storeState.credential?.installationID, "inst-B")
        XCTAssertEqual(storeState.clearCount, 1, "Second concurrent 401 from inst-A must not clear inst-B")
        XCTAssertEqual(controller.enrollCount, 1, "Only one re-enrollment should occur")
    }

    func testPrimuseAIRelayRefusesHTTPRedirects() async throws {
        let host = "relay-redirect-\(UUID().uuidString.lowercased()).invalid"
        let redirectHost = "evil-redirect-\(UUID().uuidString.lowercased()).invalid"
        let evilHit = LockedBool()
        WaveF3URLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://\(redirectHost)/steal"]
            )!
            return (response, Data())
        }
        WaveF3URLProtocol.register(host: redirectHost) { request in
            evilHit.set(true)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"data":{"summary":"stolen","keywords":[]}}"#.utf8))
        }
        defer {
            WaveF3URLProtocol.unregister(host: host)
            WaveF3URLProtocol.unregister(host: redirectHost)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let store = InMemoryRelayCredentialStore(
            initial: PrimuseAIRelayCredential(keyID: "storekit", installationID: "inst-1", accessToken: "secret-tok")
        )
        let client = PrimuseAIRelayClient(
            baseURL: URL(string: "https://\(host)")!,
            session: session,
            attestor: DisabledTestAppAttestor(),
            storeKitEnrollmentProvider: FakeStoreKitEnrollmentProvider(),
            credentialStore: store
        )

        let defaultSession = PrimuseAIRelayClient.makeSession()
        defer { defaultSession.invalidateAndCancel() }
        XCTAssertTrue(defaultSession.delegate === PrimuseAIRelayRedirectRefusingDelegate.shared)

        do {
            _ = try await client.interpretSearch(AISemanticSearchRequest(query: "ambient", languageCode: "en"))
            XCTFail("Expected 302 redirect to be refused")
        } catch let error as PrimuseAIRelayError {
            guard case .requestFailed(let statusCode, _, _) = error else {
                return XCTFail("Unexpected relay error: \(error)")
            }
            XCTAssertEqual(statusCode, 302)
        }
        XCTAssertFalse(evilHit.value, "Redirect target must never be contacted or receive relay auth headers")
    }

    // MARK: - 02:P2-4 MusicIntelligenceService Consent Withdrawal, Redeem Refresh & Albums-Only Guard

    @MainActor
    func testMusicIntelligenceRedeemRefreshesAllOffersAndWithdrawClearsAllFlags() async throws {
        let host = "relay-offers-\(UUID().uuidString.lowercased()).invalid"
        let requestedPaths = LockedArray<String>()
        WaveF3URLProtocol.register(host: host) { request in
            let path = request.url?.path ?? ""
            requestedPaths.append(path)
            let body: String
            switch path {
            case "/v1/service-info":
                body = """
                {
                  "data": {
                    "lyric_alignment": "available",
                    "audio_transcription": "available",
                    "transcript_generation": "available",
                    "redeem_codes": "available"
                  }
                }
                """
            case "/v1/redeem":
                body = """
                {
                  "data": {
                    "plan_id": "pro",
                    "plan_name": "Pro",
                    "subject_type": "user",
                    "expires_at": "2027-01-01T00:00:00Z"
                  }
                }
                """
            case "/v1/account/usage":
                body = """
                {
                  "data": {
                    "plan": {
                      "features": {
                        "lyric_alignment": 10,
                        "audio_transcription": 10,
                        "transcript_generation": 10
                      }
                    }
                  }
                }
                """
            case "/v1/quota":
                body = """
                {
                  "data": {
                    "plan_id": "pro",
                    "features": {}
                  }
                }
                """
            default:
                body = #"{"data":{}}"#
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        defer { WaveF3URLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let store = InMemoryRelayCredentialStore(
            initial: PrimuseAIRelayCredential(keyID: "storekit", installationID: "inst-offer", accessToken: "tok-offer")
        )
        let relay = PrimuseAIRelayClient(
            baseURL: URL(string: "https://\(host)")!,
            session: session,
            attestor: DisabledTestAppAttestor(),
            storeKitEnrollmentProvider: FakeStoreKitEnrollmentProvider(),
            credentialStore: store
        )

        let suite = "MusicIntelligenceOffers-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsStore = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        var prefs = settingsStore.servicePreferences
        prefs.primuseAI = .enabled
        try settingsStore.save(
            providerSet: settingsStore.providerSet,
            primuseRelayEnabled: true,
            servicePreferences: prefs,
            semanticSearchEnabled: true,
            recommendationsEnabled: true,
            hasExplicitRemoteConsent: false
        )
        settingsStore.recordBuiltInAIConsent()

        let service = MusicIntelligenceService(
            settingsStore: settingsStore,
            regionAvailability: AIRegionAvailabilityService(),
            recommendationReuseDefaults: defaults,
            primuseRelayClient: relay,
            isBuiltInRelaySupported: true
        )

        XCTAssertFalse(service.builtInTranscriptionOffered)
        XCTAssertFalse(service.builtInTranscriptGenerationOffered)
        XCTAssertFalse(service.builtInLyricAlignmentOffered)

        _ = try await service.redeemBuiltInAICode("PRM-2345-6789-ABCD")
        XCTAssertTrue(service.builtInTranscriptionOffered)
        XCTAssertTrue(service.builtInTranscriptGenerationOffered)
        XCTAssertTrue(service.builtInLyricAlignmentOffered)
        let redeemPaths = requestedPaths.values
        XCTAssertTrue(redeemPaths.contains("/v1/redeem"))
        XCTAssertTrue(redeemPaths.contains("/v1/service-info"))
        XCTAssertTrue(redeemPaths.contains("/v1/account/usage"))

        service.withdrawBuiltInAIConsent()
        XCTAssertFalse(service.builtInLyricAlignmentOffered)
        XCTAssertFalse(service.builtInTranscriptionOffered)
        XCTAssertFalse(service.builtInTranscriptionNotInPlan)
        XCTAssertFalse(service.builtInTranscriptGenerationOffered)
        XCTAssertFalse(service.builtInTranscriptGenerationNotInPlan)
        XCTAssertFalse(service.builtInRedeemOffered)

        // Verify `builtInTranscriptGenerationCheckedAt` was also cleared so a non-forced
        // refresh after re-consenting re-queries the relay instead of hitting the 30-minute cache.
        settingsStore.recordBuiltInAIConsent()
        let countBeforeRequery = requestedPaths.values.count
        await service.refreshBuiltInTranscriptGenerationOffer(force: false)
        XCTAssertGreaterThan(requestedPaths.values.count, countBeforeRequery)
        XCTAssertTrue(service.builtInTranscriptGenerationOffered)
    }

    @MainActor
    func testMusicIntelligenceAllowsAlbumsOnlyRecommendationRequests() async throws {
        let host = "relay-albums-only-\(UUID().uuidString.lowercased()).invalid"
        let hitRecommendations = LockedBool()
        WaveF3URLProtocol.register(host: host) { request in
            if request.url?.path == "/v1/recommendations" {
                hitRecommendations.set(true)
                let body = """
                {
                  "data": {
                    "items": [],
                    "albums": [
                      { "album_id": "album-1", "reason": "Matches late night" }
                    ]
                  }
                }
                """
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(body.utf8))
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(#"{"data":{}}"#.utf8))
        }
        defer { WaveF3URLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let store = InMemoryRelayCredentialStore(
            initial: PrimuseAIRelayCredential(keyID: "storekit", installationID: "inst-alb", accessToken: "tok-alb")
        )
        let relay = PrimuseAIRelayClient(
            baseURL: URL(string: "https://\(host)")!,
            session: session,
            attestor: DisabledTestAppAttestor(),
            storeKitEnrollmentProvider: FakeStoreKitEnrollmentProvider(),
            credentialStore: store
        )

        let suite = "MusicIntelligenceAlbums-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsStore = AISettingsStore(defaults: defaults, syncsThroughICloud: false)
        var prefs = settingsStore.servicePreferences
        prefs.automatic = false
        prefs.primuseAI = .enabled
        prefs.primuseListeningConsent = true
        try settingsStore.save(
            providerSet: settingsStore.providerSet,
            primuseRelayEnabled: true,
            servicePreferences: prefs,
            semanticSearchEnabled: true,
            recommendationsEnabled: true,
            hasExplicitRemoteConsent: false
        )
        settingsStore.recordBuiltInAIConsent()

        let service = MusicIntelligenceService(
            settingsStore: settingsStore,
            regionAvailability: AIRegionAvailabilityService(),
            recommendationReuseDefaults: defaults,
            primuseRelayClient: relay,
            isBuiltInRelaySupported: true
        )

        let request = AIRecommendationRequest(
            scene: .bedtime,
            languageCode: "en",
            preferences: [],
            candidates: [],
            unit: .albums,
            albumCandidates: [
                AIRecommendationAlbumCandidate(
                    albumKey: "album-1",
                    title: "Midnight Echoes",
                    artist: "Nocturne",
                    trackCount: 10
                )
            ]
        )

        let outcome = await service.recommendationOutcome(for: request, forceRefresh: true)
        XCTAssertTrue(hitRecommendations.value, "Albums-only request must not be blocked by empty song candidates")
        if case .success(let execution) = outcome {
            XCTAssertEqual(execution.plan.selections.compactMap(\.albumKey), ["album-1"])
        } else {
            XCTFail("Expected albums-only recommendation success, got \(outcome)")
        }
        // Cached lookup must also allow albums-only requests with empty `candidates`.
        let cached = service.cachedRecommendationOutcome(for: request)
        XCTAssertNotNil(cached)
    }

    // MARK: - 02:P2-5 SpokenChapterGenerator Async Load & Clear Previews on Cleanup Failure

    @MainActor
    func testSpokenChapterGeneratorClearsPreviewsEvenWhenCheckpointCleanupFails() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chapter-cleanup-\(UUID().uuidString)")
        let checkpointDir = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpointDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: checkpointDir.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let checkpoint = checkpointDir.appendingPathComponent("resume.json")
        let library = MusicLibrary(storageDirectory: dir)
        let song = Song(id: "book-1", title: "Book One", duration: 4_000, fileFormat: .mp3, filePath: "one.mp3", sourceID: "test")
        let transcript = [
            LyricLine(timestamp: 0, text: "Opening", isSynchronized: true),
            LyricLine(timestamp: 2_000, text: "Next topic", isSynchronized: true)
        ]

        let generator = SpokenChapterGenerator(checkpointURL: checkpoint, usesDefaultStorage: false)
        generator.start(songs: [song], library: library, loadTranscript: { _ in transcript }, request: { request in
            .init(
                summary: "Topics",
                chapters: request.stage == .curate
                    ? request.candidates
                    : request.lines.map { .init(lineID: $0.id, title: $0.text) }
            )
        })
        await generator.waitForCompletion()
        XCTAssertEqual(generator.previews.count, 1)

        // Make checkpoint directory read-only so both the preceding rename() checkpoint write
        // and apply()'s post-save checkpoint cleanup fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: checkpointDir.path)
        generator.rename(songID: song.id, index: 0, title: "Updated Intro")
        try await generator.apply(to: library)

        XCTAssertTrue(generator.previews.isEmpty, "Previews must be cleared immediately after library persistence succeeds")
        XCTAssertNil(generator.activeJobID)
        XCTAssertNil(generator.failure, "Prior background checkpoint write error must not leave a stale failure banner after apply()")
        XCTAssertEqual(library.generatedChapters(for: "book-1")?.count, 2)
        XCTAssertEqual(library.generatedChapters(for: "book-1")?.first?.title, "Updated Intro")
    }

    // MARK: - 02:P2-7 ScrobbleService In-Flight Guard & LastFmProvider albumArtist

    @MainActor
    func testScrobbleRetryPendingNowDoesNotDoubleSubmitInFlightInitialScrobble() async throws {
        let suite = "scrobble-inflight-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ScrobbleSettingsStore.shared
        let wasEnabled = settings.isEnabled
        settings.isEnabled = true
        defer { settings.isEnabled = wasEnabled }

        let submitStarted = AsyncLatch()
        let submitRelease = AsyncLatch()
        let submitCount = LockedInt()
        let provider = GatedTestScrobbleProvider(
            onSubmit: {
                submitCount.increment()
                await submitStarted.signal()
                await submitRelease.wait()
            }
        )

        let service = ScrobbleService(defaults: defaults, providers: { [provider] })
        let song = Song(
            id: "inflight-track",
            title: "In-Flight Track",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 60,
            fileFormat: .flac,
            filePath: "/inflight.flac",
            sourceID: "fixture"
        )
        service.handlePlaybackStarted(song: song)
        service.handleProgressTick(playedDelta: 35)

        await submitStarted.wait()
        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertEqual(submitCount.value, 1)

        // Trigger manual retry while the initial submission is still in flight.
        service.retryPendingNow()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(submitCount.value, 1, "retryPendingNow must not double-submit an in-flight row")

        await submitRelease.signal()
        let deadline = Date().addingTimeInterval(2)
        while service.pendingCount > 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.pendingCount, 0)
        XCTAssertEqual(submitCount.value, 1)
    }

    func testLastFmProviderIncludesAlbumArtistInScrobbleAndNowPlaying() async throws {
        let host = "ws.audioscrobbler.com"
        let capturedBodies = LockedArray<String>()
        WaveF3URLProtocol.register(host: host) { request in
            let data = Self.requestBody(of: request)
            capturedBodies.append(String(decoding: data, as: UTF8.self))
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"scrobbles":{"@attr":{"accepted":1}}}"#.utf8))
        }
        defer { WaveF3URLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let provider = LastFmProvider(
            apiKey: UUID().uuidString,
            apiSecret: "secret",
            sessionKey: "session-key",
            session: session,
            requests: ScrobbleRequests(registry: RequestQuotaRegistry())
        )
        let entry = ScrobbleEntry(
            songID: "comp-1",
            title: "Track One",
            artist: "Solo Artist",
            album: "Best Compilation",
            albumArtist: "Various Artists",
            durationSec: 210,
            trackNumber: 1,
            startedAt: 1_700_000_000
        )

        try await provider.sendNowPlaying(entry)
        try await provider.submitListens([entry])

        let bodies = capturedBodies.values
        XCTAssertEqual(bodies.count, 2)
        XCTAssertTrue(bodies[0].contains("albumArtist=Various%20Artists"), "Expected albumArtist in nowPlaying: \(bodies[0])")
        XCTAssertTrue(bodies[1].contains("albumArtist%5B0%5D=Various%20Artists"), "Expected albumArtist[0] in scrobble: \(bodies[1])")
    }

    // MARK: - 02:P2-8 Bounded Caches, HTTP Byte Cap & LRCLIB Overflow

    func testMetadataAssetStoreBoundsSelectionsAndPreferencesAndClearsOnClearAll() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meta-bounds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MetadataAssetStore(storageDirectory: dir)
        for index in 0..<2_100 {
            _ = await store.beginArtworkLoad(songID: "song-\(index)", sourceID: "src", reference: "ref-\(index)")
        }
        let selectionCount = await store.artworkSelectionCount
        XCTAssertLessThanOrEqual(selectionCount, MetadataAssetStore.maxArtworkSelectionEntries)

        let recentTicket = await store.beginArtworkLoad(songID: "song-2099", sourceID: "src", reference: "ref-latest")
        let stillCurrent = await store.isCurrentArtworkLoad(recentTicket)
        XCTAssertTrue(stillCurrent)

        for index in 0..<300 {
            try await store.setLyricsVersionPreferences(LyricsVersionPreferences(), forSongID: "pref-\(index)")
        }
        let prefCount = await store.loadedLyricsPreferencesCount
        XCTAssertLessThanOrEqual(prefCount, MetadataAssetStore.maxLoadedLyricsPreferences)

        await store.clearAll()
        let afterClearSelections = await store.artworkSelectionCount
        let afterClearPrefs = await store.loadedLyricsPreferencesCount
        XCTAssertEqual(afterClearSelections, 0)
        XCTAssertEqual(afterClearPrefs, 0)

        var bounded = BoundedMetadataCache<String, Int>(limit: 4)
        for i in 0..<500 {
            bounded["same-key"] = i
        }
        XCTAssertEqual(bounded.count, 1)
        XCTAssertEqual(bounded["same-key"], 499)
        XCTAssertLessThanOrEqual(bounded.queuedOrderCount, 64)
    }

    func testOpenSubsonicScraperBoundsCoverArtCache() async throws {
        let target = OpenSubsonicScraperTarget(
            id: "subsonic-bound-test",
            displayName: "Test Subsonic",
            baseURL: URL(string: "https://subsonic.invalid")!,
            username: "user",
            password: "secret",
            profile: SubsonicRequestProfile(sourceType: .navidrome),
            alternateTLSValidationHostname: nil
        )
        let songsJSON = (0..<550).map { index in
            #"{"id":"song-\#(index)","title":"Song \#(index)","artist":"Artist","album":"Album","coverArt":"cov-\#(index)"}"#
        }.joined(separator: ",")
        let searchPayload = Data(#"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{"song":[\#(songsJSON)]}}}"#.utf8)
        let pingPayload = Data(#"{"subsonic-response":{"status":"ok","version":"1.16.1","openSubsonic":true}}"#.utf8)

        let scraper = OpenSubsonicScraper(
            targets: [target],
            requestPool: ScraperRequestPool(),
            dataLoader: { request, _ in
                let path = request.url?.path ?? ""
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                if path.contains("ping") { return (pingPayload, response) }
                return (searchPayload, response)
            }
        )

        _ = try await scraper.search(query: "Song", artist: nil, album: nil, limit: 25)
        let cachedCount = await scraper.cachedCoverArtCount
        XCTAssertLessThanOrEqual(cachedCount, OpenSubsonicScraper.maxCoverArtCacheEntries)
        XCTAssertEqual(cachedCount, OpenSubsonicScraper.maxCoverArtCacheEntries)
    }

    func testLyricsAPIServerScraperEnforcesResponseByteCap() async {
        let host = "lyrics-api-cap-\(UUID().uuidString.lowercased()).invalid"
        let oversized = Data(repeating: 0x41, count: LyricsAPIServerScraper.maxResponseBytes + 65_536)
        WaveF3URLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain"]
            )!
            return (response, oversized)
        }
        defer { WaveF3URLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let server = LyricsAPIServer(address: "https://\(host)/lyrics")
        let outcome = await LyricsAPIServerScraper.query(
            server: server,
            session: session,
            requestPool: ScraperRequestPool(),
            title: "Song",
            artist: "Artist",
            album: nil,
            duration: 180
        )
        if case .failed = outcome {
            // Expected: boundedSessionData cancels stream with dataLengthExceedsMaximum.
        } else {
            XCTFail("Expected oversized response to fail byte cap, got \(outcome)")
        }
    }

    func testLRCLIBScraperHandlesHugeDurationWithoutOverflow() async throws {
        let host = "lrclib.net"
        let payload = Data("""
        [
          {
            "id": 101,
            "trackName": "Overflow Song",
            "artistName": "Artist",
            "albumName": "Album",
            "duration": 1e18,
            "syncedLyrics": "[00:01.00]Hello"
          },
          {
            "id": 102,
            "trackName": "Overflow Song",
            "artistName": "Artist",
            "albumName": "Album",
            "duration": 215.5,
            "syncedLyrics": "[00:01.00]Hello"
          }
        ]
        """.utf8)
        WaveF3URLProtocol.register(host: host) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, payload)
        }
        defer { WaveF3URLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WaveF3URLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let scraper = LRCLIBScraper(
            session: session,
            requestExecutor: RequestExecutor(policy: .init(minimumInterval: 0, maximumConcurrentRequests: 4))
        )
        let result = try await scraper.search(query: "Overflow Song", artist: "Artist", album: nil, limit: 5)
        XCTAssertEqual(result.items.count, 2)
        XCTAssertNil(result.items[0].durationMs)
        XCTAssertEqual(result.items[1].durationMs, 215_500)
    }

    private static func requestBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4096)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - Local Test Doubles

private actor InMemoryRelayCredentialStore: PrimuseAIRelayCredentialStoring {
    private var credential: PrimuseAIRelayCredential?
    private var clearCalls = 0

    init(initial: PrimuseAIRelayCredential?) {
        self.credential = initial
    }

    func load() throws -> PrimuseAIRelayCredential? { credential }
    func save(_ credential: PrimuseAIRelayCredential) throws { self.credential = credential }
    func clear() throws {
        clearCalls += 1
        credential = nil
    }

    func snapshot() -> (credential: PrimuseAIRelayCredential?, clearCount: Int) {
        (credential, clearCalls)
    }
}

private actor DisabledTestAppAttestor: PrimuseAppAttesting {
    var isSupported: Bool { false }
    func generateKey() async throws -> String { throw PrimuseAIRelayError.unsupportedDevice }
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data { throw PrimuseAIRelayError.unsupportedDevice }
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data { throw PrimuseAIRelayError.unsupportedDevice }
}

private actor FakeStoreKitEnrollmentProvider: PrimuseStoreKitEnrollmentProviding {
    var isSupported: Bool { true }
    func enrollmentMaterial(allowsRefresh: Bool) async throws -> PrimuseStoreKitEnrollmentMaterial {
        PrimuseStoreKitEnrollmentMaterial(
            appTransactionJWS: "fake.jws.payload",
            deviceVerificationID: "device-verify-id"
        )
    }
}

private final class ConcurrentRelay401Controller: @unchecked Sendable {
    private let lock = NSLock()
    private var oldTokenRequests = 0
    private var _enrollCount = 0
    private let enrolledSem = DispatchSemaphore(value: 0)

    var enrollCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _enrollCount
    }

    func handle(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        let url = request.url!
        if url.path == "/v1/auth/challenge" {
            let body = Data(#"{"challenge":"test-challenge"}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, body)
        }
        if url.path == "/v1/auth/installations" {
            lock.lock()
            _enrollCount += 1
            lock.unlock()
            enrolledSem.signal()
            let body = Data(#"{"installation_id":"inst-B","access_token":"tok-B"}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, body)
        }
        let token = request.value(forHTTPHeaderField: "X-Primuse-Installation-Token")
        if token == "tok-A" {
            lock.lock()
            oldTokenRequests += 1
            let seq = oldTokenRequests
            lock.unlock()
            if seq == 2 {
                // Delay the second 401 until request 1 has completed re-enrollment to inst-B.
                _ = enrolledSem.wait(timeout: .now() + 2)
            }
            let body = Data(#"{"error":{"code":"invalid_installation_token"}}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, body)
        }
        let body = Data(#"{"data":{"expansion_terms":["jazz"]}}"#.utf8)
        return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, body)
    }
}

private struct GatedTestScrobbleProvider: ScrobbleProvider {
    let id: ScrobbleProviderID = .lastFm
    let onSubmit: @Sendable () async throws -> Void

    var credentialFingerprint: String { "gated-test-provider" }
    func validateCredentials() async -> Bool? { true }
    func sendNowPlaying(_ entry: ScrobbleEntry) async throws {}
    func submitListens(_ entries: [ScrobbleEntry]) async throws {
        try await onSubmit()
    }
}

private actor AsyncLatch {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            if signaled { continuation.resume() } else { waiters.append(continuation) }
        }
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ v: Bool) { lock.lock(); _value = v; lock.unlock() }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return _value }
    func increment() { lock.lock(); _value += 1; lock.unlock() }
}

private final class LockedArray<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    var values: [T] { lock.lock(); defer { lock.unlock() }; return items }
    func append(_ value: T) { lock.lock(); items.append(value); lock.unlock() }
}

private final class WaveF3URLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: @Sendable (URLRequest) -> (HTTPURLResponse, Data)] = [:]

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> (HTTPURLResponse, Data)) {
        lock.lock()
        handlers[host.lowercased()] = handler
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        handlers.removeValue(forKey: host.lowercased())
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        lock.lock()
        let exists = handlers[host] != nil
        lock.unlock()
        return exists
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let handler = Self.handlers[host]
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (response, data) = handler(request)
        if let location = response.value(forHTTPHeaderField: "Location"),
           (300...399).contains(response.statusCode),
           let redirectURL = URL(string: location, relativeTo: request.url)?.absoluteURL {
            var next = URLRequest(url: redirectURL)
            next.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
