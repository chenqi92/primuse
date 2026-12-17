import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 启动阶段与封面视图在主线程上的两处曲库读(真机 d12):
/// - 启动时的 MV 计数走部分索引与按 id 读专用的连接,不在主线程上占连接池的读连接(那一句以前要把整张歌曲表读一遍);
/// - 「这位艺人有没有 Apple Music 的歌」只问有没有,不把名下的歌整份列出来;两条池读连接都被占着时照样马上答完。
@MainActor
final class LaunchCountsAndArtistPresenceTests: IncomingRowsTwinTestCase {
    override func tearDown() async throws {
        LibraryCatalog.mainThreadPooledStatementsForTesting = nil
        try await super.tearDown()
    }

    private func launchedLibrary(_ name: String, songs: [Song]) async throws -> MusicLibrary {
        let storage = try await fixtureDirectory(name, songs: songs)
        let library = await launch(storage, unloaded: true)
        try await waitUntilUsable(library)
        await library.waitForCatalogMirror()
        return library
    }

    /// 两首带 MV 的歌;Apple Music 资料库里三首:一位艺人两边都有,一位只在 Apple Music 里。
    private func songs(_ prefix: String) -> [Song] {
        var songs = Self.fixture(prefix: prefix)
        for index in 0..<2 {
            var song = Self.row("\(prefix)-mv-\(index)", "Clip \(index)", album: "Clips", artist: "Ada", path: "/MV/\(index).flac")
            song.mvPath = "/MV/\(index).mp4"
            songs.append(song)
        }
        for index in 0..<3 {
            songs.append(Self.row(
                "\(prefix)-am-\(index)", "Cloud \(index)", album: "Cloud", artist: index == 0 ? "Ada" : "Cloud Only",
                path: "/Cloud/\(index)", source: Self.appleMusic
            ))
        }
        return songs
    }

    func testLaunchCountsDoNotCountMusicVideosOnAPooledReaderOnTheMainThread() async throws {
        let prefix = "launch-mv"
        let library = try await launchedLibrary(prefix, songs: songs(prefix))

        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        library.applyLaunchCountsFromTheCatalog()
        let pooledOnMain = LibraryCatalog.mainThreadPooledStatementsForTesting ?? []

        // 对照:其余几项启动计数仍在池里读,记录器看得见主线程上的池读(没有它,下面一条什么也证明不了)。
        XCTAssertFalse(pooledOnMain.isEmpty, "the trace sees the launch counts' pooled reads on the main thread")
        XCTAssertFalse(pooledOnMain.contains { $0.contains("s.flags &") }, "the music-video count ran on a pooled reader")
        XCTAssertEqual(library.lastCatalogMusicVideoCount, 2)
        XCTAssertTrue(library.hasMusicVideoContent)
    }

    func testColdLaunchPublishesCountsWithoutAggregatingOnMain() async throws {
        try await verifyStartupCounts("launch-background", smallStateOnly: true)
    }

    func testSnapshotFallbackPublishesCountsWithoutAggregatingOnMain() async throws {
        try await verifyStartupCounts("launch-snapshot", smallStateOnly: false)
    }

    private func verifyStartupCounts(_ name: String, smallStateOnly: Bool) async throws {
        let fixture = songs(name)
        let storage = try await fixtureDirectory(name, songs: fixture)
        let disabled: Set<String> = [Self.sourceB]
        let library = MusicLibrary.makePreparing(
            storageDirectory: storage, disabledSourceIDs: disabled, catalogMirroring: .enabled(startDelay: .zero)
        )
        libraries.append(library)
        let classification = SpokenWordStore.shared.classificationSnapshot
        library.startCatalogBeforePublish(spokenWordClassification: classification)
        let prepared = await MusicLibrary.prepareStartup(
            disabledSourceIDs: disabled, storageDirectory: storage, artistNameConfiguration: .defaultValue,
            spokenWordClassification: classification, withoutTheSongModel: smallStateOnly
        )
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        await library.publishStartup(prepared) { prepared }
        let statements = LibraryCatalog.mainThreadPooledStatementsForTesting ?? []
        LibraryCatalog.mainThreadPooledStatementsForTesting = nil
        XCTAssertTrue(library.isUsable)
        XCTAssertEqual(library.songCountBySourceID, Dictionary(grouping: fixture, by: \.sourceID).mapValues(\.count))
        XCTAssertEqual(library.sourceIDsWithPlayableSongs, Set(fixture.filter(\.isPlayable).map(\.sourceID)).subtracting(disabled))
        XCTAssertEqual(library.lastCatalogMusicVideoCount, 2)
        XCTAssertEqual(statements.filter { $0.contains("GROUP BY s.sourceKey") || $0.contains("SELECT s.kind, s.id") }, [])
    }

    func testUnchangedSyncRechecksMembershipsOffMainAndKeepsHistoryOrder() async throws {
        let fixture = songs("launch-members")
        let library = try await launchedLibrary("launch-members", songs: fixture)
        let first = fixture[0].id, second = fixture[1].id
        let id = "launch-members-test"
        library.playlistSongIDs[id] = [first, "missing", second, first]
        library.recentPlaybackSongIDs = [second, "missing", first, second]
        library.noteUnchangedIncomingSongs(affectedSourceIDs: [Self.appleMusic], notifyRemovals: false, pruneMissingSongs: false)
        XCTAssertEqual(library.playlistSongIDs[id]?.count, 4, "the commit must not synchronously read the playlist")
        let deadline = ContinuousClock.now + .seconds(5)
        while !library.playlistCleanupIsVerified, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(library.playlistSongIDs[id], [first, second])
        XCTAssertEqual(library.recentPlaybackSongIDs, [second, first, second])
    }

