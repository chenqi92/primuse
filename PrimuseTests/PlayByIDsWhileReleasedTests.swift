import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// P1:按 id 起播(`play(queueIDs:)`)经曲库目录装上队列:一窗与续接、可播放过滤、随机与抽歌偏好加权、随机连播、
/// 请求更新顶替、以及目录暂不可答时的提示「曲库准备中」。
@MainActor
final class PlayByIDsWhileReleasedTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        QueueRequestRandom.seedForTesting = nil
        AudioPlayerService.queueRequestSinkForTesting = nil
        AudioPlayerService.queueRequestCatalogRefusesForTesting = false
        AudioPlayerService.queueRequestHoldTimeout = .seconds(60)
        try await super.tearDown()
    }

    func makePlayer(_ library: MusicLibrary, _ name: String) throws -> AudioPlayerService {
        let suite = "p1-\(name)-\(UUID().uuidString)"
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
            activateAudioSession: { _ in XCTFail("P1 tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off
        return player
    }

    static func playbackFixture(_ prefix: String) -> [Song] {
        let artists = ["Ada", "Ben", "Cleo", "Various Artists", "", "Dee", "Eli", "Fay"]
        return (0..<1_150).map { n in
            var song = Song(
                id: "\(prefix)-m\(n)", title: "Track \(n)", albumTitle: "Album \(n % 40)", artistName: artists[n % artists.count],
                trackNumber: n / 40 + 1, duration: 150 + Double(n % 200), fileFormat: .flac,
                filePath: "Music/Album \(n % 40)/\(n).flac", sourceID: Self.sourceA, genre: n.isMultiple(of: 3) ? "Rock" : "Pop"
            )
            song.serverPlayCount = n.isMultiple(of: 7) ? n % 23 : nil
            song.dateAdded = Date(timeIntervalSince1970: 1_700_500_000 + Double(n))
            if n % 397 == 5 {
                song.duration = 0
                song.filePath = ""
            }
            return song
        }
    }

    static func linkShuffle(_ library: MusicLibrary, _ prefix: String) {
        library.setShuffleLinked(songID: "\(prefix)-m80", direction: .next, isLinked: true)
        library.setShuffleLinked(songID: "\(prefix)-m161", direction: .previous, isLinked: true)
    }

    static func request(_ musicIDs: [String], _ prefix: String) -> [String] {
        var ids = musicIDs
        ids.insert("\(prefix)-missing", at: 300)
        ids.insert("\(prefix)-blueb-1", at: 301)
        ids.insert("\(prefix)-book-1", at: 650)
        ids.append(ids[10])
        return ids
    }

    struct Case {
        let name: String
        let start: Int
        let order: LargeQueueRequestOrder
        let playableOnly: Bool
        let preference: ShufflePreference
        var ids: [String]? = nil
    }

    static func cases(_ prefix: String) -> [Case] {
        [
            Case(name: "play all", start: 0, order: .asGiven, playableOnly: true, preference: .uniform),
            Case(name: "from a song deep in the list", start: 700, order: .asGiven, playableOnly: true, preference: .uniform),
            Case(name: "tap a song (songs page)", start: 820, order: .rotatedToStart, playableOnly: false, preference: .uniform),
            Case(name: "start on a missing id", start: 300, order: .asGiven, playableOnly: true, preference: .uniform),
            Case(name: "shuffle", start: 0, order: .shuffled, playableOnly: true, preference: .uniform),
            Case(name: "shuffle after a song", start: 40, order: .shuffledAfterStart, playableOnly: true, preference: .uniform),
            Case(name: "shuffle, frequent artists", start: 0, order: .shuffled, playableOnly: true, preference: .frequentArtists),
            Case(name: "shuffle, rare songs", start: 0, order: .shuffled, playableOnly: false, preference: .rareSongs),
            Case(name: "a folder of five", start: 2, order: .asGiven, playableOnly: true, preference: .uniform,
                 ids: ["\(prefix)-m3", "\(prefix)-m4", "\(prefix)-m5", "\(prefix)-m6", "\(prefix)-blueb-2"]),
            Case(name: "nothing to play", start: 0, order: .shuffled, playableOnly: true, preference: .uniform,
                 ids: ["\(prefix)-missing", "\(prefix)-blueb-1", "\(prefix)-m5"]),
        ]
    }

    struct Planned: Equatable {
        var items: [Song]
        var selected: Int
        var requested: [String]?
        var nextOffset: Int?
        var leadingEnd: Int?
        var fromCatalog: Bool

        var summary: String {
            "items=\(items.count) first=\(items.first?.id ?? "-") selected=\(selected) requested=\(requested?.count ?? 0) next=\(nextOffset ?? -1)"
        }
    }

    static func planned(_ outcome: QueueIDsPreparation) -> Planned? {
        guard case .prepared(let prepared, _, let fromCatalog) = outcome else { return nil }
        return Planned(
            items: prepared.items, selected: prepared.selectedIndex, requested: prepared.continuation?.requestedIDs,
            nextOffset: prepared.continuation?.nextOffset, leadingEnd: prepared.continuation?.leadingEnd,
            fromCatalog: fromCatalog
        )
    }

    func plans(_ player: AudioPlayerService, request: [String], prefix: String) async -> [String: Planned?] {
        var result: [String: Planned?] = [:]
        for item in Self.cases(prefix) {
            player.playbackSettings.shufflePreference = item.preference
            QueueRequestRandom.seedForTesting = 0x5EED
            let outcome = await player.prepareQueue(
                ids: item.ids ?? request, startingAt: item.start, order: item.order, playableOnly: item.playableOnly
            )
            if case .superseded = outcome { XCTFail("\(item.name): superseded") }
            if case .cannotAnswer = outcome { XCTFail("\(item.name): cannot answer") }
            result[item.name] = Self.planned(outcome)
        }
        player.playbackSettings.shufflePreference = .uniform
        return result
    }

    func assertSamePlans(
        _ actual: [String: Planned?], _ expected: [String: Planned?], fromCatalog: Bool, _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(Set(actual.keys), Set(expected.keys), step, file: file, line: line)
        for (name, wanted) in expected {
            guard let got = actual[name] else { continue }
            guard var wanted, var got else {
                XCTAssertEqual(got == nil, wanted == nil, "\(step) \(name): one side planned nothing", file: file, line: line)
                continue
            }
            XCTAssertEqual(got.fromCatalog, fromCatalog, "\(step) \(name): which path planned it", file: file, line: line)
            got.fromCatalog = false
            wanted.fromCatalog = false
            XCTAssertEqual(got.items.map(\.id), wanted.items.map(\.id), "\(step) \(name): the window", file: file, line: line)
            XCTAssertEqual(got, wanted, "\(step) \(name): \(got.summary) vs \(wanted.summary)", file: file, line: line)
        }
    }

    func launchedPair(
        _ prefix: String, prepare: (MusicLibrary) -> Void = { _ in }
    ) async throws -> (loaded: MusicLibrary, neverLoaded: MusicLibrary) {
        let (source, storage) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        Self.linkShuffle(source, prefix)
        prepare(source)
        source.markPortableSnapshotDirtyForTesting()
        guard case .success = await source.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await source.waitForCatalogMirror()
        await source.stopCatalogMirror()
        let loaded = await launch(try copyOfDirectory(storage, "\(prefix)-loaded"), unloaded: false)
        let neverLoaded = await launch(try copyOfDirectory(storage, "\(prefix)-never"), unloaded: true)
        try await waitUntilUsable(neverLoaded)
        XCTAssertTrue(loaded.isUsable)
        XCTAssertTrue(neverLoaded.isUsable)
        return (loaded, neverLoaded)
    }

    // MARK: - The planner's inputs from the catalog

    func testRequestsByIDsPlanConsistentQueuesFromCatalog() async throws {
        let prefix = "p1r"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        Self.linkShuffle(library, prefix)
        let player = try makePlayer(library, prefix)
        XCTAssertFalse(library.shuffleLinkGraph.isEmpty, "the link graph is in play")
        let musicIDs = library.musicSongs.map(\.id)
        XCTAssertGreaterThan(musicIDs.count, QueueWindowPolicy.windowLimit)
        let request = Self.request(musicIDs, prefix)
        let baseline = await plans(player, request: request, prefix: prefix)
        XCTAssertNotNil(baseline["play all"] ?? nil)
        XCTAssertNotNil((baseline["play all"] ?? nil)?.requested, "a window and a continuation")
        XCTAssertNil(baseline["nothing to play"] ?? nil)
        XCTAssertNotEqual((baseline["shuffle"] ?? nil)?.items.map(\.id), (baseline["play all"] ?? nil)?.items.map(\.id))
        XCTAssertNotEqual((baseline["shuffle, frequent artists"] ?? nil)?.items.map(\.id), (baseline["shuffle"] ?? nil)?.items.map(\.id))

        let before = try await releaseForReal(library)
        let repeated = await plans(player, request: request, prefix: prefix)
        assertSamePlans(repeated, baseline, fromCatalog: true, "catalog")
        assertNoLoadAndNoArrayRead(library, since: before, "plans from catalog")

        var delivered: [PreparedQueueRequest<Song>] = []
        AudioPlayerService.queueRequestSinkForTesting = { delivered.append($0) }
        QueueRequestRandom.seedForTesting = 0x5EED
        await player.play(queueIDs: request, startingAt: 820, order: .rotatedToStart, playableOnly: false)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.items.map(\.id), (baseline["tap a song (songs page)"] ?? nil)?.items.map(\.id))
        XCTAssertNil(player.lastPlaybackError)
    }

    func testRequestsByIDsAcrossIndependentRelaunchesPlanIdenticalQueues() async throws {
        let prefix = "p1n"
        let (first, second) = try await launchedPair(prefix)
        let request = Self.request(first.musicSongs.map(\.id), prefix)
        let expected = await plans(try makePlayer(first, "\(prefix)-loaded"), request: request, prefix: prefix)
        let actual = await plans(try makePlayer(second, "\(prefix)-never"), request: request, prefix: prefix)
        assertSamePlans(actual, expected, fromCatalog: true, "relaunch")
    }

    // MARK: - Entries that hand ids to the player

    func testListenToAnythingKeepsEachTrackStopWhenReplacingTheQueue() async throws {
        let (library, _) = try makeLaunchedTwin("anything", songs: Self.fixture())
        await library.waitForCatalogMirror()
        let player = try makePlayer(library, "anything")
        let suite = "ListeningIntentTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = ListeningIntentService(defaults: defaults)
        var delivered: PreparedQueueRequest<Song>?
        AudioPlayerService.queueRequestSinkForTesting = { delivered = $0 }

        for shuffled in [false, true] {
            for behavior in [RepeatBehavior.playOnce, .trackByTrack] {
                player.shuffleEnabled = shuffled
                player.repeatBehavior = behavior
                delivered = nil
                let started = await service.play(.builtIn(.anything), player: player, library: library)
                XCTAssertTrue(started)
                let request = try XCTUnwrap(delivered)
                player.setQueue(request.items, startAt: request.selectedIndex)
                player.currentSong = request.items[request.selectedIndex]
                XCTAssertFalse(player.shuffleEnabled)
                XCTAssertEqual(player.repeatBehavior, behavior)
                let expectedIndex = request.selectedIndex + (behavior == .trackByTrack ? 1 : 0)
                XCTAssertTrue(player.stopForTrackEndIfNeeded())
                XCTAssertEqual(player.currentIndex, expectedIndex)
                XCTAssertEqual(player.currentSong?.id, player.queuedSong(at: expectedIndex)?.id)
            }
        }
    }

    /// 快捷指令「播放歌单 / 播放艺人」:打开随机时整份打乱、从抽到的第一首放起、播放器的随机亮着;没打开时照原来的先后。
    func testIntentQueueIsShuffledAndShowsShuffleOnlyWhenAsked() async throws {
        let prefix = "p1i"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        await library.waitForCatalogMirror()
        let player = try makePlayer(library, prefix)
        let playable = library.musicSongs.filter(\.isPlayable).map(\.id)
        XCTAssertGreaterThan(playable.count, QueueWindowPolicy.windowLimit)
        var delivered: PreparedQueueRequest<Song>?
        AudioPlayerService.queueRequestSinkForTesting = { delivered = $0 }
        QueueRequestRandom.seedForTesting = 0x5EED

        await player.startIntentQueue(ids: playable, shuffled: true).value
        XCTAssertTrue(player.shuffleEnabled, "the player shows shuffle as on")
        let shuffled = try XCTUnwrap(delivered)
        XCTAssertEqual(shuffled.selectedIndex, 0)
        XCTAssertLessThanOrEqual(shuffled.items.count, QueueWindowPolicy.windowLimit, "one window of songs, the rest stays ids")
        XCTAssertNotEqual(shuffled.items.map(\.id), Array(playable.prefix(shuffled.items.count)))
        XCTAssertNotEqual(shuffled.items.first?.id, playable.first, "starts from a shuffled song")
        XCTAssertEqual(Set(shuffled.continuation?.requestedIDs ?? []), Set(playable), "nothing is left out")

        delivered = nil
        await player.startIntentQueue(ids: playable, shuffled: false).value
        XCTAssertFalse(player.shuffleEnabled)
        let ordered = try XCTUnwrap(delivered)
        XCTAssertEqual(ordered.items.map(\.id), Array(playable.prefix(ordered.items.count)))
        XCTAssertEqual(ordered.selectedIndex, 0)
    }

    func testEntriesThatHandOverIDsPlayTheSameQueueAcrossRelaunches() async throws {
        let prefix = "p1p"
        func mix(_ library: MusicLibrary, _ prefix: String) -> Playlist {
            library.createPlaylist(name: "Mix", songIDs: [
                "\(prefix)-m3", "\(prefix)-m700", "\(prefix)-blueb-1", "\(prefix)-m5", "\(prefix)-m40", "\(prefix)-gone",
            ])
        }
        func entries(_ library: MusicLibrary, genreID: String, playlistID: String) async throws -> [String: Planned?] {
            let host = try XCTUnwrap(library.catalogHost)
            let list = SongListCatalogList()
            let key = SongListCatalogList.Key(order: .title, scope: .visibleMusic, baseScope: .visibleMusic)
            let ready = await list.prepare(key: key, host: host)
            XCTAssertTrue(ready, "the songs page list")
            let ordered = await list.orderedSongIDs()
            let pageIDs = try XCTUnwrap(ordered)
            list.reset()
            let player = try makePlayer(library, "\(prefix)-\(UUID().uuidString.prefix(4))")
            let tapped = try XCTUnwrap(pageIDs.firstIndex { $0.hasSuffix("-m777") })
            let genre = await library.genreContentsOffTheMain(genreID)
            let genreSongIDs = try XCTUnwrap(genre).songIDs
            let requests: [(String, [String], Int, LargeQueueRequestOrder, Bool)] = [
                ("songs page: tap a song", pageIDs, tapped, .rotatedToStart, false),
                ("genre: play all", genreSongIDs, 0, .asGiven, true),
                ("playlist group: play all", library.songIDs(forPlaylist: playlistID), 0, .asGiven, true),
            ]
            var result: [String: Planned?] = [:]
            for (name, ids, start, order, playableOnly) in requests {
                XCTAssertFalse(ids.isEmpty, name)
                result[name] = Self.planned(await player.prepareQueue(
                    ids: ids, startingAt: start, order: order, playableOnly: playableOnly
                ))
            }
            return result
        }
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        let playlist = mix(library, prefix)
        let genreID = try XCTUnwrap(library.visibleGenres.first { $0.name == "Rock" }?.id)
        let loaded = try await entries(library, genreID: genreID, playlistID: playlist.id)
        XCTAssertGreaterThan((loaded["genre: play all"] ?? nil)?.items.count ?? 0, 300)
        let before = try await releaseForReal(library)
        let released = try await entries(library, genreID: genreID, playlistID: playlist.id)
        assertSamePlans(released, loaded, fromCatalog: true, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "entries")

        let (launchedLoaded, neverLoaded) = try await launchedPair("p1q") { _ = mix($0, "p1q") }
        let launchedGenre = try XCTUnwrap(launchedLoaded.visibleGenres.first { $0.name == "Rock" }?.id)
        let launchedMix = try XCTUnwrap(launchedLoaded.playlists.first { $0.name == "Mix" }?.id)
        let expected = try await entries(launchedLoaded, genreID: launchedGenre, playlistID: launchedMix)
        let actual = try await entries(neverLoaded, genreID: launchedGenre, playlistID: launchedMix)
        assertSamePlans(actual, expected, fromCatalog: true, "relaunch")
    }

    // MARK: - The exhausted-shuffle extension

    func testAnExhaustedShuffleExtendsFromTheCatalog() async throws {
        func extended(_ player: AudioPlayerService, _ library: MusicLibrary, _ prefix: String) async throws -> [String: [String]] {
            var result: [String: [String]] = [:]
            for preference in [ShufflePreference.uniform, .frequentArtists] {
                let first = try XCTUnwrap(library.unobservedVisibleSong(id: "\(prefix)-m9"))
                player.shuffleEnabled = false
                player.setQueue([first], startAt: 0)
                player.currentSong = first
                player.shuffleEnabled = true
                player.playbackSettings.shufflePreference = preference
                QueueRequestRandom.seedForTesting = 0xE47
                let didExtend = await player.extendExhaustedShuffleHoldingTheSongModel()
                XCTAssertTrue(didExtend, "\(preference)")
                result[preference.rawValue] = player.queueEntries.dropFirst().map(\.song.id)
            }
            player.playbackSettings.shufflePreference = .uniform
            return result
        }
        let prefix = "p1e"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        Self.linkShuffle(library, prefix)
        let player = try makePlayer(library, prefix)
        let loaded = try await extended(player, library, prefix)
        XCTAssertEqual(loaded["uniform"]?.count, QueueWindowPolicy.windowLimit, "one window of library songs")
        XCTAssertNotEqual(loaded["uniform"], loaded["frequentArtists"])
        let before = try await releaseForReal(library)
        let released = try await extended(player, library, prefix)
        XCTAssertEqual(released, loaded, "same songs in the same order")
        assertNoLoadAndNoArrayRead(library, since: before, "the shuffle extension")

        let (launchedLoaded, neverLoaded) = try await launchedPair("p1f")
        let expected = try await extended(try makePlayer(launchedLoaded, "p1f-loaded"), launchedLoaded, "p1f")
        let actual = try await extended(try makePlayer(neverLoaded, "p1f-never"), neverLoaded, "p1f")
        XCTAssertEqual(actual, expected, "relaunch: the same songs in the same order")
    }

    // MARK: - Cannot answer, superseded

    func testWhenTheCatalogCannotAnswerNothingPlaysAndTheLibraryIsPreparing() async throws {
        let prefix = "p1x"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        let player = try makePlayer(library, prefix)
        let ids = library.musicSongs.map(\.id)
        AudioPlayerService.queueRequestCatalogRefusesForTesting = true
        AudioPlayerService.queueRequestHoldTimeout = .milliseconds(300)
        var delivered = 0
        AudioPlayerService.queueRequestSinkForTesting = { _ in delivered += 1 }
        let outcome = await player.prepareQueue(ids: ids, startingAt: 0, order: .asGiven, playableOnly: true)
        guard case .cannotAnswer = outcome else { return XCTFail("cannot answer, not \(outcome)") }
        await player.play(queueIDs: ids, startingAt: 1, order: .rotatedToStart, playableOnly: false)
        XCTAssertEqual(delivered, 0, "nothing is installed")
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertEqual(player.lastPlaybackError, String(localized: "library_preparing"), "the library-preparing feedback")
    }

    func testANewerRequestSupersedesOneStillPreparingFromTheCatalog() async throws {
        let prefix = "p1s"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        let player = try makePlayer(library, prefix)
        let musicIDs = library.musicSongs.map(\.id)
        let before = try await releaseForReal(library)
        var delivered: [String] = []
        AudioPlayerService.queueRequestSinkForTesting = { delivered.append($0.items[$0.selectedIndex].id) }
        let startToken = player.queueRequestToken
        let first = Task { @MainActor in await player.play(queueIDs: musicIDs, startingAt: 0) }
        for _ in 0..<1_000 where player.queueRequestToken == startToken { await Task.yield() }
        XCTAssertNotEqual(player.queueRequestToken, startToken, "the first request is preparing")
        await player.play(queueIDs: musicIDs, startingAt: 5)
        await first.value
        XCTAssertEqual(delivered, [musicIDs[5]], "only the newer request is installed")
        assertNoLoadAndNoArrayRead(library, since: before, "superseded request")
    }
}
