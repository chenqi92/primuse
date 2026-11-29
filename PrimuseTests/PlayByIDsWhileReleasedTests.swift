import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// P1:按 id 起播(歌曲页点歌、全部播放、随机、文件夹播放、快捷操作、Siri……都交 id 给 `play(queueIDs:)`)在歌曲模型
/// 不在内存里时照样装上队列,而且就是装着模型时装的那一张:同样的 id、同样的先后、同样的一窗与续接、同样按能不能放挑;
/// 随机的在同一个随机源下排出同样的结果(含抽歌偏好的加权与随机连播)。真放掉、从没装过都一样,不装模型、不读整库数组、
/// 不占用。目录答不了时占用一次(`.userAction`)照装着时那样排;连模型也装不回来时什么也不放,提示「曲库准备中」。
@MainActor
final class PlayByIDsWhileReleasedTests: LibraryReleasedTwinTestCase {
    override func tearDown() async throws {
        QueueRequestRandom.seedForTesting = nil
        AudioPlayerService.queueRequestSinkForTesting = nil
        AudioPlayerService.queueRequestCatalogRefusesForTesting = false
        AudioPlayerService.queueRequestHoldTimeout = .seconds(60)
        MusicLibrary.songModelHoldRequestsForTesting = nil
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

    /// 一千多首音乐(比一窗多):八位艺人(含占位署名、空署名),每七首里一首有服务器播放次数,三首放不了(没时长、没路径),
    /// 专辑曲序连着(随机连播按专辑找上一首、下一首)。日期是整秒(旧库只存到秒)。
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

    /// 随机连播(#335):两首设了开关的歌。
    static func linkShuffle(_ library: MusicLibrary, _ prefix: String) {
        library.setShuffleLinked(songID: "\(prefix)-m80", direction: .next, isLinked: true)
        library.setShuffleLinked(songID: "\(prefix)-m161", direction: .previous, isLinked: true)
    }

    /// 歌曲页那种请求:可见音乐的 id(库内顺序),中间夹一个不在曲库里的、一首停用源里的、一首有声书,末尾重复一首。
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

    /// 准备出来的样子(续接的令牌每次不同,不比)。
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

    /// 每个情形各排一次,同一个随机种子。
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

    /// 装好、设了随机连播、落了盘的库,照今天装法启动一次、不装模型启动一次(各开一份拷贝)。
    func launchedPair(
        _ prefix: String, prepare: (MusicLibrary) -> Void = { _ in }
    ) async throws -> (loaded: MusicLibrary, neverLoaded: MusicLibrary) {
        let (source, storage) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        Self.linkShuffle(source, prefix)
        prepare(source)
        await assertShadowMatches(source, "fixture")
        source.markPortableSnapshotDirtyForTesting()
        guard case .success = await source.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await source.waitForCatalogMirror()
        await source.stopCatalogMirror()
        let loaded = await launch(try copyOfDirectory(storage, "\(prefix)-loaded"), unloaded: false)
        let neverLoaded = await launch(try copyOfDirectory(storage, "\(prefix)-never"), unloaded: true)
        try await waitUntilUsable(neverLoaded)
        XCTAssertTrue(loaded.isReady)
        guard !neverLoaded.isReady else { throw XCTSkip("the unloaded launch fell back to a load on a busy machine") }
        return (loaded, neverLoaded)
    }

    // MARK: - The planner's inputs from the catalog

    /// 真放掉之后每个情形排出的与装着模型时相同,走的是目录;不装、不读整库数组、不占用。
    func testRequestsByIDsAfterARealReleasePlanTheLoadedQueue() async throws {
        let prefix = "p1r"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        Self.linkShuffle(library, prefix)
        await assertShadowMatches(library, "fixture")
        let player = try makePlayer(library, prefix)
        XCTAssertFalse(library.shuffleLinkGraph.isEmpty, "the link graph is in play")
        let musicIDs = library.musicSongs.map(\.id)
        XCTAssertGreaterThan(musicIDs.count, QueueWindowPolicy.windowLimit)
        let request = Self.request(musicIDs, prefix)
        let loaded = await plans(player, request: request, prefix: prefix)
        XCTAssertNotNil(loaded["play all"] ?? nil)
        XCTAssertNotNil((loaded["play all"] ?? nil)?.requested, "a window and a continuation")
        XCTAssertNil(loaded["nothing to play"] ?? nil)
        XCTAssertNotEqual((loaded["shuffle"] ?? nil)?.items.map(\.id), (loaded["play all"] ?? nil)?.items.map(\.id))
        XCTAssertNotEqual((loaded["shuffle, frequent artists"] ?? nil)?.items.map(\.id), (loaded["shuffle"] ?? nil)?.items.map(\.id))

        MusicLibrary.songModelHoldRequestsForTesting = []
        let before = try await releaseForReal(library)
        let released = await plans(player, request: request, prefix: prefix)
        assertSamePlans(released, loaded, fromCatalog: true, "released")
        XCTAssertEqual(songModelHolds(of: library), [], "no hold")
        assertNoLoadAndNoArrayRead(library, since: before, "plans while released")

        // 整个 `play(queueIDs:)`:交给装队列的那一窗与上面相同(测试里不起播)。
        var delivered: [PreparedQueueRequest<Song>] = []
        AudioPlayerService.queueRequestSinkForTesting = { delivered.append($0) }
        QueueRequestRandom.seedForTesting = 0x5EED
        await player.play(queueIDs: request, startingAt: 820, order: .rotatedToStart, playableOnly: false)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.items.map(\.id), (loaded["tap a song (songs page)"] ?? nil)?.items.map(\.id))
        XCTAssertNil(player.lastPlaybackError)
        assertNoLoadAndNoArrayRead(library, since: before, "play(queueIDs:) while released")
    }

