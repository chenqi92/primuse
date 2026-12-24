import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 启动时曲库(目录)答不上来,恢复没能试:库里存着的播放会话不能被随后的「空播放器」保存清掉;
/// 恢复看过、确实一首都放不了(歌都没了)时照旧可以清。停着的那首不在曲库(服务器专辑页点的歌)、
/// 被删掉、来源关着,各有各的接法。
@MainActor
final class PlaybackSessionRestoreUnreadableCatalogTests: XCTestCase {
    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    /// 同一个 `sessionDirectory` 再建一个就是「下次打开 App」。
    private func makePlayer(librarySongs: [Song] = [], sessionDirectory: URL? = nil) async throws -> AudioPlayerService {
        let suite = "restore-unreadable-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"), catalogMirroring: .automatic)
        if let last = librarySongs.last {
            library.addSongs(librarySongs, affectedSourceIDs: ["server"])
            for _ in 0..<500 where library.unobservedVisibleSong(id: last.id) == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(library.unobservedVisibleSong(id: last.id))
            // 目录还没写完这几首时恢复会先不做、几秒后再试;这里要测的是写完以后的样子。
            let caughtUp = await library.catalogHost?.catchUpWithQueuedWrites()
            XCTAssertEqual(caughtUp, true)
        }
        let musicMemory = MusicSessionMemoryStore(
            defaults: defaults, url: directory.appendingPathComponent("music-memory.json")
        )
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        return AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: (sessionDirectory ?? directory).appendingPathComponent("session.json")),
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
        let player = try await makePlayer()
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
        let player = try await makePlayer()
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

    // MARK: - 停着的那首不在曲库、被删掉、来源关着

    private func songs(_ count: Int) -> [Song] {
        (0..<count).map {
            Song(id: "s\($0)", title: "Song \($0)", duration: 180, fileFormat: .flac,
                 filePath: "/tracks/\($0).flac", sourceID: "server")
        }
    }

    private func saveSession(_ player: AudioPlayerService, queue: [Song], currentIndex: Int) throws -> Data {
        try player.playbackSessionStore.save(.init(
            queueSongIDs: queue.map(\.id), currentSongID: queue[currentIndex].id, currentIndex: currentIndex,
            currentTime: 47, duration: 180, wasPlaying: true, shuffleEnabled: false,
            shuffledIndices: [], shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false
        ))
        return try Data(contentsOf: player.playbackSessionStore.url)
    }

    /// 服务器专辑页的队列里混着还没入库的歌,停在其中一首:下次打开停在同一首、同一个位置,一首不少。
    /// 四十首以内与更长的队列走的是两条路。
    func testServerTrackOutsideTheLibraryIsRestoredInPlace() async throws {
        for count in [12, 68] {
            let album = songs(count)
            let outside = [album[2], album[count / 2], album[count - 2]]
            let stored = album.filter { song in !outside.contains { $0.id == song.id } }
            let player = try await makePlayer(librarySongs: stored)
            player.setQueue(album, startAt: count / 2)
            player.currentSong = album[count / 2]
            player.currentTime = 51
            player.persistPlaybackSession(flushImmediately: true)
            let url = player.playbackSessionStore.url
            let remembered = await SongsOutsideLibraryMemory.shared.songs(beside: url)
            XCTAssertEqual(Set(remembered.map(\.id)), Set(outside.map(\.id)), "Library songs are not copied")

            let reopened = try await makePlayer(librarySongs: stored, sessionDirectory: url.deletingLastPathComponent())
            await reopened.restorePlaybackSessionIfAvailable()

            XCTAssertEqual(reopened.queue.map(\.id), album.map(\.id))
            XCTAssertEqual(reopened.currentSong?.id, album[count / 2].id)
            XCTAssertEqual(reopened.currentSong?.filePath, album[count / 2].filePath)
            XCTAssertEqual(reopened.currentIndex, count / 2)
            XCTAssertEqual(reopened.currentTime, 51)
            XCTAssertFalse(reopened.isPlaying)
        }
    }

    /// 整张专辑都没入库,而这次启动时还不认识它的来源:不能当成歌没了清掉会话,认识了再接上。
    func testAlbumOutsideTheLibraryWaitsForASourceThatIsNotKnownYet() async throws {
        let album = songs(5)
        let player = try await makePlayer()
        try await waitForSongLookup(player)
        player.setQueue(album, startAt: 2)
        player.currentSong = album[2]
        player.currentTime = 51
        player.persistPlaybackSession(flushImmediately: true)
        let url = player.playbackSessionStore.url
        let remembered = await SongsOutsideLibraryMemory.shared.songs(beside: url)
        XCTAssertEqual(remembered.map(\.id), album.map(\.id))

        let reopened = try await makePlayer(sessionDirectory: url.deletingLastPathComponent())
        await reopened.restorePlaybackSessionIfAvailable(startupSourceIDs: ["another"])
        XCTAssertNil(reopened.currentSong)
        XCTAssertFalse(reopened.playbackSessionRestoreLifecycle.permitsEmptySessionClear)
        reopened.persistPlaybackSession(clearWhenEmpty: true, flushImmediately: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        await reopened.restorePlaybackSessionIfAvailable(startupSourceIDs: ["server"])
        XCTAssertEqual(reopened.queue.map(\.id), album.map(\.id))
        XCTAssertEqual(reopened.currentSong?.id, album[2].id)
        XCTAssertEqual(reopened.currentTime, 51)
        XCTAssertFalse(reopened.isPlaying)
    }

    /// 用户删掉的歌和没入库的歌一样查不到。它还挂在队列里时也不能另存下来,否则下次打开又回来。
    func testDeletedSongIsNotRememberedAsASongOutsideTheLibrary() async throws {
        let queue = songs(3)
        let player = try await makePlayer(librarySongs: [queue[0], queue[1]])
        let library = try XCTUnwrap(player.library)
        library.deleteSong(queue[1])
        XCTAssertNil(library.unobservedVisibleSong(id: queue[1].id))
        try await waitForSongLookup(player)

        let url = player.playbackSessionStore.url
        SongsOutsideLibraryMemory.shared.remember(
            queue, notIn: library.lookupOutsideTheModel, of: library, beside: url
        )
        let remembered = await SongsOutsideLibraryMemory.shared.songs(beside: url)
        XCTAssertEqual(remembered.map(\.id), [queue[2].id])
    }

    private func waitForSongLookup(_ player: AudioPlayerService) async throws {
        let library = try XCTUnwrap(player.library)
        for _ in 0..<500 where library.lookupOutsideTheModel == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(library.lookupOutsideTheModel)
    }

    func testOnlyTheCurrentSongIsGoneSoTheQueueStopsAtTheNextOneWithoutPlaying() async throws {
        for count in [6, 60] {
            let queue = songs(count)
            let stored = queue.filter { $0.id != queue[3].id }
            let player = try await makePlayer(librarySongs: stored)
            _ = try saveSession(player, queue: queue, currentIndex: 3)

            await player.restorePlaybackSessionIfAvailable()

            XCTAssertEqual(player.queue.map(\.id), stored.map(\.id))
            XCTAssertEqual(player.currentSong?.id, queue[4].id)
            XCTAssertEqual(player.currentIndex, 3)
            XCTAssertEqual(player.currentTime, 0)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.takeRestoredSessionAutoplayDecision(enabled: true, isForeground: true),
                           "A song the listener was not on must not start by itself")
        }
    }

    func testSwitchedOffSourceKeepsTheStoredSessionUntilItIsSwitchedOnAgain() async throws {
        let queue = songs(18)
        let player = try await makePlayer(librarySongs: queue)
        let library = try XCTUnwrap(player.library)
        let stored = try saveSession(player, queue: queue, currentIndex: 5)
        library.updateDisabledSourceIDs(["server"])
        XCTAssertNil(library.unobservedVisibleSong(id: queue[5].id))

        await player.restorePlaybackSessionIfAvailable()
        XCTAssertNil(player.currentSong)
        XCTAssertFalse(player.playbackSessionRestoreLifecycle.permitsEmptySessionClear)
        player.persistPlaybackSession(clearWhenEmpty: true, flushImmediately: true)
        XCTAssertEqual(try Data(contentsOf: player.playbackSessionStore.url), stored)

        library.updateDisabledSourceIDs([])
        for _ in 0..<500 where library.unobservedVisibleSong(id: queue[5].id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        await player.restorePlaybackSessionIfAvailable()
        XCTAssertEqual(player.queue.map(\.id), queue.map(\.id))
        XCTAssertEqual(player.currentSong?.id, queue[5].id)
        XCTAssertEqual(player.currentTime, 47)
        XCTAssertFalse(player.isPlaying)
    }
}
