import PrimuseKit
import XCTest
@testable import Primuse

/// 「为你推荐」的呈现只在输入变了时重算,算出来的与每次现算的一样。
@MainActor
final class HomeForYouPresentationCacheTests: XCTestCase {
    private actor NoCredentials: AICredentialStoring {
        func lookupAPIKey(configuration: AIRemoteProviderConfiguration) -> AICredentialLookup { .notConfigured }
        func requireAPIKey(configuration: AIRemoteProviderConfiguration) throws -> String {
            throw MusicIntelligenceError.unavailable(.missingCredential)
        }
        func saveAPIKey(_ rawValue: String, configuration: AIRemoteProviderConfiguration) throws -> Bool { false }
        func deleteAPIKey(configuration: AIRemoteProviderConfiguration) throws {}
    }

    private func result(_ id: String) -> MusicDiscoveryResult {
        MusicDiscoveryResult(
            song: Song(id: id, title: "Song \(id)", artistName: "Artist", duration: 200, fileFormat: .flac,
                       filePath: "/\(id).flac", sourceID: "source"),
            score: 1,
            reasons: [.libraryPick]
        )
    }

    func testSameInputsReuseThePresentationAndChangedResultsRecompute() throws {
        let suite = "HomeForYouPresentationCache-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory)
        let intelligence = MusicIntelligenceService(
            settingsStore: AISettingsStore(defaults: defaults), credentialStore: NoCredentials(),
            recommendationReuseDefaults: defaults
        )
        let feed = HomeForYouAIFeed()
        let cache = ObservedDerivation<HomeForYouPresentation.Inputs, HomeForYouPresentation>()
        let results = ["a", "b", "c"].map(result)

        func cached(_ results: [MusicDiscoveryResult]) -> HomeForYouPresentation {
            HomeForYouPresentation.cached(
                in: cache, results: results, unit: .songs, excludesCurrentAlbumPick: true,
                library: library, intelligence: intelligence, feed: feed
            )
        }
        let direct = HomeForYouPresentation(
            results: results, unit: .songs, excludesCurrentAlbumPick: true,
            library: library, intelligence: intelligence, feed: feed
        )

        let first = cached(results)
        XCTAssertEqual(first.entries, direct.entries)
        XCTAssertEqual(first.key, direct.key)
        XCTAssertEqual(first.songs, direct.songs)

        // `body` 因为别的原因重跑:同样的输入不再重算。
        _ = cached(results)
        XCTAssertEqual(cache.computeCount, 1)

        // 候选换了顺序:重算,按新的顺序显示。
        let reordered = cached(results.reversed())
        XCTAssertEqual(cache.computeCount, 2)
        XCTAssertEqual(reordered.entries, [.song("c"), .song("b"), .song("a")])
    }
}
