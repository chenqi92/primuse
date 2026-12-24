import Foundation
import Testing
@testable import PrimuseKit

@Suite(.serialized)
@MainActor
struct SongloftPlaybackProgressTests {
    private func song(_ id: Int64) -> Song {
        Song(id: SongloftAPIProtocol.digest("source:songloft:\(id)"), title: "Track \(id)",
             duration: 12, fileFormat: .mp3, filePath: SongloftAPIProtocol.trackPath(id: id, fileExtension: "mp3"),
             sourceID: "source")
    }

    private func session() -> SongloftPlaybackSession {
        SongloftPlaybackSession(defaults: UserDefaults(suiteName: "SongloftTests.\(UUID().uuidString)")!)
    }

    @Test func resumeAfterDroppedWriteOnlyForMatchingVersion() async throws {
        let remote = ProgressFixture(), player = session()
        let start = await player.open(player.reset(), access: remote, source: "source", playlist: 10, scope: "one")
        #expect(start?.songID == nil)
        player.select(song(7))
        await remote.offline(true)
        player.save(songID: song(7).id, seconds: 11.901, mode: "order", force: true)
        await player.drain()
        await remote.offline(false)
        let replay = await player.open(player.reset(), access: remote, source: "source", playlist: 10, scope: "one")
        #expect(replay?.songID == song(7).id)
        #expect(replay?.seconds == 11.901)
        #expect(await remote.writes == [11901])
        player.select(song(7))
        await remote.offline(true)
        player.save(songID: song(7).id, seconds: 3, mode: "loop", force: true)
        await player.drain()
        await remote.offline(false)
        try await remote.clearPlaylistProgress(id: 10)
        let cleared = await player.open(player.reset(), access: remote, source: "source", playlist: 10, scope: "one")
        #expect(cleared?.songID == nil)
        #expect(cleared?.restartFromBeginning == true)
        #expect(await remote.writes == [11901])
    }

    @Test func staleWritersStopAfterConflictAndResumeOnlyOnNewSelection() async throws {
        let remote = ProgressFixture(), player = session()
        _ = await player.open(player.reset(), access: remote, source: "source", playlist: 7, scope: "one")
        player.select(song(4))
        let other = try #require(SongloftProgressWrite(version: 0, songID: 1, seconds: 9.125))
        _ = try await remote.setPlaylistProgress(id: 7, update: other)
        player.save(songID: song(4).id, seconds: 4, mode: nil, force: true)
        player.save(songID: song(4).id, seconds: 11, mode: nil, force: true)
        await player.drain()
        #expect(await remote.conflicts == 1)
        #expect(await remote.writes == [9125])
        let current = await player.open(player.reset(), access: remote, source: "source", playlist: 7, scope: "one")
        #expect(current?.songID == song(1).id)
        #expect(current?.seconds == 9.125)
    }

    @Test func songsInTwoListsKeepIndependentCursorsAndFinalZeroDoesNotReplaceCompletion() async {
        let remote = ProgressFixture(), player = session()
        for id: Int64 in [3, 4] {
            _ = await player.open(player.reset(), access: remote, source: "source", playlist: id, scope: "one")
            player.select(song(5))
            for seconds in [2.5, 7.5, 0, 11.91] {
                player.save(songID: song(5).id, seconds: seconds, mode: "order", force: true)
            }
            if id == 3 {
                player.save(songID: song(5).id, seconds: 12, mode: "order", force: true, completed: true)
                player.save(songID: song(5).id, seconds: 0, mode: nil, force: true)
            }
        }
        await player.drain()
        #expect(await remote.writes.sorted() == [11910, 12000])
        let completed = await player.open(player.reset(), access: remote, source: "source", playlist: 3, scope: "one")
        #expect(completed?.completed == true)
        #expect(completed?.songID == nil)
        let second = await player.open(player.reset(), access: remote, source: "source", playlist: 4, scope: "one")
        #expect(second?.seconds == 11.91)
    }

    @Test func failedReadDisablesWritesAndOlderQueueCannotReopen() async {
        let remote = ProgressFixture(), player = session()
        let old = player.reset()
        await remote.offline(true)
        let failed = await player.open(player.reset(), access: remote, source: "source", playlist: 4, scope: "two")
        #expect(failed == nil)
        await remote.offline(false)
        let stale = await player.open(old, access: remote, source: "source", playlist: 3, scope: "one")
        #expect(stale == nil)
        player.select(song(1))
        player.save(songID: song(1).id, seconds: 8, mode: "order", force: true)
        await player.drain()
        #expect(await remote.writes.isEmpty)
        player.reset()
    }

    /// An hour behind a locked screen, 18 songs: a request every half minute instead of every five seconds, the
    /// server still learns within five seconds which song is playing, and pausing does not wait.
    @Test func anHourInTheBackgroundAsksTheServerTwiceAMinute() async {
        let remote = ProgressFixture(), player = session()
        _ = await player.open(player.reset(), access: remote, source: "source", playlist: 10, scope: "one")
        for id: Int64 in 1...18 {
            let playing = song(id)
            player.select(playing)
            for tick in 1...400 {
                player.save(songID: playing.id, seconds: Double(tick) / 2, mode: "order", force: false,
                            every: SongloftPlaybackSession.backgroundSaveInterval)
                if tick.isMultiple(of: 10) { await player.drain() }
            }
        }
        // Each song at 5, 35, 65, 95, 125, 155 and 185 seconds.
        let writes = await remote.writes
        #expect(writes.count == 18 * 7)
        let firstSong: [Int64] = [5_000, 35_000, 65_000]
        #expect(Array(writes.prefix(3)) == firstSong)
        player.save(songID: song(18).id, seconds: 199, mode: "order", force: true,
                    every: SongloftPlaybackSession.backgroundSaveInterval)
        await player.drain()
        #expect(await remote.writes.last == 199_000)
    }

