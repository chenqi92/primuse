import PrimuseKit
import XCTest
@testable import Primuse

/// Mac「更多」里速度、升降调两项的当前值跟着正在放的这首走(REQ-495)。
@MainActor
final class MacSongSpeedPitchPanelTests: XCTestCase {
    func testThePanelsShowTheSongsOwnSpeedAndKeyAndTheGeneralOnesForOthers() throws {
        let suite = "mac-song-speed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let modes = ListeningPlayModeStore.shared.ledger
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        settings.outputMode = .effects
        settings.playbackRate = 1.1
        let store = SongSpeedPitchStore(storeURL: directory.appendingPathComponent("song_speed_pitch.json"))
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            mediaRemote: TestMediaRemoteClient(),
            activateAudioSession: { _ in XCTFail("This test must not start audio") }
        )
        player.transitionBoundary.songSpeedPitch.storeOverride = store
        let persistence = player.playbackSessionPersistence
        defer {
            store.saveNow()
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        func song(_ id: String) -> Song {
            Song(id: id, title: "Song \(id)", artistName: "Quiet Band", duration: 240,
                 fileFormat: .flac, filePath: "/music/\(id).flac", sourceID: "local-source")
        }
        let plain = song("plain"), chosen = song("chosen")
        player.setQueue([plain, chosen], startAt: 0)
        player.currentSong = plain
        store.set(MusicSpeedPitch(independentRate: 1.25, pitchSemitones: 2), for: chosen)

        XCTAssertEqual(MacPlaybackRatePanel.currentRate(player), 1.1)
        XCTAssertEqual(MacPlaybackPitchPanel.displayedValue(player), PlaybackPitchText.valueLabel(0))
        XCTAssertFalse(player.speedPitch.isOnlyForThisSong)

        player.currentSong = chosen
        XCTAssertEqual(MacPlaybackRatePanel.currentRate(player), 1.25)
        XCTAssertEqual(MacPlaybackPitchPanel.displayedValue(player), "+2")

        player.speedPitch.setVarispeed(speedPercent: 75)
        XCTAssertTrue(MacPlaybackPitchPanel.isVarispeed(player))
        XCTAssertEqual(MacPlaybackRatePanel.currentRate(player), 0.75)
        XCTAssertEqual(settings.playbackRate, 1.1, "The panel moved this song's numbers, not everyone's.")

        player.currentSong = plain
        XCTAssertFalse(MacPlaybackPitchPanel.isVarispeed(player))
        XCTAssertEqual(MacPlaybackRatePanel.currentRate(player), 1.1)
    }
}
