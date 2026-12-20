import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class PodcastSmartPlaylistStoreTests: XCTestCase {
    private var suitesToClean: [String] = []

    override func tearDown() async throws {
        for suite in suitesToClean {
            UserDefaults().removePersistentDomain(forName: suite)
        }
        suitesToClean.removeAll()
        try await super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "com.welape.primuse.tests.podcast-smart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        suitesToClean.append(suite)
        return defaults
    }

    private func makeShow(id: String, title: String, artworkURL: URL? = nil, playedThrough: Date? = nil) -> PodcastShow {
        PodcastShow(
            id: id,
            feedURL: URL(string: "https://example.com/\(id).xml")!,
            title: title,
            artworkURL: artworkURL,
            subscribedAt: Date(timeIntervalSince1970: 1_700_000_000),
            playedThrough: playedThrough
        )
    }

    private func makeEpisode(
        id: String,
        showID: String,
        publishedAt: Date,
        duration: TimeInterval = 1800
    ) -> PodcastEpisode {
        PodcastEpisode(
            id: id,
            showID: showID,
            guid: id,
            title: id,
            publishedAt: publishedAt,
            duration: duration,
            enclosureURL: URL(string: "https://example.com/\(id).mp3")!,
            firstSeenAt: publishedAt
        )
    }

    func testStartsEmptyWithoutWritingToDefaults() throws {
        let defaults = try makeDefaults()
        let store = PodcastSmartPlaylistStore(defaults: defaults, syncsWithCloud: false, observesLiveStores: false)
        XCTAssertTrue(store.playlists.isEmpty)
        XCTAssertNil(defaults.string(forKey: PodcastSmartPlaylistStore.localStorageKey))
        XCTAssertNil(defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists))
    }

    func testPersistsUpdatesAndDeletesWithCompactTombstoneWithoutResurrection() throws {
        let defaults = try makeDefaults()
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_400)
        let store = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { t2 }
        )

        store.save(PodcastSmartPlaylist(id: "blank", name: "   "), now: t1)
        XCTAssertTrue(store.playlists.isEmpty)

        let commute = PodcastSmartPlaylist(
            id: "pl-commute",
            name: "  Commute Secret Name  ",
            symbol: "car",
            selectedShowIDs: ["secret-selected-show"],
            priorityShowIDs: ["secret-priority-show"],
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
        XCTAssertEqual(store.playlist(id: "pl-commute")?.name, "Commute Secret Name")

        let reloaded = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { t2 }
        )
        XCTAssertEqual(reloaded.playlists.map(\.id), ["pl-commute", "pl-evening"])
        XCTAssertEqual(reloaded.playlist(id: "pl-commute")?.maxDurationMinutes, 30)

        store.delete(id: "pl-commute", now: t2)
        XCTAssertEqual(store.playlists.map(\.id), ["pl-evening"])

        let storedRaw = try XCTUnwrap(defaults.string(forKey: CloudKVSKey.podcastSmartPlaylists))
        XCTAssertFalse(storedRaw.contains("Commute Secret Name"))
        XCTAssertFalse(storedRaw.contains("secret-selected-show"))
        XCTAssertFalse(storedRaw.contains("secret-priority-show"))
        XCTAssertTrue(storedRaw.contains("\"tombstones\":{\"pl-commute\":"))

        let remoteDoc = PodcastSmartPlaylistDocument(items: [
            PodcastSmartPlaylist(id: "pl-commute", name: "Commute Old", sortOrderIndex: 0, updatedAt: t1),
            PodcastSmartPlaylist(id: "pl-deep", name: "Deep Dives", sortOrderIndex: 2, updatedAt: t2),
        ])
        defaults.set(remoteDoc.encoded(), forKey: CloudKVSKey.podcastSmartPlaylists)
        store.mergeFromCloud(now: t2)
        XCTAssertEqual(store.playlists.map(\.id), ["pl-evening", "pl-deep"])
        XCTAssertNil(store.playlist(id: "pl-commute"))
    }

    func testStoreDropsTombstonesOlderThan120Days() throws {
        let defaults = try makeDefaults()
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let deletedAt = createdAt.addingTimeInterval(60)
        let after120Days = deletedAt.addingTimeInterval(PodcastSmartPlaylistDocument.tombstoneLifetime + 60)

        let store = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { deletedAt }
        )
        store.save(PodcastSmartPlaylist(id: "pl-old", name: "Old"), now: createdAt)
        store.delete(id: "pl-old", now: deletedAt)
        XCTAssertEqual(store.document.tombstones["pl-old"], deletedAt)

        // Reloading more than 120 days later prunes the expired tombstone.
        let reloadedLater = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { after120Days }
        )
        XCTAssertNil(reloadedLater.document.tombstones["pl-old"])
    }

    func testPodcastLibrarySectionIncludesSmartPlaylistsAndHidesWhenDisabled() {
        var layout = PodcastLibrarySectionLayout.decode("")
        XCTAssertEqual(
            layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: false),
            [
                .rememberedQueue, .myShows, .continueListening, .smartPlaylists,
                .latestEpisodes, .likedEpisodes, .localShows, .listeningStats,
            ]
        )
        XCTAssertFalse(
            layout.visibleSections(hasSubscriptions: false, hasLibraryEpisodes: true).contains(.smartPlaylists)
        )
        layout.setVisible(false, for: .smartPlaylists)
        XCTAssertFalse(
            layout.visibleSections(hasSubscriptions: true, hasLibraryEpisodes: false).contains(.smartPlaylists)
        )
    }

    func testMonotonicClockStampingOnSaveAndDeleteWhenClockIsBehind() throws {
        let defaults = try makeDefaults()
        let tFuture = Date(timeIntervalSince1970: 1_700_005_000)
        let tBehind = Date(timeIntervalSince1970: 1_700_000_000)
        let store = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { tFuture }
        )

        store.save(PodcastSmartPlaylist(id: "pl-1", name: "Initial"), now: tFuture)
        let firstStamp = try XCTUnwrap(store.playlist(id: "pl-1")?.updatedAt)

        store.save(PodcastSmartPlaylist(id: "pl-1", name: "Edited With Slow Clock"), now: tBehind)
        let secondStamp = try XCTUnwrap(store.playlist(id: "pl-1")?.updatedAt)
        XCTAssertEqual(secondStamp.timeIntervalSince1970, firstStamp.timeIntervalSince1970 + 0.001, accuracy: 1e-6)

        store.delete(id: "pl-1", now: tBehind)
        let tombstoneStamp = try XCTUnwrap(store.document.tombstones["pl-1"])
        XCTAssertEqual(tombstoneStamp.timeIntervalSince1970, secondStamp.timeIntervalSince1970 + 0.001, accuracy: 1e-6)
    }

    func testCloudKVSSyncMergesTwoDevicesAndPushesCompactTombstoneBack() throws {
        let kvs = InMemorySmartPlaylistKVS()
        let defaultsA = try makeDefaults()
        let defaultsB = try makeDefaults()
        let cloudA = CloudKVSSync(store: kvs, defaults: defaultsA, observing: nil)
        let cloudB = CloudKVSSync(store: kvs, defaults: defaultsB, observing: nil)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        let storeA = PodcastSmartPlaylistStore(
            defaults: defaultsA,
            cloud: cloudA,
            syncsWithCloud: true,
            observesLiveStores: false,
            clock: { t2 }
        )
        storeA.save(PodcastSmartPlaylist(id: "pl-a", name: "Morning", symbol: "sun.max"), now: t1)

        let storeB = PodcastSmartPlaylistStore(
            defaults: defaultsB,
            cloud: cloudB,
            syncsWithCloud: true,
            observesLiveStores: false,
            clock: { t2 }
        )
        XCTAssertEqual(storeB.playlists.map(\.id), ["pl-a"])

        // Device A deletes pl-a while sync is paused; Device B adds pl-b online.
        defaultsA.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        storeA.delete(id: "pl-a", now: t2)
        storeB.save(PodcastSmartPlaylist(id: "pl-b", name: "Workout", symbol: "bolt"), now: t2)

        // Device A reconnects: catchUp pulls pl-b, merges with local tombstone, and pushes merged state.
        defaultsA.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        _ = cloudA.catchUp()
        XCTAssertEqual(storeA.playlists.map(\.id), ["pl-b"])

        let pushedRaw = try XCTUnwrap(kvs.string(forKey: CloudKVSKey.podcastSmartPlaylists))
        XCTAssertFalse(pushedRaw.contains("Morning"))
        let pushed = try XCTUnwrap(PodcastSmartPlaylistDocument.decode(pushedRaw))
        XCTAssertEqual(pushed.activePlaylists.map(\.id), ["pl-b"])
        XCTAssertEqual(pushed.tombstones["pl-a"], t2)

        // Device B catches up and receives Device A's tombstone while keeping pl-b.
        _ = cloudB.catchUp()
        XCTAssertEqual(storeB.playlists.map(\.id), ["pl-b"])
        XCTAssertNil(storeB.playlist(id: "pl-a"))
    }

    func testCloudBudgetSkipsPushWhenLivePlaylistsExceedBudgetWhileKeepingLocalPersistence() throws {
        let kvs = InMemorySmartPlaylistKVS()
        let defaults = try makeDefaults()
        let cloud = CloudKVSSync(store: kvs, defaults: defaults, observing: nil)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let store = PodcastSmartPlaylistStore(
            defaults: defaults,
            cloud: cloud,
            syncsWithCloud: true,
            observesLiveStores: false,
            cloudByteBudget: 120,
            clock: { now }
        )
        store.save(
            PodcastSmartPlaylist(
                id: "pl-large",
                name: "A Smart Playlist Exceeding Tiny Cloud Budget",
                selectedShowIDs: ["show-1", "show-2", "show-3"],
                priorityShowIDs: ["show-1"]
            ),
            now: now
        )

        XCTAssertEqual(store.playlists.map(\.id), ["pl-large"])
        XCTAssertNotNil(defaults.string(forKey: PodcastSmartPlaylistStore.localStorageKey))
        XCTAssertNil(kvs.string(forKey: CloudKVSKey.podcastSmartPlaylists))
    }

    func testPrecomputedSummaryAvoidsRecomputingMembershipOnFifteenSecondPositionTicks() throws {
        let defaults = try makeDefaults()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let store = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { now }
        )

        store.save(PodcastSmartPlaylist(id: "pl-unplayed", name: "Unplayed", filter: .unplayed), now: now)
        store.save(PodcastSmartPlaylist(id: "pl-inprogress", name: "In Progress", filter: .inProgress), now: now)

        let artURL = URL(string: "https://example.com/show.jpg")!
        let show = makeShow(id: "show-1", title: "Daily News", artworkURL: artURL)
        let ep1 = makeEpisode(id: "ep-1", showID: "show-1", publishedAt: now, duration: 2700) // 45m
        let ep2 = makeEpisode(id: "ep-2", showID: "show-1", publishedAt: now.addingTimeInterval(60), duration: 1800) // 30m
        let episodesByShow = ["show-1": [ep2, ep1]]

        // Prime summaries with ep-1 already in progress at 60s (44m + 30m = 74m remaining).
        store.refreshSummaries(
            shows: [show],
            episodesByShow: episodesByShow,
            finishedIDs: [],
            positions: ["ep-1": 60],
            downloadedIDs: [],
            forceFullRecompute: true
        )
        XCTAssertEqual(store.membershipEvaluationCount, 2)
        XCTAssertEqual(store.summaryPublishCount, 1)
        XCTAssertEqual(store.summary(for: "pl-unplayed").episodeIDs, ["ep-2", "ep-1"])
        XCTAssertEqual(store.summary(for: "pl-unplayed").displayedRemainingMinutes, 74)
        XCTAssertEqual(store.summary(for: "pl-unplayed").previewArtworkURLs, [artURL])
        XCTAssertEqual(store.summary(for: "pl-inprogress").episodeIDs, ["ep-1"])
        XCTAssertEqual(store.resolvedEntries(for: "pl-unplayed").first?.show?.title, "Daily News")

        // 15-second autosave tick: remaining goes from 74m 00s -> 73m 45s (still displays 74 min).
        // Must NOT re-evaluate membership and must NOT publish an @Observable invalidation.
        store.refreshSummaries(
            shows: [show],
            episodesByShow: episodesByShow,
            finishedIDs: [],
            positions: ["ep-1": 75],
            downloadedIDs: [],
            forceFullRecompute: false
        )
        XCTAssertEqual(store.membershipEvaluationCount, 2)
        XCTAssertEqual(store.summaryPublishCount, 1)

        // Advance across a minute boundary (60s -> 180s, 74m -> 72m):
        // Still must NOT re-evaluate membership; only lightweight remaining update publishes.
        store.refreshSummaries(
            shows: [show],
            episodesByShow: episodesByShow,
            finishedIDs: [],
            positions: ["ep-1": 180],
            downloadedIDs: [],
            forceFullRecompute: false
        )
        XCTAssertEqual(store.membershipEvaluationCount, 2)
        XCTAssertEqual(store.summaryPublishCount, 2)
        XCTAssertEqual(store.summary(for: "pl-unplayed").displayedRemainingMinutes, 72)
        XCTAssertEqual(store.summary(for: "pl-inprogress").displayedRemainingMinutes, 42)

        // Untouched episode ep-2 starts playing: ONLY .inProgress playlist re-evaluates membership (2 -> 3).
        store.refreshSummaries(
            shows: [show],
            episodesByShow: episodesByShow,
            finishedIDs: [],
            positions: ["ep-1": 180, "ep-2": 30],
            downloadedIDs: [],
            forceFullRecompute: false
        )
        XCTAssertEqual(store.membershipEvaluationCount, 3)
        XCTAssertEqual(store.summary(for: "pl-inprogress").episodeIDs, ["ep-2", "ep-1"])

        // Marking ep-1 finished updates membership for both playlists.
        store.refreshSummaries(
            shows: [show],
            episodesByShow: episodesByShow,
            finishedIDs: ["ep-1"],
            positions: ["ep-2": 30],
            downloadedIDs: [],
            forceFullRecompute: false
        )
        XCTAssertEqual(store.summary(for: "pl-unplayed").episodeIDs, ["ep-2"])
        XCTAssertEqual(store.summary(for: "pl-inprogress").episodeIDs, ["ep-2"])
    }

    func testDownloadChangesReevaluateOnlyDownloadedPlaylists() throws {
        let store = PodcastSmartPlaylistStore(defaults: try makeDefaults(), syncsWithCloud: false)
        store.save(PodcastSmartPlaylist(id: "all", name: "All", filter: .unplayed))
        store.save(PodcastSmartPlaylist(id: "offline", name: "Offline", filter: .downloaded))
        let show = makeShow(id: "show", title: "Show")
        let episode = makeEpisode(id: "episode", showID: show.id, publishedAt: Date(), duration: 120)

        store.refreshSummaries(
            shows: [show], episodesByShow: [show.id: [episode]],
            finishedIDs: [], positions: [:], downloadedIDs: []
        )
        XCTAssertEqual(store.membershipEvaluationCount, 2)
        XCTAssertEqual(store.summary(for: "offline").episodeCount, 0)

        store.refreshSummaries(
            shows: [show], episodesByShow: [show.id: [episode]],
            finishedIDs: [], positions: [:], downloadedIDs: [episode.id]
        )
        XCTAssertEqual(store.membershipEvaluationCount, 3)
        XCTAssertEqual(store.summary(for: "offline").episodeIDs, [episode.id])
        XCTAssertEqual(store.summary(for: "all").episodeIDs, [episode.id])
    }

    func testLiveChangesCoalesceAndPublishUpdatedCounts() async throws {
        let notifications = NotificationCenter()
        let show = makeShow(id: "show", title: "Show")
        let episode = makeEpisode(id: "episode", showID: show.id, publishedAt: Date(), duration: 120)
        @MainActor final class Downloads { var ids: Set<String> = [] }
        let downloads = Downloads()
        var snapshotReads = 0
        let store = PodcastSmartPlaylistStore(
            defaults: try makeDefaults(),
            syncsWithCloud: false,
            observesLiveStores: true,
            notificationCenter: notifications,
            readLibrary: {
                snapshotReads += 1
                return PodcastSmartPlaylistLibrarySnapshot(
                    shows: [show], episodesByShow: [show.id: [episode]],
                    finishedIDs: [], positions: [:], downloadedIDs: downloads.ids
                )
            }
        )
        XCTAssertEqual(snapshotReads, 0)
        store.save(PodcastSmartPlaylist(id: "all", name: "All", filter: .unplayed))
        store.save(PodcastSmartPlaylist(id: "offline", name: "Offline", filter: .downloaded))
        let previousReads = snapshotReads
        let previousEvaluations = store.membershipEvaluationCount
        let changed = XCTNSNotificationExpectation(
            name: .primusePodcastSmartPlaylistsDidChange,
            object: store,
            notificationCenter: notifications
        )

        downloads.ids.insert(episode.id)
        for _ in 0..<10 {
            notifications.post(name: .primusePodcastDownloadsDidChange, object: nil)
            notifications.post(name: .primusePodcastsDidChange, object: nil)
        }
        XCTAssertEqual(snapshotReads, previousReads)
        let result = await XCTWaiter.fulfillment(of: [changed], timeout: 3)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(snapshotReads, previousReads + 1)
        XCTAssertEqual(store.membershipEvaluationCount, previousEvaluations + 2)
        XCTAssertEqual(store.summary(for: "offline").episodeIDs, [episode.id])
    }

    func testSmartPlaylistIntentQueryMatchesAndResolvesIsolatedStore() async throws {
        let defaults = try makeDefaults()
        let isolatedStore = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false
        )
        let playlistID = "intent-smart-pl-\(UUID().uuidString)"
        let playlist = PodcastSmartPlaylist(id: playlistID, name: "Morning Briefing", symbol: "sun.max")
        isolatedStore.save(playlist)

        // Verify shared store was never mutated.
        XCTAssertNil(PodcastSmartPlaylistStore.shared.playlist(id: playlistID))

        let query = PrimusePodcastSmartPlaylistQuery(store: isolatedStore)
        let matched = try await query.entities(matching: "Briefing")
        XCTAssertEqual(matched.map(\.id), [playlistID])

        let byID = try await query.entities(for: [playlistID])
        XCTAssertEqual(byID.map(\.name), ["Morning Briefing"])
        XCTAssertEqual(byID.map(\.symbol), ["sun.max"])

        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(suggested.map(\.id), [playlistID])
    }

    /// 第一次用到条数(播客页、车机)时不在主线程上同步整算:当场什么都不发布,后台算好后再发布。
    func testFirstSummaryRefreshIsComputedOffTheCallingTurn() async throws {
        let defaults = try makeDefaults()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let show = makeShow(id: "show-1", title: "Daily News")
        let episode = makeEpisode(id: "ep-1", showID: "show-1", publishedAt: now)
        let store = PodcastSmartPlaylistStore(
            defaults: defaults,
            syncsWithCloud: false,
            observesLiveStores: false,
            clock: { now },
            readLibrary: {
                PodcastSmartPlaylistLibrarySnapshot(
                    shows: [show], episodesByShow: ["show-1": [episode]],
                    finishedIDs: [], positions: [:], downloadedIDs: []
                )
            }
        )
        store.save(PodcastSmartPlaylist(id: "pl-unplayed", name: "Unplayed", filter: .unplayed), now: now)
        XCTAssertEqual(store.summaryPublishCount, 0)

        store.refreshSummariesIfNeeded()
        XCTAssertEqual(store.summaryPublishCount, 0)

        let deadline = Date().addingTimeInterval(5)
        while store.summaryPublishCount == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.summaryPublishCount, 1)
        XCTAssertEqual(store.summary(for: "pl-unplayed").episodeIDs, ["ep-1"])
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
