import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 扫描剪枝收尾时主线程上的两处曲库读(真机 d10:一次 14 s、一次 8 s):
/// - 播放会话记忆核对队列与续接名单里哪些歌已经不在,按批问(一句几百个 id),不逐首查;目录答不了时什么都不删。
/// - 歌单成员要排除的「收藏的播客」按 id 读专用的连接,不排在连接池后面。
@MainActor
final class MainThreadReadsAfterScanPruneTests: IncomingRowsTwinTestCase {
    override func tearDown() async throws {
        MusicLibrary.absentSongIDBatchesForTesting = nil
        MusicLibrary.absentSongIDsCannotAnswerForTesting = false
        try await super.tearDown()
    }

    private func launchedLibrary(_ name: String, songs: [Song]) async throws -> MusicLibrary {
        let storage = try await fixtureDirectory(name, songs: songs)
        let library = await launch(storage, unloaded: true)
        try await waitUntilUsable(library)
        await library.waitForCatalogMirror()
        return library
    }

    /// 一份记着 `queue`、正在放 `current` 的播放会话记忆(用完删掉它的文件与设置)。
    private func memoryStore(queue: [String], current: String) throws -> MusicSessionMemoryStore {
        let suite = "prune-batches-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("music.json"))
        let index = try XCTUnwrap(queue.firstIndex(of: current))
        let snapshot = PlaybackSessionSnapshot(
            queueSongIDs: queue, currentSongID: current, currentIndex: index, currentTime: 0, duration: 180,
            wasPlaying: false, shuffleEnabled: false, shuffledIndices: [], shufflePosition: 0, repeatMode: .off,
            isAtTrackEnd: false
        )
        store.save(.init(snapshot: snapshot, title: "Queue", songID: current, sourceID: Self.sourceA, savedAt: Date()))
        return store
    }

    /// 队列里有十四首在曲库里、一千一百九十首已经不在:按 500 一批问三次,留下的就是在曲库里的那些,先后不变。
    func testPruningAsksWhichSongsAreGoneInBatches() async throws {
        let prefix = "prune-batches"
        let songs = Self.fixture(prefix: prefix)
        let library = try await launchedLibrary(prefix, songs: songs)
        let present = songs.filter { $0.sourceID == Self.sourceA }.map(\.id)
        let gone = (0..<1_190).map { "\(prefix)-gone-\($0)" }
        let store = try memoryStore(queue: present + gone, current: present[0])

        MusicLibrary.absentSongIDBatchesForTesting = []
        await store.pruneStaleSongs(forSourceIDs: [Self.sourceA], library: library)

        let batches = try XCTUnwrap(MusicLibrary.absentSongIDBatchesForTesting)
        XCTAssertEqual(batches.sorted(by: >), [500, 500, present.count + gone.count - 1_000])
        XCTAssertEqual(store.memory?.snapshot.queueSongIDs, present)
        XCTAssertEqual(store.memory?.snapshot.currentSongID, present[0])
    }

    /// 很长的一串 id(续接名单可以是整个曲库):按 500 一批问、不攒成整份数组,答案与逐首问的相同。
    func testAbsentIDsAreAskedInBatchesAlongALongSequence() async throws {
        let prefix = "absent-sequence"
        let songs = Self.fixture(prefix: prefix)
        let library = try await launchedLibrary(prefix, songs: songs)
        let present = songs.filter { $0.sourceID == Self.sourceA }.map(\.id)
        let ids = (0..<1_300).lazy.map { index in index % 100 == 0 ? present[(index / 100) % present.count] : "\(prefix)-gone-\(index)" }

        MusicLibrary.absentSongIDBatchesForTesting = []
        let answer = await library.absentSongIDsOutsideTheModel(among: ids)
        let absent = try XCTUnwrap(answer)

        XCTAssertEqual(MusicLibrary.absentSongIDBatchesForTesting, [500, 500, 300])
        XCTAssertEqual(absent, Set(ids.filter { library.storedSong(id: $0) == nil }))
        XCTAssertEqual(absent.count, 1_287)
    }

    /// 目录此刻答不了:一首都不删(答不了不是「不在了」)。
    func testPruningRemovesNothingWhenTheCatalogCannotAnswer() async throws {
        let prefix = "prune-unanswered"
        let songs = Self.fixture(prefix: prefix)
        let library = try await launchedLibrary(prefix, songs: songs)
        let present = songs.filter { $0.sourceID == Self.sourceA }.map(\.id)
        let queue = present + ["\(prefix)-gone-1", "\(prefix)-gone-2"]
        let store = try memoryStore(queue: queue, current: present[0])

        MusicLibrary.absentSongIDsCannotAnswerForTesting = true
        await store.pruneStaleSongs(forSourceIDs: [Self.sourceA], library: library)

        XCTAssertEqual(store.memory?.snapshot.queueSongIDs, queue)
    }