    func testArtistAppleMusicPresenceAnswersLikeTheSongListWithoutWaitingForThePool() async throws {
        let prefix = "artist-am"
        let library = try await launchedLibrary(prefix, songs: songs(prefix))
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let artists = try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys)
        XCTAssertFalse(artists.isEmpty)

        // 每位可见艺人:快答与原来整份列歌再看源的答案相同;曲目艺人都能快答。
        var answeredByPresence = 0
        for artist in artists {
            let listed = library.artistSongs(artist.id).contains { $0.sourceID == AppleMusicLibraryIdentity.sourceID }
            XCTAssertEqual(library.artistHasAppleMusicSongs(artist.id), listed, artist.name)
            if let fast = library.artistHasSongs(inSource: AppleMusicLibraryIdentity.sourceID, artistID: artist.id) {
                XCTAssertEqual(fast, listed, artist.name)
                answeredByPresence += 1
            }
        }
        XCTAssertGreaterThan(answeredByPresence, 0)
        let ada = try XCTUnwrap(artists.first { $0.name == "Ada" })
        let cloudOnly = try XCTUnwrap(artists.first { $0.name == "Cloud Only" })
        XCTAssertTrue(library.artistHasAppleMusicSongs(ada.id))
        XCTAssertTrue(library.artistHasAppleMusicSongs(cloudOnly.id))

        // 两条池读连接都被长语句占着:照样马上答完。看门狗在八秒后放开占着的连接。
        let readers = LibraryScale.maximumReaderCount
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<readers {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<readers {
            XCTAssertEqual(entered.wait(timeout: .now() + 10), .success, "both pooled readers are held")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<readers { release.signal() }
        }
        let started = ContinuousClock.now
        let answer = library.artistHasAppleMusicSongs(ada.id)
        let elapsed = started.duration(to: .now)
        for _ in 0..<readers { release.signal() }
        XCTAssertTrue(answer)
        XCTAssertLessThan(elapsed, .seconds(4), "the main-thread question waited for a pooled reader")
    }

    /// 封面加载器那一问:本机移除过歌,快答就让位(逐首看要按身份筛),以前于是在主线程上把名下的歌整份列出来、占着
    /// 连接池读(真机 d14 扫描期间每格艺人封面 1–6 s)。现在按目录答「有没有」,主线程上不碰连接池;移除的那首不是
    /// 谁唯一的 Apple Music 歌时,与整份列歌的答案相同。
    func testArtworkPresenceAnswersFromTheCatalogWhenSongsWereRemovedOnThisDevice() async throws {
        let prefix = "artist-am-removed"
        let fixture = songs(prefix)
        let library = try await launchedLibrary(prefix, songs: fixture)
        let removed = try XCTUnwrap(fixture.first { $0.sourceID != Self.appleMusic && $0.artistName != "Ada" })
        _ = try library.removeSongsFromThisDevice([removed])
        await library.waitForCatalogMirror()
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let artists = try catalog.artists(keys: catalog.artistKeys(visibleOnly: true).keys)
        let ada = try XCTUnwrap(artists.first { $0.name == "Ada" })
        XCTAssertNil(library.artistHasSongs(inSource: AppleMusicLibraryIdentity.sourceID, artistID: ada.id),
                     "with a song removed on this device the exact quick answer steps aside")

        // 对照:精确的那一问照旧整份列歌,记录器看得见它在主线程上的池读。
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        XCTAssertTrue(library.artistHasAppleMusicSongs(ada.id))
        XCTAssertFalse(LibraryCatalog.mainThreadPooledStatementsForTesting?.isEmpty ?? true, "the exact answer lists the songs")

        for artist in artists {
            let listed = library.artistSongs(artist.id).contains { $0.sourceID == AppleMusicLibraryIdentity.sourceID }
            let answersFromTheCatalog = catalog.artistSourcePresenceForTesting(artist.id)
            LibraryCatalog.mainThreadPooledStatementsForTesting = []
            let exact = await library.artistHasAppleMusicSongsOffTheMain(artist.id)
            XCTAssertEqual(exact, listed, artist.name)
            XCTAssertEqual(LibraryCatalog.mainThreadPooledStatementsForTesting ?? [], [], "editor read \(artist.name) synchronously")
            let estimated = await library.artistHasAppleMusicSongsOffTheMain(artist.id, allowCatalogEstimate: true)
            XCTAssertEqual(estimated, listed, artist.name)
            if answersFromTheCatalog {
                XCTAssertEqual(LibraryCatalog.mainThreadPooledStatementsForTesting ?? [], [], "\(artist.name) was listed")
            }
        }
    }
}

private extension LibraryCatalog {
    /// 名下有曲目(不是只当过专辑艺人):这样的艺人封面那一问按目录答。
    func artistSourcePresenceForTesting(_ artistID: String) -> Bool {
        (try? artistSourcePresence(artistID: artistID, sourceID: AppleMusicLibraryIdentity.sourceID).hasSongs) ?? false
    }
}