    /// The unsent write used to live among the settings every page watches, and moved on with each save.
    @Test func aWriteTheOlderVersionCouldNotSendStillArrivesFromItsOldPlace() async throws {
        let legacy = try #require(UserDefaults(suiteName: "SongloftTests.\(UUID().uuidString)"))
        let store = try #require(UserDefaults(suiteName: "SongloftTests.\(UUID().uuidString)"))
        func unsent(_ defaults: UserDefaults) -> [String] {
            defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("songloft.pending.") }
        }
        let remote = ProgressFixture()
        let older = SongloftPlaybackSession(defaults: legacy, legacyDefaults: legacy)
        _ = await older.open(older.reset(), access: remote, source: "source", playlist: 10, scope: "one")
        older.select(song(7))
        await remote.offline(true)
        older.save(songID: song(7).id, seconds: 90, mode: "order", force: true)
        await older.drain()
        #expect(unsent(legacy).count == 1)
        await remote.offline(false)

        let player = SongloftPlaybackSession(defaults: store, legacyDefaults: legacy)
        let start = await player.open(player.reset(), access: remote, source: "source", playlist: 10, scope: "one")
        #expect(start?.songID == song(7).id)
        #expect(start?.seconds == 90)
        #expect(await remote.writes == [90_000])
        #expect(unsent(legacy).isEmpty)
        #expect(unsent(store).isEmpty)

        player.select(song(7))
        await remote.offline(true)
        player.save(songID: song(7).id, seconds: 120, mode: "order", force: true)
        await player.drain()
        #expect(unsent(legacy).isEmpty, "new writes stay out of the old place")
        #expect(unsent(store).count == 1)
    }

    @Test func equalBookTitlesAndOverlappingChaptersHaveStableIdentities() async throws {
        let lists = try SongloftAPIProtocol.decoder().decode([SongloftPlaylist].self, from: Data(#"[{"id":5,"name":"Two","labels":["audiobook"]},{"id":3,"name":"Two","labels":["audiobook"]}]"#.utf8))
        let index = try await SongloftAudiobookIndex.build(books: lists, sourceID: "a") { id in
            id == 3 ? [7, 6] : [6, 5]
        }
        let tracks = try SongloftAPIProtocol.decoder().decode([SongloftTrack].self, from: Data(#"[{"id":6,"type":"local","format":"mp3","title":"Six"},{"id":5,"type":"local","format":"mp3","title":"Five"}]"#.utf8))
        let a = try #require(tracks[0].makeSong(sourceID: "a", books: index))
        let b = try #require(tracks[1].makeSong(sourceID: "a", books: index))
        #expect(SongloftAudiobookIndex.bookID(a) == 3)
        #expect(a.trackNumber == 2)
        #expect(a.genre == "Audiobook")
        #expect(SpokenWordBookGrouping.bookID(for: .init(song: a)) != SpokenWordBookGrouping.bookID(for: .init(song: b)))
        let id = ServerPlaylistIdentity.playlistID(sourceID: "one.two", serverPlaylistID: "5")
        #expect(SongloftPlaybackContext.mirror(id)?.source == "one.two")
        #expect(SongloftPlaybackContext.mirror(id)?.playlist == 5)
        #expect(SongloftProgressWrite(version: 0, songID: 1, seconds: .infinity) == nil)
    }
}

private actor ProgressFixture: SongloftProgressAccess {
    private(set) var conflicts = 0
    private(set) var writes: [Int64] = []
    private var versions: [Int64: Int64] = [:]
    private var state: [Int64: SongloftProgressWrite] = [:]
    private var unavailable = false
    func offline(_ enabled: Bool) { unavailable = enabled }
    func playlistProgress(id: Int64) async throws -> SongloftProgress {
        if unavailable { throw URLError(.notConnectedToInternet) }
        let data = state[id]
        return SongloftProgress(song: data.map { .init(id: $0.songID) }, positionMs: data?.positionMs ?? 0,
                                playMode: data?.playMode ?? "", completed: data?.completed ?? false,
                                invalid: false, version: versions[id, default: 0], updatedAt: nil)
    }
    func setPlaylistProgress(id: Int64, update: SongloftProgressWrite) async throws -> SongloftProgress {
        if unavailable { throw URLError(.notConnectedToInternet) }
        guard versions[id, default: 0] == update.version else {
            conflicts += 1
            throw SongloftServiceError.badServerResponse(409)
        }
        state[id] = update
        versions[id, default: 0] += 1
        writes.append(update.positionMs)
        return try await playlistProgress(id: id)
    }
    func clearPlaylistProgress(id: Int64) async throws {
        versions[id, default: 0] += 1
        state[id] = nil
    }
}
