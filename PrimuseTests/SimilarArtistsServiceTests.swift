import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse
#if os(macOS)
import AppKit
#endif

final class SimilarArtistsServiceTests: XCTestCase {
    private static let online = SimilarArtistsNetworkConditions(
        isFeatureEnabled: true,
        isOfflineMode: false,
        allowsAutomaticInternetRequests: true,
        isConstrained: false
    )

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "SimilarArtistsServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        return (defaults, suite)
    }

    @MainActor
    private func makeSourceManager() -> SourceManager {
        let previousOfflineData = UserDefaults.standard.data(forKey: OfflineModeState.storageKey)
        let sourceManager = SourceManager(sourcesProvider: { [] })
        sourceManager.setGlobalOfflineMode(false)
        addTeardownBlock {
            if let previousOfflineData {
                UserDefaults.standard.set(previousOfflineData, forKey: OfflineModeState.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: OfflineModeState.storageKey)
            }
        }
        return sourceManager
    }

    @MainActor
    private func makeLibrary(
        songs: [Song],
        disabledSourceIDs: Set<String> = []
    ) async throws -> MusicLibrary {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimilarArtistsLibrary.\(UUID().uuidString)")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(disabledSourceIDs: disabledSourceIDs, storageDirectory: directory)
        await library.addSongsAndWaitForCatalog(songs)
        for _ in 0..<200 where library.readableCatalogReader == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(library.readableCatalogReader)
        return library
    }

    private func makeSong(
        id: String,
        artist: String,
        sourceID: String = "src-a",
        genre: String? = "Rock"
    ) -> Song {
        Song(
            id: id,
            title: "Track \(id)",
            albumTitle: "Album \(id)",
            artistName: artist,
            albumArtistName: artist,
            trackNumber: 1,
            discNumber: 1,
            duration: 200,
            fileFormat: .flac,
            filePath: "/\(sourceID)/\(artist)/\(id).flac",
            sourceID: sourceID,
            genre: genre
        )
    }

    @MainActor
    func testOptInDefaultsToOffAndMakesZeroNetworkRequests() async throws {
        let (defaults, _) = try makeDefaults()
        XCTAssertFalse(SimilarArtistsPreferences.isEnabled(defaults: defaults))

        let fixture = MockLastFmSimilarFixture(
            body: #"{"similarartists":{"artist":[{"name":"Mira Sol","match":"0.95"}]}}"#
        )
        let service = SimilarArtistsService(api: fixture.api())
        let library = try await makeLibrary(songs: [
            makeSong(id: "s1", artist: "Orbit Window"),
            makeSong(id: "s2", artist: "Mira Sol"),
        ])
        let seed = try XCTUnwrap(library.visibleArtist(named: "Orbit Window"))
        let conditions = SimilarArtistsNetworkConditions(
            isFeatureEnabled: SimilarArtistsPreferences.isEnabled(defaults: defaults),
            isOfflineMode: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: false
        )

        let raw = await service.similarArtists(for: seed.name, conditions: conditions)
        let matched = await service.matchingLibraryArtists(
            for: seed,
            reader: library.readableCatalogReader,
            conditions: conditions
        )

        XCTAssertTrue(raw.isEmpty)
        XCTAssertTrue(matched.isEmpty)
        XCTAssertEqual(fixture.requests.count, 0)
    }

    @MainActor
    func testMockLastFmResponseMatchesLocalLibraryArtistsOffMainActor() async throws {
        let library = try await makeLibrary(
            songs: [
                makeSong(id: "s1", artist: "Orbit Window"),
                makeSong(id: "s2", artist: "Mira Sol"),
                makeSong(id: "s3", artist: "Tösta"),
                makeSong(id: "s4", artist: "Lantern Assembly"),
                makeSong(id: "s5", artist: "Hidden Artist", sourceID: "src-disabled"),
                makeSong(id: "s6", artist: "Podcast Host", genre: "Podcast"),
                makeSong(id: "s7", artist: "Various Artists"),
            ],
            disabledSourceIDs: ["src-disabled"]
        )
        let seed = try XCTUnwrap(library.visibleArtist(named: "Orbit Window"))
        let reader = try XCTUnwrap(library.readableCatalogReader)

        let ranOffMain = try await reader.read { catalog in
            let isOffMain = !Thread.isMainThread
            let found = try catalog.matchingVisibleArtists(
                candidateNames: ["Mira Sol", "tosta"],
                excludingArtistID: seed.id,
                excludingArtistName: seed.name,
                limit: 12
            )
            return (isOffMain, found.map(\.name))
        }
        XCTAssertTrue(ranOffMain.0, "Catalog lookup must execute off the main thread")
        XCTAssertEqual(ranOffMain.1, ["Mira Sol", "Tösta"])

        let body = """
        {"similarartists":{"artist":[
            {"name":"Orbit Window","match":"1.0","url":"https://www.last.fm/music/Orbit+Window"},
            {"name":"Not In Library","match":"0.95","url":"https://www.last.fm/music/Not+In+Library"},
            {"name":"Mira Sol","match":"0.91","url":"https://www.last.fm/music/Mira+Sol"},
            {"name":"Hidden Artist","match":"0.88"},
            {"name":"Podcast Host","match":"0.85"},
            {"name":"Various Artists","match":"0.82"},
            {"name":"tosta","match":"0.79","url":"https://www.last.fm/music/Tosta"},
            {"name":"TÖSTA","match":"0.76"},
            {"name":"Lantern Assembly","match":"0.71","url":"https://www.last.fm/music/Lantern+Assembly"}
        ]}}
        """
        let fixture = MockLastFmSimilarFixture(body: body)
        let service = SimilarArtistsService(api: fixture.api())

        let matched = await service.matchingLibraryArtists(
            for: seed,
            reader: reader,
            conditions: Self.online
        )
        XCTAssertEqual(matched.map(\.name), ["Mira Sol", "Tösta", "Lantern Assembly"])
        XCTAssertEqual(fixture.requests.count, 1)
        let queryItems = URLComponents(url: try XCTUnwrap(fixture.requests.first?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(queryItems.first(where: { $0.name == "method" })?.value, "artist.getSimilar")
        XCTAssertEqual(queryItems.first(where: { $0.name == "artist" })?.value, "Orbit Window")

        let cachedLimited = await service.matchingLibraryArtists(
            for: seed,
            reader: reader,
            conditions: Self.online,
            resultLimit: 2
        )
        XCTAssertEqual(cachedLimited.map(\.name), ["Mira Sol", "Tösta"])
        XCTAssertEqual(fixture.requests.count, 1, "Second lookup must serve from cache")
    }

    func testBoundedCacheAndFailureCooldownEviction() async {
        let clock = TestClock(now: Date(timeIntervalSince1970: 1_000))
        let requests = LockedBox<[String]>([])
        let failingArtists: Set<String> = ["Fail 1", "Fail 2", "Fail 3", "Fail 4", "Fail 5"]

        let service = SimilarArtistsService(
            fetchSimilar: { artist, _ in
                requests.withValue { $0.append(artist) }
                if failingArtists.contains(artist) {
                    throw URLError(.cannotFindHost)
                }
                return [SimilarArtistsService.Entry(name: "\(artist) Peer", match: 0.8, lastFmURL: nil)]
            },
            cacheLimit: 3,
            failureCacheLimit: 3,
            ttl: 60,
            failureCooldown: 30,
            now: { clock.current }
        )

        _ = await service.similarArtists(for: "Artist A", conditions: Self.online)
        _ = await service.similarArtists(for: "Artist B", conditions: Self.online)
        _ = await service.similarArtists(for: "Artist C", conditions: Self.online)
        // Touch A so B becomes least recently used before inserting D.
        _ = await service.similarArtists(for: "Artist A", conditions: Self.online)
        _ = await service.similarArtists(for: "Artist D", conditions: Self.online)

        let cacheCount = await service.cacheCount
        XCTAssertEqual(cacheCount, 3)
        XCTAssertEqual(requests.value, ["Artist A", "Artist B", "Artist C", "Artist D"])

        _ = await service.similarArtists(for: "Artist A", conditions: Self.online)
        _ = await service.similarArtists(for: "Artist C", conditions: Self.online)
        _ = await service.similarArtists(for: "Artist D", conditions: Self.online)
        XCTAssertEqual(requests.value.count, 4, "A, C, D must remain cached")

        _ = await service.similarArtists(for: "Artist B", conditions: Self.online)
        XCTAssertEqual(requests.value.count, 5, "Evicted LRU entry B must re-fetch")

        clock.advance(by: 61)
        _ = await service.similarArtists(for: "Artist B", conditions: Self.online)
        XCTAssertEqual(requests.value.count, 6, "Expired cache entry must re-fetch after TTL")

        for index in 1...5 {
            let empty = await service.similarArtists(for: "Fail \(index)", conditions: Self.online)
            XCTAssertTrue(empty.isEmpty)
        }
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cooldownCount, 3, "Failure cooldown map must stay strictly bounded")

        let countBeforeCooldownRetry = requests.value.count
        _ = await service.similarArtists(for: "Fail 3", conditions: Self.online)
        _ = await service.similarArtists(for: "Fail 4", conditions: Self.online)
        _ = await service.similarArtists(for: "Fail 5", conditions: Self.online)
        XCTAssertEqual(requests.value.count, countBeforeCooldownRetry, "Active cooldown entries must suppress retries")

        clock.advance(by: 31)
        _ = await service.similarArtists(for: "Fail 5", conditions: Self.online)
        XCTAssertEqual(requests.value.count, countBeforeCooldownRetry + 1, "Expired cooldown must allow retry")
    }

    @MainActor
    func testOfflineModeNoNetworkAndLowDataGatingIgnoreWifiOnlyCloudDetails() async throws {
        let (defaults, _) = try makeDefaults()
        let sourceManager = makeSourceManager()
        SimilarArtistsPreferences.setEnabled(true, defaults: defaults)
        // Turning ON "Wi-Fi only for cloud details" must NOT disable similar artists on cellular.
        defaults.set(true, forKey: MetadataBackfillService.wifiOnlyDefaultsKey)

        sourceManager.setGlobalOfflineMode(true)
        let offlineModeSnapshot = SimilarArtistsService.currentNetworkConditions(
            defaults: defaults,
            network: .shared,
            sourceManager: sourceManager
        )
        XCTAssertTrue(offlineModeSnapshot.isOfflineMode)
        XCTAssertFalse(offlineModeSnapshot.allowsRemoteLookup)

        sourceManager.setGlobalOfflineMode(false)
        let onlineSnapshot = SimilarArtistsService.currentNetworkConditions(
            defaults: defaults,
            network: .shared,
            sourceManager: sourceManager
        )
        XCTAssertFalse(onlineSnapshot.isOfflineMode)
        XCTAssertTrue(onlineSnapshot.isFeatureEnabled)

        let requests = LockedBox<[String]>([])
        let service = SimilarArtistsService(
            fetchSimilar: { artist, _ in
                requests.withValue { $0.append(artist) }
                return [SimilarArtistsService.Entry(name: "Mira Sol", match: 0.9, lastFmURL: nil)]
            }
        )

        let gatedConditions: [SimilarArtistsNetworkConditions] = [
            .init(isFeatureEnabled: false, isOfflineMode: false, allowsAutomaticInternetRequests: true, isConstrained: false),
            .init(isFeatureEnabled: true, isOfflineMode: true, allowsAutomaticInternetRequests: true, isConstrained: false),
            .init(isFeatureEnabled: true, isOfflineMode: false, allowsAutomaticInternetRequests: false, isConstrained: false),
            .init(isFeatureEnabled: true, isOfflineMode: false, allowsAutomaticInternetRequests: true, isConstrained: true),
        ]

        for conditions in gatedConditions {
            let result = await service.similarArtists(for: "Orbit Window", conditions: conditions)
            XCTAssertTrue(result.isEmpty)
        }
        XCTAssertEqual(requests.value.count, 0)
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cooldownCount, 0, "Network- or offline-gated skips must not poison failure cooldown")

        let fetchedOnline = await service.similarArtists(for: "Orbit Window", conditions: Self.online)
        XCTAssertEqual(fetchedOnline.map(\.name), ["Mira Sol"])
        XCTAssertEqual(requests.value.count, 1)

        // Cached entry remains readable in Offline Mode or without network, with zero extra calls.
        let offlineMode = SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            isOfflineMode: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: false
        )
        let cachedInOfflineMode = await service.similarArtists(for: "Orbit Window", conditions: offlineMode)
        XCTAssertEqual(cachedInOfflineMode.map(\.name), ["Mira Sol"])
        XCTAssertEqual(requests.value.count, 1)

        let noNetwork = SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            isOfflineMode: false,
            allowsAutomaticInternetRequests: false,
            isConstrained: false
        )
        let cachedWithoutNetwork = await service.similarArtists(for: "Orbit Window", conditions: noNetwork)
        XCTAssertEqual(cachedWithoutNetwork.map(\.name), ["Mira Sol"])
        XCTAssertEqual(requests.value.count, 1)

        // Disabling the opt-in hides cached entries immediately too.
        let disabled = SimilarArtistsNetworkConditions(
            isFeatureEnabled: false,
            isOfflineMode: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: false
        )
        let hiddenWhenDisabled = await service.similarArtists(for: "Orbit Window", conditions: disabled)
        XCTAssertTrue(hiddenWhenDisabled.isEmpty)
    }

    func testCancellationDoesNotPoisonCooldownAndPlaceholdersNeverFetch() async throws {
        let requests = LockedBox<[String]>([])
        let started = expectation(description: "Fetch started")
        let shouldSleep = LockedBox<Bool>(true)

        let service = SimilarArtistsService(
            fetchSimilar: { artist, _ in
                requests.withValue { $0.append(artist) }
                if shouldSleep.value {
                    started.fulfill()
                    try await Task.sleep(for: .seconds(30))
                }
                return [SimilarArtistsService.Entry(name: "Mira Sol", match: 0.9, lastFmURL: nil)]
            }
        )

        for placeholder in ["", "   ", "Various Artists", "Unknown Artist", "群星"] {
            let result = await service.similarArtists(for: placeholder, conditions: Self.online)
            XCTAssertTrue(result.isEmpty)
        }
        XCTAssertEqual(requests.value.count, 0)

        let task = Task {
            await service.similarArtists(for: "Orbit Window", conditions: Self.online)
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled.isEmpty)
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cooldownCount, 0)

        shouldSleep.withValue { $0 = false }
        let retried = await service.similarArtists(for: "Orbit Window", conditions: Self.online)
        XCTAssertEqual(retried.map(\.name), ["Mira Sol"])
        XCTAssertEqual(requests.value.count, 2)
    }

    func testCancellingOneWaiterKeepsSharedInFlightFetchAliveForRestartedWaiter() async throws {
        let requests = LockedBox<[String]>([])
        let fetchCancelled = LockedBox<Bool>(false)
        let started = expectation(description: "Shared fetch started")
        let gate = AsyncTestGate()

        let service = SimilarArtistsService(
            fetchSimilar: { artist, _ in
                requests.withValue { $0.append(artist) }
                started.fulfill()
                do {
                    try await gate.wait()
                } catch is CancellationError {
                    fetchCancelled.withValue { $0 = true }
                    throw CancellationError()
                }
                return [
                    SimilarArtistsService.Entry(name: "Mira Sol", match: 0.95, lastFmURL: nil),
                    SimilarArtistsService.Entry(name: "Tösta", match: 0.85, lastFmURL: nil),
                ]
            }
        )

        let firstWaiter = Task {
            await service.similarArtists(for: "Orbit Window", conditions: Self.online)
        }
        await fulfillment(of: [started], timeout: 3)

        let restartedWaiter = Task {
            await service.similarArtists(for: "Orbit Window", conditions: Self.online)
        }
        let joinDeadline = ContinuousClock.now + .seconds(3)
        while await service.inFlightWaiterCount < 2, ContinuousClock.now < joinDeadline {
            await Task.yield()
        }
        let joinedCount = await service.inFlightWaiterCount
        XCTAssertEqual(joinedCount, 2, "Second waiter must join the active in-flight fetch")

        // Cancel the first waiter while the shared request is still in flight.
        firstWaiter.cancel()
        let cancelledResult = await firstWaiter.value
        XCTAssertTrue(cancelledResult.isEmpty, "Cancelled waiter must exit promptly with an empty result")
        let remainingWaiters = await service.inFlightWaiterCount
        XCTAssertEqual(remainingWaiters, 1, "Shared fetch must keep the restarted waiter attached")
        XCTAssertFalse(fetchCancelled.value, "Shared fetch must not cancel while another waiter remains")

        gate.open()
        let restartedResult = await restartedWaiter.value
        XCTAssertEqual(restartedResult.map(\.name), ["Mira Sol", "Tösta"])
        XCTAssertEqual(requests.value.count, 1, "Restarted waiter must reuse the original in-flight fetch")
        let cacheCount = await service.cacheCount
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cacheCount, 1)
        XCTAssertEqual(cooldownCount, 0)
    }

    func testImmediateCancelAndRestartNeverReturnsStaleCancelledResult() async throws {
        for iteration in 0..<8 {
            let started = expectation(description: "Iteration \(iteration) started")
            let callCount = LockedBox<Int>(0)
            let gate = AsyncTestGate()
            let artistName = "Orbit Window \(iteration)"

            let service = SimilarArtistsService(
                fetchSimilar: { _, _ in
                    let attempt = callCount.withValue { value -> Int in
                        value += 1
                        return value
                    }
                    if attempt == 1 {
                        started.fulfill()
                        try await gate.wait()
                    }
                    return [
                        SimilarArtistsService.Entry(name: "Mira Sol", match: 0.92, lastFmURL: nil),
                        SimilarArtistsService.Entry(name: "Tösta", match: 0.81, lastFmURL: nil),
                    ]
                }
            )

            let firstWaiter = Task {
                await service.similarArtists(for: artistName, conditions: Self.online)
            }
            await fulfillment(of: [started], timeout: 3)

            // Simulate SwiftUI .task(id:) cancelling the old task and starting the restarted task back-to-back.
            firstWaiter.cancel()
            let restartedWaiter = Task {
                await service.similarArtists(for: artistName, conditions: Self.online)
            }
            gate.open()

            let firstResult = await firstWaiter.value
            let restartedResult = await restartedWaiter.value
            XCTAssertTrue(firstResult.isEmpty)
            XCTAssertEqual(
                restartedResult.map(\.name),
                ["Mira Sol", "Tösta"],
                "Restarted waiter must never receive someone else's .cancelled (iteration \(iteration))"
            )
            let cooldownCount = await service.failureCooldownCount
            XCTAssertEqual(cooldownCount, 0)
        }
    }

    @MainActor
    func testSettingsCatalogAndOfflineBackupIncludeSimilarArtistsSetting() {
        XCTAssertEqual(SettingsCatalog.byID["scraping.similarArtists"]?.page, .scraping)
        XCTAssertTrue(SettingsCatalog.search("Last.fm").contains { $0.id == "scraping.similarArtists" })
        XCTAssertTrue(SettingsCatalog.search("相似艺人").contains { $0.id == "scraping.similarArtists" })
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(SimilarArtistsPreferences.enabledKey))
    }

    #if os(macOS)
    @MainActor
    func testLoaderModifierFiresTaskWhenEnabledRespectsOfflineModeAndSurvivesInFlightRestart() async throws {
        let (defaults, _) = try makeDefaults()
        let library = try await makeLibrary(songs: [
            makeSong(id: "s1", artist: "Orbit Window"),
            makeSong(id: "s2", artist: "Mira Sol"),
            makeSong(id: "s3", artist: "Tösta"),
        ])
        let seed = try XCTUnwrap(library.visibleArtist(named: "Orbit Window"))
        let started = expectation(description: "Initial loader fetch started")
        let gate = AsyncTestGate()
        let requestCount = LockedBox<Int>(0)
        let service = SimilarArtistsService(
            fetchSimilar: { _, _ in
                let count = requestCount.withValue { value -> Int in
                    value += 1
                    return value
                }
                if count == 1 {
                    started.fulfill()
                    try await gate.wait()
                }
                return [
                    SimilarArtistsService.Entry(name: "Mira Sol", match: 0.9, lastFmURL: nil),
                    SimilarArtistsService.Entry(name: "tosta", match: 0.8, lastFmURL: nil),
                    SimilarArtistsService.Entry(name: "Lantern Assembly", match: 0.7, lastFmURL: nil),
                ]
            }
        )
        let recorder = LoaderObservationBox()

        let sourceManager = makeSourceManager()
        sourceManager.setGlobalOfflineMode(true)
        let harness = SimilarArtistsLoaderHarness(
            artist: seed,
            service: service,
            defaults: defaults,
            recorder: recorder
        )
        .environment(library)
        .environment(sourceManager)

        let host = NSHostingView(rootView: harness)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        // Default OFF: task runs on the non-empty host container but makes zero network requests.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(requestCount.value, 0)
        XCTAssertTrue(recorder.latestNames.isEmpty)

        // Turning opt-in ON while Offline Mode is enabled still makes zero network requests.
        SimilarArtistsPreferences.setEnabled(true, defaults: defaults)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(requestCount.value, 0)
        XCTAssertTrue(recorder.latestNames.isEmpty)

        // Leaving Offline Mode starts the fetch; publish a catalog update while Last.fm is in flight
        // so .task(id:) restarts, then release the gate and verify the shelf still populates cleanly.
        sourceManager.setGlobalOfflineMode(false)
        await fulfillment(of: [started], timeout: 5)
        await library.addSongsAndWaitForCatalog([makeSong(id: "s4", artist: "Lantern Assembly", sourceID: "src-b")])
        gate.open()

        let deadline = ContinuousClock.now + .seconds(5)
        while recorder.latestNames != ["Mira Sol", "Tösta", "Lantern Assembly"], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(recorder.latestNames, ["Mira Sol", "Tösta", "Lantern Assembly"])
        let requestsAfterPopulate = requestCount.value
        XCTAssertGreaterThanOrEqual(requestsAfterPopulate, 1)

        // Turning opt-in back OFF clears the shelf without making any new requests.
        SimilarArtistsPreferences.setEnabled(false, defaults: defaults)
        let clearDeadline = ContinuousClock.now + .seconds(5)
        while !recorder.latestNames.isEmpty, ContinuousClock.now < clearDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(recorder.latestNames.isEmpty)
        XCTAssertEqual(requestCount.value, requestsAfterPopulate)
    }
    #endif
}