    /// 「保持离线」核对整份读歌单成员:按批读、先后与成员顺序相同;有一批读不出来就整个答不了,不能拿缺了一截的成员
    /// 去替换下载清单(以前逐首点查,读失败的那首直接漏掉,已下载的歌随之失去「保持离线」)。
    func testKeepOfflinePlaylistMembersAreReadInBatchesAndNilOnFailure() async throws {
        let prefix = "keep-offline-batches"
        let songs = Self.fixture(prefix: prefix)
        let library = try await launchedLibrary(prefix, songs: songs)
        let members = songs.map(\.id)
        let playlist = library.createPlaylist(name: "Keep", songIDs: members)
        await library.waitForCatalogMirror()
        let read = await library.storedSongs(forPlaylist: playlist.id, batchSize: 2)
        XCTAssertEqual(read?.map(\.id), library.storedSongs(forPlaylist: playlist.id).map(\.id))
        let memberCount = library.playlistMemberIDs(playlist.id).count
        XCTAssertGreaterThan(memberCount, 2, "more than one batch")
        XCTAssertEqual(read?.count, memberCount)

        let pending = try XCTUnwrap(library.catalogHost?.pendingWrites)
        pending.suspend()
        defer { pending.resumeFollowing() }
        let failed = await library.storedSongs(forPlaylist: playlist.id, batchSize: 2)
        XCTAssertNil(failed, "a failed read must not look like a shorter playlist")
    }

    /// 本机移除过别的歌(按身份筛的那条路),这时目录读失败:同样一首都不删。以前逐首 `storedSong(id:)` 分不出读失败与
    /// 不在,一条无关的移除记录就让读错一次把整条队列当成已删,当前这首也被跳过。
    func testPruningRemovesNothingWhenReadsFailWithDeviceRemovals() async throws {
        let prefix = "prune-removals-unanswered"
        let songs = Self.fixture(prefix: prefix)
        let library = try await launchedLibrary(prefix, songs: songs)
        let present = songs.filter { $0.sourceID == Self.sourceA }.map(\.id)
        let unrelated = try XCTUnwrap(songs.first { $0.sourceID == Self.sourceB })
        _ = try library.removeSongsFromThisDevice([unrelated])
        XCTAssertFalse(library.deviceLocalExcludedSongIdentities.isEmpty)
        let store = try memoryStore(queue: present, current: present[0])
        let gone = "\(prefix)-gone-1"
        XCTAssertEqual(library.absentSongIDsOutsideTheModel([present[0], gone]), [gone], "answers normally while readable")

        let pending = try XCTUnwrap(library.catalogHost?.pendingWrites)
        pending.suspend()
        defer { pending.resumeFollowing() }
        XCTAssertNil(library.absentSongIDsOutsideTheModel(present), "a failed read is not «all gone»")
        await store.pruneStaleSongs(forSourceIDs: [Self.sourceA], library: library)

        XCTAssertEqual(store.memory?.snapshot.queueSongIDs, present)
        XCTAssertEqual(store.memory?.snapshot.currentSongID, present[0])
    }

    /// 连接池里的两条读连接都被长语句占着:主线程上算「收藏的播客」照样很快答完,答案不变。
    /// 看门狗在八秒后放开占着的连接,免得出了问题测试整个挂住。
    func testLikedPodcastIDsDoNotWaitForThePooledReaders() async throws {
        let prefix = "liked-pods"
        var songs = Self.fixture(prefix: prefix)
        let episode = Song(
            id: "\(prefix)-episode", title: "Episode", albumTitle: "Daily Show", artistName: "Host", trackNumber: 1,
            duration: 1_800, fileFormat: .mp3, filePath: "/Podcasts/Daily/1.mp3", sourceID: Self.sourceA, genre: "Podcast"
        )
        songs.append(episode)
        let library = try await launchedLibrary(prefix, songs: songs)
        library.setLiked(songID: episode.id, isLiked: true, propagatesServerMutation: false)
        library.setLiked(songID: "\(prefix)-blue-1", isLiked: true, propagatesServerMutation: false)
        await library.waitForCatalogMirror()
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        XCTAssertEqual(try catalog.contentKind(songID: episode.id), .podcast)
        XCTAssertEqual(library.likedPodcastIDsOutsideTheModel(), [episode.id])
        // 清掉记下的答案,在两条读连接都被占着时重算。
        library.likedPodcastIDsOutsideTheModelMemo = nil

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
        let liked = library.likedPodcastIDsOutsideTheModel()
        let elapsed = started.duration(to: .now)
        for _ in 0..<readers { release.signal() }

        XCTAssertEqual(liked, [episode.id])
        XCTAssertLessThan(elapsed, .seconds(4), "the main-thread read waited for a pooled reader")
    }
}
