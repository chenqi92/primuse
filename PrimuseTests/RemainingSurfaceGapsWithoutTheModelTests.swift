import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// U13:剩余界面、Siri 与播放面(`PlayerMoreMenu` 相似浮层、`AIRecommendationLibraryView` / `AISongDiscoveryView`、
/// Mac 歌曲页页头动作、首轮同步 `ShuffleWeighting` 服务器播放次数预热、Siri 播客起播计划与分流)在三种曲库状态下
/// (`loaded`、`released`、`never-loaded`)的一致性,以及目录答不了时的占用退路(「答不了绝不当成没有」)。
@MainActor
final class RemainingSurfaceGapsWithoutTheModelTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        AppServices.siriPodcastCatalogRefusesForTesting = false
        AppServices.siriPodcastHoldTimeout = .seconds(8)
        AppServices.siriPodcastCatalogWaitTimeout = .seconds(8)
        AudioPlayerService.queueRequestCatalogRefusesForTesting = false
        AudioPlayerService.queueRequestHoldTimeout = .seconds(60)
        SongListHeaderSongs.catalogRefusesForTesting = false
        SongDiscoveryLibraryRows.catalogRefusesForTesting = false
        SongDiscoveryLibraryRows.catalogStreamFailsForTesting = false
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        MusicLibrary.songModelHoldRequestsForTesting = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures & Helpers

    private struct PersistedPodcastLibrary: Codable {
        var shows: [PodcastShow]
        var removed: [String: Date]?
    }

    private func makePlayer(_ library: MusicLibrary, _ name: String) throws -> AudioPlayerService {
        let suite = "u13-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let sessionDirectory = directory.appendingPathComponent("\(name)-player", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        let musicMemory = MusicSessionMemoryStore(
            defaults: defaults, url: sessionDirectory.appendingPathComponent("music-memory.json")
        )
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: sessionDirectory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: musicMemory,
            queueBookmarkStore: QueueBookmarkStore(directory: sessionDirectory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("U13 unit tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off
        return player
    }

    private func makePodcastStore(_ name: String) async throws -> (
        store: PodcastStore, rssShow: PodcastShow, rssEpisodes: [PodcastEpisode]
    ) {
        let suite = "u13-pod-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let storeDir = directory.appendingPathComponent("\(name)-podcasts", isDirectory: true)
        let episodesDir = storeDir.appendingPathComponent("Episodes", isDirectory: true)
        try FileManager.default.createDirectory(at: episodesDir, withIntermediateDirectories: true)

        let feedURL = try XCTUnwrap(URL(string: "https://example.com/podcasts/morning-news.xml"))
        let parsed = PodcastFeed(
            title: "Morning News",
            author: "Newsroom",
            summary: "Daily briefing",
            isSerial: false,
            items: (1...3).map { index in
                PodcastFeedItem(
                    guid: "rss-guid-\(index)",
                    title: "Briefing \(index)",
                    publishedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index * 86_400)),
                    duration: 900,
                    enclosureURL: URL(string: "https://example.com/podcasts/ep-\(index).mp3")!,
                    enclosureType: "audio/mpeg",
                    enclosureLength: 1_000_000,
                    season: 1,
                    number: index
                )
            }
        )
        let subscribed = PodcastFeedMerge.subscribe(
            feed: parsed,
            feedURL: feedURL,
            now: Date(timeIntervalSince1970: 1_750_500_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(PersistedPodcastLibrary(shows: [subscribed.show], removed: [:]))
            .write(to: storeDir.appendingPathComponent("shows.json"))
        let episodesURL = episodesDir.appendingPathComponent(PodcastIdentity.digest(subscribed.show.id) + ".json")
        try encoder.encode(subscribed.episodes).write(to: episodesURL)

        let store = PodcastStore(defaults: defaults, directory: storeDir)
        store.loadIfNeeded()
        for _ in 0..<200 where !store.isLoaded {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(store.isLoaded)
        return (store, subscribed.show, subscribed.episodes)
    }

    private static func podcastSongsFixture(_ prefix: String) -> [Song] {
        var episodes: [Song] = []
        for index in 1...3 {
            var song = Song(
                id: "\(prefix)-daily-\(index)",
                title: "Daily Episode \(index)",
                albumTitle: "Daily Show",
                artistName: "Host",
                trackNumber: index,
                duration: 1_800,
                fileFormat: .mp3,
                filePath: "/Podcasts/Daily/\(index).mp3",
                sourceID: Self.sourceA,
                genre: "Podcast"
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_710_000_000 + Double(index * 3_600))
            episodes.append(song)
        }
        // 同节目下的不可播放单集与停用源单集,外加同名标题的有声书章节。
        var broken = Song(
            id: "\(prefix)-daily-broken",
            title: "Daily Broken",
            albumTitle: "Daily Show",
            artistName: "Host",
            trackNumber: 4,
            duration: 0,
            fileFormat: .mp3,
            filePath: "",
            sourceID: Self.sourceA,
            genre: "Podcast"
        )
        broken.dateAdded = Date(timeIntervalSince1970: 1_710_020_000)
        episodes.append(broken)

        var hidden = Song(
            id: "\(prefix)-daily-hidden",
            title: "Daily Hidden",
            albumTitle: "Daily Show",
            artistName: "Host",
            trackNumber: 5,
            duration: 1_200,
            fileFormat: .mp3,
            filePath: "/Podcasts/Daily/5.mp3",
            sourceID: Self.sourceB,
            genre: "Podcast"
        )
        hidden.dateAdded = Date(timeIntervalSince1970: 1_710_030_000)
        episodes.append(hidden)

        for index in 1...2 {
            var archived = Song(
                id: "\(prefix)-arch-\(index)",
                title: "Archive Episode \(index)",
                albumTitle: "Archive Cast",
                artistName: "Curator",
                trackNumber: index,
                duration: 1_500,
                fileFormat: .mp3,
                filePath: "/Podcasts/Archive/\(index).mp3",
                sourceID: Self.sourceA,
                genre: "Podcast"
            )
            archived.dateAdded = Date(timeIntervalSince1970: 1_710_100_000 + Double(index * 3_600))
            episodes.append(archived)
        }

        var collidingBook = Song(
            id: "\(prefix)-book-collide",
            title: "Book Chapter 1",
            albumTitle: "Daily Show",
            artistName: "Host",
            trackNumber: 1,
            duration: 2_400,
            fileFormat: .m4a,
            filePath: "/Audiobooks/Daily Show/01.m4b",
            sourceID: Self.sourceA,
            genre: "Audiobook"
        )
        collidingBook.dateAdded = Date(timeIntervalSince1970: 1_710_200_000)
        episodes.append(collidingBook)
        return episodes
    }

    private static func musicScaleFixture(_ prefix: String, count: Int) -> [Song] {
        let artists = ["Ada", "Ben", "Cleo", "Various Artists", "", "Dee", "Eli", "Fay"]
        let genres = ["Rock", "Jazz", "Pop", "Electronic"]
        return (0..<count).map { n in
            var song = Song(
                id: "\(prefix)-m\(n)",
                title: "Track \(n)",
                albumTitle: "Album \(n % 35)",
                artistName: artists[n % artists.count],
                trackNumber: n / 35 + 1,
                duration: 160 + Double(n % 180),
                fileFormat: .flac,
                filePath: "Music/Album \(n % 35)/\(n).flac",
                sourceID: Self.sourceA,
                genre: genres[n % genres.count],
                year: 1995 + (n % 28),
                coverArtFileName: n.isMultiple(of: 4) ? "cover-\(n % 12).jpg" : nil
            )
            song.serverPlayCount = n.isMultiple(of: 6) ? (n % 19) + 1 : nil
            song.dateAdded = Date(timeIntervalSince1970: 1_705_000_000 + Double(n))
            if n % 397 == 5 {
                song.duration = 0
                song.filePath = ""
            }
            return song
        }
    }

    // MARK: - 1. Siri Podcast Play Plans & Resolution (Three States + Hold Fallback)

    func testSiriPodcastPlayPlansAndResolutionMatchLoadedAcrossAllThreeStates() async throws {
        let prefix = "u13-siri"
        let songs = Self.fixture(prefix: prefix) + Self.podcastSongsFixture(prefix)
        let (source, storage) = try await launchFixture(prefix, songs: songs)
        let dailyShowID = try XCTUnwrap(source.localPodcastBookIDs["\(prefix)-daily-1"])
        let archiveShowID = try XCTUnwrap(source.localPodcastBookIDs["\(prefix)-arch-1"])
        let siriDailyID = "library-show:\(dailyShowID)"

        let (podcastStore, rssShow, rssEpisodes) = try await makePodcastStore(prefix)
        let settingsSuite = "u13-show-settings-\(UUID().uuidString)"
        let settingsDefaults = try XCTUnwrap(UserDefaults(suiteName: settingsSuite))
        defer { settingsDefaults.removePersistentDomain(forName: settingsSuite) }
        let settingsStore = LocalPodcastShowSettingsStore(defaults: settingsDefaults)
        settingsStore.update(dailyShowID) { $0.order = .oldestFirst }

        let radioItems = [SiriNamedMediaItem(id: "radio-daily", name: "Daily Live FM")]

        let copyLoaded = try copyOfDirectory(storage, "\(prefix)-loaded")
        let copyReleased = try copyOfDirectory(storage, "\(prefix)-released")
        let copyNeverLoaded = try copyOfDirectory(storage, "\(prefix)-unloaded")

        let loaded = await launch(copyLoaded, unloaded: false)
        let released = await launch(copyReleased, unloaded: false)
        let neverLoaded = await launch(copyNeverLoaded, unloaded: true)
        XCTAssertTrue(loaded.isReady)
        await released.waitForCatalogMirror()
        let releasedBefore = try await releaseForReal(released)
        XCTAssertEqual(neverLoaded.songModelLaunch, "unloaded")
        XCTAssertFalse(neverLoaded.isReady)

        MusicLibrary.songModelHoldRequestsForTesting = []

        func evaluateAll(_ library: MusicLibrary, tag: String) async throws -> [String: SiriPodcastPlayResolution] {
            var outcomes: [String: SiriPodcastPlayResolution] = [:]

            // 情形 A:本机单集最近听过(归档节目的单集更新但应跳过),续播应命中 `Daily Show` 第 2 集并按旧到新接第 3 集。
            let localProgress = SpokenWordStore(
                storeURL: directory.appendingPathComponent("progress-local-\(tag).json")
            )
            localProgress.setArchived(true, bookIDs: [archiveShowID])
            localProgress.rememberPosition(120, duration: 900, forSongID: rssEpisodes[0].id)
            try await Task.sleep(for: .milliseconds(5))
            localProgress.rememberPosition(400, duration: 1_800, forSongID: "\(prefix)-daily-2")
            try await Task.sleep(for: .milliseconds(5))
            localProgress.rememberPosition(200, duration: 1_500, forSongID: "\(prefix)-arch-1")

            outcomes["inProgress-localWins"] = await AppServices.resolveSiriPodcastForPlay(
                query: nil, identifiers: [], library: library,
                podcastStore: podcastStore, progress: localProgress, settingsStore: settingsStore,
                radioItems: radioItems
            )
            outcomes["named-localShow"] = await AppServices.resolveSiriPodcastForPlay(
                query: "Daily Show", identifiers: [], library: library,
                podcastStore: podcastStore, progress: localProgress, settingsStore: settingsStore,
                radioItems: radioItems
            )
            outcomes["id-localShow"] = await AppServices.resolveSiriPodcastForPlay(
                query: nil,
                identifiers: [SiriMediaIdentifier.namespaced(siriDailyID, as: "podcastshow")],
                library: library,
                podcastStore: podcastStore, progress: localProgress, settingsStore: settingsStore,
                radioItems: radioItems
            )
            outcomes["named-rssShow"] = await AppServices.resolveSiriPodcastForPlay(
                query: rssShow.title, identifiers: [], library: library,
                podcastStore: podcastStore, progress: localProgress, settingsStore: settingsStore,
                radioItems: radioItems
            )
            outcomes["named-strongRadio"] = await AppServices.resolveSiriPodcastForPlay(
                query: "Daily Live FM", identifiers: [], library: library,
                podcastStore: podcastStore, progress: localProgress, settingsStore: settingsStore,
                radioItems: radioItems
            )
            outcomes["named-weakUnknown"] = await AppServices.resolveSiriPodcastForPlay(
                query: "Nonexistent Podcast XYZ", identifiers: [], library: library,
                podcastStore: podcastStore, progress: localProgress, settingsStore: settingsStore,
                radioItems: radioItems
            )

            // 情形 B:订阅单集比本机单集更新,续播应命中订阅单集。
            let rssProgress = SpokenWordStore(
                storeURL: directory.appendingPathComponent("progress-rss-\(tag).json")
            )
            rssProgress.rememberPosition(300, duration: 1_800, forSongID: "\(prefix)-daily-1")
            try await Task.sleep(for: .milliseconds(5))
            rssProgress.rememberPosition(180, duration: 900, forSongID: rssEpisodes[1].id)
            if let rssPlan = await AppServices.podcastPlanForInProgressEpisodeAnswering(
                library: library, podcastStore: podcastStore, progress: rssProgress, settingsStore: settingsStore
            ) {
                outcomes["inProgress-rssWins"] = .podcast(rssPlan)
            } else {
                outcomes["inProgress-rssWins"] = .none
            }
            return outcomes
        }

        let loadedAnswers = try await evaluateAll(loaded, tag: "loaded")
        guard case .podcast(let localWinPlan)? = loadedAnswers["inProgress-localWins"],
              case .library(let localWinQueue) = localWinPlan.playback else {
            return XCTFail("Expected local podcast resume plan on loaded library")
        }
        XCTAssertEqual(localWinQueue.map(\.id), ["\(prefix)-daily-2", "\(prefix)-daily-3"])
        XCTAssertEqual(loadedAnswers["named-strongRadio"], .tryRadio)
        XCTAssertEqual(loadedAnswers["named-weakUnknown"], SiriPodcastPlayResolution.none)

        let releasedAnswers = try await evaluateAll(released, tag: "released")
        let neverLoadedAnswers = try await evaluateAll(neverLoaded, tag: "neverLoaded")

        XCTAssertEqual(releasedAnswers, loadedAnswers, "released Siri podcast plans must match loaded")
        XCTAssertEqual(neverLoadedAnswers, loadedAnswers, "never-loaded Siri podcast plans must match loaded")
        assertNoLoadAndNoArrayRead(released, since: releasedBefore, "Siri podcast plans while released")
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.loads, 0, "no load on never-loaded Siri podcast plans")
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.arrayReadsWhileUnloaded, 0)
        XCTAssertEqual(songModelHolds(of: released), [])
        XCTAssertEqual(songModelHolds(of: neverLoaded), [])
    }

    func testSiriPodcastPlayPlansTakeOneTimedHoldWhenCatalogCannotAnswer() async throws {
        let prefix = "u13-siri-hold"
        let songs = Self.fixture(prefix: prefix) + Self.podcastSongsFixture(prefix)
        let (library, _) = try makeLaunchedTwin(prefix, songs: songs)
        await assertShadowMatches(library, "fixture")
        let dailyShowID = try XCTUnwrap(library.localPodcastBookIDs["\(prefix)-daily-1"])
        let (podcastStore, rssShow, rssEpisodes) = try await makePodcastStore(prefix)
        let progress = SpokenWordStore(storeURL: directory.appendingPathComponent("hold-progress.json"))
        progress.rememberPosition(250, duration: 1_800, forSongID: "\(prefix)-daily-2")

        let expectedShowPlan = AppServices.libraryPodcastPlan(
            showID: dailyShowID, in: library, progress: progress
        )
        let expectedResumePlan = AppServices.podcastPlanForInProgressEpisode(
            in: library, podcastStore: podcastStore, progress: progress
        )
        XCTAssertNotNil(expectedShowPlan)
        XCTAssertNotNil(expectedResumePlan)

        let before = try await releaseForReal(library)
        MusicLibrary.songModelHoldRequestsForTesting = []
        AppServices.siriPodcastCatalogRefusesForTesting = true

        // 纯订阅节目起播与纯订阅进度不依赖曲库目录:即使目录拒绝也不占用、不装模型。
        let rssOnlyProgress = SpokenWordStore(storeURL: directory.appendingPathComponent("rss-only-progress.json"))
        rssOnlyProgress.rememberPosition(90, duration: 900, forSongID: rssEpisodes[0].id)
        let rssPlan = await AppServices.podcastPlanForIntentAnswering(
            showID: rssShow.id, library: library, podcastStore: podcastStore, progress: rssOnlyProgress
        )
        let rssResume = await AppServices.podcastPlanForInProgressEpisodeAnswering(
            library: library, podcastStore: podcastStore, progress: rssOnlyProgress
        )
        XCTAssertNotNil(rssPlan)
        XCTAssertNotNil(rssResume)
        assertNoLoadAndNoArrayRead(library, since: before, "RSS-only Siri podcast while catalog refuses")
        XCTAssertEqual(songModelHolds(of: library), [])

        // 点名本机节目:目录答不了时占用一次 `.userAction` 把模型装回来并给出相同计划。
        let resolvedShow = await AppServices.resolveSiriPodcastForPlay(
            query: "Daily Show", identifiers: [], library: library,
            podcastStore: podcastStore, progress: progress, radioItems: []
        )
        XCTAssertEqual(resolvedShow, expectedShowPlan.map(SiriPodcastPlayResolution.podcast))
        XCTAssertEqual(songModelHolds(of: library), [.userAction])

        // 再次真放掉后测未点名续播:同样只走一次 `.userAction` 占用并给出相同计划。
        _ = try await releaseForReal(library)
        MusicLibrary.songModelHoldRequestsForTesting = []
        let resolvedResume = await AppServices.podcastPlanForInProgressEpisodeAnswering(
            library: library, podcastStore: podcastStore, progress: progress
        )
        XCTAssertEqual(resolvedResume, expectedResumePlan)
        XCTAssertEqual(songModelHolds(of: library), [.userAction])
    }

    // MARK: - 2. Initial Synchronous ShuffleWeighting Server-Count Warm

    func testInitialSynchronousShuffleWeightingUsesWarmedCatalogServerCountsOnFirstTap() async throws {
        let prefix = "u13-shuf"
        let songs = Self.fixture(prefix: prefix) + Self.musicScaleFixture(prefix, count: 180)
        let (source, storage) = try await launchFixture(prefix, songs: songs)
        let smallList = Array(source.musicSongs.prefix(28))
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("u13-shuffle-history.json"))
        history.record(
            song: smallList[0],
            startedAt: Date(timeIntervalSince1970: 1_800_000_100),
            listenedSec: 150
        )

        // 先在参照库上算出装着模型时的标准答案,随后把 `ShufflePlayCountStore.shared` 彻底清空。
        var loadedOrders: [ShufflePreference: [String]] = [:]
        let store = ShufflePlayCountStore.shared
        for preference in [ShufflePreference.frequentSongs, .rareSongs, .frequentArtists, .rareArtists] {
            var rng = QueueRequestRandom()
            QueueRequestRandom.seedForTesting = 0x1357_2468
            rng = QueueRequestRandom()
            let weighting = try XCTUnwrap(store.weighting(for: preference, library: source))
            loadedOrders[preference] = weighting.shuffled(smallList, song: { $0 }, using: &rng).map(\.id)
        }
        QueueRequestRandom.seedForTesting = nil

        // (a) 装着模型启动后从未调过 `weighting`,直接真放掉:自动挂钩预热完成后,第一次同步调用即与参照库逐首一致。
        let copyReleased = try copyOfDirectory(storage, "\(prefix)-released")
        store.resetForTesting()
        let released = await launch(copyReleased, unloaded: false)
        await released.waitForCatalogMirror()
        MusicLibrary.songModelHoldRequestsForTesting = []
        let releasedBefore = try await releaseForReal(released)
        let warmedOnRelease = await store.waitForAutomaticCatalogWarmForTesting(for: released)
        XCTAssertTrue(warmedOnRelease, "release hook must warm server play counts without a prior shuffle call")
        for preference in [ShufflePreference.frequentSongs, .rareSongs, .frequentArtists, .rareArtists] {
            QueueRequestRandom.seedForTesting = 0x1357_2468
            var rng = QueueRequestRandom()
            let weighting = try XCTUnwrap(store.weighting(for: preference, library: released))
            let actual = weighting.shuffled(smallList, song: { $0 }, using: &rng).map(\.id)
            XCTAssertEqual(actual, loadedOrders[preference], "released first-tap parity for \(preference)")
        }
        QueueRequestRandom.seedForTesting = nil
        assertNoLoadAndNoArrayRead(released, since: releasedBefore, "released first-tap weighted shuffle")
        XCTAssertEqual(songModelHolds(of: released), [])

        // (b) 从未装过模型的启动:自动挂钩预热完成后,第一次同步调用同样与参照库逐首一致。
        let copyUnloaded = try copyOfDirectory(storage, "\(prefix)-unloaded")
        store.resetForTesting()
        let neverLoaded = await launch(copyUnloaded, unloaded: true)
        XCTAssertEqual(neverLoaded.songModelLaunch, "unloaded")
        MusicLibrary.songModelHoldRequestsForTesting = []
        let warmedOnUnloadedLaunch = await store.waitForAutomaticCatalogWarmForTesting(for: neverLoaded)
        XCTAssertTrue(warmedOnUnloadedLaunch, "unloaded launch hook must warm server play counts automatically")
        for preference in [ShufflePreference.frequentSongs, .rareSongs, .frequentArtists, .rareArtists] {
            QueueRequestRandom.seedForTesting = 0x1357_2468
            var rng = QueueRequestRandom()
            let weighting = try XCTUnwrap(store.weighting(for: preference, library: neverLoaded))
            let actual = weighting.shuffled(smallList, song: { $0 }, using: &rng).map(\.id)
            XCTAssertEqual(actual, loadedOrders[preference], "never-loaded first-tap parity for \(preference)")
        }
        QueueRequestRandom.seedForTesting = nil
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.loads, 0)
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.arrayReadsWhileUnloaded, 0)
        XCTAssertEqual(songModelHolds(of: neverLoaded), [])
    }

    // MARK: - 3. Mac Songs Header Actions (Queue All, Insert Next, Multi-Batch Off-Main Resolve)

    func testMacSongsHeaderActionsMatchLoadedAcrossAllThreeStatesAndHoldFallback() async throws {
        let prefix = "u13-mac-hdr"
        let extra = Self.musicScaleFixture(prefix, count: 1_150)
        let songs = Self.fixture(prefix: prefix) + extra
        let (source, storage) = try await launchFixture(prefix, songs: songs)
        let seedThree = Array(source.musicSongs.prefix(3))
        var headerIDs = source.musicSongs.dropFirst(3).map(\.id)
        headerIDs.insert("\(prefix)-missing", at: 200)
        headerIDs.insert("\(prefix)-blueb-1", at: 201) // 停用源
        headerIDs.append(headerIDs[5]) // 重复项

        let copyLoaded = try copyOfDirectory(storage, "\(prefix)-loaded")
        let copyReleased = try copyOfDirectory(storage, "\(prefix)-released")
        let copyNeverLoaded = try copyOfDirectory(storage, "\(prefix)-unloaded")

        let loaded = await launch(copyLoaded, unloaded: false)
        let released = await launch(copyReleased, unloaded: false)
        let neverLoaded = await launch(copyNeverLoaded, unloaded: true)
        await released.waitForCatalogMirror()
        let releasedBefore = try await releaseForReal(released)
        MusicLibrary.songModelHoldRequestsForTesting = []

        struct HeaderSnapshot: Equatable {
            let appendWindowIDs: [String]
            let appendContinuationIDs: [String]?
            let appendNextOffset: Int?
            let insertWindowIDs: [String]
            let insertContinuationIDs: [String]?
            let insertNextOffset: Int?
            let resolvedPlayableIDs: [String]?
            let resolvedAllVisibleIDs: [String]?
        }

        func exercise(_ library: MusicLibrary, name: String) async throws -> HeaderSnapshot {
            let appendPlayer = try makePlayer(library, "\(name)-append")
            appendPlayer.setQueue(seedThree, startAt: 0)
            await appendPlayer.appendToQueue(queueIDs: headerIDs)

            let insertPlayer = try makePlayer(library, "\(name)-insert")
            insertPlayer.setQueue(seedThree, startAt: 0)
            _ = await insertPlayer.insertNextInQueue(queueIDs: headerIDs)

            let playable = await SongListHeaderSongs.resolveVisibleSongs(
                ids: headerIDs, playableOnly: true, in: library
            )
            let allVisible = await SongListHeaderSongs.resolveVisibleSongs(
                ids: headerIDs, playableOnly: false, in: library
            )
            return HeaderSnapshot(
                appendWindowIDs: appendPlayer.queueEntries.map(\.song.id),
                appendContinuationIDs: appendPlayer.queueContinuation?.requestedIDs,
                appendNextOffset: appendPlayer.queueContinuation?.nextOffset,
                insertWindowIDs: insertPlayer.queueEntries.map(\.song.id),
                insertContinuationIDs: insertPlayer.queueContinuation?.requestedIDs,
                insertNextOffset: insertPlayer.queueContinuation?.nextOffset,
                resolvedPlayableIDs: playable?.map(\.id),
                resolvedAllVisibleIDs: allVisible?.map(\.id)
            )
        }

        let loadedSnap = try await exercise(loaded, name: "loaded")
        XCTAssertEqual(loadedSnap.appendWindowIDs.count, QueueWindowPolicy.windowLimit, "append stays windowed")
        XCTAssertGreaterThan(loadedSnap.appendContinuationIDs?.count ?? 0, QueueWindowPolicy.windowLimit)
        XCTAssertGreaterThan(loadedSnap.resolvedPlayableIDs?.count ?? 0, SongListHeaderSongs.catalogBatchSize)
        XCTAssertGreaterThan(
            loadedSnap.resolvedAllVisibleIDs?.count ?? 0,
            loadedSnap.resolvedPlayableIDs?.count ?? 0,
            "playableOnly=false keeps unplayable visible rows for metadata scraping"
        )

        let releasedSnap = try await exercise(released, name: "released")
        let neverLoadedSnap = try await exercise(neverLoaded, name: "neverLoaded")

        XCTAssertEqual(releasedSnap, loadedSnap, "released header actions must match loaded")
        XCTAssertEqual(neverLoadedSnap, loadedSnap, "never-loaded header actions must match loaded")
        assertNoLoadAndNoArrayRead(released, since: releasedBefore, "Mac Songs header actions while released")
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.loads, 0)
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.arrayReadsWhileUnloaded, 0)
        XCTAssertEqual(songModelHolds(of: released), [])
        XCTAssertEqual(songModelHolds(of: neverLoaded), [])

        // 目录拒绝回答时:显式导出/加队列走一次 `.userAction` 占用拿到同样结果;连模型也装不回来时返回 nil 而不给空列表。
        SongListHeaderSongs.catalogRefusesForTesting = true
        let heldResolved = await SongListHeaderSongs.resolveVisibleSongs(
            ids: Array(headerIDs.prefix(40)), playableOnly: true, in: released
        )
        XCTAssertEqual(heldResolved?.map(\.id), Array((loadedSnap.resolvedPlayableIDs ?? []).prefix(39)))
        XCTAssertEqual(songModelHolds(of: released), [.userAction])
        SongListHeaderSongs.catalogRefusesForTesting = false

        let bare = MusicLibrary(
            disabledSourceIDs: [Self.sourceB],
            storageDirectory: directory.appendingPathComponent("hdr-bare"),
            artistNameConfiguration: .defaultValue,
            catalogMirroring: .disabled
        )
        libraries.append(bare)
        bare.addSongs(Array(songs.prefix(30)), affectedSourceIDs: [Self.sourceA, Self.sourceB])
        bare.dropSongModelForMeasurement(includingCollections: true)
        SongListHeaderSongs.catalogRefusesForTesting = true
        let unanswerable = await SongListHeaderSongs.resolveVisibleSongs(
            ids: [songs[0].id], playableOnly: true, in: bare, holdTimeout: .milliseconds(120)
        )
        XCTAssertNil(unanswerable, "cannot answer must return nil, never an empty export")
    }

    // MARK: - 4. AIRecommendationLibraryView, AISongDiscoveryView & MacSimilarSongsPopover

    func testRecommendationsDiscoveryAndSimilarPopoverMatchLoadedAcrossAllThreeStates() async throws {
        let prefix = "u13-ai"
        let extra = Self.musicScaleFixture(prefix, count: 165)
        let songs = Self.fixture(prefix: prefix) + extra
        let (source, storage) = try await launchFixture(prefix, songs: songs)
        let seed = extra[12]
        let ownedSong = extra[5]
        let aiSuggestions = [
            SongDiscoverySuggestion(title: ownedSong.title, artist: ownedSong.artistName ?? "Dee", reason: "owned"),
            SongDiscoverySuggestion(title: "Unowned Horizon", artist: "Ada", reason: "fresh"),
        ]
        let fakeLastFm = [
            SimilarTracksCandidate(
                title: extra[20].title,
                artist: extra[20].artistName ?? "Cleo",
                match: 0.88,
                lastFmURL: nil,
                librarySong: extra[20]
            ),
        ]

        let copyLoaded = try copyOfDirectory(storage, "\(prefix)-loaded")
        let copyReleased = try copyOfDirectory(storage, "\(prefix)-released")
        let copyNeverLoaded = try copyOfDirectory(storage, "\(prefix)-unloaded")

        let loaded = await launch(copyLoaded, unloaded: false)
        let released = await launch(copyReleased, unloaded: false)
        let neverLoaded = await launch(copyNeverLoaded, unloaded: true)
        await released.waitForCatalogMirror()
        let releasedBefore = try await releaseForReal(released)
        MusicLibrary.songModelHoldRequestsForTesting = []

        struct DiscoveryPicture: Equatable {
            let recommendations: [MusicDiscoveryResult]?
            let genres: [String]?
            let taste: AISongDiscoveryView.TasteInput?
            let filteredTitles: [String]?
            let similarLocal: [MacSimilarSongsPopoverRows.Row]?
            let similarMergedIDs: [String]
        }

        func capture(_ library: MusicLibrary) async throws -> DiscoveryPicture {
            let recs = await AIRecommendationLibraryView.localRecommendations(in: library, limit: 36)
            let genres = await AISongDiscoveryView.genreChoices(in: library)
            let prepared = await AISongDiscoveryView.tasteProfile(
                in: library, focusGenre: nil, ignoredArtistNames: ["Various Artists"]
            )
            let filtered: [SongDiscoverySuggestion]?
            if let prepared {
                filtered = await AISongDiscoveryView.filterOwnedSuggestions(
                    aiSuggestions, using: prepared.rows, in: library
                )
            } else {
                filtered = nil
            }
            let localRows = await MacSimilarSongsPopoverRows.localRows(for: seed, in: library)
            let pool = await MacSimilarSongsPopoverRows.similarPool(in: library)
            XCTAssertNotNil(pool)
            let merged = MacSimilarSongsPopoverRows.mergedRows(
                localRows: localRows ?? [], lastFmCandidates: fakeLastFm
            )
            return DiscoveryPicture(
                recommendations: recs,
                genres: genres,
                taste: prepared?.input,
                filteredTitles: filtered?.map(\.title),
                similarLocal: localRows,
                similarMergedIDs: merged.map { $0.id }
            )
        }

        let loadedPic = try await capture(loaded)
        XCTAssertEqual(loadedPic.recommendations?.count, 36)
        XCTAssertEqual(loadedPic.filteredTitles, ["Unowned Horizon"])
        XCTAssertFalse(loadedPic.similarLocal?.isEmpty ?? true)

        let releasedPic = try await capture(released)
        let neverLoadedPic = try await capture(neverLoaded)
        XCTAssertEqual(releasedPic, loadedPic, "released AI/similar surfaces must match loaded")
        XCTAssertEqual(neverLoadedPic, loadedPic, "never-loaded AI/similar surfaces must match loaded")
        assertNoLoadAndNoArrayRead(released, since: releasedBefore, "AI & similar surfaces while released")
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.loads, 0)
        XCTAssertEqual(neverLoaded.songModelResidencyStatistics.arrayReadsWhileUnloaded, 0)
        XCTAssertEqual(songModelHolds(of: released), [])
        XCTAssertEqual(songModelHolds(of: neverLoaded), [])

        // 被动的风格候选在目录答不了时返回 nil、不占用模型;显式去重在流式读中途失败时退回一次占用,绝不误报「全部已有」。
        SongDiscoveryLibraryRows.catalogRefusesForTesting = true
        let passiveGenres = await AISongDiscoveryView.genreChoices(in: neverLoaded)
        XCTAssertNil(passiveGenres, "passive genre choices must not hold or return empty")
        XCTAssertEqual(songModelHolds(of: neverLoaded), [])
        SongDiscoveryLibraryRows.catalogRefusesForTesting = false

        let maybeRows = await SongDiscoveryLibraryRows.current(released, holdingWhenTheCatalogCannotAnswer: false)
        let catalogRows = try XCTUnwrap(maybeRows)
        SongDiscoveryLibraryRows.catalogStreamFailsForTesting = true
        let recoveredFilter = await AISongDiscoveryView.filterOwnedSuggestions(
            aiSuggestions, using: catalogRows, in: released
        )
        XCTAssertEqual(recoveredFilter?.map(\.title), ["Unowned Horizon"], "mid-stream failure recovers via hold")
        XCTAssertEqual(songModelHolds(of: released), [.userAction])
        SongDiscoveryLibraryRows.catalogStreamFailsForTesting = false

        // Mac 相似歌曲浮层在特征表答不了时同样走一次 `.userAction` 占用。
        _ = try await releaseForReal(released)
        MusicLibrary.songModelHoldRequestsForTesting = []
        MusicDiscoveryCatalogTable.setRefusesForTesting(true)
        let heldSimilar = await MacSimilarSongsPopoverRows.localRows(for: seed, in: released)
        XCTAssertEqual(heldSimilar, loadedPic.similarLocal)
        XCTAssertEqual(songModelHolds(of: released), [.userAction])
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        _ = source
    }
}
