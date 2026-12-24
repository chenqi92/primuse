import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// #166: a music queue that runs out keeps going with similar songs, shown
/// under the autoplay divider; the listener's own additions play first.
final class AutoContinuationPlayerTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() {
        cleanups.forEach { $0() }
        cleanups = []
        super.tearDown()
    }

    private func song(_ id: String, artist: String, album: String, genre: String, track: Int) -> Song {
        Song(
            id: id, title: "Song \(id)", albumID: "album-\(album)", albumTitle: album, artistName: artist,
            trackNumber: track, duration: 200, fileFormat: .flac,
            filePath: "/\(artist)/\(album)/\(id).flac", sourceID: "local-source", genre: genre, year: 2001
        )
    }

    private var library: [Song] {
        var songs: [Song] = []
        for track in 0..<7 { songs.append(song("faye\(track)", artist: "Faye", album: "Blue", genre: "Jazz", track: track + 1)) }
        for track in 0..<7 { songs.append(song("faye-b\(track)", artist: "Faye", album: "Green", genre: "Jazz", track: track + 1)) }
        for index in 0..<30 { songs.append(song("rock\(index)", artist: "Band \(index % 6)", album: "Loud \(index % 6)", genre: "Rock", track: index)) }
        return songs
    }

    @MainActor
    private func makePlayer() async throws -> AudioPlayerService {
        let suite = "auto-continuation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let songs = library
        let musicLibrary = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        musicLibrary.addSongs(songs, affectedSourceIDs: ["local-source"])
        for _ in 0..<500 where musicLibrary.unobservedVisibleSong(id: songs.last!.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(musicLibrary.unobservedVisibleSong(id: songs.last!.id))
        let player = AudioPlayerService(
            library: musicLibrary,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Queue tests must not start audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off
        return player
    }

    @MainActor
    private func continueQueue(_ player: AudioPlayerService) async {
        player.scheduleAutoContinuationIfNeeded()
        await player.autoContinuationTask?.value
    }

    @MainActor
    func testOneSongQueueIsFollowedBySimilarSongsUnderAutoplay() async throws {
        let player = try await makePlayer()
        let seed = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye0"))
        player.setQueue([seed], startAt: 0)
        XCTAssertEqual(player.autoContinuationDecision, .similarSongs)

        await continueQueue(player)

        let added = Array(player.queueEntries.dropFirst())
        XCTAssertFalse(added.isEmpty)
        XCTAssertLessThanOrEqual(added.count, QueueContinuationPolicy.batchSize)
        XCTAssertTrue(added.allSatisfy { player.isAutoContinuationEntry($0) })
        XCTAssertFalse(added.contains { $0.song.id == seed.id })
        XCTAssertEqual(Set(added.map(\.song.id)).count, added.count)
        // The most similar come first: the same artist, then variety.
        XCTAssertEqual(added.first?.song.artistName, "Faye")
        XCTAssertLessThanOrEqual(added.filter { $0.song.albumTitle == "Blue" }.count, 3)
        XCTAssertLessThanOrEqual(added.filter { $0.song.artistName == "Faye" }.count, 5)

        let upNext = QueueContinuationPolicy.splitUpcoming(player.upcomingQueueEntries) {
            player.isAutoContinuationEntry($0.entry)
        }
        XCTAssertTrue(upNext.queued.isEmpty)
        XCTAssertEqual(upNext.autoplay.count, added.count)

        // Songs the listener queues play before the autoplay songs.
        let extra = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "rock29"))
        player.appendToQueue([extra])
        XCTAssertEqual(player.queuedSong(at: 1)?.id, extra.id)
        XCTAssertFalse(player.isAutoContinuationEntry(player.queueEntries[1]))

        // The queue has songs ahead now: nothing more is added.
        player.scheduleAutoContinuationIfNeeded()
        XCTAssertNil(player.autoContinuationTask)
    }

    /// #81: casting to a speaker with the screen off, on the last queued song.
    /// The queue goes on by itself, so the app must stay awake to push it.
    @MainActor
    func testCastingStaysAwakeOnTheLastSongWhenTheQueueContinuesByItself() async throws {
        let player = try await makePlayer()
        let seed = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye0"))
        player.setQueue([seed], startAt: 0)
        player.castingRenderer = RemoteRenderer(
            udn: "speaker", friendlyName: "Speaker", host: "localhost",
            location: try XCTUnwrap(URL(string: "http://localhost/renderer")), lastSeen: Date()
        )
        player.isPlaying = true
        defer {
            player.isPlaying = false
            player.castingRenderer = nil
        }
        XCTAssertNil(player.nextSongInQueue())
        XCTAssertFalse(player.castingSession.servesLocalMedia)
        XCTAssertTrue(player.shouldMaintainCastingKeepAlive)

        // Nothing follows: no reason to hold the app in the background.
        player.playbackSettings.autoContinueSimilarEnabled = false
        XCTAssertFalse(player.shouldMaintainCastingKeepAlive)
        player.playbackSettings.autoContinueSimilarEnabled = true
        player.isPlaying = false
        XCTAssertFalse(player.shouldMaintainCastingKeepAlive)
    }

    #if os(iOS)
    /// Nothing was found to go on with: the silence kept for the next song ends
    /// with the queue, so the audio session goes back to other apps.
    @MainActor
    func testCastingQueueThatReallyEndsReleasesTheAudioSession() async throws {
        let player = try await makePlayer()
        player.castingRenderer = RemoteRenderer(
            udn: "speaker", friendlyName: "Speaker", host: "localhost",
            location: try XCTUnwrap(URL(string: "http://localhost/renderer")), lastSeen: Date()
        )
        defer {
            player.audioEngine.stopSilenceKeepAlive()
            player.castingRenderer = nil
        }
        player.audioEngine.startSilenceKeepAlive()
        try XCTSkipUnless(player.audioEngine.isSilenceKeepAliveRunning, "This host cannot start an audio engine")

        player.isPlaying = false
        player.deactivateAudioSessionAtTrackEndIfAppropriate()
        XCTAssertFalse(player.audioEngine.isSilenceKeepAliveActive)
    }
    #endif

    @MainActor
    func testQueueEndsAsBeforeWhenSwitchedOffRepeatingOrShuffling() async throws {
        let player = try await makePlayer()
        let seed = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye0"))
        player.setQueue([seed], startAt: 0)

        player.playbackSettings.autoContinueSimilarEnabled = false
        player.scheduleAutoContinuationIfNeeded()
        XCTAssertNil(player.autoContinuationTask)

        player.playbackSettings.autoContinueSimilarEnabled = true
        player.repeatMode = .all
        player.scheduleAutoContinuationIfNeeded()
        XCTAssertNil(player.autoContinuationTask)

        // Shuffle keeps its own library continuation.
        player.shuffleEnabled = true
        player.repeatMode = .off
        XCTAssertEqual(player.autoContinuationDecision, .shuffleFromLibrary)
        player.scheduleAutoContinuationIfNeeded()
        XCTAssertNil(player.autoContinuationTask)
        XCTAssertEqual(player.queueCount, 1)
    }

    @MainActor
    func testATopUpStartedBeforeShuffleWasTurnedOnAddsNothing() async throws {
        let player = try await makePlayer()
        let seed = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye0"))
        player.setQueue([seed], startAt: 0)
        player.scheduleAutoContinuationIfNeeded()
        XCTAssertNotNil(player.autoContinuationTask)
        player.shuffleEnabled = true
        await player.autoContinuationTask?.value
        XCTAssertTrue(player.autoContinuationEntryIDs.isEmpty)
    }

    @MainActor
    func testANewQueueDropsTheAutoplayMarks() async throws {
        let player = try await makePlayer()
        let seed = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye0"))
        player.setQueue([seed], startAt: 0)
        await continueQueue(player)
        XCTAssertFalse(player.autoContinuationEntryIDs.isEmpty)

        let other = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "rock0"))
        player.setQueue([other, seed], startAt: 0)
        XCTAssertTrue(player.autoContinuationEntryIDs.isEmpty)
        XCTAssertEqual(player.autoContinuationDecision, QueueContinuationPolicy.Decision.none)
    }

    @MainActor
    func testQueueEndExtendsFromCatalogOnlyAtEndAndDoesNotMarkDeadEndWhilePreparing() async throws {
        let player = try await makePlayer()
        let library = try XCTUnwrap(player.library)
        let first = try XCTUnwrap(library.unobservedVisibleSong(id: "faye0"))
        let second = try XCTUnwrap(library.unobservedVisibleSong(id: "faye1"))

        // 后面还有歌:相似续播与随机续歌都不提前触发。
        player.shuffleEnabled = false
        player.setQueue([first, second], startAt: 0)
        player.scheduleAutoContinuationIfNeeded()
        XCTAssertNil(player.autoContinuationTask)

        player.shuffleEnabled = true
        player.setQueue([first, second], startAt: 0)
        player.currentSong = first
        let extendedEarly = await player.extendExhaustedShuffleHoldingTheSongModel()
        XCTAssertFalse(extendedEarly)
        XCTAssertEqual(player.queueCount, 2)

        // 放到最后一首:相似续播与随机续歌都从目录接上。
        player.shuffleEnabled = false
        player.setQueue([first], startAt: 0)
        await continueQueue(player)
        XCTAssertGreaterThan(player.queueCount, 1)

        player.setQueue([first], startAt: 0)
        player.currentSong = first
        player.shuffleEnabled = true
        let extendedAtEnd = await player.extendExhaustedShuffleHoldingTheSongModel()
        XCTAssertTrue(extendedAtEnd)
        XCTAssertGreaterThan(player.queueCount, 1)

        // 曲库仍在准备中:不会把这一首记成死胡同。
        let preparingDir = FileManager.default.temporaryDirectory.appendingPathComponent("auto-cont-prep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: preparingDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: preparingDir) }
        let preparingLibrary = MusicLibrary.makePreparing(storageDirectory: preparingDir)
        let suite = "auto-cont-prep-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preparingPlayer = AudioPlayerService(
            library: preparingLibrary,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: preparingDir.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        preparingPlayer.playbackSettings.autoContinueSimilarEnabled = true
        preparingPlayer.shuffleEnabled = false
        preparingPlayer.setQueue([first], startAt: 0)
        preparingPlayer.currentSong = first
        preparingPlayer.scheduleAutoContinuationIfNeeded()
        if let pendingTask = preparingPlayer.autoContinuationTask {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while preparingPlayer.autoContinuationTask != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            if preparingPlayer.autoContinuationTask == nil {
                _ = await pendingTask.value
            }
        }
        XCTAssertEqual(preparingPlayer.queueCount, 1)
        XCTAssertNil(preparingPlayer.autoContinuationDeadEndEntryID, "a preparing library is not a dead end")
        preparingPlayer.resetAutoContinuation()
    }

    @MainActor
    func testSmartShuffleSpreadsArtistsAndManualEarlySkipSteersUpcomingQueue() async throws {
        let player = try await makePlayer()
        let library = try XCTUnwrap(player.library)
        let allSongs = self.library.compactMap { library.unobservedVisibleSong(id: $0.id) }
        XCTAssertEqual(allSongs.count, self.library.count)

        // Uniform preference must remain strictly unweighted and never steer upcoming order.
        player.playbackSettings.shufflePreference = .uniform
        XCTAssertNil(ShufflePlayCountStore.shared.weighting(for: .uniform, library: library))

        let faye0 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye0"))
        let faye1 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye1"))
        let faye2 = try XCTUnwrap(library.unobservedVisibleSong(id: "faye2"))
        let rock0 = try XCTUnwrap(library.unobservedVisibleSong(id: "rock0"))
        let rock1 = try XCTUnwrap(library.unobservedVisibleSong(id: "rock1"))
        let queue = [faye0, faye1, faye2, rock0, rock1]
        player.shuffleEnabled = false
        player.setQueue(queue, startAt: 0)
        player.currentSong = faye0
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3, 4]
        player.shufflePosition = 0
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 5, duration: 200)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4], "Uniform shuffle must not rearrange on skip")

        // Weighted preference applies artist anti-clumping and early-skip steering.
        player.playbackSettings.shufflePreference = .frequentSongs
        var maxConsecutiveFaye = 0
        for _ in 0..<5 {
            let ordered = player.shufflePlayOrder(allSongs)
            XCTAssertEqual(Set(ordered.map(\.id)), Set(allSongs.map(\.id)))
            var streak = 0
            for song in ordered {
                if song.artistName == "Faye" {
                    streak += 1
                    maxConsecutiveFaye = max(maxConsecutiveFaye, streak)
                } else {
                    streak = 0
                }
            }
        }
        XCTAssertLessThanOrEqual(maxConsecutiveFaye, 2)

        player.shuffleEnabled = false
        player.setQueue(queue, startAt: 0)
        player.currentSong = faye0
        player.shuffleEnabled = true
        player.shuffledIndices = [0, 1, 2, 3, 4]
        player.shufflePosition = 0

        // A late skip (>= 20s) is not an early rejection and leaves upcoming order intact.
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 45, duration: 200)
        XCTAssertEqual(player.shuffledIndices, [0, 1, 2, 3, 4])

        // An early skip (< 20s and < 35%) steers the next track away from the skipped artist
        // while keeping the already-played prefix (0...shufflePosition) untouched.
        player.noteManualShuffleSkipIfNeeded(of: faye0, listenedSeconds: 5, duration: 200)
        XCTAssertEqual(player.shuffledIndices.first, 0)
        let steeredNext = player.queueEntries[player.shuffledIndices[1]].song
        XCTAssertNotEqual(steeredNext.artistName, "Faye")
        XCTAssertEqual(Set(player.shuffledIndices), Set(0..<queue.count))
        XCTAssertFalse(player.currentShuffleSessionFeedback().isEmpty)

        // Starting a new queue resets in-session skip feedback automatically.
        player.setQueue([rock0, rock1], startAt: 0)
        XCTAssertTrue(player.currentShuffleSessionFeedback().isEmpty)
    }

    @MainActor
    func testAutoContinuationExcludesDuplicateTitleAndArtistEditions() async throws {
        // REQ-256 regression: another copy of the playing song (different song.id / format / bracketed
        // edition suffix, same title + artist) must not be queued by auto-continuation, where it would
        // be prefetched/transcoded and then immediately skipped by `skipsAdjacentDuplicate`.
        let player = try await makePlayer()
        let seed = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye0"))
        let duplicateLossy = Song(
            id: "faye0-mp3-copy",
            title: seed.title,
            albumID: "album-Blue-MP3",
            albumTitle: "Blue",
            artistName: seed.artistName,
            trackNumber: 1,
            duration: 200,
            fileFormat: .mp3,
            filePath: "/NAS2/Faye/Blue/faye0.mp3",
            sourceID: "nas-2",
            genre: "Jazz",
            year: 2001
        )
        let remasteredEdition = Song(
            id: "faye0-remaster",
            title: "\(seed.title) (Remastered 2024)",
            albumID: "album-Blue-Remaster",
            albumTitle: "Blue (Deluxe)",
            artistName: seed.artistName,
            trackNumber: 1,
            duration: 201,
            fileFormat: .flac,
            filePath: "/NAS2/Faye/Blue/faye0-remaster.flac",
            sourceID: "nas-2",
            genre: "Jazz",
            year: 2024
        )
        let distinctNext = try XCTUnwrap(player.library?.unobservedVisibleSong(id: "faye1"))
        let batchDuplicate = Song(
            id: "faye1-alt-copy",
            title: distinctNext.title,
            albumID: "album-Blue-MP3",
            albumTitle: "Blue",
            artistName: distinctNext.artistName,
            trackNumber: 2,
            duration: 200,
            fileFormat: .mp3,
            filePath: "/NAS2/Faye/Blue/faye1.mp3",
            sourceID: "nas-2",
            genre: "Jazz",
            year: 2001
        )

        player.setQueue([seed], startAt: 0)
        XCTAssertFalse(
            player.appendAutoContinuation(songs: [duplicateLossy, remasteredEdition]),
            "Copies matching an already-queued song's normalized title+artist must be rejected"
        )
        XCTAssertEqual(player.queueCount, 1)

        XCTAssertTrue(
            player.appendAutoContinuation(songs: [duplicateLossy, distinctNext, batchDuplicate]),
            "Distinct song should append while filtering both queued and intra-batch title+artist duplicates"
        )
        XCTAssertEqual(player.queueEntries.map(\.song.id), [seed.id, distinctNext.id])
    }
}