    /// 从没装过模型的启动:与同一份落了盘的库照今天装法启动的那一次排出的相同。
    func testRequestsByIDsInALaunchThatNeverLoadedPlanTheLoadedQueue() async throws {
        let prefix = "p1n"
        let (loaded, neverLoaded) = try await launchedPair(prefix)
        let request = Self.request(loaded.musicSongs.map(\.id), prefix)
        let expected = await plans(try makePlayer(loaded, "\(prefix)-loaded"), request: request, prefix: prefix)
        MusicLibrary.songModelHoldRequestsForTesting = []
        let before = neverLoaded.songModelResidencyStatistics
        let actual = await plans(try makePlayer(neverLoaded, "\(prefix)-never"), request: request, prefix: prefix)
        assertSamePlans(actual, expected, fromCatalog: true, "never loaded")
        XCTAssertFalse(songModelHolds(of: neverLoaded).contains(.userAction), "no hold for the requests")
        assertNoLoadAndNoArrayRead(neverLoaded, since: before, "plans in a launch that never loaded")
    }

    // MARK: - Entries that hand ids to the player

    /// 交 id 给 `play(queueIDs:)` 的入口:歌曲页(目录列表按标题排,点中间一首)、流派页(全部播放)、歌单分组(全部播放)。
    /// 三种状态下交出的 id 相同,装上的那一窗也相同;放掉、没装过时不装模型、不读整库数组。
    func testEntriesThatHandOverIDsPlayTheSameQueueInEveryState() async throws {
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
            let requests: [(String, [String], Int, LargeQueueRequestOrder, Bool)] = [
                ("songs page: tap a song", pageIDs, tapped, .rotatedToStart, false),
                ("genre: play all", library.songIDs(forGenre: genreID), 0, .asGiven, true),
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
        await assertShadowMatches(library, "fixture")
        let genreID = try XCTUnwrap(library.visibleGenres.first { $0.name == "Rock" }?.id)
        let loaded = try await entries(library, genreID: genreID, playlistID: playlist.id)
        XCTAssertGreaterThan((loaded["genre: play all"] ?? nil)?.items.count ?? 0, 300)
        let before = try await releaseForReal(library)
        let released = try await entries(library, genreID: genreID, playlistID: playlist.id)
        assertSamePlans(released, loaded, fromCatalog: true, "released")
        assertNoLoadAndNoArrayRead(library, since: before, "entries while released")

        let (launchedLoaded, neverLoaded) = try await launchedPair("p1q") { _ = mix($0, "p1q") }
        let launchedGenre = try XCTUnwrap(launchedLoaded.visibleGenres.first { $0.name == "Rock" }?.id)
        let launchedMix = try XCTUnwrap(launchedLoaded.playlists.first { $0.name == "Mix" }?.id)
        let expected = try await entries(launchedLoaded, genreID: launchedGenre, playlistID: launchedMix)
        let neverBefore = neverLoaded.songModelResidencyStatistics
        let actual = try await entries(neverLoaded, genreID: launchedGenre, playlistID: launchedMix)
        assertSamePlans(actual, expected, fromCatalog: true, "never loaded")
        assertNoLoadAndNoArrayRead(neverLoaded, since: neverBefore, "entries in a launch that never loaded")
    }

    // MARK: - The exhausted-shuffle extension

    /// 随机放完一轮从整库续一段:歌曲模型不在内存里时在目录上挑,接上的与装着时相同(同一个随机源;完全随机、
    /// 按常听歌手加权两种;随机连播在里面);真放掉、从没装过都一样,不装、不读整库数组、不占用。
    func testAnExhaustedShuffleExtendsFromTheCatalogLikeTheLoadedLibrary() async throws {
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
        await assertShadowMatches(library, "fixture")
        let player = try makePlayer(library, prefix)
        let loaded = try await extended(player, library, prefix)
        XCTAssertEqual(loaded["uniform"]?.count, QueueWindowPolicy.windowLimit, "one window of library songs")
        XCTAssertNotEqual(loaded["uniform"], loaded["frequentArtists"])
        MusicLibrary.songModelHoldRequestsForTesting = []
        let before = try await releaseForReal(library)
        let released = try await extended(player, library, prefix)
        XCTAssertEqual(released, loaded, "released: the same songs in the same order")
        XCTAssertEqual(songModelHolds(of: library), [], "no hold")
        assertNoLoadAndNoArrayRead(library, since: before, "the shuffle extension while released")

        let (launchedLoaded, neverLoaded) = try await launchedPair("p1f")
        let expected = try await extended(try makePlayer(launchedLoaded, "p1f-loaded"), launchedLoaded, "p1f")
        let neverBefore = neverLoaded.songModelResidencyStatistics
        let actual = try await extended(try makePlayer(neverLoaded, "p1f-never"), neverLoaded, "p1f")
        XCTAssertEqual(actual, expected, "never loaded: the same songs in the same order")
        assertNoLoadAndNoArrayRead(neverLoaded, since: neverBefore, "the shuffle extension in a launch that never loaded")
    }

    // MARK: - Cannot answer, superseded

    /// 目录答不了:占用一次(`.userAction`),模型装回来后照装着时那样排,结果与装着时相同。
    func testWhenTheCatalogCannotAnswerOneHoldPlaysTheLoadedQueue() async throws {
        let prefix = "p1h"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        await assertShadowMatches(library, "fixture")
        let player = try makePlayer(library, prefix)
        let request = Self.request(library.musicSongs.map(\.id), prefix)
        QueueRequestRandom.seedForTesting = 0x5EED
        let expected = Self.planned(await player.prepareQueue(ids: request, startingAt: 0, order: .shuffled, playableOnly: true))
        XCTAssertNotNil(expected)

        MusicLibrary.songModelHoldRequestsForTesting = []
        let before = try await releaseForReal(library)
        AudioPlayerService.queueRequestCatalogRefusesForTesting = true
        QueueRequestRandom.seedForTesting = 0x5EED
        var actual = Self.planned(await player.prepareQueue(ids: request, startingAt: 0, order: .shuffled, playableOnly: true))
        XCTAssertEqual(actual?.fromCatalog, false, "planned on the loaded model")
        actual?.fromCatalog = false
        XCTAssertEqual(actual, expected, "the loaded queue after one hold")
        XCTAssertEqual(songModelHolds(of: library), [.userAction], "exactly one user-action hold")
        XCTAssertEqual(library.songModelResidencyStatistics.loads, before.loads + 1, "one load")
    }

    /// 目录答不了、模型也装不回来:什么也不放,提示「曲库准备中」,不是默不作声,也不当成「没有歌」。
    func testWhenNeitherTheCatalogNorTheModelAnswersNothingPlaysAndTheLibraryIsPreparing() async throws {
        let prefix = "p1x"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix))
        await assertShadowMatches(library, "fixture")
        let player = try makePlayer(library, prefix)
        let ids = library.musicSongs.map(\.id)
        library.songModelResidencyEnabled = true
        library.dropSongModelForMeasurement(includingCollections: true)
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

    /// 准备途中来了新的请求:旧的作废,只装新的那一张。
    func testANewerRequestSupersedesOneStillPreparingFromTheCatalog() async throws {
        let prefix = "p1s"
        let (library, _) = try makeLaunchedTwin(prefix, songs: Self.fixture(prefix: prefix), extra: Self.playbackFixture(prefix))
        await assertShadowMatches(library, "fixture")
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
        assertNoLoadAndNoArrayRead(library, since: before, "superseded request while released")
    }
}
