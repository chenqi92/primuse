import Foundation
import MediaPlayer
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MediaRemoteCommandTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        for cleanup in cleanups.reversed() { cleanup() }
        cleanups.removeAll()
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "mediaremote-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        cleanups.append { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mediaremote-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makePlayer(library: MusicLibrary? = nil) throws -> AudioPlayerService {
        let directory = makeDirectory()
        let defaults = try makeDefaults()
        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("MediaRemote tests must not activate audio") }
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

    private func makeSong(_ id: String = UUID().uuidString, genre: String? = nil) -> Song {
        Song(
            id: id,
            title: "Track \(id)",
            albumTitle: "Album",
            artistName: "Artist",
            duration: 240,
            fileFormat: .flac,
            filePath: "/music/\(id).flac",
            sourceID: "local-source",
            genre: genre
        )
    }

    func testShuffleAndRepeatCommandsSyncWithMediaRemoteCenter() throws {
        let player = try makePlayer()
        let tracks = [makeSong("a"), makeSong("b")]
        player.setQueue(tracks, startAt: 0)
        player.currentSong = tracks[0]
        player.currentItemIsSpokenWord = false
        player.updateNowPlayingInfo()

        let center = MPRemoteCommandCenter.shared()
        XCTAssertTrue(center.changeShuffleModeCommand.isEnabled)
        XCTAssertTrue(center.changeRepeatModeCommand.isEnabled)

        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.items), .success)
        XCTAssertTrue(player.shuffleEnabled)
        XCTAssertEqual(center.changeShuffleModeCommand.currentShuffleType, .items)

        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.off), .success)
        XCTAssertFalse(player.shuffleEnabled)
        XCTAssertEqual(center.changeShuffleModeCommand.currentShuffleType, .off)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.one), .success)
        XCTAssertEqual(player.repeatMode, .one)
        XCTAssertEqual(center.changeRepeatModeCommand.currentRepeatType, .one)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.all), .success)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertEqual(center.changeRepeatModeCommand.currentRepeatType, .all)

        XCTAssertEqual(player.handleRemoteChangeRepeatModeCommand(.off), .success)
        XCTAssertEqual(player.repeatMode, .off)
        XCTAssertEqual(center.changeRepeatModeCommand.currentRepeatType, .off)
    }

    func testPlaybackRateCommandRespectsOutputModeAndSpokenWord() throws {
        let player = try makePlayer()
        let song = makeSong("rate-music")
        player.setQueue([song], startAt: 0)
        player.currentSong = song
        player.currentItemIsSpokenWord = false

        player.playbackSettings.outputMode = .highFidelity
        player.updateNowPlayingInfo()
        let center = MPRemoteCommandCenter.shared()
        XCTAssertFalse(center.changePlaybackRateCommand.isEnabled)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.25), .commandFailed)

        player.playbackSettings.outputMode = .effects
        player.updateNowPlayingInfo()
        XCTAssertTrue(center.changePlaybackRateCommand.isEnabled)
        XCTAssertEqual(
            center.changePlaybackRateCommand.supportedPlaybackRates.map(\.floatValue),
            RemoteCommandTransportPolicy.supportedPlaybackRates
        )
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.25), .success)
        XCTAssertEqual(player.playbackSettings.playbackRate, 1.25, accuracy: 0.001)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(0), .commandFailed)

        // Spoken word allows rate adjustments regardless of music output mode and disables shuffle.
        let chapter = makeSong("rate-book", genre: "Audiobook")
        player.setQueue([chapter], startAt: 0)
        player.currentSong = chapter
        player.currentItemIsSpokenWord = true
        if let bookID = player.currentBookID {
            cleanups.append { SpokenWordStore.shared.setPlaybackRate(nil, forBookID: bookID) }
        }
        player.playbackSettings.outputMode = .highFidelity
        player.updateNowPlayingInfo()
        XCTAssertTrue(center.changePlaybackRateCommand.isEnabled)
        XCTAssertFalse(center.changeShuffleModeCommand.isEnabled)
        XCTAssertEqual(player.handleRemoteChangeShuffleModeCommand(.items), .commandFailed)
        XCTAssertEqual(player.handleRemoteChangePlaybackRateCommand(1.5), .success)
        XCTAssertEqual(player.currentSpokenWordRate, 1.5, accuracy: 0.001)
    }

    func testLikeCommandWorksCrossPlatformIncludingMacOS() async throws {
        let libraryDir = makeDirectory()
        let library = MusicLibrary(storageDirectory: libraryDir)
        await library.whenReady()
        let track = makeSong("like-track")
        library.addSongs([track])

        let player = try makePlayer(library: library)
        player.setQueue([track], startAt: 0)
        player.currentSong = track
        player.playbackSettings.lockScreenShowsLike = true
        player.updateNowPlayingInfo()

        let center = MPRemoteCommandCenter.shared()
        XCTAssertTrue(center.likeCommand.isEnabled)
        XCTAssertFalse(center.likeCommand.isActive)

        XCTAssertEqual(player.handleRemoteLikeCommand(isNegative: false), .success)
        XCTAssertTrue(library.isLiked(songID: track.id))
        XCTAssertTrue(center.likeCommand.isActive)

        XCTAssertEqual(player.handleRemoteLikeCommand(isNegative: true), .success)
        XCTAssertFalse(library.isLiked(songID: track.id))
        XCTAssertFalse(center.likeCommand.isActive)

        player.playbackSettings.lockScreenShowsLike = false
        player.updateNowPlayingInfo()
        XCTAssertFalse(center.likeCommand.isEnabled)
    }
}
