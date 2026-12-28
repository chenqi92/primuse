import Foundation
import PrimuseKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

final class ScrobbleRequestTests: XCTestCase, @unchecked Sendable {
    func testUnauthorizedSubmissionWithUnavailableValidationKeepsRetryableCooldown() async throws {
        let suite = "scrobble-unknown-validation-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let fixture = ScrobbleHTTPFixture(status: 401)
        let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
        let provider = ListenBrainzProvider(userToken: UUID().uuidString, session: fixture.session(), requests: requests)
        do { try await provider.submitListens([Self.entry]); XCTFail("Expected deferred retry") }
        catch let failure as HTTPResponseFailure {
            XCTAssertEqual(failure.statusCode, 401)
            XCTAssertEqual(failure.isRetryable, true)
            XCTAssertGreaterThan(failure.retryAfter ?? 0, 290)
        }
        XCTAssertEqual(fixture.count, 2)
    }

    func testFreshlyValidTokenWithUnauthorizedSubmissionIsDeferredAcrossRestart() async throws {
        let suite = "scrobble-valid-unauthorized-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let fixture = ScrobbleHTTPFixture(status: 401, validationBody: #"{"valid":true,"code":200}"#)
        let session = fixture.session()
        let token = UUID().uuidString
        for _ in 0..<2 {
            let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
            let provider = ListenBrainzProvider(userToken: token, session: session, requests: requests)
            do { try await provider.submitListens([Self.entry]); XCTFail("Expected a deferred submission") }
            catch let failure as HTTPResponseFailure {
                XCTAssertEqual(failure.statusCode, 401)
                XCTAssertGreaterThan(failure.retryAfter ?? 0, 290)
            }
        }
        XCTAssertEqual(fixture.count, 2, "One write and one fresh validation, no immediate replay or restart bypass")
    }

    func testListenBrainzForbiddenResponsesRemainRetryableAndShareCooldown() async throws {
        for body in [#"{"error":"Forbidden"}"#, "<html>Access denied</html>"] {
            for retryAfter in [nil, "3600"] as [String?] {
                let suite = "scrobble-forbidden-" + UUID().uuidString
                defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
                let fixture = ScrobbleHTTPFixture(status: 403,
                    headers: retryAfter.map { ["Retry-After": $0] } ?? [:], body: body)
                let session = fixture.session()
                let token = UUID().uuidString
                for _ in 0..<2 {
                    let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
                    let provider = ListenBrainzProvider(userToken: token, session: session, requests: requests)
                    do {
                        try await provider.submitListens([Self.entry])
                        XCTFail("Expected a retryable forbidden response")
                    } catch let failure as HTTPResponseFailure {
                        XCTAssertEqual(failure.statusCode, 403)
                        XCTAssertGreaterThan(failure.retryAfter ?? 0, retryAfter == nil ? 50 : 3590)
                    } catch { XCTFail("Forbidden response incorrectly rejected the token: \(error)") }
                    do {
                        try await provider.sendNowPlaying(Self.entry)
                        XCTFail("Now Playing bypassed the shared cooldown")
                    } catch is HTTPResponseFailure {}
                    let valid = await provider.validateCredentials()
                    XCTAssertNil(valid, "A blocked request does not prove that the token is invalid")
                }
                XCTAssertEqual(fixture.count, 1, "Restart and Now Playing must honor the cooldown")
            }
        }
    }

