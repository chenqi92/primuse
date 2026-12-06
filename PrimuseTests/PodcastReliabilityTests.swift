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

    // MARK: - Intro / Outro

    func testLocalPodcastUsesSpokenWordIntroOutroAndRSSEpisodeDoesNot() throws {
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
        let expected = SpokenWordIntroOutro(introSeconds: 180, outroSeconds: 60)
        cleanups.append { SpokenWordIntroOutroPreferences.shared.set(nil, forBookID: bookID) }
        SpokenWordIntroOutroPreferences.shared.set(expected, forBookID: bookID)

        XCTAssertEqual(player.spokenWordIntroOutro(for: localPodcast), expected)

        let rssEpisode = Song(
            id: "podcast:\(UUID().uuidString)",
            title: "RSS Episode",
            albumTitle: "RSS Show",
            artistName: "Host",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "https://media.example.com/ep.mp3",
            sourceID: PodcastPlaybackSong.sourceID,
            genre: PodcastPlaybackSong.genre
        )
        XCTAssertNil(player.spokenWordIntroOutro(for: rssEpisode))
    }

    func testOutroSkipClearsHandledStateWhenUserSeeksBackBeforeOutro() throws {
        let player = try makePlayer()
        let song = Song(
            id: "outro-reset-\(UUID().uuidString)",
            title: "Chapter 1",
            albumTitle: "Book",
            artistName: "Author",
            duration: 1800,
            fileFormat: .mp3,
            filePath: "/tmp/chapter1.mp3",
            sourceID: "local-source",
            genre: "Audiobook"
        )
        cleanups.append {
            PodcastPlaybackState.shared.outroHandledEpisodeID = nil
            PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = nil
        }

        player.currentSong = song
        player.isPlaying = true
        player.duration = 1800
        player.currentTime = 1200
        PodcastPlaybackState.shared.outroHandledEpisodeID = song.id
        PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID = song.id

        var finishedCount = 0
        player.applyOutroSkipIfNeeded(
            for: song,
            skip: SpokenWordIntroOutro(introSeconds: 30, outroSeconds: 60),
            totalDuration: 1800,
            trigger: "spoken-word-outro"
        ) {
            finishedCount += 1
        }
        XCTAssertEqual(finishedCount, 0)
        XCTAssertNil(PodcastPlaybackState.shared.outroHandledEpisodeID)
        XCTAssertNil(PodcastPlaybackState.shared.positionSaveSuppressedEpisodeID)
    }

    // MARK: - Podcast & Spoken-Word KVS Catch-up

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

    // MARK: - Audiobookshelf Progress Sync

    func testServerProgressSyncCoordinatorAdoptsAudiobookshelfProgressByBoundedIDsAndProtectsPlayingItem() async throws {
        let defaults = try makeDefaults()
        let directory = makeDirectory()
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        var absSource = MusicSource(
            id: "abs-src-\(UUID().uuidString)",
            name: "My ABS",
            type: .audiobookshelf,
            host: "abs.example.com"
        )
        absSource.excludedServerLibraryIDs = ["excluded-lib"]

        let path1 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "1"), fileExtension: "m4b")
        let path2 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_2", kind: .file(ino: "2"), fileExtension: "m4b")
        let pathExcluded = AudiobookshelfAPIProtocol.trackPath(itemID: "li_3", kind: .episode(id: "ep_3"), fileExtension: "mp3")
        let id1 = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: path1))
        let id2 = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: path2))
        let idExcluded = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: pathExcluded))

        let song1 = Song(id: id1, title: "Book 1", duration: 3600, fileFormat: .m4a, filePath: path1, sourceID: absSource.id, genre: "Audiobook", serverLibraryID: "lib-main")
        let song2 = Song(id: id2, title: "Book 2", duration: 3600, fileFormat: .m4a, filePath: path2, sourceID: absSource.id, genre: "Audiobook", serverLibraryID: "lib-main")
        let songExcluded = Song(id: idExcluded, title: "Hidden Ep", duration: 1800, fileFormat: .mp3, filePath: pathExcluded, sourceID: absSource.id, genre: "Podcast", serverLibraryID: "excluded-lib")

        let allSongsByID = [id1: song1, id2: song2, idExcluded: songExcluded]
        var requestedIDBatches: [[String]] = []
        var adoptedIDs: [String] = []
        var finishCount = 0
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)

        let coordinator = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults,
            store: store,
            sources: { [absSource] },
            songs: { sourceID, ids in
                XCTAssertEqual(sourceID, absSource.id)
                requestedIDBatches.append(ids)
                return ids.compactMap { allSongsByID[$0] }
            },
            fetch: { _ in [] },
            fetchAudiobookshelf: { _ in
                [
                    ServerListeningProgress(songPath: path1, position: 420, duration: 3600, isFinished: false, updatedAt: stamp),
                    ServerListeningProgress(songPath: path2, position: 900, duration: 3600, isFinished: false, updatedAt: stamp),
                    ServerListeningProgress(songPath: pathExcluded, position: 300, duration: 1800, isFinished: false, updatedAt: stamp),
                ]
            },
            protectedSongID: { song2.id },
            didAdopt: { adoptedIDs.append($0.id) },
            didFinishAdopting: { finishCount += 1 }
        )

        XCTAssertTrue(coordinator.hasSources)
        await coordinator.refresh(manual: true)

        XCTAssertEqual(requestedIDBatches, [[id1, id2, idExcluded]])
        XCTAssertEqual(adoptedIDs, [song1.id])
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(store.position(forSongID: song1.id)?.position ?? -1, 420, accuracy: 0.5)
        XCTAssertNil(store.position(forSongID: song2.id))
        XCTAssertNil(store.position(forSongID: songExcluded.id))
    }

    func testAudiobookshelfSyncRecordsFailureAndSkipsCooldownWhenLibraryUnavailable() async throws {
        let defaults = try makeDefaults()
        let directory = makeDirectory()
        let store = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        let absSource = MusicSource(
            id: "abs-err-\(UUID().uuidString)",
            name: "ABS Error",
            type: .audiobookshelf,
            host: "abs.example.com"
        )
        let path1 = AudiobookshelfAPIProtocol.trackPath(itemID: "li_1", kind: .file(ino: "1"), fileExtension: "m4b")
        let id1 = try XCTUnwrap(AudiobookshelfAPIProtocol.songID(sourceID: absSource.id, trackPath: path1))
        let song1 = Song(id: id1, title: "Book 1", duration: 3600, fileFormat: .m4a, filePath: path1, sourceID: absSource.id, genre: "Audiobook")

        var libraryReady = false
        var shouldThrow = false
        var fetchCount = 0
        let stamp = Date(timeIntervalSince1970: 1_730_000_000)

        let coordinator = ServerSpokenWordProgressSyncCoordinator(
            defaults: defaults,
            store: store,
            sources: { [absSource] },
            songs: { _, ids in libraryReady ? [song1].filter { ids.contains($0.id) } : nil },
            fetch: { _ in [] },
            fetchAudiobookshelf: { _ in
                fetchCount += 1
                if shouldThrow { throw URLError(.cannotConnectToHost) }
                return [ServerListeningProgress(songPath: path1, position: 500, duration: 3600, isFinished: false, updatedAt: stamp)]
            },
            protectedSongID: { nil }
        )

        await coordinator.refresh()
        XCTAssertEqual(fetchCount, 1)
        XCTAssertNil(store.position(forSongID: song1.id))

        libraryReady = true
        await coordinator.refresh()
        XCTAssertEqual(fetchCount, 2, "Unanswered library round must not start cooldown")
        XCTAssertEqual(store.position(forSongID: song1.id)?.position ?? -1, 500, accuracy: 0.5)

        shouldThrow = true
        await coordinator.refresh(manual: true)
        XCTAssertTrue(coordinator.failedSourceIDs.contains(absSource.id))
    }

    // MARK: - Sleep Timer (Shake-to-Extend Default OFF + Wake-Up Smart Rewind)

    func testSleepTimerShakeToExtendDefaultsOffAndRespectsWindowAndCooldown() throws {
        let player = try makePlayer()
        let prevExists = UserDefaults.standard.object(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
        cleanups.append {
            player.cancelSleep()
            if let prevExists {
                UserDefaults.standard.set(prevExists, forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            }
            SleepTimerShakeExtender.shared.resetCooldownForTesting()
        }
        UserDefaults.standard.removeObject(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
        SleepTimerShakeExtender.shared.resetCooldownForTesting()

        XCTAssertFalse(player.sleepTimerShakeToExtend, "Shake-to-extend must stay OFF by default")

        let now = Date()
        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now), "Shake must do nothing while disabled")

        player.sleepTimerShakeToExtend = true
        player.scheduleSleep(until: now.addingTimeInterval(20 * 60))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now))

        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertTrue(player.handleSleepTimerShakeExtension(now: now))
        let extendedEnd = try XCTUnwrap(player.sleepTimerEndDate)
        XCTAssertGreaterThan(extendedEnd.timeIntervalSince(now), 14 * 60)

        player.scheduleSleep(until: now.addingTimeInterval(45))
        XCTAssertFalse(player.handleSleepTimerShakeExtension(now: now.addingTimeInterval(1)))
    }

    /// 摇一摇的传感器只在定时最后 5 分钟、正在播放时开:更早的先等着,暂停、取消、关开关、摇一下延长到窗口之外
    /// 都关掉,继续播放时回到窗口里再开。模拟器没有传感器,这里看判下来的结果(`SleepTimerShakeExtender.listening`)。
    func testSleepTimerShakeSensorListensOnlyInTheClosingWindowWhilePlaying() throws {
        let player = try makePlayer()
        let extender = SleepTimerShakeExtender.shared
        let prevExists = UserDefaults.standard.object(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
        cleanups.append {
            player.cancelSleep()
            player.isPlaying = false
            if let prevExists {
                UserDefaults.standard.set(prevExists, forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SleepTimerShakeExtendPolicy.preferenceKey)
            }
            SleepTimerShakeExtender.shared.resetCooldownForTesting()
        }
        SleepTimerShakeExtender.shared.resetCooldownForTesting()

        player.sleepTimerShakeToExtend = true
        player.isPlaying = true
        #if os(iOS)
        player.scheduleSleep(until: Date().addingTimeInterval(20 * 60))
        guard case .waiting(let delay) = extender.listening else {
            return XCTFail("a 20-minute timer waits for its last 5 minutes, got \(extender.listening)")
        }
        XCTAssertEqual(delay, 15 * 60, accuracy: 5)

        player.scheduleSleep(until: Date().addingTimeInterval(4 * 60))
        XCTAssertEqual(extender.listening, .listening)
        player.isPlaying = false
        XCTAssertEqual(extender.listening, .off, "paused: the sensor is off")
        player.isPlaying = true
        XCTAssertEqual(extender.listening, .listening, "resumed inside the window: on again")

        XCTAssertTrue(player.handleSleepTimerShakeExtension())
        guard case .waiting = extender.listening else {
            return XCTFail("a shake that extends past the window turns the sensor off, got \(extender.listening)")
        }

        player.scheduleSleep(until: Date().addingTimeInterval(60))
        XCTAssertEqual(extender.listening, .listening)
        player.cancelSleep()
        XCTAssertEqual(extender.listening, .off, "cancelled")

        player.scheduleSleep(until: Date().addingTimeInterval(60))
        XCTAssertEqual(extender.listening, .listening)
        player.sleepTimerShakeToExtend = false
        XCTAssertEqual(extender.listening, .off, "switched off")
        #else
        // Mac 没有运动传感器,也不给这个开关:定时排在哪儿,传感器都一直关着。
        for minutes in [20.0, 4, 1] {
            player.scheduleSleep(until: Date().addingTimeInterval(minutes * 60))
            XCTAssertEqual(extender.listening, .off, "no motion sensor on Mac (\(minutes) min)")
        }
        #endif
    }

    func testSleepWakeAutoRewindRewindsSpokenWordOnImmediateResumeAndClearsAfterManualSeek() throws {
        let player = try makePlayer()
        cleanups.append {
            PodcastPlaybackState.shared.sleepTimerPausedSongID = nil
        }

        player.playbackSettings.spokenWordSmartRewindEnabled = true
        player.playbackSettings.spokenWordSmartRewindLimitSeconds = 60

        let song = Song(
            id: "sleep-wake-\(UUID().uuidString)",
            title: "Chapter 1",
            albumTitle: "Audiobook",
            artistName: "Author",
            duration: 1800,
            fileFormat: .m4a,
            filePath: "/tmp/sleep-wake.m4b",
            sourceID: "local-test",
            genre: "Audiobook"
        )
        player.currentSong = song
        player.currentItemIsSpokenWord = true
        player.isPlaying = false
        player.isAtTrackEnd = false
        player.spokenWordStoppedAt = (song.id, Date())

        PodcastPlaybackState.shared.sleepTimerPausedSongID = nil
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: song, from: 600, seeksInPlace: false))

        PodcastPlaybackState.shared.sleepTimerPausedSongID = song.id
        let target = try XCTUnwrap(player.spokenWordSmartRewindTarget(for: song, from: 600, seeksInPlace: false))
        XCTAssertEqual(target, 570, accuracy: 0.5)

        player.currentTime = 600
        player.noteSpokenWordSeekWhilePaused(to: 750, isRecovery: false)
        XCTAssertNil(PodcastPlaybackState.shared.sleepTimerPausedSongID)
        XCTAssertNil(player.spokenWordSmartRewindTarget(for: song, from: 750, seeksInPlace: false))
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
