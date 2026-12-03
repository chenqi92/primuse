import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class PodcastSmartPlaylistStoreTests: XCTestCase {
    private var suitesToClean: [String] = []

    override func tearDown() {
        for suite in suitesToClean {
            UserDefaults().removePersistentDomain(forName: suite)
        }
        suitesToClean.removeAll()
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "com.welape.primuse.tests.podcast-smart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        suitesToClean.append(suite)
        return defaults
    }

    func testStartsEmptyWithoutWritingToDefaults() throws {
        let defaults = try makeDefaults()
        let store = PodcastSmartPlaylistStore(defaults: defaults, syncsWithCloud: false)
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertNil(defaults.string(forKey: PodcastSmartPlaylistStore.localStorageKey))
        XCTAssertNil(defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists))
    }

    func testPersistsUpdatesReordersAndDeletesWithoutResurrection() throws {
        let defaults = try makeDefaults()
        let store = PodcastSmartPlaylistStore(defaults: defaults, syncsWithCloud: false)
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_400)

        store.save(PodcastSmartPlaylist(id: "blank", name: "   "), now: t1)
        XCTAssertTrue(store.playlists.isEmpty)

        let commute = PodcastSmartPlaylist(
            id: "pl-commute",
            name: "  Commute  ",
            symbol: "car",
            priorityShowIDs: ["show-news"],
            filter: .unplayed,
            sort: .shortestFirst,
            maxDurationMinutes: 30
        )
        let evening = PodcastSmartPlaylist(
            id: "pl-evening",
            name: "Evening",
            symbol: "moon.stars",
            filter: .downloaded,
            sort: .longestFirst
        )
        store.save(commute, now: t1)
        store.save(evening, now: t1)
        XCTAssertEqual(store.playlists.map(\.id), ["pl-commute", "pl-evening"])
        XCTAssertEqual(store.playlist(id: "pl-commute")?.name, "Commute")

        store.move(fromOffsets: IndexSet(integer: 1), toOffset: 0, now: t2)
        XCTAssertEqual(store.playlists.map(\.id), ["pl-evening", "pl-commute"])

        let reloaded = PodcastSmartPlaylistStore(defaults: defaults, syncsWithCloud: false)
        XCTAssertEqual(reloaded.playlists.map(\.id), ["pl-evening", "pl-commute"])
        XCTAssertEqual(reloaded.playlist(id: "pl-commute")?.maxDurationMinutes, 30)

        store.delete(id: "pl-commute", now: t3)
        XCTAssertEqual(store.playlists.map(\.id), ["pl-evening"])

        let remoteDoc = PodcastSmartPlaylistDocument(items: [
            PodcastSmartPlaylist(id: "pl-commute", name: "Commute Old", updatedAt: t1, isDeleted: false),
            PodcastSmartPlaylist(id: "pl-deep", name: "Deep Dives", updatedAt: t3, isDeleted: false),
        ])
        defaults.set(remoteDoc.encoded(), forKey: CloudKVSKey.podcastSmartPlaylists)
        store.mergeFromCloud()
        XCTAssertEqual(store.playlists.map(\.id), ["pl-evening", "pl-deep"])
        XCTAssertNil(store.playlist(id: "pl-commute"))
    }

    func testCloudKVSSyncMergesTwoDevicesAndPushesMergedDocumentBack() throws {
        let kvs = InMemorySmartPlaylistKVS()
        let defaultsA = try makeDefaults()
        let defaultsB = try makeDefaults()
        let cloudA = CloudKVSSync(store: kvs, defaults: defaultsA, observing: nil)
        let cloudB = CloudKVSSync(store: kvs, defaults: defaultsB, observing: nil)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        let storeA = PodcastSmartPlaylistStore(defaults: defaultsA, cloud: cloudA, syncsWithCloud: true)
        storeA.save(PodcastSmartPlaylist(id: "pl-a", name: "Morning", symbol: "sun.max"), now: t1)

        let storeB = PodcastSmartPlaylistStore(defaults: defaultsB, cloud: cloudB, syncsWithCloud: true)
        XCTAssertEqual(storeB.playlists.map(\.id), ["pl-a"])

        // Device A deletes pl-a while sync is paused; Device B adds pl-b online.
        defaultsA.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        storeA.delete(id: "pl-a", now: t2)
        storeB.save(PodcastSmartPlaylist(id: "pl-b", name: "Workout", symbol: "bolt"), now: t2)

        // Device A reconnects: catchUp pulls pl-b, merges with local tombstone, and pushes merged state.
        defaultsA.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        _ = cloudA.catchUp()
        XCTAssertEqual(storeA.playlists.map(\.id), ["pl-b"])

        let pushed = PodcastSmartPlaylistDocument.decode(kvs.string(forKey: CloudKVSKey.podcastSmartPlaylists))
        XCTAssertEqual(pushed?.activePlaylists.map(\.id), ["pl-b"])
        XCTAssertEqual(pushed?.items.first(where: { $0.id == "pl-a" })?.isDeleted, true)

        // Device B catches up and receives Device A's tombstone while keeping pl-b.
        _ = cloudB.catchUp()
        XCTAssertEqual(storeB.playlists.map(\.id), ["pl-b"])
        XCTAssertNil(storeB.playlist(id: "pl-a"))
    }

    func testSmartPlaylistIntentQueryMatchesAndResolvesSharedStore() async throws {
        let playlistID = "intent-smart-pl-\(UUID().uuidString)"
        let playlist = PodcastSmartPlaylist(id: playlistID, name: "Morning Briefing", symbol: "sun.max")
        PodcastSmartPlaylistStore.shared.save(playlist)
        defer { PodcastSmartPlaylistStore.shared.delete(id: playlistID) }

        let query = PrimusePodcastSmartPlaylistQuery()
        let matched = try await query.entities(matching: "Briefing")
        XCTAssertTrue(matched.contains { $0.id == playlistID })

        let byID = try await query.entities(for: [playlistID])
        XCTAssertEqual(byID.map(\.name), ["Morning Briefing"])
        XCTAssertEqual(byID.map(\.symbol), ["sun.max"])

        let suggested = try await query.suggestedEntities()
        XCTAssertTrue(suggested.contains { $0.id == playlistID })
    }
}

private final class InMemorySmartPlaylistKVS: CloudKeyValueStore {
    var dictionaryRepresentation: [String: Any] = [:]

    func object(forKey key: String) -> Any? { dictionaryRepresentation[key] }
    func set(_ value: Any?, forKey key: String) { dictionaryRepresentation[key] = value }
    func removeObject(forKey key: String) { dictionaryRepresentation.removeValue(forKey: key) }
    func double(forKey key: String) -> Double { (dictionaryRepresentation[key] as? NSNumber)?.doubleValue ?? 0 }
    func string(forKey key: String) -> String? { dictionaryRepresentation[key] as? String }
    @discardableResult func synchronize() -> Bool { true }
}