    @MainActor
    func testValidListenBrainzTokenWithForbiddenSubmissionKeepsDurableQueue() async throws {
        let suite = "scrobble-valid-forbidden-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let queueURL = FileManager.default.temporaryDirectory.appendingPathComponent("scrobble-queue-\(UUID().uuidString).json")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: queueURL)
        }
        let settings = ScrobbleSettingsStore.shared
        let wasEnabled = settings.isEnabled
        settings.isEnabled = false
        defer { settings.isEnabled = wasEnabled }
        let fixture = ScrobbleHTTPFixture(status: 200, body: #"{"valid":true,"code":200}"#)
        let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
        let provider = ListenBrainzProvider(userToken: UUID().uuidString, session: fixture.session(), requests: requests)
        let valid = await provider.validateCredentials()
        XCTAssertEqual(valid, true)
        fixture.setResponse(status: 403, headers: ["Content-Type": "text/html"], body: "<html>Access denied</html>")
        let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] })
        let before = Date().timeIntervalSince1970
        service.handlePlaybackStarted(song: Song(id: "forbidden", title: "Track", albumTitle: "Album", artistName: "Artist",
            duration: 60, fileFormat: .flac, filePath: "/fixture.flac", sourceID: "fixture"))
        service.handleProgressTick(playedDelta: 30)
        for _ in 0..<1_000 where queueDeadline(queueURL, key: "serverRetryAt") < before + 50 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertTrue(service.rejectedCredentials.isEmpty)
        XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"))
        XCTAssertGreaterThanOrEqual(queueDeadline(queueURL, key: "serverRetryAt"), before + 50)
        let reopened = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] })
        reopened.retryPendingNow()
        XCTAssertEqual(reopened.pendingCount, 1)
        XCTAssertTrue(reopened.rejectedCredentials.isEmpty)
        XCTAssertGreaterThanOrEqual(queueDeadline(queueURL), before + 50)
        XCTAssertEqual(fixture.count, 2)
    }

    func testSubmissionCooldownAlsoBlocksNowPlaying() async throws {
        for lastFM in [false, true] {
            let fixture = ScrobbleHTTPFixture(status: 429, headers: ["Retry-After": "3600"])
            let session = fixture.session()
            let key = UUID().uuidString
            let provider: any ScrobbleProvider = lastFM
                ? LastFmProvider(apiKey: key, apiSecret: "secret", sessionKey: "session", session: session)
                : ListenBrainzProvider(userToken: key, session: session)
            for submit in [true, false] {
                do {
                    if submit { try await provider.submitListens([Self.entry]) }
                    else { try await provider.sendNowPlaying(Self.entry) }
                    XCTFail("Expected complete server cooldown")
                } catch let failure as HTTPResponseFailure {
                    XCTAssertEqual(failure.statusCode, 429)
                    XCTAssertGreaterThan(failure.retryAfter ?? 0, 3590)
                } catch { XCTFail("Lost structured cooldown: \(error)") }
            }
            XCTAssertEqual(fixture.count, 1, "Now Playing may not spend a separate quota")
        }
    }
    func testLongDateCooldownSurvivesNewStoreAndRegistry() async throws {
        let suite = "scrobble-cooldown-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let fixture = ScrobbleHTTPFixture(status: 503, headers: ["Retry-After": formatter.string(from: Date().addingTimeInterval(86400))])
        let session = fixture.session()
        for _ in 0..<2 {
            let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
            let provider = ListenBrainzProvider(userToken: "private-fixture-token", session: session, requests: requests)
            do { try await provider.sendNowPlaying(Self.entry); XCTFail("Expected persisted cooldown") }
            catch let failure as HTTPResponseFailure { XCTAssertGreaterThan(failure.retryAfter ?? 0, 86390) }
        }
        XCTAssertEqual(fixture.count, 1)
        let data = try XCTUnwrap(UserDefaults(suiteName: suite)?.data(forKey: "primuse.scrobble.serverCooldowns.v1"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-fixture-token"))
    }

    func testPersistedCooldownIsBoundedAgainstHugeDelaysAndClockRollback() async throws {
        let suite = "scrobble-cooldown-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let limit = ScrobbleCooldownStore.maximumDelay
        let fixture = ScrobbleHTTPFixture(status: 429, headers: ["Retry-After": "2592000"])
        let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
        do {
            try await ListenBrainzProvider(userToken: "fixture", session: fixture.session(), requests: requests)
                .sendNowPlaying(Self.entry)
            XCTFail("Expected the server cooldown")
        } catch let failure as HTTPResponseFailure { XCTAssertEqual(failure.retryAfter, limit) }

        let key = "bounded-fixture"
        let start: TimeInterval = 1_800_000_000
        await ScrobbleCooldownStore(suiteName: suite, now: { start }).record(key, status: 429, delay: 30 * 86_400)
        // Recorded, then the system clock went back ten days: still at most one bound away.
        let rolledBack = start - 10 * 86_400
        do { try await ScrobbleCooldownStore(suiteName: suite, now: { rolledBack }).check(key); XCTFail("Expected cooldown") }
        catch let failure as HTTPResponseFailure { XCTAssertEqual(failure.retryAfter, limit) }
        try await ScrobbleCooldownStore(suiteName: suite, now: { rolledBack + limit }).check(key)
    }

    func testLastFMOperationFailedIsQueuedForRetry() async throws {
        let fixture = ScrobbleHTTPFixture(status: 200, body: #"{"error":8,"message":"Operation failed"}"#)
        let provider = LastFmProvider(apiKey: UUID().uuidString, apiSecret: "fixture", sessionKey: "fixture",
            session: fixture.session(), requests: ScrobbleRequests(registry: RequestQuotaRegistry()))
        do { try await provider.submitListens([Self.entry]); XCTFail("Expected a retryable failure") }
        catch let error as ScrobbleError { XCTFail("Error 8 was dropped as \(error)") }
        catch let failure as HTTPResponseFailure { XCTAssertEqual(failure.isRetryable, true) }
        XCTAssertEqual(fixture.count, 1)
    }

    func testIndependentAccountsAndEndpointsCanSubmitDuringAnotherCooldown() async throws {
        let fixture = ScrobbleHTTPFixture(status: 429, headers: ["Retry-After": "3600"])
        let session = fixture.session()
        let registry = RequestQuotaRegistry()
        let suite = "scrobble-isolation-" + UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let requests = ScrobbleRequests(registry: registry, cooldowns: ScrobbleCooldownStore(suiteName: suite))
        let first = ListenBrainzProvider(userToken: "reader-a", session: session, requests: requests)
        do { try await first.submitListens([Self.entry]); XCTFail("Expected quota") } catch is HTTPResponseFailure {}
        fixture.setResponse(status: 200, headers: [:], body: "{}")
        try await ListenBrainzProvider(userToken: "reader-b", session: session, requests: requests).sendNowPlaying(Self.entry)
        try await ListenBrainzProvider(userToken: "reader-a", baseURL: URL(string: "https://independent.invalid")!,
            session: session, requests: requests).sendNowPlaying(Self.entry)
        do { try await first.sendNowPlaying(Self.entry); XCTFail("Original account bypassed quota") } catch is HTTPResponseFailure {}
        XCTAssertEqual(fixture.count, 3)
    }

    func testLastFMBusinessQuotaIsSharedWithDiscoveryAndNewSession() async throws {
        for status in [200, 400] {
            let fixture = ScrobbleHTTPFixture(status: status, body: #"{"error":29,"message":"limited"}"#)
            let session = fixture.session()
            let key = UUID().uuidString
            let registry = RequestQuotaRegistry()
            let requests = ScrobbleRequests(registry: registry)
            for sk in ["old-session", "new-session"] {
                do { try await LastFmProvider(apiKey: key, apiSecret: "fixture", sessionKey: sk, session: session, requests: requests).sendNowPlaying(Self.entry)
                    XCTFail("Business quota must remain a failure")
                } catch let failure as HTTPResponseFailure { XCTAssertTrue(failure.isRateLimitFailure); XCTAssertGreaterThan(failure.retryAfter ?? 0, 25) }
                catch { XCTFail("HTTP \(status) business quota lost: \(String(describing: error))") }
            }
            #if !os(tvOS)
            let discovery = LastFmSimilarAPI(apiKey: { key }, session: session, quotaRegistry: registry)
            do { _ = try await discovery.similarTracks(artist: "Artist", track: "Track"); XCTFail("Discovery bypassed application quota") }
            catch let failure as HTTPResponseFailure { XCTAssertTrue(failure.isRateLimitFailure) }
            #endif
            XCTAssertEqual(fixture.count, 1)
        }
    }

    func testUnknownWriteResultsNeverReplayAtTransportLayer() async throws {
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            for lastFM in [false, true] {
                let fixture = ScrobbleHTTPFixture(status: 0, error: URLError(code))
                let session = fixture.session()
                let provider: any ScrobbleProvider = lastFM
                    ? LastFmProvider(apiKey: UUID().uuidString, apiSecret: "fixture", sessionKey: "fixture", session: session)
                    : ListenBrainzProvider(userToken: UUID().uuidString, session: session)
                do { try await provider.submitListens([Self.entry]); XCTFail("Expected ambiguous transport failure") }
                catch let error as ScrobbleError { XCTAssertTrue(error.isRetryable, "The durable at-least-once queue still owns recovery") }
                XCTAssertEqual(fixture.count, 1)
            }
        }
    }

    func testCancellationStopsHeldTransportAndDoesNotReplay() async throws {
        let fixture = ScrobbleHTTPFixture(status: 200, hold: true)
        let started = expectation(description: "submission started")
        let stopped = expectation(description: "submission stopped")
        fixture.started = started; fixture.stopped = stopped
        let provider = ListenBrainzProvider(userToken: UUID().uuidString, session: fixture.session())
        let pending = Task { try await provider.submitListens([Self.entry]) }
        defer { pending.cancel() }
        await fulfillment(of: [started], timeout: 5)
        pending.cancel()
        do { try await pending.value; XCTFail("Cancellation lost") }
        catch { XCTAssertTrue(OperationCancellationPolicy.isCancellation(error)) }
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(fixture.count, 1)
    }

    @MainActor
    func testServerDeadlineSurvivesQueuePersistenceAndManualRetry() async throws {
        let suite = "scrobble-queue-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let queueURL = FileManager.default.temporaryDirectory.appendingPathComponent("scrobble-queue-\(UUID().uuidString).json")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: queueURL)
        }
        let settings = ScrobbleSettingsStore.shared
        let wasEnabled = settings.isEnabled
        settings.isEnabled = false // Hold the automatic scheduler while observing the durable contract.
        defer { settings.isEnabled = wasEnabled }
        let fixture = ScrobbleHTTPFixture(status: 503, headers: ["Retry-After": "3600"])
        let provider = ListenBrainzProvider(userToken: UUID().uuidString, session: fixture.session())
        let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] })
        let before = Date().timeIntervalSince1970
        let song = Song(id: UUID().uuidString, title: "Queue fixture", albumTitle: "Album", artistName: "Artist",
            duration: 60, fileFormat: .flac, filePath: "/fixture.flac", sourceID: "fixture")
        service.handlePlaybackStarted(song: song)
        service.handleProgressTick(playedDelta: 30)
        // Up to ten seconds: the first submission runs on a busy build host's executor too.
        for _ in 0..<1_000 {
            if queueDeadline(queueURL) >= before + 3590 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"))
        XCTAssertGreaterThanOrEqual(queueDeadline(queueURL), before + 3590)
        service.retryPendingNow()
        let reopened = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] })
        reopened.retryPendingNow()
        XCTAssertGreaterThanOrEqual(queueDeadline(queueURL), before + 3590, "Manual retry or restart cannot shorten server cooldown")
        XCTAssertEqual(fixture.count, 1)
    }

    @MainActor
    func testRejectedTokenHoldsListensUntilANewTokenSendsThem() async throws {
        let suite = "scrobble-rejected-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let queueURL = FileManager.default.temporaryDirectory.appendingPathComponent("scrobble-queue-\(UUID().uuidString).json")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: queueURL)
        }
        let settings = ScrobbleSettingsStore.shared
        let wasEnabled = settings.isEnabled
        settings.isEnabled = false // Only the explicit retry below may send.
        defer { settings.isEnabled = wasEnabled }
        let fixture = ScrobbleHTTPFixture(status: 401, validationBody: #"{"valid":false,"code":200}"#)
        let requests = ScrobbleRequests(registry: RequestQuotaRegistry(), cooldowns: ScrobbleCooldownStore(suiteName: suite))
        var provider = ListenBrainzProvider(userToken: UUID().uuidString, session: fixture.session(), requests: requests)
        let rejectedFingerprint = provider.credentialFingerprint
        let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] })
        func listen(_ id: String) {
            service.handlePlaybackStarted(song: Song(id: id, title: id, albumTitle: "Album", artistName: "Artist",
                duration: 60, fileFormat: .flac, filePath: "/\(id).flac", sourceID: "fixture"))
            service.handleProgressTick(playedDelta: 30)
        }

        listen("first")
        for _ in 0..<1_000 where service.rejectedCredentials[.listenBrainz] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.rejectedCredentials[.listenBrainz], rejectedFingerprint)
        XCTAssertEqual(service.pendingCount, 1, "A rejected token must not drop the listen")
        XCTAssertTrue(service.hasRejectedCredential(for: .listenBrainz))

        listen("second")
        XCTAssertEqual(service.pendingCount, 2)
        XCTAssertEqual(fixture.count, 2, "The rejected token is only rechecked once, then held")

        fixture.setResponse(status: 200, headers: [:], body: "{}")
        provider = ListenBrainzProvider(userToken: UUID().uuidString, session: fixture.session(), requests: requests)
        XCTAssertFalse(service.hasRejectedCredential(for: .listenBrainz))
        settings.isEnabled = true
        service.retryPendingNow()
        for _ in 0..<1_000 where service.pendingCount > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(service.pendingCount, 0)
        XCTAssertEqual(fixture.count, 4)
    }
    @MainActor
    func testServerSwitchSeparatesQueuedAndInProgressListensAcrossRestart() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let firstURL = URL(string: "https://history.invalid/first")!
            let secondURL = URL(string: "https://history.invalid/second")!
            let first = ScrobbleRecordingProvider(id: .listenBrainz, serverURL: firstURL, token: "old")
            let second = ScrobbleRecordingProvider(id: .listenBrainz, serverURL: secondURL, token: "other")
            let renewed = ScrobbleRecordingProvider(id: .listenBrainz, serverURL: firstURL, token: "new")
            var active = first
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [active] }, spokenWordStore: store)
            service.noteCredentialValidation(for: .listenBrainz, isValid: false, fingerprint: first.credentialFingerprint)
            service.handlePlaybackStarted(song: contentSong("queued"))
            service.handleProgressTick(playedDelta: 240)
            service.handlePlaybackStarted(song: contentSong("playing-at-switch"))
            active = second
            service.handleProgressTick(playedDelta: 240)
            XCTAssertEqual(service.pendingCount, 2)
            XCTAssertTrue(second.listens.isEmpty)
            XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v1"), "Build 137 must not see custom-server listens")
            XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"))

            let saved = try readQueueFile(queueURL)
            service.clearQueue()
            try writeQueueFile(saved, to: queueURL)
            let reopened = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [active] }, spokenWordStore: store)
            defer { reopened.clearQueue() }
            ScrobbleSettingsStore.shared.isEnabled = true
            reopened.noteCredentialValidation(for: .listenBrainz, isValid: false, fingerprint: first.credentialFingerprint)
            XCTAssertFalse(reopened.hasRejectedCredential(for: .listenBrainz))
            reopened.retryPendingNow()
            reopened.handlePlaybackStarted(song: contentSong("after-switch"))
            reopened.handleProgressTick(playedDelta: 240)
            for _ in 0..<500 where reopened.pendingCount != 2 || second.nowPlaying.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(second.listens, ["after-switch"])
            XCTAssertEqual(second.nowPlaying, ["after-switch"])
            XCTAssertEqual(reopened.pendingCount, 2)

            active = renewed
            reopened.retryPendingNow()
            for _ in 0..<500 where reopened.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(Set(renewed.listens), ["queued", "playing-at-switch"])
            XCTAssertEqual(reopened.pendingCount, 0)
            XCTAssertTrue(first.listens.isEmpty)
        }
    }

    @MainActor
    func testSwitchToServerWithoutTokenRetainsListenButRemovingTokenOnOriginalServerDoesNot() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let first = ScrobbleRecordingProvider(id: .listenBrainz)
            let second = URL(string: "https://history.invalid")!
            var ready: [any ScrobbleProvider] = [first]
            var savedURL = ListenBrainzServerAddress.officialURL
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { ready },
                                          savedListenBrainzURL: { savedURL }, spokenWordStore: store)
            defer { service.clearQueue() }
            ScrobbleSettingsStore.shared.isEnabled = true
            ScrobbleSettingsStore.shared.sendNowPlaying = false
            service.handlePlaybackStarted(song: contentSong("revoked"))
            ready = []
            service.handleProgressTick(playedDelta: 240)
            XCTAssertEqual(service.pendingCount, 0)

            ready = [first]
            service.handlePlaybackStarted(song: contentSong("before-address-only-switch"))
            ready = []
            savedURL = second
            service.handleProgressTick(playedDelta: 240)
            XCTAssertEqual(service.pendingCount, 1)
            savedURL = ListenBrainzServerAddress.officialURL
            ready = [first]
            service.retryPendingNow()
            for _ in 0..<500 where service.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(first.listens, ["before-address-only-switch"])
            XCTAssertEqual(service.pendingCount, 0)
        }
    }

    @MainActor
    func testLegacyAndUnknownDestinationsCannotFollowCurrentCustomServer() async throws {
        for legacyOfficial in [true, false] {
            try await withContentFixture { defaults, queueURL, store in
                let custom = ScrobbleRecordingProvider(id: .listenBrainz, serverURL: URL(string: "https://history.invalid"))
                let official = ScrobbleRecordingProvider(id: .listenBrainz)
                let locked = ScrobbleRecordingProvider(id: .listenBrainz, serverURL: nil)
                let lastFm = ScrobbleRecordingProvider(id: .lastFm)
                let now = Int(Date().timeIntervalSince1970)
                let row: [String: Any] = ["entry": ["songID": "legacy", "title": "Legacy", "artist": "Fixture", "startedAt": now],
                                          "pendingProviders": ["listenBrainz", "lastFm"], "attempts": 0, "nextRetryAt": 0]
                defaults.set(try JSONSerialization.data(withJSONObject: [row]), forKey: "primuse.scrobble.queue.v1")
                var active = locked
                let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [active] },
                                              legacyQueueIsOfficial: { nil },
                                              spokenWordStore: store, songLookup: { ScrobbleSongLookup(single: { self.contentSong($0) }) })
                service.handlePlaybackStarted(song: contentSong("started-while-locked"))
                active = custom
                service.handleProgressTick(playedDelta: 240)
                XCTAssertEqual(service.pendingCount, 2)
                let saved = try readQueueFile(queueURL)
                service.clearQueue()
                try writeQueueFile(saved, to: queueURL)
                var legacyDecision: Bool?
                let reopened = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [active, lastFm] },
                                              legacyQueueIsOfficial: { legacyDecision },
                                              spokenWordStore: store, songLookup: { ScrobbleSongLookup(single: { self.contentSong($0) }) })
                defer { reopened.clearQueue() }
                legacyDecision = legacyOfficial
                ScrobbleSettingsStore.shared.isEnabled = true
                reopened.retryPendingNow()
                for _ in 0..<500 where lastFm.listens.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(lastFm.listens, ["legacy"])
                XCTAssertTrue(custom.listens.isEmpty)
                XCTAssertEqual(reopened.pendingCount, 2)

                active = official
                reopened.retryPendingNow()
                reopened.handlePlaybackStarted(song: contentSong("new-official"))
                reopened.handleProgressTick(playedDelta: 240)
                let expectedPending = legacyOfficial ? 1 : 2
                for _ in 0..<500 where reopened.pendingCount != expectedPending { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(reopened.pendingCount, expectedPending)
                XCTAssertEqual(Set(official.listens), legacyOfficial ? ["legacy", "new-official"] : ["new-official"])
                XCTAssertTrue(custom.listens.isEmpty)
            }
        }
    }

    @MainActor
    func testDowngradeQueueImportIsIdempotentAndPreservesNewLegacyTargets() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let v1 = "primuse.scrobble.queue.v1"
            let startedAt = Int(Date().timeIntervalSince1970)
            func legacy(_ id: String, _ targets: [String]) -> [String: Any] {
                ["entry": ["songID": id, "title": id, "artist": "Fixture", "startedAt": startedAt],
                 "pendingProviders": targets, "attempts": 0, "nextRetryAt": 0]
            }
            let original = legacy("prior", ["lastFm"])
            let incoming = try JSONSerialization.data(withJSONObject: [original])
            defaults.set(incoming, forKey: v1)
            let lastFm = ScrobbleRecordingProvider(id: .lastFm)
            let official = ScrobbleRecordingProvider(id: .listenBrainz)
            @MainActor func reopen() -> ScrobbleService {
                ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [lastFm, official] },
                                legacyQueueIsOfficial: { true }, spokenWordStore: store, songLookup: { ScrobbleSongLookup(single: { self.contentSong($0) }) })
            }
            let first = reopen()
            XCTAssertNil(defaults.data(forKey: v1))
            XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"))
            XCTAssertEqual(first.pendingCount, 1)
            let migrated = try readQueueFile(queueURL)
            first.clearQueue()
            try writeQueueFile(migrated, to: queueURL)
            // An interrupted migration can leave the same v1 bytes alongside the migrated queue file.
            defaults.set(incoming, forKey: v1)
            let resumed = reopen()
            XCTAssertNil(defaults.data(forKey: v1))
            XCTAssertEqual(resumed.pendingCount, 1)
            ScrobbleSettingsStore.shared.isEnabled = true
            resumed.retryPendingNow()
            for _ in 0..<500 where resumed.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(lastFm.listens, ["prior"])
            ScrobbleSettingsStore.shared.isEnabled = false

            // A downgraded client can extend its copy with a new target and another listen.
            defaults.set(try JSONSerialization.data(withJSONObject: [
                legacy("prior", ["lastFm", "listenBrainz"]), legacy("during-downgrade", ["lastFm", "listenBrainz"])
            ]), forKey: v1)
            let upgraded = reopen()
            defer { upgraded.clearQueue() }
            XCTAssertNil(defaults.data(forKey: v1))
            XCTAssertEqual(upgraded.pendingCount, 2)
            ScrobbleSettingsStore.shared.isEnabled = true
            upgraded.retryPendingNow()
            for _ in 0..<500 where upgraded.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(lastFm.listens, ["prior", "during-downgrade"])
            XCTAssertEqual(Set(official.listens), ["prior", "during-downgrade"])
            XCTAssertEqual(upgraded.pendingCount, 0)
        }
    }

    @MainActor
    func testNonMusicNeverReachesProvidersButKeepsSourcePlaybackFeedback() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let providers = ScrobbleProviderID.allCases.map { ScrobbleRecordingProvider(id: $0) }
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { providers },
                                          spokenWordStore: store, songLookup: { .unavailable })
            defer { service.clearQueue() }
            ScrobbleSettingsStore.shared.isEnabled = true
            var serverStarts: [String] = []
            var serverListens: [String] = []
            service.serverScrobbleHandler = { song, submission in
                if submission { serverListens.append(song.id) }
                else { serverStarts.append(song.id) }
            }
            store.setKind(.spokenWord, forSongIDs: ["marked-book"])
            store.setFolderKind(.spokenWord, sourceID: "fixture", path: "/Books")
            let blocked = [
                contentSong("rss", sourceID: PodcastPlaybackSong.sourceID),
                contentSong("audiobook", path: "/chapter.m4b"),
                contentSong("podcast-file", genre: "Podcast"),
                contentSong("lecture", genre: "Lecture"),
                contentSong("marked-book"),
                contentSong("folder-book", path: "/Books/part.mp3"),
                contentSong("server-book", sourceID: "books-server"),
                contentSong("radio", sourceID: RadioStation.playbackSourceID)
            ]
            for song in blocked {
                service.handlePlaybackStarted(song: song)
                service.handleProgressTick(playedDelta: 240)
            }
            var videoPodcast = contentSong("video-podcast", sourceID: PodcastPlaybackSong.sourceID)
            videoPodcast.duration = 0
            videoPodcast.mvPath = "https://fixture.invalid/episode.mp4"
            service.handlePlaybackStarted(song: videoPodcast)
            service.handlePlaybackDurationResolved(songID: videoPodcast.id, duration: 900)
            service.handleProgressTick(playedDelta: 240)

            store.setKind(.music, forSongIDs: ["corrected-music"])
            var videoMusic = contentSong("music-video")
            videoMusic.duration = 0
            videoMusic.mvPath = "https://fixture.invalid/music.mp4"
            let music = [contentSong("long-music"), contentSong("corrected-music", path: "/music.m4b"), videoMusic]
            for song in music {
                service.handlePlaybackStarted(song: song)
                if song.duration == 0 { service.handlePlaybackDurationResolved(songID: song.id, duration: 900) }
                service.handleProgressTick(playedDelta: 239)
                XCTAssertFalse(providers.contains { $0.listens.contains(song.id) })
                service.handleProgressTick(playedDelta: 1)
            }
            for _ in 0..<500 where service.pendingCount > 0 || providers.contains(where: { $0.listens.count < music.count || $0.nowPlaying.count < music.count }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            for provider in providers {
                XCTAssertEqual(Set(provider.nowPlaying), Set(music.map(\.id)))
                XCTAssertEqual(Set(provider.listens), Set(music.map(\.id)))
            }
            XCTAssertEqual(serverStarts.count, blocked.count + 1 + music.count)
            XCTAssertEqual(serverListens, serverStarts)
            XCTAssertEqual(service.pendingCount, 0)
        }
    }

    /// 服务器回传的开关只管音乐，由回调按内容执行（有声内容一律回传，见 `ServerPlaybackReportPolicy.reports`）；
    /// 这里只管把每一次开始、听够都交出去，Last.fm 不受这个开关影响。
    @MainActor
    func testServerHandlerSeesEveryPlayWhileLastFmIgnoresTheServerSwitch() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let settings = ScrobbleSettingsStore.shared
            let provider = ScrobbleRecordingProvider(id: .lastFm)
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] },
                                          spokenWordStore: store, songLookup: { .unavailable })
            var reports = [String]()
            service.serverScrobbleHandler = { song, submission in
                reports.append(song.id + (submission ? ":played" : ":started"))
            }

            settings.isEnabled = true
            service.handlePlaybackStarted(song: contentSong("first"))
            settings.reportPlaybackToServer = false
            service.handleProgressTick(playedDelta: 240)
            service.handlePlaybackStarted(song: contentSong("private"))
            service.handleProgressTick(playedDelta: 240)
            settings.reloadAfterOfflineImport()
            XCTAssertFalse(settings.reportPlaybackToServer)
            for _ in 0..<500 where provider.listens.count < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(Set(provider.listens), ["first", "private"])
            XCTAssertEqual(reports, ["first:started", "first:played", "private:started", "private:played"])

            settings.isEnabled = false
            settings.reportPlaybackToServer = true
            service.handlePlaybackStarted(song: contentSong("resumed"))
            service.handleProgressTick(playedDelta: 240)
            XCTAssertEqual(reports.suffix(2), ["resumed:started", "resumed:played"])
        }
    }

    /// 调严的计入规则只管音乐；有声内容照默认的一半或 4 分钟回传。
    @MainActor
    func testStricterListenCountRuleAppliesToMusicOnly() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let rule = ListenCountRule(percent: 80, countsAfterFourMinutes: false)
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [] },
                                          spokenWordStore: store, songLookup: { .unavailable },
                                          listenCountRule: { rule })
            var played = [String]()
            service.serverScrobbleHandler = { song, submission in
                if submission { played.append(song.id) }
            }
            var music = contentSong("music")
            music.duration = 600
            service.handlePlaybackStarted(song: music)
            service.handleProgressTick(playedDelta: 479)
            XCTAssertEqual(played, [])
            service.handleProgressTick(playedDelta: 1)
            XCTAssertEqual(played, ["music"])

            var book = contentSong("book", path: "/chapter.m4b")
            book.duration = 600
            service.handlePlaybackStarted(song: book)
            service.handleProgressTick(playedDelta: 240)
            XCTAssertEqual(played, ["music", "book"])
        }
    }

    /// 本机记录默认照旧听满 30 秒就记；跟随计入规则后音乐要听够规则，有声内容照记。
    @MainActor
    func testLocalHistoryFollowsListenCountRuleOnlyWhenAsked() async throws {
        try await withContentFixture { defaults, _, store in
            let rule = ListenCountRule(percent: 80, countsAfterFourMinutes: false)
            @MainActor func makeHistory(follows: Bool) throws -> PlayHistoryStore {
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("listen-rule-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                return PlayHistoryStore(storeURL: folder.appendingPathComponent("history.json"),
                                        defaults: defaults, spokenWordStore: store,
                                        localListenRule: { (rule, follows) })
            }
            @MainActor func play(_ history: PlayHistoryStore, _ song: Song, _ seconds: TimeInterval) {
                history.beginSession(song: song)
                history.tick(playedDelta: seconds)
                history.endSession()
            }
            var music = contentSong("music")
            music.duration = 300
            var unknown = contentSong("unknown")
            unknown.duration = 0
            let book = contentSong("book", path: "/chapter.m4b")

            let lenient = try makeHistory(follows: false)
            play(lenient, music, 29)
            play(lenient, music, 60)
            XCTAssertEqual(lenient.entries.map(\.songID), ["music"])

            let strict = try makeHistory(follows: true)
            play(strict, music, 60)
            play(strict, music, 240)
            play(strict, unknown, 31)
            play(strict, book, 60)
            XCTAssertEqual(strict.entries.map(\.songID), ["book", "unknown", "music"])
        }
    }

    @MainActor
    func testSwitchingToSpokenWordAndReclassificationDoNotSubmitMusicSession() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let provider = ScrobbleRecordingProvider(id: .lastFm)
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] },
                                          spokenWordStore: store, songLookup: { .unavailable })
            defer { service.clearQueue() }
            service.handlePlaybackStarted(song: contentSong("music"))
            service.handleProgressTick(playedDelta: 239)
            service.handlePlaybackStarted(song: contentSong("book", path: "/chapter.m4b"))
            service.handleProgressTick(playedDelta: 240)
            service.handlePlaybackStarted(song: contentSong("reclassified"))
            store.setKind(.podcast, forSongIDs: ["reclassified"])
            service.handleProgressTick(playedDelta: 240)
            service.handlePlaybackStarted(song: contentSong("control"))
            service.handleProgressTick(playedDelta: 240)
            for _ in 0..<500 where provider.listens.isEmpty || service.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(provider.listens, ["control"])
            XCTAssertEqual(service.pendingCount, 0)
        }
    }

    @MainActor
    func testLegacyQueueFiltersKnownNonMusicAndHoldsUnknownUntilLibraryResolves() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let provider = ScrobbleRecordingProvider(id: .lastFm)
            let podcastID = PodcastIdentity.episodeID(showID: "fixture", guid: "episode")
            store.setKind(.spokenWord, forSongIDs: ["marked-book"])
            var songs = ["music": contentSong("music"), "book": contentSong("book", path: "/chapter.m4b")]
            let ids = ["music", "book", "marked-book", podcastID, RadioStation.playbackSongIDPrefix + "fixture", "unknown"]
            let rows: [[String: Any]] = ids.map { id in
                ["entry": ["songID": id, "title": id, "artist": "Fixture", "startedAt": Int(Date().timeIntervalSince1970)],
                 "pendingProviders": ["lastFm"], "attempts": 0, "nextRetryAt": 0]
            }
            defaults.set(try JSONSerialization.data(withJSONObject: rows), forKey: "primuse.scrobble.queue.v1")
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] },
                                          spokenWordStore: store, songLookup: { ScrobbleSongLookup(single: { songs[$0] }) })
            defer { service.clearQueue() }
            XCTAssertEqual(service.pendingCount, 2)
            ScrobbleSettingsStore.shared.isEnabled = true
            service.retryPendingNow()
            for _ in 0..<500 where service.pendingCount != 1 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(provider.listens, ["music"])
            XCTAssertEqual(service.pendingCount, 1, "Unknown legacy records remain pending without being sent")

            ScrobbleSettingsStore.shared.isEnabled = false
            let saved = try readQueueFile(queueURL)
            XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v1"))
            XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"))
            service.clearQueue()
            try writeQueueFile(saved, to: queueURL)
            songs["unknown"] = contentSong("unknown")
            let reopened = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [provider] },
                                           spokenWordStore: store, songLookup: { ScrobbleSongLookup(single: { songs[$0] }) })
            defer { reopened.clearQueue() }
            ScrobbleSettingsStore.shared.isEnabled = true
            reopened.retryPendingNow()
            for _ in 0..<500 where reopened.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(provider.listens, ["music", "unknown"])
            XCTAssertEqual(reopened.pendingCount, 0)
        }
    }

    @MainActor
    func testPersistedContentSupportsRetryWithoutLibraryAndRechecksFolderClassification() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let initial = ScrobbleRecordingProvider(id: .lastFm)
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [initial] },
                                          spokenWordStore: store, songLookup: { .unavailable })
            defer { service.clearQueue() }
            for song in [contentSong("music"), contentSong("later-book", path: "/Books/part.mp3")] {
                service.handlePlaybackStarted(song: song)
                service.handleProgressTick(playedDelta: 240)
            }
            XCTAssertEqual(service.pendingCount, 2)
            let saved = try readQueueFile(queueURL)
            for _ in 0..<500 where service.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(service.pendingCount, 0)
            service.clearQueue()
            try writeQueueFile(saved, to: queueURL)
            store.setFolderKind(.spokenWord, sourceID: "fixture", path: "/Books")
            let online = ScrobbleRecordingProvider(id: .lastFm)
            let reopened = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [online] },
                                           spokenWordStore: store, songLookup: { .unavailable })
            defer { reopened.clearQueue() }
            XCTAssertEqual(reopened.pendingCount, 1)
            ScrobbleSettingsStore.shared.isEnabled = true
            reopened.retryPendingNow()
            for _ in 0..<500 where reopened.pendingCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(online.listens, ["music"])
            XCTAssertEqual(reopened.pendingCount, 0)
        }
    }

    /// 整理补报队列与重试一轮时,整队只取一次查歌对象、按批查歌,不再一条一取一查(REQ-224 的主线程卡顿)。
    @MainActor
    func testQueueRoundsTakeOneLookupAndQueryInBatches() async throws {
        try await withContentFixture { defaults, queueURL, store in
            let now = Int(Date().timeIntervalSince1970)
            let rows: [[String: Any]] = (0..<5_000).map { index in
                ["entry": ["songID": "song-\(index)", "title": "Song", "artist": "Fixture", "startedAt": now - index],
                 "pendingProviders": ["lastFm"], "attempts": 0, "nextRetryAt": 0]
            }
            defaults.set(try JSONSerialization.data(withJSONObject: ["entries": rows]), forKey: "primuse.scrobble.queue.v2")
            var lookups = 0
            var batches: [Int] = []
            let service = ScrobbleService(defaults: defaults, queueFileURL: queueURL, providers: { [] }, spokenWordStore: store, songLookup: {
                lookups += 1
                return ScrobbleSongLookup { ids in
                    batches.append(ids.count)
                    return ids.map { $0.hasSuffix("7") ? self.contentSong($0, path: "/chapter.m4b") : self.contentSong($0) }
                }
            })
            defer { service.clearQueue() }
            XCTAssertEqual(lookups, 1, "Opening the queue prunes it once")
            XCTAssertEqual(batches, Array(repeating: 500, count: 10))
            XCTAssertEqual(service.pendingCount, 4_500, "Spoken-word rows are still dropped")
            XCTAssertNil(defaults.data(forKey: "primuse.scrobble.queue.v2"), "One-time migration clears UserDefaults queue")
            XCTAssertTrue(FileManager.default.fileExists(atPath: queueURL.path))

            lookups = 0
            batches = []
            ScrobbleSettingsStore.shared.isEnabled = true
            service.retryPendingNow()
            // 手动重试先整理一次,重试那一轮再整批判定一次,轮末存盘又整理一次。
            for _ in 0..<500 where lookups < 3 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(lookups, 3)
            XCTAssertEqual(batches, Array(repeating: 500, count: 27))
            XCTAssertEqual(service.pendingCount, 4_500, "Listens without a usable provider stay queued")
        }
    }

    @MainActor
    private func withContentFixture(_ body: @MainActor (UserDefaults, URL, SpokenWordStore) async throws -> Void) async throws {
        let suite = "scrobble-content-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queueURL = folder.appendingPathComponent("scrobble-queue.json")
        let store = SpokenWordStore(storeURL: folder.appendingPathComponent("spoken.json"))
        store.updateFolderTagSources([
            MusicSource(id: "fixture", name: "Fixture", type: .webdav),
            MusicSource(id: "books-server", name: "Books", type: .tingReader)
        ], pruningStaleTags: false)
        let settings = ScrobbleSettingsStore.shared
        let previous = (settings.isEnabled, settings.enabledProviders, settings.sendNowPlaying, settings.reportPlaybackToServer)
        settings.reportPlaybackToServer = true
        settings.isEnabled = false
        settings.enabledProviders = Set(ScrobbleProviderID.allCases)
        settings.sendNowPlaying = true
        defer {
            settings.isEnabled = false
            settings.enabledProviders = previous.1
            settings.reportPlaybackToServer = previous.3
            settings.sendNowPlaying = previous.2
            settings.isEnabled = previous.0
            store.persistLocally()
            ScrobbleService.flushPendingQueueWrites()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try await body(defaults, queueURL, store)
    }

    private func contentSong(_ id: String, path: String = "/fixture.flac", genre: String? = nil,
                             sourceID: String = "fixture") -> Song {
        Song(id: id, title: id, artistName: "Fixture", duration: 3600, fileFormat: .flac,
             filePath: path, sourceID: sourceID, genre: genre)
    }

    private func readQueueFile(_ url: URL) throws -> Data {
        ScrobbleService.flushPendingQueueWrites()
        return try Data(contentsOf: url)
    }

    private func writeQueueFile(_ data: Data, to url: URL) throws {
        ScrobbleService.flushPendingQueueWrites()
        try data.write(to: url, options: .atomic)
    }

    private func queueDeadline(_ queueURL: URL, key: String = "nextRetryAt") -> TimeInterval {
        ScrobbleService.flushPendingQueueWrites()
        guard let data = try? Data(contentsOf: queueURL),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = state["entries"] as? [[String: Any]] else { return 0 }
        return rows.first?[key] as? Double ?? 0
    }

    static let entry = ScrobbleEntry(songID: "fixture", title: "Title + &", artist: "Artist", startedAt: 1_700_000_000)
}

