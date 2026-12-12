import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 随机播放按存下的过渡往下接(#519 第三步):开关开着、淡入淡出开着时,存了 A → B 的两首
/// 在随机顺序里总是挨着,完全随机(默认档)和按播放次数加权的档位都一样;别的时候照常随机。
@MainActor
final class ShuffleSavedTransitionTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShuffleSavedTransition-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func playbackSettings() throws -> PlaybackSettingsStore {
        let suite = "ShuffleSavedTransition.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.outputMode = .effects
        settings.prewarmQueueCount = 0
        settings.audioCacheEnabled = false
        settings.crossfadeEnabled = true
        return settings
    }

    private func song(_ id: String) -> Song {
        Song(id: id, title: "Song \(id)", artistName: "Artist \(id)", duration: 200, fileFormat: .wav,
             filePath: "/tmp/\(id).wav", sourceID: "shuffle-saved-transition")
    }

    /// 洗 `rounds` 次,数 B 紧跟在 A 后面的次数。
    private func adjacentRounds(_ player: AudioPlayerService, from: Int, to: Int, rounds: Int = 20) -> Int {
        (0..<rounds).filter { _ in
            let order = player.shuffledQueueIndices(0..<player.queueEntries.count)
            XCTAssertEqual(order.sorted(), Array(0..<player.queueEntries.count))
            guard let position = order.firstIndex(of: from), position + 1 < order.count else { return false }
            return order[position + 1] == to
        }.count
    }

    func testShuffleKeepsASavedPairTogetherOnlyWhenItWouldBeHeard() throws {
        let settings = try playbackSettings()
        let store = SavedSongTransitionStore(
            storeURL: try temporaryDirectory().appendingPathComponent("saved_song_transitions.json")
        )
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        player.transitionBoundary.savedTransitionStoreOverride = store
        let songs = (0..<12).map { song("s\($0)") }
        player.setQueue(songs)
        player.shuffleEnabled = false
        // s3 → s8:随机顺序里 s8 总在 s3 后面接着放。
        XCTAssertNil(player.savedTransitionShuffleLinks(), "Nothing saved yet")
        store.save(SavedSongTransition(blendStart: 180, blendLength: 8), from: songs[3], to: songs[8])
        XCTAssertNotNil(player.savedTransitionShuffleLinks())
        for preference in [ShufflePreference.uniform, .rareSongs] {
            settings.shufflePreference = preference
            XCTAssertNotNil(player.savedTransitionShuffleLinks(), "\(preference)")
            XCTAssertEqual(adjacentRounds(player, from: 3, to: 8), 20, "\(preference)")

            // 各入口自己排好的整张列表也一样。
            for _ in 0..<10 {
                let ordered = player.shufflePlayOrder(songs).map(\.id)
                XCTAssertEqual(ordered.sorted(), songs.map(\.id).sorted())
                let position = try XCTUnwrap(ordered.firstIndex(of: "s3"))
                XCTAssertEqual(position + 1 < ordered.count ? ordered[position + 1] : nil, "s8", "\(preference) \(ordered)")
            }

            // 打头的那首不动,从它接起。
            for _ in 0..<10 {
                XCTAssertEqual(Array(player.shuffledQueueIndices(0..<12, leading: 3).prefix(2)), [3, 8], "\(preference)")
            }
        }

        settings.shuffleFollowsSavedTransitions = false
        XCTAssertNil(player.savedTransitionShuffleLinks())
        XCTAssertLessThan(adjacentRounds(player, from: 3, to: 8), 20, "Switched off")
        settings.shuffleFollowsSavedTransitions = true

        settings.crossfadeEnabled = false
        XCTAssertNil(player.savedTransitionShuffleLinks(), "Saved transitions only play with crossfade on")
        settings.crossfadeEnabled = true

        store.delete(from: songs[3], to: songs[8])
        XCTAssertNil(player.savedTransitionShuffleLinks(), "Deleted")
    }

    func testTheSettingDefaultsOnAndSurvivesOlderSettings() throws {
        let decoded = try JSONDecoder().decode(PlaybackSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(decoded.shuffleFollowsSavedTransitions)
        var settings = PlaybackSettings()
        settings.shuffleFollowsSavedTransitions = false
        let roundTrip = try JSONDecoder().decode(PlaybackSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(roundTrip.shuffleFollowsSavedTransitions)
        XCTAssertFalse(PlaybackSettings.deviceLocalFields.names.contains("shuffleFollowsSavedTransitions"))
    }
}