#if os(macOS)
@MainActor
private final class LoaderObservationBox {
    var latestNames: [String] = []
}

private struct SimilarArtistsLoaderHarness: View {
    let artist: Artist
    let service: SimilarArtistsService
    let defaults: UserDefaults
    let recorder: LoaderObservationBox

    @State private var similarArtists: [Artist] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: artist.name)
            if !similarArtists.isEmpty {
                ArtistSimilarArtistsSectionView(similarArtists: similarArtists)
            }
        }
        .artistSimilarArtistsLoader(
            artist: artist,
            similarArtists: $similarArtists,
            service: service,
            defaults: defaults,
            networkConditions: { isFeatureEnabled, isOfflineMode in
                SimilarArtistsNetworkConditions(
                    isFeatureEnabled: isFeatureEnabled,
                    isOfflineMode: isOfflineMode,
                    allowsAutomaticInternetRequests: true,
                    isConstrained: false
                )
            }
        )
        .onChange(of: similarArtists) { _, newValue in
            recorder.latestNames = newValue.map(\.name)
        }
    }
}
#endif

private final class AsyncTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Void, Error>? = lock.withLock {
                    if Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    if isOpen {
                        return .success(())
                    }
                    waiters[id] = continuation
                    return nil
                }
                if let result {
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
                waiters.removeValue(forKey: id)
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func open() {
        let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
            isOpen = true
            let all = Array(waiters.values)
            waiters.removeAll()
            return all
        }
        for continuation in pending {
            continuation.resume()
        }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        storage = initial
    }

    var value: Value {
        lock.withLock { storage }
    }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&storage) }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(now: Date) {
        self.date = now
    }

    var current: Date {
        lock.withLock { date }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(interval) }
    }
}

private final class MockLastFmSimilarFixture: @unchecked Sendable {
    let key = UUID().uuidString
    let status: Int
    let body: Data
    let registry: RequestQuotaRegistry
    private let lock = NSLock()
    private var recorded: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { recorded } }

    lazy var session: URLSession = {
        MockLastFmSimilarProtocol.lock.withLock { MockLastFmSimilarProtocol.fixtures[key] = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockLastFmSimilarProtocol.self]
        return URLSession(configuration: config)
    }()

    init(status: Int = 200, body: String, registry: RequestQuotaRegistry = RequestQuotaRegistry()) {
        self.status = status
        self.body = Data(body.utf8)
        self.registry = registry
    }

    func api() -> LastFmSimilarAPI {
        let key = key
        return LastFmSimilarAPI(apiKey: { key }, session: session, quotaRegistry: registry)
    }

    func record(_ request: URLRequest) {
        lock.withLock { recorded.append(request) }
    }
}

private final class MockLastFmSimilarProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var fixtures: [String: MockLastFmSimilarFixture] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "api_key" }?
            .value ?? ""
        guard let fixture = Self.lock.withLock({ Self.fixtures[key] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        fixture.record(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: fixture.status,
            httpVersion: nil,
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
