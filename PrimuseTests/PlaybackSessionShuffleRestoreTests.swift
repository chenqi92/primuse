import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 退出前开着随机,下次打开 App 还是随机,接下来放的先后也和退出前一样:本地队列、超过一窗带续接的大队列,
/// 以及一轮放完从整库续上一段之后(那一轮只剩续进来的歌)。
@MainActor
final class PlaybackSessionShuffleRestoreTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    private func songs(_ count: Int) -> [Song] {
        (0..<count).map {
            Song(id: "s\($0)", title: "Song \($0)", duration: 180, fileFormat: .flac,
                 filePath: "/music/\($0).flac", sourceID: "local-source")
        }
    }

    /// 同一个 `sessionDirectory` 再建一个就是「下次打开 App」:会话文件和续接文件都在那里,曲库另起一份。
    private func makePlayer(
        librarySongs: [Song], sessionDirectory: URL, sessionStore: PlaybackSessionStore? = nil
    ) async throws -> AudioPlayerService {
        let suite = "shuffle-restore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"), catalogMirroring: .automatic)
        library.addSongs(librarySongs, affectedSourceIDs: ["local-source"])
        for _ in 0..<500 where library.unobservedVisibleSong(id: librarySongs.last!.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(library.unobservedVisibleSong(id: librarySongs.last!.id))
        let musicMemory = MusicSessionMemoryStore(
            defaults: defaults, url: sessionDirectory.appendingPathComponent("music-memory.json")
        )
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        return AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: sessionStore ?? PlaybackSessionStore(url: sessionDirectory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: musicMemory,
            queueBookmarkStore: QueueBookmarkStore(directory: sessionDirectory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("Shuffle restore tests must not start audio") }
        )
    }

    private func makeSessionDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shuffle-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// 打开随机(同队列页的开关:先关再开,不管听书留下的播放方式把它设成了什么),循环关着,先后才是确定的。
    private func turnShuffleOn(_ player: AudioPlayerService) {
        player.repeatMode = .off
        player.shuffleEnabled = false
        player.shuffleEnabled = true
    }

    /// 往后走 `steps` 首,像自然播完一样。
    private func advance(_ player: AudioPlayerService, steps: Int) {
        for _ in 0..<steps {
            XCTAssertTrue(player.advanceToNextIndex())
        }
        player.currentSong = player.queuedSong(at: player.currentIndex)
    }

    private struct Expected {
        let queue: [String]
        let currentIndex: Int
        let shuffledIndices: [Int]
        let shufflePosition: Int
        let played: [String]
        let upcoming: [String]
        let next: String?
    }

    private func expected(from player: AudioPlayerService) -> Expected {
        Expected(
            queue: player.queue.map(\.id),
            currentIndex: player.currentIndex,
            shuffledIndices: player.shuffledIndices,
            shufflePosition: player.shuffleAnchorPosition ?? player.shufflePosition,
            played: player.playedQueueEntries.map(\.entry.song.id),
            upcoming: player.upcomingQueueEntries.map(\.entry.song.id),
            next: player.nextSongInQueue()?.id
        )
    }

    private func assertRestored(_ restored: AudioPlayerService, matches expected: Expected,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(restored.shuffleEnabled, "shuffle was on when the app quit", file: file, line: line)
        XCTAssertEqual(restored.queue.map(\.id), expected.queue, file: file, line: line)
        XCTAssertEqual(restored.currentIndex, expected.currentIndex, file: file, line: line)
        XCTAssertEqual(restored.currentSong?.id, expected.queue[expected.currentIndex], file: file, line: line)
        XCTAssertEqual(restored.shuffledIndices, expected.shuffledIndices, file: file, line: line)
        XCTAssertEqual(restored.shuffleAnchorPosition ?? restored.shufflePosition, expected.shufflePosition,
                       file: file, line: line)
        XCTAssertEqual(restored.playedQueueEntries.map(\.entry.song.id), expected.played, file: file, line: line)
        XCTAssertEqual(restored.upcomingQueueEntries.map(\.entry.song.id), expected.upcoming, file: file, line: line)
        XCTAssertEqual(restored.nextSongInQueue()?.id, expected.next, file: file, line: line)
    }

    #if os(iOS)
    func testResigningActiveNeverWaitsForASlowWriteAndCommitsTheLatestQueue() async throws {
        let catalog = songs(50)
        let directory = try makeSessionDirectory()
        let writing = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = PlaybackSessionStore(url: directory.appendingPathComponent("session.json")) { data, url in
            let first = writing.withLock { started in
                defer { started = true }
                return !started
            }
            if first {
                guard release.wait(timeout: .now() + 4) == .success else {
                    XCTFail("The scene callback waited for a blocked session writer")
                    return
                }
            }
            try data.write(to: url, options: .atomic)
        }
        let player = try await makePlayer(librarySongs: catalog, sessionDirectory: directory, sessionStore: store)
        player.setQueue(catalog, startAt: 3)
        player.currentSong = catalog[3]
        player.persistPlaybackSession()
        for _ in 0..<200 where !writing.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(writing.withLock { $0 })
        player.setQueue(catalog, startAt: 8)
        player.currentSong = catalog[8]
        let start = ProcessInfo.processInfo.systemUptime
        player.handleAppWillResignActive()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        release.signal()
        XCTAssertLessThan(elapsed, 1.0)
        let coordinator = player.playbackSessionPersistence
        let outcome = await Task.detached { coordinator.drain() }.value
        XCTAssertTrue(outcome.persisted(generation: player.playbackSessionPersistGeneration))
        let saved = try XCTUnwrap(store.load())
        XCTAssertEqual(saved.queueSongIDs, catalog.map(\.id))
        XCTAssertEqual(saved.currentSongID, catalog[8].id)
        XCTAssertEqual(saved.currentIndex, 8)
    }
    #endif

    func testShuffledQueueRestoresShuffledInTheSameOrder() async throws {
        let catalog = songs(12)
        let directory = try makeSessionDirectory()
        let player = try await makePlayer(librarySongs: catalog, sessionDirectory: directory)
        player.setQueue(catalog, startAt: 3)
        player.currentSong = catalog[3]
        turnShuffleOn(player)
        advance(player, steps: 4)
        player.currentTime = 40
        let saved = expected(from: player)
        XCTAssertEqual(saved.played.count, 4)
        XCTAssertEqual(saved.upcoming.count, 7)
        player.persistPlaybackSession(flushImmediately: true)

        let relaunched = try await makePlayer(librarySongs: catalog, sessionDirectory: directory)
        await relaunched.restorePlaybackSessionIfAvailable(startupSourceIDs: ["local-source"])

        assertRestored(relaunched, matches: saved)
        XCTAssertEqual(relaunched.currentTime, 40)
        XCTAssertFalse(relaunched.isPlaying)
    }

    func testServerRadioDoesNotExtendAtEndAndReusingEntriesForOrdinaryPlaybackClearsOrigins() async throws {
        let catalog = songs(12)
        let player = try await makePlayer(librarySongs: catalog, sessionDirectory: makeSessionDirectory())
        let radio = SongRadioContext(source: .serverOnly, origins: [catalog[1].id: .server])
        player.playbackSettings.autoContinueSimilarEnabled = true
        player.currentSong = catalog[0]
        player.isLoading = true
        await player.play(queue: [catalog[0], catalog[1]], songRadio: radio)
        player.repeatMode = .off
        player.shuffleEnabled = false
        XCTAssertNil(player.songRadioOrigin(for: try XCTUnwrap(player.queueEntries.first)))
        let last = try XCTUnwrap(player.queueEntries.last)
        XCTAssertEqual(player.songRadioOrigin(for: last), .server)
        advance(player, steps: 1)
        XCTAssertNil(player.nextSongInQueue())
        await player.awaitAutoContinuationAtQueueEnd()
        XCTAssertEqual(player.queueCount, 2)
        turnShuffleOn(player)
        advance(player, steps: 1)
        XCTAssertNil(player.nextSongInQueue())
        let extended = await player.extendExhaustedShuffleHoldingTheSongModel()
        XCTAssertFalse(extended)
        XCTAssertEqual(player.queueCount, 2)

        player.shuffleEnabled = false
        player.setQueue([catalog[0], catalog[1]])
        XCTAssertEqual(player.queueEntries.last?.id, last.id)
        XCTAssertNil(player.songRadioOrigin(for: try XCTUnwrap(player.queueEntries.last)))
        advance(player, steps: 1)
        XCTAssertEqual(player.autoContinuationDecision, .similarSongs)
        player.isLoading = false
    }

    func testRadioRestoresOriginsByOccurrenceAcrossDeferredQueueAndMissingTracks() async throws {
        let catalog = songs(48)
        let directory = try makeSessionDirectory()
        let player = try await makePlayer(librarySongs: catalog, sessionDirectory: directory)
        let context = SongRadioContext(source: .serverOnly, origins: Dictionary(
            uniqueKeysWithValues: catalog.dropFirst().map { ($0.id, SongRadioOrigin.server) }
        ))
        player.currentSong = catalog[0]
        player.isLoading = true
        await player.play(queue: catalog, songRadio: context)
        player.isLoading = false
        player.shuffleEnabled = false
        player.repeatMode = .off
        player.appendToQueue([catalog[1]])
        XCTAssertNil(player.songRadioOrigin(for: try XCTUnwrap(player.queueEntries.last)))
        player.persistPlaybackSession(flushImmediately: true)

        var available = catalog
        available.remove(at: 4)
        let reopened = try await makePlayer(librarySongs: available, sessionDirectory: directory)
        await reopened.restorePlaybackSessionIfAvailable(startupSourceIDs: ["local-source"])
        XCTAssertEqual(reopened.queue.map(\.id), available.map(\.id) + [catalog[1].id])
        XCTAssertNil(reopened.songRadioOrigin(for: try XCTUnwrap(reopened.queueEntries.first)))
        for entry in reopened.queueEntries.dropFirst().dropLast() {
            XCTAssertEqual(reopened.songRadioOrigin(for: entry), .server)
        }
        XCTAssertNil(reopened.songRadioOrigin(for: try XCTUnwrap(reopened.queueEntries.last)))
        advance(reopened, steps: max(0, reopened.queueCount - 1))
        XCTAssertEqual(reopened.autoContinuationDecision, .none)
    }

    func testShuffledLargeQueueRestoresItsWindowContinuationAndOrder() async throws {
        let request = songs(2_000)
        let directory = try makeSessionDirectory()
        let player = try await makePlayer(librarySongs: request, sessionDirectory: directory)
        player.setQueue(request, startAt: 0)
        XCTAssertEqual(player.queueCount, QueueWindowPolicy.windowLimit)
        turnShuffleOn(player)
        // 快放完这一窗时从续接补上一批:补上的接在这一轮后面,窗口超过上限。
        player.shufflePosition = 900
        player.currentIndex = player.shuffledIndices[900]
        player.currentSong = player.queuedSong(at: player.currentIndex)
        player.refillQueueFromContinuationIfNeeded(); await player.queueContinuationReadTask?.value
        XCTAssertEqual(player.queueCount, 1_500)
        let continuation = try XCTUnwrap(player.queueContinuation)
        advance(player, steps: 3)
        let saved = expected(from: player)
        player.persistPlaybackSession(flushImmediately: true)
        await player.queueContinuationWriteTask?.value

        let relaunched = try await makePlayer(librarySongs: request, sessionDirectory: directory)
        await relaunched.restorePlaybackSessionIfAvailable(startupSourceIDs: ["local-source"])

        assertRestored(relaunched, matches: saved)
        XCTAssertEqual(relaunched.queueContinuation, continuation)
    }

    func testShuffleContinuedFromTheLibraryKeepsItsOrderAfterRelaunch() async throws {
        let catalog = songs(10)
        let directory = try makeSessionDirectory()
        let player = try await makePlayer(librarySongs: catalog, sessionDirectory: directory)
        player.setQueue(Array(catalog.prefix(4)), startAt: 0)
        player.currentSong = catalog[0]
        turnShuffleOn(player)
        // 这一轮放到最后一首,再从整库续上一段:这一轮只剩正在放的这首和续进来的六首。
        advance(player, steps: 3)
        XCTAssertNil(player.nextSongInQueue())
        XCTAssertTrue(player.appendShuffleExtension(Array(catalog[4...])))
        advance(player, steps: 2)
        let saved = expected(from: player)
        XCTAssertEqual(saved.upcoming.count, 4)
        XCTAssertTrue(Set(saved.upcoming).isSubset(of: Set(catalog[4...].map(\.id))),
                      "only the songs continued from the library are still to come")
        player.persistPlaybackSession(flushImmediately: true)

        let relaunched = try await makePlayer(librarySongs: catalog, sessionDirectory: directory)
        await relaunched.restorePlaybackSessionIfAvailable(startupSourceIDs: ["local-source"])

        // 以前这里退回了队列本来的先后:前一轮已经放过的四首又从头按顺序放一遍。
        assertRestored(relaunched, matches: saved)
    }
}
