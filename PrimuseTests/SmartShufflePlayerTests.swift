import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SmartShufflePlayerTests: XCTestCase {
    private func makeFixtureSongs() -> [Song] {
        var songs: [Song] = []
        for i in 0..<12 {
            songs.append(Song(
                id: "faye-\(i)", title: "Faye \(i)", albumTitle: i < 6 ? "Blue" : "Green",
                artistName: "Faye", trackNumber: (i % 6) + 1, duration: 200,
                fileFormat: .flac, filePath: "/faye/\(i).flac", sourceID: "local-smart",
                genre: "Jazz", year: 2001
            ))
        }
        for i in 0..<24 {
            songs.append(Song(
                id: "band-\(i)", title: "Band \(i)", albumTitle: "Album \(i % 6)",
                artistName: "Band \(i % 6)", trackNumber: (i / 6) + 1, duration: 210,
                fileFormat: .flac, filePath: "/band/\(i).flac", sourceID: "local-smart",
                genre: i.isMultiple(of: 2) ? "Rock" : "Pop", year: 2005 + (i % 6)
            ))
        }
        return songs
    }

    func testSmartShuffleSpreadsArtistsAndManualEarlySkipSteersQueue() async throws {
        let suite = "smart-shuffle-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let fixture = makeFixtureSongs()
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("lib", isDirectory: true))
        library.addSongs(fixture, affectedSourceIDs: ["local-smart"])
        await library.waitForPendingIndex()

        let settings = PlaybackSettingsStore(
            defaults: defaults,
            cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Smart shuffle tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off

        let indexed = fixture.compactMap { library.unobservedVisibleSong(id: $0.id) }
        XCTAssertEqual(indexed.count, fixture.count)

        // 0. Uniform preference stays strictly unweighted even when smart signals are warmed.
        library.setLiked(songID: "faye-0", isLiked: true, propagatesServerMutation: false)
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"))
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        history.record(song: indexed[0], startedAt: t0, listenedSec: 120)
        history.record(song: indexed[1], startedAt: t0.addingTimeInterval(300), listenedSec: 120)
        history.record(song: indexed[2], startedAt: t0.addingTimeInterval(600), listenedSec: 120)
        // Pin PlayHistoryStore newest-first ordering relied on by recency early-exit.
        XCTAssertEqual(history.entries.map(\.songID), [indexed[2].id, indexed[1].id, indexed[0].id])
        for i in 0..<(history.entries.count - 1) {
            XCTAssertGreaterThanOrEqual(history.entries[i].playedAt, history.entries[i + 1].playedAt)
        }
        let signals = await ShufflePlayCountStore.shared.prepareSmartSignals(
            for: library, history: history, now: t0.addingTimeInterval(900)
        )
        XCTAssertTrue(signals.isLiked("faye-0"))
        XCTAssertLessThan(signals.recency.songMultiplier(songID: indexed[2].id), 0.1)
        settings.shufflePreference = .uniform
        XCTAssertNil(ShufflePlayCountStore.shared.weighting(for: .uniform, library: library))
        XCTAssertNotNil(ShufflePlayCountStore.shared.weighting(for: .frequentSongs, library: library))

        // 1. Weighted shufflePlayOrder spreads Faye's 12 songs instead of clumping them back-to-back.
        settings.shufflePreference = .frequentSongs
        var maxStreak = 0
        for _ in 0..<5 {
            let ordered = player.shufflePlayOrder(indexed)
            XCTAssertEqual(Set(ordered.map(\.id)), Set(indexed.map(\.id)))
            var streak = 0
            for song in ordered {
                if song.artistName == "Faye" {
                    streak += 1
                    maxStreak = max(maxStreak, streak)
                } else {
                    streak = 0
                }
            }
        }
        XCTAssertLessThanOrEqual(maxStreak, 2)

        // 2. Manual early skip steers upcoming shuffle order away from the skipped artist/album,
        //    preserving 0...shufflePosition, while a late skip (or .uniform) does nothing.
        let faye0 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-0"))
        let faye1 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-1"))
        let faye2 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-2"))
        let band0 = try XCTUnwrap(library.unobservedVisibleSong(id: "band-0"))
        let band1 = try XCTUnwrap(library.unobservedVisibleSong(id: "band-1"))
        let queue = [faye0, faye1, faye2, band0, band1]
        player.setQueue(queue, startAt: 0)
        player.currentSong = faye0
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3, 4]
        player.shufflePosition = 0

        settings.shufflePreference = .uniform
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 5, duration: 200)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4])

        settings.shufflePreference = .frequentSongs
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 45, duration: 200)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4])

        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 5, duration: 200)
        XCTAssertEqual(player.shuffledIndices.first, 0)
        let steeredNext = player.queueEntries[player.shuffledIndices[1]].song
        XCTAssertNotEqual(steeredNext.artistName, "Faye")
        XCTAssertEqual(Set(player.shuffledIndices), Set(0..<queue.count))
        XCTAssertFalse(player.currentShuffleSessionFeedback().isEmpty)

        // 3. New queue automatically resets ephemeral session skip feedback.
        player.setQueue([band0, band1], startAt: 0)
        XCTAssertTrue(player.currentShuffleSessionFeedback().isEmpty)
        await library.stopCatalogMirror()
    }
}
