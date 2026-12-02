import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class PodcastReliabilityTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "podcast-reliability-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("podcast-reliability-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makePlayer() throws -> AudioPlayerService {
        let directory = makeDirectory()
        let defaults = try makeDefaults()
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            library: nil,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Podcast reliability tests must not activate audio") }
        )
        let modes = ListeningPlayModeStore.shared.ledger
        let persistence = player.playbackSessionPersistence
        cleanups.append {
            player.currentSong = nil
            player.stop()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        return player
    }

    func testSpokenWordCompletionRevisionBumpsOnFinishAndClearNotOnAutosave() {
        let directory = makeDirectory()
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        let songID = "podcast:\(UUID().uuidString)"

        let initial = store.completionRevision
        store.rememberPosition(120, duration: 1800, forSongID: songID)
        XCTAssertEqual(store.completionRevision, initial, "Mid-episode autosaves must not trigger download purge")

        store.markFinished(true, songIDs: [songID])
        let afterFinish = store.completionRevision
        XCTAssertGreaterThan(afterFinish, initial)

        store.markFinished(false, songIDs: [songID])
        let afterUnfinish = store.completionRevision
        XCTAssertGreaterThan(afterUnfinish, afterFinish)

        store.rememberPosition(300, duration: 1800, forSongID: songID)
        XCTAssertEqual(store.completionRevision, afterUnfinish)

        store.clearPosition(forSongID: songID)
        XCTAssertGreaterThan(store.completionRevision, afterUnfinish)
    }

    func testAirPlaySampleBufferBackendDisabledWhenVoiceBoostActive() throws {
        let player = try makePlayer()
        let episode = Song(
            id: "podcast:\(UUID().uuidString)",
            title: "Episode 1",
            albumTitle: "Show",
            artistName: "Host",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "https://media.example.com/ep1.mp3",
            sourceID: PodcastPlaybackSong.sourceID,
            genre: PodcastPlaybackSong.genre
        )
        let previousEQ = player.equalizerService.isEnabled
        let previousFX = player.audioEffectsService.effectChainEnabled
        cleanups.append {
            player.equalizerService.isEnabled = previousEQ
            player.audioEffectsService.effectChainEnabled = previousFX
        }
        player.equalizerService.isEnabled = false
        player.audioEffectsService.effectChainEnabled = false
        player.playbackSettings.spatialAudioEnabled = false
        player.playbackSettings.crossfadeEnabled = false
        player.playbackSettings.spokenWordVoiceBoostEnabled = false

        XCTAssertTrue(player.shouldUseAirPlaySampleBufferBackend(for: episode, isAirPlayOutput: true))

        player.playbackSettings.spokenWordVoiceBoostEnabled = true
        XCTAssertFalse(
            player.shouldUseAirPlaySampleBufferBackend(for: episode, isAirPlayOutput: true),
            "AirPlay 2 must route through AVAudioEngine when Voice Boost is active"
        )
    }

    func testSpokenWordToSpokenWordTrackChangeReappliesPerBookRate() throws {
        let player = try makePlayer()
        let bookA = Song(
            id: "local-book-a-\(UUID().uuidString)",
            title: "Episode A",
            albumTitle: "Show Alpha \(UUID().uuidString)",
            artistName: "Host Alpha",
            albumArtistName: "Host Alpha",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "/Books/Alpha/01.mp3",
            sourceID: "local-source",
            genre: "Audiobook"
        )
        let bookB = Song(
            id: "local-book-b-\(UUID().uuidString)",
            title: "Episode B",
            albumTitle: "Show Beta \(UUID().uuidString)",
            artistName: "Host Beta",
            albumArtistName: "Host Beta",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "/Books/Beta/01.mp3",
            sourceID: "local-source",
            genre: "Audiobook"
        )
        let bookAID = player.spokenWordBookID(for: bookA)
        let bookBID = player.spokenWordBookID(for: bookB)
        cleanups.append {
            SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookAID)
            SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookBID)
        }
        player.playbackSettings.spokenWordPlaybackRate = 1.0
        SpokenWordStore.shared.setPlaybackRate(1.25, forBookID: bookAID)
        SpokenWordStore.shared.setPlaybackRate(1.75, forBookID: bookBID)

        player.currentSong = bookA
        player.handleSpokenWordItemChange(to: bookA)
        XCTAssertEqual(player.audioEngine.playbackRate, 1.25, accuracy: 0.001)

        player.currentSong = bookB
        player.handleSpokenWordItemChange(to: bookB)
        XCTAssertEqual(player.audioEngine.playbackRate, 1.75, accuracy: 0.001)
    }

    func testLocalPodcastUsesSpokenWordIntroOutro() throws {
        let player = try makePlayer()
        let localPodcast = Song(
            id: "local-podcast-\(UUID().uuidString)",
            title: "Episode 1",
            albumTitle: "Local Show \(UUID().uuidString)",
            artistName: "Creator",
            albumArtistName: "Creator",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "/Podcasts/LocalShow/01.mp3",
            sourceID: "local-source",
            genre: "Podcast"
        )
        let bookID = player.spokenWordBookID(for: localPodcast)
        let expected = SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 15)
        cleanups.append { SpokenWordIntroOutroPreferences.shared.set(nil, forBookID: bookID) }
        SpokenWordIntroOutroPreferences.shared.set(expected, forBookID: bookID)

        XCTAssertEqual(player.spokenWordIntroOutro(for: localPodcast), expected)
    }

    func testPodcastStoreApplyBumpsDefinitionModifiedAtOnFeedMove() async throws {
        let defaults = try makeDefaults()
        let directory = makeDirectory()
        let oldURL = URL(string: "https://old.example.com/rss.xml")!
        let newURL = URL(string: "https://new.example.com/rss.xml")!
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let initialFeed = PodcastFeed(title: "Moved Show", items: [
            PodcastFeedItem(guid: "ep1", title: "Ep 1", publishedAt: t0, enclosureURL: URL(string: "https://media.example.com/1.mp3"))
        ])
        let subscribed = PodcastFeedMerge.subscribe(feed: initialFeed, feedURL: oldURL, now: t0)
        struct SeedLibrary: Encodable { var shows: [PodcastShow]; var removed: [String: Date] }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(SeedLibrary(shows: [subscribed.show], removed: [:]))
        try data.write(to: directory.appendingPathComponent("shows.json"))

        let store = PodcastStore(defaults: defaults, directory: directory)
        store.loadIfNeeded()
        for _ in 0..<50 where !store.isLoaded {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.subscribedShows.first?.definitionModifiedAt, t0)

        var movedFeed = initialFeed
        movedFeed.newFeedURL = newURL
        let mergedMove = PodcastFeedMerge.refresh(
            show: subscribed.show,
            existing: subscribed.episodes,
            feed: movedFeed,
            now: t0.addingTimeInterval(60)
        )
        store.apply(mergedMove, etag: "\"v2\"", lastModified: nil, upgradedURL: newURL)

        let updated = try XCTUnwrap(store.subscribedShows.first)
        XCTAssertEqual(updated.feedURL, newURL)
        XCTAssertEqual(updated.id, subscribed.show.id)
        XCTAssertGreaterThan(updated.definitionModifiedAt, t0)
    }

    func testCloudKVSMergingRegistrationPullsRemoteChangesEvenWhenLocalRevisionIsNewer() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: CloudSyncChannel.masterDefaultsKey)
        defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)
        let key = "primuse_podcast_merging_test_\(UUID().uuidString)"
        let remoteStore = InMemoryCloudKVSStore()
        let sync = CloudKVSSync(store: remoteStore, defaults: defaults, observing: nil)

        var reloadCount = 0
        sync.registerMerging(key: key) { reloadCount += 1 }
        defaults.set(false, forKey: CloudSyncChannel.settings.defaultsKey)
        defaults.set("local-copy", forKey: key)
        sync.markChanged(key: key)

        remoteStore.set("remote-copy", forKey: key)
        remoteStore.set(10.0, forKey: "\(key)__updatedAt")
        remoteStore.set("other-device", forKey: "\(key)__writerID")
        defaults.set(true, forKey: CloudSyncChannel.settings.defaultsKey)

        let result = sync.catchUp()
        XCTAssertEqual(result.pulled, 1)
        XCTAssertEqual(result.pushed, 0)
        XCTAssertGreaterThanOrEqual(reloadCount, 1)
        XCTAssertEqual(defaults.string(forKey: key), "remote-copy")
    }

    func testPodcastSmartPlaylistStorePersistsMergesAndDeletesWithoutResurrection() throws {
        let defaults = try makeDefaults()
        let store = PodcastSmartPlaylistStore(defaults: defaults, syncsWithCloud: false)
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        let commute = PodcastSmartPlaylist(
            id: "pl-commute",
            name: "Commute",
            symbol: "car",
            priorityShowIDs: ["show-news"],
            filter: .unplayed,
            sort: .shortestFirst,
            maxDurationMinutes: 30
        )
        store.save(commute, now: t1)
        XCTAssertEqual(store.playlists.map(\.id), ["pl-commute"])

        let reloaded = PodcastSmartPlaylistStore(defaults: defaults, syncsWithCloud: false)
        XCTAssertEqual(reloaded.playlist(id: "pl-commute")?.maxDurationMinutes, 30)

        store.delete(id: "pl-commute", now: t2)
        XCTAssertTrue(store.playlists.isEmpty)

        // Simulate older remote device pushing pre-delete copy + a brand-new playlist.
        let remoteDoc = PodcastSmartPlaylistDocument(items: [
            PodcastSmartPlaylist(id: "pl-commute", name: "Commute Old", updatedAt: t1, isDeleted: false),
            PodcastSmartPlaylist(id: "pl-deep", name: "Deep Dives", updatedAt: t2, isDeleted: false),
        ])
        defaults.set(remoteDoc.encoded(), forKey: CloudKVSKey.podcastSmartPlaylists)
        store.mergeFromCloud()
        XCTAssertEqual(store.playlists.map(\.id), ["pl-deep"])
    }
}

private final class InMemoryCloudKVSStore: CloudKeyValueStore, @unchecked Sendable {
    var dictionaryRepresentation: [String: Any] = [:]
    func object(forKey key: String) -> Any? { dictionaryRepresentation[key] }
    func set(_ value: Any?, forKey key: String) { dictionaryRepresentation[key] = value }
    func removeObject(forKey key: String) { dictionaryRepresentation.removeValue(forKey: key) }
    func double(forKey key: String) -> Double { (dictionaryRepresentation[key] as? NSNumber)?.doubleValue ?? 0 }
    func string(forKey key: String) -> String? { dictionaryRepresentation[key] as? String }
    @discardableResult func synchronize() -> Bool { true }
}