private final class ScrobbleRecordingProvider: ScrobbleProvider, @unchecked Sendable {
    let id: ScrobbleProviderID
    let credentialFingerprint: String
    let serverURL: URL?
    private let lock = NSLock()
    private var recordedNowPlaying: [String] = []
    private var recordedListens: [String] = []
    var nowPlaying: [String] { lock.withLock { recordedNowPlaying } }
    var listens: [String] { lock.withLock { recordedListens } }

    init(id: ScrobbleProviderID, serverURL: URL? = ListenBrainzServerAddress.officialURL, token: String = "content-fixture") {
        self.id = id
        self.serverURL = id == .listenBrainz ? serverURL : nil
        self.credentialFingerprint = ScrobbleCredentialFingerprint.of(id.rawValue, serverURL?.absoluteString ?? "", token)
    }
    func validateCredentials() async -> Bool? { true }
    func sendNowPlaying(_ entry: ScrobbleEntry) async throws {
        lock.withLock { recordedNowPlaying.append(entry.songID) }
    }
    func submitListens(_ entries: [ScrobbleEntry]) async throws {
        lock.withLock { recordedListens.append(contentsOf: entries.map(\.songID)) }
    }
}

private final class ScrobbleHTTPFixture: @unchecked Sendable {
    private var status: Int
    private var headers: [String: String]
    private var body: Data
    let error: URLError?
    let hold: Bool
    let validationBody: String?
    var started: XCTestExpectation?
    var stopped: XCTestExpectation?
    private let lock = NSLock()
    private var requests = 0
    var count: Int { lock.withLock { requests } }
    init(status: Int, headers: [String: String] = [:], body: String = "{}", error: URLError? = nil, hold: Bool = false, validationBody: String? = nil) {
        self.status = status; self.headers = headers; self.body = Data(body.utf8); self.error = error; self.hold = hold
        self.validationBody = validationBody
    }
    func setResponse(status: Int, headers: [String: String], body: String) {
        lock.withLock { self.status = status; self.headers = headers; self.body = Data(body.utf8) }
    }
    func reply(for request: URLRequest) -> (Int, [String: String], Data) {
        lock.withLock {
            requests += 1
            if request.url?.path.hasSuffix("validate-token") == true, let validationBody {
                return (200, [:], Data(validationBody.utf8))
            }
            return (status, headers, body)
        }
    }
    func session() -> URLSession {
        ScrobbleHTTPProtocol.lock.withLock { ScrobbleHTTPProtocol.fixture = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScrobbleHTTPProtocol.self]
        return URLSession(configuration: config)
    }
}
private final class ScrobbleHTTPProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixture: ScrobbleHTTPFixture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let fixture = Self.lock.withLock { Self.fixture! }
        let (status, headers, body) = fixture.reply(for: request)
        fixture.started?.fulfill()
        if fixture.hold { return }
        if let error = fixture.error { client?.urlProtocol(self, didFailWithError: error); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.lock.withLock { Self.fixture }?.stopped?.fulfill() }
}
