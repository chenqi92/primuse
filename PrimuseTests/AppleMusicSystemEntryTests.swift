import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 系统播放器正在放、却只给了歌名和副标题的条目:播放页、歌词和小组件照样得换到它。
@MainActor
final class AppleMusicSystemEntryTests: XCTestCase {
    private typealias MusicLibrary = Primuse.MusicLibrary
    private typealias Song = PrimuseKit.Song
    private typealias Entry = AppleMusicQueueFollower.Entry

    private func withService(
        _ body: (MusicLibrary, AppleMusicService, AppleMusicLibraryService) async throws -> Void
    ) async throws {
        let suite = "apple-music-entry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults)
        await library.whenReady()
        let appleMusic = AppleMusicService(playbackSettings: PlaybackSettingsStore(defaults: defaults), library: library)
        let service = AppleMusicLibraryService(library: library, appleMusic: appleMusic, defaults: defaults)
        try await body(library, appleMusic, service)
        _ = await library.persistNowAndWait()
    }

    private func row(_ id: String, _ title: String, by artist: String, on album: String) -> Song {
        Song(
            id: id, title: title, albumTitle: album, artistName: artist, duration: 200,
            fileFormat: .m4a, filePath: "i.\(id)", sourceID: AppleMusicLibraryService.systemSourceID
        )
    }

    /// 镜像每半秒看一次系统在放的条目。曲库行的索引第一次用到才开始建,建好之前先显示系统给的歌名。
    func testTheLibraryRowTakesOverOnceItsIndexIsReady() async throws {
        try await withService { library, appleMusic, service in
            let boat = row("paper-boat", "Paper Boat", by: "Lantern Choir", on: "Harbour")
            library.addSongs([boat], affectedSourceIDs: [boat.sourceID])
            let entry = Entry(id: "n1", title: "Paper Boat", subtitle: "Lantern Choir — Harbour")
            @MainActor func poll() { appleMusic.showUnlistedEntry(entry, artworkURL: nil, in: service) }

            poll()
            XCTAssertNil(appleMusic.unlistedNowPlayingSong, "the entry can still get its song")
            poll()
            XCTAssertEqual(appleMusic.unlistedNowPlayingSong?.title, "Paper Boat")
            for _ in 0..<500 where appleMusic.unlistedNowPlayingSong?.id != boat.id {
                try await Task.sleep(for: .milliseconds(10))
                poll()
            }
            XCTAssertEqual(appleMusic.unlistedNowPlayingSong?.id, boat.id)
            XCTAssertEqual(appleMusic.unlistedNowPlayingSong?.filePath, boat.filePath)
            XCTAssertEqual(appleMusic.currentDuration, 200)

            appleMusic.showUnlistedEntry(nil, artworkURL: nil, in: service)
            XCTAssertNil(appleMusic.unlistedNowPlayingSong)
        }
    }

    func testANameIsALibraryRowOnlyWhenOneRowFits() async throws {
        try await withService { library, _, service in
            let rows = [
                row("paper-boat", "Paper Boat", by: "Lantern Choir", on: "Harbour"),
                row("tin-kite", "Tin Kite", by: "Lantern Choir", on: "Harbour"),
                row("tin-kite-live", "Tin Kite", by: "North Pier", on: "Live at the Pier"),
            ]
            library.addSongs(rows, affectedSourceIDs: [AppleMusicLibraryService.systemSourceID])
            @MainActor func found(_ title: String, _ subtitle: String?) -> String? {
                service.librarySong(namedByEntry: title, subtitle: subtitle)?.id
            }
            for _ in 0..<500 where found("Paper Boat", "Lantern Choir") == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(found("Paper Boat", "Lantern Choir"), "paper-boat")
            XCTAssertEqual(found("Paper Boat", "Lantern Choir — Harbour"), "paper-boat")
            XCTAssertEqual(found("Paper Boat", nil), "paper-boat")
            XCTAssertNil(found("Paper Boat", "North Pier"), "another artist's song of that name")
            XCTAssertEqual(found("Tin Kite", "North Pier"), "tin-kite-live")
            XCTAssertNil(found("Tin Kite", nil), "two rows go by that name")
        }
    }

