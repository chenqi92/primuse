import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class SmartShufflePlayerTests: XCTestCase {
    func testShuffleUsesPersistedPlaysAndAppliesNewPlaysOnlyOnce() async throws {
        let suite = "ShuffleHistory-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = ShufflePlayCountStore.shared
        defer {
            store.resetForTesting()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history.json"), temporaryLedger: true,
                                       defaults: defaults)
        let ledger = try await history.historyDatabase()
        let song = makeFixtureSongs()[0]
        let previous = (0..<3).map {
            ListeningLedger.Play(songID: song.id, title: song.title, artist: "Solace", album: "Rainfall",
                                 playedAt: Date(timeIntervalSince1970: Double(100 + $0)), listenedSec: 60,
                                 sourceID: song.sourceID)
        }
        _ = try await Task.detached { try ledger.insert(previous) }.value
        XCTAssertTrue(history.entries.isEmpty)
        await store.loadLifetimeCountsIfNeeded(history: history)?.value
        let candidate = ShuffleCandidate(songID: song.id, artistKey: nil, serverPlayCount: 0)
        func count() -> Int { store.playCounts(library: nil, history: history).songPlayCount(candidate) }
        XCTAssertEqual(count(), 3)
        history.record(song: song, startedAt: Date().addingTimeInterval(-90), listenedSec: 60)
        XCTAssertEqual(count(), 4)
        try await history.waitForHistoryWrites()
        XCTAssertEqual(count(), 4)
        history.clearAll()
        try await history.waitForHistoryWrites()
        await store.loadLifetimeCountsIfNeeded(history: history)?.value
        XCTAssertEqual(count(), 0)
    }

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

    func testEarlySkipSteeringPreservesPlayNextAndShownUpNextRows() async throws {
        let suite = "smart-shuffle-pin-\(UUID().uuidString)"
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
        settings.shufflePreference = .frequentSongs
        let player = AudioPlayerService(
            library: library,
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Smart shuffle tests must not start audio") }
        )
        player.repeatMode = .off

        let faye0 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-0"))
        let faye1 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-1"))
        let faye2 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-2"))
        let faye3 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye-3"))
        let band0 = try XCTUnwrap(library.unobservedVisibleSong(id: "band-0"))
        let band1 = try XCTUnwrap(library.unobservedVisibleSong(id: "band-1"))

        // 1. Shuffle on, "Play Next" two songs (both by the skipped artist), early skip:
        //    both hand-queued songs must remain immediately next in exact order while the
        //    auto-shuffled tail after them is steered away from the skipped artist.
        player.setQueue([faye0, faye3, band0, band1], startAt: 0)
        player.currentSong = faye0
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3]
        player.shufflePosition = 0
        XCTAssertNotNil(player.insertNextInQueue([faye1, faye2]))

        let beforePlayNextOrder = player.shuffledIndices.map { player.queueEntries[$0].song.id }
        XCTAssertEqual(Array(beforePlayNextOrder.prefix(4)), ["faye-0", "faye-1", "faye-2", "faye-3"])

        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 4, duration: 200)
        let afterPlayNextOrder = player.shuffledIndices.map { player.queueEntries[$0].song.id }
        XCTAssertEqual(Array(afterPlayNextOrder.prefix(3)), ["faye-0", "faye-1", "faye-2"],
                       "Play Next songs must stay immediately next after an early skip")
        XCTAssertNotEqual(player.queueEntries[player.shuffledIndices[3]].song.artistName, "Faye",
                          "Unseen auto-shuffled tracks after hand-queued songs should still be steered")

        // 2. Rows already shown in Up Next stay fixed; steering only touches unseen rows after them.
        player.setQueue([faye0, faye1, faye2, faye3, band0, band1], startAt: 0)
        player.currentSong = faye0
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3, 4, 5]
        player.shufflePosition = 0
        player.noteUpNextEntryShown(player.queueEntries[1].id)
        player.noteUpNextEntryShown(player.queueEntries[2].id)

        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 4, duration: 200)
        let afterVisibleOrder = player.shuffledIndices.map { player.queueEntries[$0].song.id }
        XCTAssertEqual(Array(afterVisibleOrder.prefix(3)), ["faye-0", "faye-1", "faye-2"],
                       "Rows already shown in Up Next must not move on early skip")
        XCTAssertNotEqual(player.queueEntries[player.shuffledIndices[3]].song.artistName, "Faye",
                          "Unseen rows beyond shown Up Next entries should still be steered")

        // 3. prepareSmartSignals stays off-main without a catalog (song recency works, no main-actor lookup loop)
        //    and computes artist recency off-main when a catalog is available (including in the second half of a 10-min bucket).
        let preparingLib = MusicLibrary.makePreparing(storageDirectory: directory.appendingPathComponent("prep-lib", isDirectory: true))
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("history-nocat.json"))
        let t0 = Date(timeIntervalSince1970: 1_800_010_000)
        history.record(song: faye0, startedAt: t0, listenedSec: 120)
        let noCatalogSignals = await ShufflePlayCountStore.shared.prepareSmartSignals(
            for: preparingLib, catalog: nil, history: history, now: t0.addingTimeInterval(60)
        )
        XCTAssertLessThan(noCatalogSignals.recency.songMultiplier(songID: faye0.id), 0.1)

        let catalogSignals = await ShufflePlayCountStore.shared.prepareSmartSignals(
            for: library, history: history, now: t0.addingTimeInterval(60)
        )
        var resolver = ShuffleArtistKeyResolver()
        let fayeKey = try XCTUnwrap(resolver.artistKey(artistName: faye0.artistName, artistID: faye0.artistID))
        XCTAssertLessThan(catalogSignals.recency.artistMultiplier(artistKey: fayeKey), 1.0)

        await library.stopCatalogMirror()
    }
}
