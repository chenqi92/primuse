import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 启动时曲库(目录)答不上来,恢复没能试:库里存着的播放会话不能被随后的「空播放器」保存清掉;
/// 恢复看过、确实一首都放不了(歌都没了)时照旧可以清。
@MainActor
final class PlaybackSessionRestoreUnreadableCatalogTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    private func makePlayer() throws -> AudioPlayerService {
        let suite = "restore-unreadable-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"), catalogMirroring: .automatic)
        let musicMemory = MusicSessionMemoryStore(
            defaults: defaults, url: directory.appendingPathComponent("music-memory.json")
        )
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        return AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: musicMemory,
            queueBookmarkStore: QueueBookmarkStore(directory: directory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("Restore tests must not start audio") }
        )
    }

    private func saveSession(_ player: AudioPlayerService) throws -> Data {
        try player.playbackSessionStore.save(.init(
            queueSongIDs: ["gone-1", "gone-2"], currentSongID: "gone-2", currentIndex: 1,
            currentTime: 47, duration: 180, wasPlaying: false, shuffleEnabled: false,
            shuffledIndices: [], shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false
        ))
        return try Data(contentsOf: player.playbackSessionStore.url)
    }

    private func waitForCatalog(readable: Bool, library: MusicLibrary) async throws {
        for _ in 0..<500 where (PlaybackCatalogAccess.reader(for: library) != nil) != readable {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(PlaybackCatalogAccess.reader(for: library) != nil, readable)
    }

    func testUnreadableCatalogLeavesTheStoredSessionAfterAnEmptyPlayerSave() async throws {
        let player = try makePlayer()
        let library = try XCTUnwrap(player.library)
        let stored = try saveSession(player)
        library.catalogHost?.mirror.poison()
        try await waitForCatalog(readable: false, library: library)

        await player.restorePlaybackSessionIfAvailable()

        XCTAssertNil(player.currentSong)
        XCTAssertTrue(player.playbackSessionRestoreLifecycle.restoreCouldNotBeAttempted)
        XCTAssertFalse(player.playbackSessionRestoreLifecycle.permitsEmptySessionClear)
        player.persistPlaybackSession(clearWhenEmpty: true, flushImmediately: true)
        XCTAssertEqual(try Data(contentsOf: player.playbackSessionStore.url), stored)
    }

    func testReadableCatalogWithTheSongsGoneStillAllowsTheClear() async throws {
        let player = try makePlayer()
        let library = try XCTUnwrap(player.library)
        _ = try saveSession(player)
        try await waitForCatalog(readable: true, library: library)

        await player.restorePlaybackSessionIfAvailable()

        XCTAssertNil(player.currentSong)
        XCTAssertFalse(player.playbackSessionRestoreLifecycle.restoreCouldNotBeAttempted)
        XCTAssertTrue(player.playbackSessionRestoreLifecycle.permitsEmptySessionClear)
        player.persistPlaybackSession(clearWhenEmpty: true, flushImmediately: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: player.playbackSessionStore.url.path))
    }
}
