import PrimuseKit
import XCTest
@testable import Primuse

/// 整张歌单、专辑的速度与升降调(#743):从它那里点播时里面的歌按它的来,单独设过的歌优先,换到别处点播就回到通用值。
@MainActor
final class CollectionSpeedPitchTests: XCTestCase {
    private var cleanups: [() -> Void] = []
    private let fast = MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2)

    override func tearDown() async throws {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        try await super.tearDown()
    }

    private func song(
        _ id: String, albumID: String? = nil, albumTitle: String = "Night Harbour", sourceID: String = "local-source"
    ) -> Song {
        Song(
            id: id, title: "Song \(id)", albumID: albumID, albumTitle: albumTitle, artistName: "Quiet Band",
            duration: 240, fileFormat: .flac, filePath: "/music/\(id).flac", sourceID: sourceID
        )
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("collection-speed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeLibrary(_ songs: [Song]) async throws -> MusicLibrary {
        let library = closingAtTeardown(MusicLibrary(storageDirectory: try makeDirectory().appendingPathComponent("library")))
        await library.addSongsAndWaitForCatalog(songs)
        return library
    }

    /// A player that never starts audio.
    private func makePlayer(library: MusicLibrary?, store: SongSpeedPitchStore? = nil) throws -> AudioPlayerService {
        let directory = try makeDirectory()
        let suite = "collection-speed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .effects
        settings.prewarmQueueCount = 0
        settings.audioCacheEnabled = false
        let modes = ListeningPlayModeStore.shared.ledger
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: TestMediaRemoteClient(),
            activateAudioSession: { _ in XCTFail("These tests must not start audio") }
        )
        let store = store ?? SongSpeedPitchStore(storeURL: directory.appendingPathComponent("song_speed_pitch.json"))
        player.transitionBoundary.songSpeedPitch.storeOverride = store
        let persistence = player.playbackSessionPersistence
        cleanups.append {
            player.speedPitchQueueReplaced()
            store.saveNow()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
        }
        return player
    }

    /// What playing from a playlist or an album page does to the queue, without the audio.
    private func queue(_ songs: [Song], from collection: SpeedPitchCollection?, on player: AudioPlayerService) {
        player.setQueue(songs, startAt: 0)
        player.speedPitchQueueInstalled(from: collection)
        player.currentSong = songs.first
    }

    private func assertPlays(
        _ player: AudioPlayerService, at rate: Float, cents: Float = 0, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(player.speedPitch.playbackRate, rate, "Shown.", file: file, line: line)
        XCTAssertEqual(player.requestedPlaybackRate, rate, "Published.", file: file, line: line)
        XCTAssertEqual(player.audioEngine.playbackRate, rate, "Heard.", file: file, line: line)
        XCTAssertEqual(player.audioEngine.userPitchCents, cents, "Heard.", file: file, line: line)
    }

    private func makePlaylistFixture() async throws -> (player: AudioPlayerService, songs: [Song], playlist: SpeedPitchCollection) {
        let songs = [song("a"), song("b"), song("elsewhere", albumTitle: "Low Tide")]
        let library = try await makeLibrary(songs)
        let playlist = library.createPlaylist(name: "Evening Walk")
        library.add(songIDs: ["a", "b"], toPlaylist: playlist.id)
        return (try makePlayer(library: library), songs, .playlist(playlist.id))
    }

    func testSongsPlayedFromAPlaylistUseItsSpeedAndOnlyThose() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        queue(songs, from: playlist, on: player)
        assertPlays(player, at: 1)
        player.songSpeedPitchStore.set(fast, for: playlist, name: "Evening Walk")
        assertPlays(player, at: 1.25, cents: 200)
        XCTAssertEqual(player.speedPitch.collection, playlist)
        XCTAssertFalse(player.speedPitch.isOnlyForThisSong)
        XCTAssertEqual(player.requestedPlaybackRate(for: songs[1]), 1.25)
        XCTAssertEqual(player.requestedPlaybackRate(for: songs[2]), 1, "Put in with “Play Next”, it is not one of the playlist's songs.")
        XCTAssertTrue(player.speedAndPitchCarryOver(from: songs[0], to: songs[1]))
        XCTAssertFalse(player.speedAndPitchCarryOver(from: songs[1], to: songs[2]))

        player.currentIndex = 2
        player.currentSong = songs[2]
        assertPlays(player, at: 1)
        XCTAssertNil(player.speedPitch.collection)
        player.songSpeedPitchStore.set(nil, for: playlist)
        player.currentIndex = 1
        player.currentSong = songs[1]
        assertPlays(player, at: 1)
    }

    func testTheSameSongPlayedFromElsewhereUsesTheGeneralSpeed() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        player.songSpeedPitchStore.set(fast, for: playlist, name: "Evening Walk")
        queue(songs, from: playlist, on: player)
        assertPlays(player, at: 1.25, cents: 200)
        // The song list: same songs, no playlist. The song that is on goes on, at the general speed.
        queue(songs, from: nil, on: player)
        assertPlays(player, at: 1)
        queue(songs, from: playlist, on: player)
        assertPlays(player, at: 1.25, cents: 200)
    }

    func testTheSongStillPlayingKeepsItsSpeedUntilTheNextQueueStarts() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        player.songSpeedPitchStore.set(fast, for: playlist, name: "Evening Walk")
        queue(songs, from: playlist, on: player)
        player.setQueue([songs[2], songs[1]], startAt: 0)
        player.speedPitchQueueInstalled(from: nil)
        assertPlays(player, at: 1.25, cents: 200)
        player.currentSong = songs[2]
        assertPlays(player, at: 1)
    }

    func testASongsOwnSpeedComesBeforeThePlaylists() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        let store = player.songSpeedPitchStore
        store.set(fast, for: playlist, name: "Evening Walk")
        store.set(MusicSpeedPitch(independentRate: 0.75), for: songs[0])
        queue(songs, from: playlist, on: player)
        assertPlays(player, at: 0.75)
        XCTAssertTrue(player.speedPitch.isOnlyForThisSong)
        XCTAssertNil(player.speedPitch.collection)
        player.speedPitch.isOnlyForThisSong = false
        assertPlays(player, at: 1.25, cents: 200)
    }

    func testTheSpeedKeyAdjustsThePlaylistAndLeavesTheGeneralSettingAlone() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        let store = player.songSpeedPitchStore
        store.set(fast, for: playlist, name: "Evening Walk")
        queue(songs, from: playlist, on: player)
        player.speedPitch.playbackRate = 1.5
        XCTAssertEqual(store.value(for: playlist), MusicSpeedPitch(independentRate: 1.5, pitchSemitones: 2))
        XCTAssertEqual(store.listedCollections.first?.record.title, "Evening Walk")
        XCTAssertEqual(player.playbackSettings.playbackRate, 1)
        assertPlays(player, at: 1.5, cents: 200)

        // Then kept for this song: the playlist gets back what it had.
        player.speedPitch.isOnlyForThisSong = true
        assertPlays(player, at: 1.5, cents: 200)
        XCTAssertEqual(store.value(for: playlist), fast)
        XCTAssertEqual(player.requestedPlaybackRate(for: songs[1]), 1.25)
        XCTAssertEqual(player.playbackSettings.musicSpeedPitch, MusicSpeedPitch())
    }

    func testAnAlbumPlayedWithoutSayingWhereFromIsStillThatAlbum() throws {
        let album = ["a", "b"].map { song($0, albumID: "harbour") }, other = song("c", albumID: "other")
        let player = try makePlayer(library: nil)
        player.songSpeedPitchStore.set(fast, for: .album("harbour"), name: "Night Harbour")
        queue(album, from: nil, on: player)
        assertPlays(player, at: 1.25, cents: 200)
        player.setSpeed(0.9, requestedFor: album)
        XCTAssertEqual(player.songSpeedPitchStore.value(for: .album("harbour"))?.rate, 0.9)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1)

        queue([album[0], other], from: nil, on: player)
        assertPlays(player, at: 1)
        queue([album[0]], from: nil, on: player)
        assertPlays(player, at: 1)
    }

    func testAfterARelaunchTheQueueIsStillThePlaylists() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        let store = player.songSpeedPitchStore
        store.set(fast, for: playlist, name: "Evening Walk")
        queue(songs, from: playlist, on: player)

        let relaunched = try makePlayer(library: player.library, store: store)
        XCTAssertEqual(relaunched.transitionBoundary.songSpeedPitch.queueCollection, playlist)
        relaunched.currentSong = songs[0]
        assertPlays(relaunched, at: 1.25, cents: 200)
    }

    func testARequestCarriesWhereItWasPlayedFrom() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        player.songSpeedPitchStore.set(fast, for: playlist, name: "Evening Walk")
        // The files are not there, so the player moves on through the queue; where it came from stays known.
        await player.play(queue: songs, startingAt: 0, from: playlist)
        XCTAssertEqual(player.transitionBoundary.songSpeedPitch.queueCollection, playlist)
        XCTAssertEqual(player.requestedPlaybackRate(for: songs[1]), 1.25)
        await player.play(queueIDs: songs.map(\.id), startingAt: 0)
        XCTAssertNil(player.transitionBoundary.songSpeedPitch.queueCollection)
        await player.play(queueIDs: songs.map(\.id), startingAt: 0, from: playlist)
        XCTAssertEqual(player.transitionBoundary.songSpeedPitch.queueCollection, playlist)
    }

    func testTheLabelsSayWhereTheSpeedComesFrom() async throws {
        let (player, songs, playlist) = try await makePlaylistFixture()
        player.songSpeedPitchStore.set(MusicSpeedPitch(), for: playlist, name: "Evening Walk")
        player.playbackSettings.playbackRate = 1.25
        XCTAssertNil(SongSpeedPitchText.settingsNote(player))
        queue(songs, from: playlist, on: player)
        let badge = SongSpeedPitchText.kindName(playlist)
        XCTAssertEqual(SongSpeedPitchText.badge(player), badge)
        XCTAssertTrue(SongSpeedPitchText.rowValue("1×", player).hasSuffix(badge))
        XCTAssertTrue(SongSpeedPitchText.note(player).hasPrefix(SongSpeedPitchText.inUseNote(playlist)))
        XCTAssertNotNil(SongSpeedPitchText.settingsNote(player))
    }

    func testBooksAndAppleMusicAlbumsDoNotOfferIt() {
        let album = Album(id: "harbour", title: "Night Harbour")
        XCTAssertNil(CollectionSpeedPitchTarget.album(album, songs: []))
        XCTAssertNil(CollectionSpeedPitchTarget.album(
            album, songs: [song("a", sourceID: AppleMusicLibraryService.systemSourceID)]
        ))
        XCTAssertEqual(CollectionSpeedPitchTarget.album(album, songs: [song("a")])?.collection, .album("harbour"))
    }
}
