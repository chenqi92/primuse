import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 单曲循环在曲尾怎么接下一遍:开着无缝播放或淡入淡出时直接接上(不拿这首交叉混合自身)。
/// 高保真直通本来就不做淡入淡出;「淡入淡出」开着(无缝播放随之关掉)时一样直接接上,不在每遍之间停一下。
/// 不同的两首在高保真下仍是重新起播。
@MainActor
final class RepeatOneLoopTransitionTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        cleanups.reversed().forEach { $0() }
        cleanups = []
        super.tearDown()
    }

    private func song(_ id: String) -> Song {
        Song(id: id, title: "Song \(id)", albumTitle: "Album", artistName: "Artist", duration: 240,
             fileFormat: .flac, filePath: "/music/\(id).flac", sourceID: "local-source")
    }

    private func makeQueuedPlayer(_ songs: [Song]) throws -> AudioPlayerService {
        let suite = "repeat-one-loop-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("repeat-one-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let modes = ListeningPlayModeStore.shared.ledger
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("These tests must not start audio") }
        )
        let persistence = player.playbackSessionPersistence
        cleanups.append {
            player.persistPlaybackSession(flushImmediately: true)
            XCTAssertNil(persistence.drain().failureDescription)
            ListeningPlayModeStore.shared.update { $0 = modes }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        player.setQueue(songs, startAt: 0)
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.isApplyingListeningPlayMode = false
        player.currentSong = songs.first
        return player
    }

    func testHighFidelityRepeatOneLoopsSeamlesslyWithCrossfadeOn() throws {
        let player = try makeQueuedPlayer([song("current"), song("next")])
        player.repeatMode = .one
        XCTAssertEqual(player.nextQueueEntryInQueue()?.id, player.queueEntries[0].id)
        var settings = player.playbackSettings.snapshot()
        settings.outputMode = .highFidelity
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = true
        XCTAssertFalse(player.shouldUseCrossfade(settings), "the direct graph never crossfades")
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless,
                       "crossfade on: the loop joins its own start, on the direct graph too")

        settings.gaplessEnabled = true
        settings.crossfadeEnabled = false
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless, "gapless on")
        settings.gaplessEnabled = false
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart, "neither on: restart as before")
    }

    func testHighFidelityCrossfadeSettingKeepsRestartingBetweenDifferentSongs() throws {
        let player = try makeQueuedPlayer([song("current"), song("next")])
        var settings = player.playbackSettings.snapshot()
        settings.outputMode = .highFidelity
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = true
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
        player.repeatMode = .all
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .restart)
    }

    func testEffectsRepeatOneStillLoopsSeamlesslyInsteadOfCrossfadingItself() throws {
        let player = try makeQueuedPlayer([song("current")])
        player.repeatMode = .one
        var settings = player.playbackSettings.snapshot()
        settings.outputMode = .effects
        settings.gaplessEnabled = false
        settings.crossfadeEnabled = true
        XCTAssertTrue(player.shouldUseCrossfade(settings))
        XCTAssertEqual(player.continuousTransitionPlan(settings: settings), .seamless)
    }
}