    func testAnEntryTheLibraryDoesNotHoldIsShownAsTheSystemCallsIt() async throws {
        try await withService { _, appleMusic, service in
            let shown = service.song(namedByEntry: "Glass Harbour", subtitle: "North Pier", artworkURL: "musicKit://art")
            XCTAssertEqual(shown.title, "Glass Harbour")
            XCTAssertEqual(shown.artistName, "North Pier")
            XCTAssertEqual(shown.coverArtFileName, "musicKit://art")
            XCTAssertEqual(shown.sourceID, AppleMusicLibraryService.systemSourceID, "MusicKit keeps the transport")
            XCTAssertEqual(shown.duration, 0, "the length of the song before it does not carry over")
            XCTAssertTrue(AppleMusicLibraryService.isNameOnly(shown), "there is no MusicKit item to look up")
            let again = service.song(namedByEntry: "Glass Harbour", subtitle: "North Pier", artworkURL: nil)
            XCTAssertEqual(again.id, shown.id)
            let other = service.song(namedByEntry: "Glass Harbour", subtitle: "Lantern Choir", artworkURL: nil)
            XCTAssertNotEqual(other.id, shown.id)
            let looked = await service.musicKitSong(amID: shown.filePath)
            XCTAssertNil(looked)

            // The system can correct the name of an entry later.
            for title in ["Track 04", "Glass Harbour"] {
                let entry = Entry(id: "n4", title: title, subtitle: "North Pier")
                for _ in 0..<2 { appleMusic.showUnlistedEntry(entry, artworkURL: nil, in: service) }
                XCTAssertEqual(appleMusic.unlistedNowPlayingSong?.title, title)
            }
        }
    }
}

/// MusicKit 放着一首队列里没有的歌:画面跟着它,队列和停在哪一行不动,存下来、接着放也都按那一行。
@MainActor
final class AppleMusicSongOutsideTheQueueTests: XCTestCase {
    private typealias MusicLibrary = Primuse.MusicLibrary
    private typealias Song = PrimuseKit.Song

