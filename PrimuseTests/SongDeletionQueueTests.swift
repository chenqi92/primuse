import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 在播放页删一首歌对播放队列的影响:先离开这首再动文件,删成了才把它从队列里拿掉。随机顺序不重排,
/// 没删成时队列照旧;正在放的不是它,就一声都不该断。
@MainActor
final class SongDeletionQueueTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    private func song(_ id: String) -> Song {
        Song(id: id, title: "Paper Boats \(id)", duration: 180, fileFormat: .flac,
             filePath: "/no-such-folder/\(id).flac", sourceID: "song-deletion-queue")
    }

    private func makePlayer(queue ids: [String]) throws -> AudioPlayerService {
        let suite = "song-deletion-queue-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let musicMemory = MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("music-memory.json"))
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        let player = AudioPlayerService(
            library: MusicLibrary(storageDirectory: directory.appendingPathComponent("library")),
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: musicMemory,
            queueBookmarkStore: QueueBookmarkStore(directory: directory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in }
        )
        cleanups.append {
            player.stop()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        player.queueEntries = ids.map { QueueEntry(song: song($0)) }
        return player
    }

    private func queued(_ player: AudioPlayerService) -> [String] { player.queueEntries.map(\.song.id) }

    func testAnotherSongPlaysOnWhenAQueuedOneIsDeleted() async throws {
        let player = try makePlayer(queue: ["a", "b", "c", "b"])
        player.currentSong = song("a")
        player.isPlaying = true

        await player.prepareForDeletingSong(withID: "b")
        XCTAssertEqual(player.currentSong?.id, "a")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(queued(player), ["a", "b", "c", "b"], "A refused deletion must leave the queue as it was")

        XCTAssertEqual(player.removeQueuedSongs(withID: "b"), 2)
        XCTAssertEqual(player.currentSong?.id, "a")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(queued(player), ["a", "c"])
    }

    /// 队列里只剩被删的这首,可正在放的是队列外的另一首:清空队列,不停播。
    func testWhatPlaysOutsideTheQueueIsNotStopped() async throws {
        let player = try makePlayer(queue: ["a"])
        player.currentSong = song("elsewhere")
        player.isPlaying = true

        await player.prepareForDeletingSong(withID: "a")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.removeQueuedSongs(withID: "a"), 1)
        XCTAssertTrue(player.queueEntries.isEmpty)
        XCTAssertEqual(player.currentSong?.id, "elsewhere")
        XCTAssertTrue(player.isPlaying)
    }

    func testTheOnlySongStopsAndLeavesTheQueueOnceItIsGone() async throws {
        let player = try makePlayer(queue: ["a"])
        player.currentSong = song("a")
        player.isPlaying = true

        await player.prepareForDeletingSong(withID: "a")
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.currentSong)
        XCTAssertEqual(queued(player), ["a"], "Still there until the file is really gone")
        XCTAssertEqual(player.removeQueuedSongs(withID: "a"), 1)
        XCTAssertTrue(player.queueEntries.isEmpty)
    }

    func testDeletingThePlayingSongMovesOnAndKeepsTheShuffleOrder() async throws {
        let player = try makePlayer(queue: ["a", "b", "c", "d", "e"])
        player.currentIndex = 4
        player.currentSong = song("e")
        player.isApplyingListeningPlayMode = true
        player.shuffleEnabled = true
        player.isApplyingListeningPlayMode = false
        // 这一轮的顺序:c -> a -> [e 正在放] -> b -> d
        player.shuffledIndices = [2, 0, 4, 1, 3]
        player.shufflePosition = 2

        await player.prepareForDeletingSong(withID: "e")
        XCTAssertNotEqual(player.currentSong?.id, "e")
        XCTAssertEqual(queued(player), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(player.shuffledIndices, [2, 0, 4, 1, 3])

        XCTAssertEqual(player.removeQueuedSongs(withID: "e"), 1)
        XCTAssertEqual(player.shuffledIndices.map { player.queueEntries[$0].song.id }, ["c", "a", "b", "d"])
    }
}
