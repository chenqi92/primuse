import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse
#if os(macOS)
import AppKit
#endif

final class SimilarArtistsServiceTests: XCTestCase {
    private static let onlineWiFi = SimilarArtistsNetworkConditions(
        isFeatureEnabled: true,
        allowsAutomaticInternetRequests: true,
        isConstrained: false,
        isMeteredNetwork: false,
        wifiOnlyOnCellular: true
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
            body: #"{"similarartists":{"artist":[{"name":"Portishead","match":"0.95"}]}}"#
        )
        let service = SimilarArtistsService(api: fixture.api())
        let library = try await makeLibrary(songs: [
            makeSong(id: "s1", artist: "Radiohead"),
            makeSong(id: "s2", artist: "Portishead"),
        ])
        let seed = try XCTUnwrap(library.visibleArtist(named: "Radiohead"))
        let conditions = SimilarArtistsNetworkConditions(
            isFeatureEnabled: SimilarArtistsPreferences.isEnabled(defaults: defaults),
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: true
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
                makeSong(id: "s1", artist: "Radiohead"),
                makeSong(id: "s2", artist: "Portishead"),
                makeSong(id: "s3", artist: "Björk"),
                makeSong(id: "s4", artist: "Massive Attack"),
                makeSong(id: "s5", artist: "Hidden Artist", sourceID: "src-disabled"),
                makeSong(id: "s6", artist: "Podcast Host", genre: "Podcast"),
                makeSong(id: "s7", artist: "Various Artists"),
            ],
            disabledSourceIDs: ["src-disabled"]
        )
        let seed = try XCTUnwrap(library.visibleArtist(named: "Radiohead"))
        let reader = try XCTUnwrap(library.readableCatalogReader)

        let ranOffMain = try await reader.read { catalog in
            let isOffMain = !Thread.isMainThread
            let found = try catalog.matchingVisibleArtists(
                candidateNames: ["Portishead", "bjork"],
                excludingArtistID: seed.id,
                excludingArtistName: seed.name,
                limit: 12
            )
            return (isOffMain, found.map(\.name))
        }
        XCTAssertTrue(ranOffMain.0, "Catalog lookup must execute off the main thread")
        XCTAssertEqual(ranOffMain.1, ["Portishead", "Björk"])

        let body = """
        {"similarartists":{"artist":[
            {"name":"Radiohead","match":"1.0","url":"https://www.last.fm/music/Radiohead"},
            {"name":"Not In Library","match":"0.95","url":"https://www.last.fm/music/Not+In+Library"},
            {"name":"Portishead","match":"0.91","url":"https://www.last.fm/music/Portishead"},
            {"name":"Hidden Artist","match":"0.88"},
            {"name":"Podcast Host","match":"0.85"},
            {"name":"Various Artists","match":"0.82"},
            {"name":"bjork","match":"0.79","url":"https://www.last.fm/music/Bjork"},
            {"name":"BJÖRK","match":"0.76"},
            {"name":"Massive Attack","match":"0.71","url":"https://www.last.fm/music/Massive+Attack"}
        ]}}
        """
        let fixture = MockLastFmSimilarFixture(body: body)
        let service = SimilarArtistsService(api: fixture.api())

        let matched = await service.matchingLibraryArtists(
            for: seed,
            reader: reader,
            conditions: Self.onlineWiFi
        )
        XCTAssertEqual(matched.map(\.name), ["Portishead", "Björk", "Massive Attack"])
        XCTAssertEqual(fixture.requests.count, 1)
        let queryItems = URLComponents(url: try XCTUnwrap(fixture.requests.first?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(queryItems.first(where: { $0.name == "method" })?.value, "artist.getSimilar")
        XCTAssertEqual(queryItems.first(where: { $0.name == "artist" })?.value, "Radiohead")

        let cachedLimited = await service.matchingLibraryArtists(
            for: seed,
            reader: reader,
            conditions: Self.onlineWiFi,
            resultLimit: 2
        )
        XCTAssertEqual(cachedLimited.map(\.name), ["Portishead", "Björk"])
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

        _ = await service.similarArtists(for: "Artist A", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Artist B", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Artist C", conditions: Self.onlineWiFi)
        // Touch A so B becomes least recently used before inserting D.
        _ = await service.similarArtists(for: "Artist A", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Artist D", conditions: Self.onlineWiFi)

        let cacheCount = await service.cacheCount
        XCTAssertEqual(cacheCount, 3)
        XCTAssertEqual(requests.value, ["Artist A", "Artist B", "Artist C", "Artist D"])

        _ = await service.similarArtists(for: "Artist A", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Artist C", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Artist D", conditions: Self.onlineWiFi)
        XCTAssertEqual(requests.value.count, 4, "A, C, D must remain cached")

        _ = await service.similarArtists(for: "Artist B", conditions: Self.onlineWiFi)
        XCTAssertEqual(requests.value.count, 5, "Evicted LRU entry B must re-fetch")

        clock.advance(by: 61)
        _ = await service.similarArtists(for: "Artist B", conditions: Self.onlineWiFi)
        XCTAssertEqual(requests.value.count, 6, "Expired cache entry must re-fetch after TTL")

        for index in 1...5 {
            let empty = await service.similarArtists(for: "Fail \(index)", conditions: Self.onlineWiFi)
            XCTAssertTrue(empty.isEmpty)
        }
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cooldownCount, 3, "Failure cooldown map must stay strictly bounded")

        let countBeforeCooldownRetry = requests.value.count
        _ = await service.similarArtists(for: "Fail 3", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Fail 4", conditions: Self.onlineWiFi)
        _ = await service.similarArtists(for: "Fail 5", conditions: Self.onlineWiFi)
        XCTAssertEqual(requests.value.count, countBeforeCooldownRetry, "Active cooldown entries must suppress retries")

        clock.advance(by: 31)
        _ = await service.similarArtists(for: "Fail 5", conditions: Self.onlineWiFi)
        XCTAssertEqual(requests.value.count, countBeforeCooldownRetry + 1, "Expired cooldown must allow retry")
    }

    func testCellularLowDataAndOfflineGatingMakeZeroNetworkRequests() async {
        let requests = LockedBox<[String]>([])
        let service = SimilarArtistsService(
            fetchSimilar: { artist, _ in
                requests.withValue { $0.append(artist) }
                return [SimilarArtistsService.Entry(name: "Portishead", match: 0.9, lastFmURL: nil)]
            }
        )

        let gatedConditions: [SimilarArtistsNetworkConditions] = [
            .init(isFeatureEnabled: false, allowsAutomaticInternetRequests: true, isConstrained: false, isMeteredNetwork: false, wifiOnlyOnCellular: true),
            .init(isFeatureEnabled: true, allowsAutomaticInternetRequests: false, isConstrained: false, isMeteredNetwork: false, wifiOnlyOnCellular: false),
            .init(isFeatureEnabled: true, allowsAutomaticInternetRequests: true, isConstrained: true, isMeteredNetwork: false, wifiOnlyOnCellular: false),
            .init(isFeatureEnabled: true, allowsAutomaticInternetRequests: true, isConstrained: false, isMeteredNetwork: true, wifiOnlyOnCellular: true),
        ]

        for conditions in gatedConditions {
            let result = await service.similarArtists(for: "Radiohead", conditions: conditions)
            XCTAssertTrue(result.isEmpty)
        }
        XCTAssertEqual(requests.value.count, 0)
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cooldownCount, 0, "Network-gated skips must not poison failure cooldown")

        let fetchedOnWiFi = await service.similarArtists(for: "Radiohead", conditions: Self.onlineWiFi)
        XCTAssertEqual(fetchedOnWiFi.map(\.name), ["Portishead"])
        XCTAssertEqual(requests.value.count, 1)

        // Cached entry remains readable when offline, with zero extra network calls.
        let offlineEnabled = SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: false,
            isConstrained: false,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: true
        )
        let cachedOffline = await service.similarArtists(for: "Radiohead", conditions: offlineEnabled)
        XCTAssertEqual(cachedOffline.map(\.name), ["Portishead"])
        XCTAssertEqual(requests.value.count, 1)

        // Disabling the opt-in hides cached entries immediately too.
        let disabled = SimilarArtistsNetworkConditions(
            isFeatureEnabled: false,
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: false,
            wifiOnlyOnCellular: true
        )
        let hiddenWhenDisabled = await service.similarArtists(for: "Radiohead", conditions: disabled)
        XCTAssertTrue(hiddenWhenDisabled.isEmpty)

        // Cellular with Wi-Fi-only explicitly turned OFF is allowed.
        let cellularAllowed = SimilarArtistsNetworkConditions(
            isFeatureEnabled: true,
            allowsAutomaticInternetRequests: true,
            isConstrained: false,
            isMeteredNetwork: true,
            wifiOnlyOnCellular: false
        )
        let fetchedOnCellular = await service.similarArtists(for: "Massive Attack", conditions: cellularAllowed)
        XCTAssertEqual(fetchedOnCellular.map(\.name), ["Portishead"])
        XCTAssertEqual(requests.value.count, 2)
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
                return [SimilarArtistsService.Entry(name: "Portishead", match: 0.9, lastFmURL: nil)]
            }
        )

        for placeholder in ["", "   ", "Various Artists", "Unknown Artist", "群星"] {
            let result = await service.similarArtists(for: placeholder, conditions: Self.onlineWiFi)
            XCTAssertTrue(result.isEmpty)
        }
        XCTAssertEqual(requests.value.count, 0)

        let task = Task {
            await service.similarArtists(for: "Radiohead", conditions: Self.onlineWiFi)
        }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled.isEmpty)
        let cooldownCount = await service.failureCooldownCount
        XCTAssertEqual(cooldownCount, 0)

        shouldSleep.withValue { $0 = false }
        let retried = await service.similarArtists(for: "Radiohead", conditions: Self.onlineWiFi)
        XCTAssertEqual(retried.map(\.name), ["Portishead"])
        XCTAssertEqual(requests.value.count, 2)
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
    func testLoaderModifierFiresTaskWhenEnabledAndSkipsNetworkWhenDisabled() async throws {
        let (defaults, _) = try makeDefaults()
        let library = try await makeLibrary(songs: [
            makeSong(id: "s1", artist: "Radiohead"),
            makeSong(id: "s2", artist: "Portishead"),
            makeSong(id: "s3", artist: "Björk"),
        ])
        let seed = try XCTUnwrap(library.visibleArtist(named: "Radiohead"))
        let fixture = MockLastFmSimilarFixture(
            body: #"{"similarartists":{"artist":[{"name":"Portishead","match":"0.9"},{"name":"bjork","match":"0.8"}]}}"#
        )
        let service = SimilarArtistsService(api: fixture.api())
        let recorder = LoaderObservationBox()

        let sourceManager = SourceManager(sourcesProvider: { [] })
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
        XCTAssertEqual(fixture.requests.count, 0)
        XCTAssertTrue(recorder.latestNames.isEmpty)

        // Turning opt-in ON triggers .task(id:) immediately and populates the shelf.
        SimilarArtistsPreferences.setEnabled(true, defaults: defaults)
        let deadline = ContinuousClock.now + .seconds(5)
        while recorder.latestNames != ["Portishead", "Björk"], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(fixture.requests.count, 1)
        XCTAssertEqual(recorder.latestNames, ["Portishead", "Björk"])

        // Turning opt-in back OFF clears the shelf without making any new requests.
        SimilarArtistsPreferences.setEnabled(false, defaults: defaults)
        let clearDeadline = ContinuousClock.now + .seconds(5)
        while !recorder.latestNames.isEmpty, ContinuousClock.now < clearDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(recorder.latestNames.isEmpty)
        XCTAssertEqual(fixture.requests.count, 1)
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
            networkConditions: { isFeatureEnabled, wifiOnlyOnCellular in
                SimilarArtistsNetworkConditions(
                    isFeatureEnabled: isFeatureEnabled,
                    allowsAutomaticInternetRequests: true,
                    isConstrained: false,
                    isMeteredNetwork: false,
                    wifiOnlyOnCellular: wifiOnlyOnCellular
                )
            }
        )
        .onChange(of: similarArtists) { _, newValue in
            recorder.latestNames = newValue.map(\.name)
        }
    }
}
#endif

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