    private let rows = (0..<5).map {
        Song(
            id: "am-\($0)", title: "Paper Boat \($0)", artistName: "Lantern Choir", duration: 180,
            fileFormat: .aac, filePath: "i.\($0)", sourceID: AppleMusicLibraryService.systemSourceID
        )
    }
    /// 只有系统给的歌名,见 `AppleMusicLibraryService.song(namedByEntry:)`。
    private let nameOnly = Song(
        id: "entry", title: "Glass Harbour", artistName: "North Pier",
        fileFormat: .aac, filePath: "", sourceID: AppleMusicLibraryService.systemSourceID
    )

    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    /// 队列是曲库里的五首,停在第三首;系统放着 `shown`,放到第 40 秒。
    private func makePlayer(showing shown: Song) async throws -> AudioPlayerService {
        let suite = "apple-music-outside-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        await library.whenReady()
        library.addSongs(rows, affectedSourceIDs: [AppleMusicLibraryService.systemSourceID])
        await library.waitForPendingIndex()
        let memory = MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("music-memory.json"))
        addTeardownBlock { @MainActor in await memory.waitForPendingPersistence() }
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: memory,
            queueBookmarkStore: QueueBookmarkStore(directory: directory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("MusicKit plays; the app's own engine must stay out of it") }
        )
        player.setQueue(rows, startAt: 2)
        player.currentSong = shown
        player.currentTime = 40
        player.duration = shown.duration
        player.isPlaying = true
        return player
    }

    func testAFinishedSyncLeavesTheMusicAndTheQueueAlone() async throws {
        let player = try await makePlayer(showing: nameOnly)
        let library = try XCTUnwrap(player.library)
        let playID = player.playID
        // 每次完整同步收尾都会发一次通知,一首没变也发。
        library.addSongs(
            rows, affectedSourceIDs: [AppleMusicLibraryService.systemSourceID],
            notifyRemovals: true, pruneMissingSongs: true
        )
        await player.waitForLibraryReconciliation()
        XCTAssertEqual(player.currentSong?.id, nameOnly.id)
        XCTAssertEqual(player.queue.map(\.id), rows.map(\.id))
        XCTAssertEqual(player.currentIndex, 2)

        // 真的少了一首,只从队列里拿掉它。
        library.addSongs(
            Array(rows.dropLast()), affectedSourceIDs: [AppleMusicLibraryService.systemSourceID],
            notifyRemovals: true, pruneMissingSongs: true
        )
        await player.waitForLibraryReconciliation()
        XCTAssertEqual(player.queue.map(\.id), ["am-0", "am-1", "am-2", "am-3"])
        XCTAssertEqual(player.currentIndex, 2)
        XCTAssertEqual(player.currentSong?.id, nameOnly.id)
        XCTAssertEqual(player.playID, playID, "nothing was started")
        XCTAssertTrue(player.isPlaying)
    }

    func testTheWholeQueueIsSavedAtItsRow() async throws {
        let player = try await makePlayer(showing: nameOnly)
        func saved() throws -> PlaybackSessionSnapshot {
            player.persistPlaybackSession(flushImmediately: true)
            return try XCTUnwrap(player.playbackSessionStore.load())
        }
        var snapshot = try saved()
        XCTAssertEqual(snapshot.queueSongIDs, rows.map(\.id))
        XCTAssertEqual(snapshot.currentIndex, 2)
        XCTAssertEqual(snapshot.currentSongID, "am-2")
        XCTAssertEqual(snapshot.currentTime, 0, "the clock is the other song's")
        XCTAssertEqual(snapshot.duration, 180)

        // 曲库里有、队列里没有的歌也一样。
        var other = rows[0]
        (other.id, other.title, other.filePath) = ("am-9", "Salt Road", "i.9")
        player.currentSong = other
        snapshot = try saved()
        XCTAssertEqual(snapshot.queueSongIDs, rows.map(\.id))
        XCTAssertEqual(snapshot.currentSongID, "am-2")

        // 队列里这一首换了个编号:还是它,进度照存。
        var catalogCopy = rows[2]
        (catalogCopy.id, catalogCopy.filePath) = ("am-2-catalog", "9002")
        player.currentSong = catalogCopy
        player.duration = catalogCopy.duration
        snapshot = try saved()
        XCTAssertEqual(snapshot.queueSongIDs, rows.map(\.id))
        XCTAssertEqual(snapshot.currentTime, 40, accuracy: 5)

        // 直接点播、没有经过这条队列的歌,还是只存它自己。
        player.isPrimuseManagingAppleMusicQueue = false
        player.currentSong = other
        snapshot = try saved()
        XCTAssertEqual(snapshot.queueSongIDs, ["am-9"])
    }

    /// 队列清空以后只剩这一首:它放不了,不留到下次打开。
    func testASongWithOnlyANameIsNotKeptForTheNextLaunch() async throws {
        let player = try await makePlayer(showing: nameOnly)
        player.clearQueue()
        player.persistPlaybackSession(flushImmediately: true)
        let kept = await SongsOutsideLibraryMemory.shared.songs(beside: player.playbackSessionStore.url)
        XCTAssertFalse(kept.contains { $0.id == nameOnly.id })
    }

    func testTheQueueIsRememberedAndCanBeBookmarked() async throws {
        let player = try await makePlayer(showing: nameOnly)
        player.rememberCurrentMusicQueue()
        let memory = try XCTUnwrap(player.musicSessionMemoryStore.memory)
        XCTAssertEqual(memory.snapshot.queueSongIDs, rows.map(\.id))
        XCTAssertEqual(memory.snapshot.currentIndex, 2)
        XCTAssertEqual(memory.title, "Paper Boat 2")
        XCTAssertTrue(player.canBookmarkCurrentQueue)
        await player.toggleCurrentQueueBookmark()
        XCTAssertEqual(player.queueBookmarkStore.bookmarks.first?.songID, "am-2")
    }

    /// 系统播放器丢了队列后按播放:没有编号的歌查不到,从队列里那一行接着放。
    func testStartingAgainGoesBackToTheQueue() async throws {
        let player = try await makePlayer(showing: nameOnly)
        defer { player.stop() }
        player.registerPlayIntent()
        player.restartAppleMusicPlayback(of: nameOnly, at: 40, caller: "test")
        XCTAssertEqual(player.pendingAppleMusicRestoredPosition?.songID, "am-2")
        XCTAssertEqual(player.pendingAppleMusicRestoredPosition?.time, 0)
        for _ in 0..<500 where player.currentSong?.id != "am-2" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.currentSong?.id, "am-2")
        XCTAssertEqual(player.currentIndex, 2)
        XCTAssertEqual(player.queue.map(\.id), rows.map(\.id))
        XCTAssertTrue(player.isPrimuseManagingAppleMusicQueue)
    }
}
