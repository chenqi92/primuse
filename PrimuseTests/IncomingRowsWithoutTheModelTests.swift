import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7a:交来的歌(扫描的提交、Apple Music 的整份刷新、仅歌单歌曲的入库与放掉)在歌曲模型不在内存里时按 id 落地,与模型
/// 一直在内存里的库落地的结果逐项相同。三个库从同一份落了盘的目录启动(小状态逐字节相同):一个一直装着模型,一个装好后
/// 真放掉,一个从没装过;同样的几批交给三个库,每一批之后比交给旧库与目录的改动、通知、替换令牌、按源计数;全部落完比目录
/// (行、先后、分组);再把两个没装模型的装回来,比歌曲(先后、每个字段)、专辑与艺人、歌单与成员、喜欢、带走的标记、墓碑、
/// 本机移除、旧库的行与整库快照(iCloud 与电视收到的那一份)。没装模型的两个:不排队、不占用、不装、不读整库数组。
@MainActor
class IncomingRowsTwinTestCase: LibraryReleasedTwinTestCase {
    static let appleMusic = AppleMusicLibraryService.systemSourceID

    override func setUp() async throws {
        try await super.setUp()
        MusicLibrary.songModelHoldRequestsForTesting = []
        MusicLibrary.incomingRowsRefusalsForTesting = []
    }

    override func tearDown() async throws {
        MusicLibrary.songModelHoldRequestsForTesting = nil
        MusicLibrary.incomingRowsRefusalsForTesting = nil
        MusicLibrary.incomingRowsReadDidFinishForTesting = nil
        for source in [Self.sourceA, Self.sourceB, Self.appleMusic] { CollectionOnlySongStore.shared.replace([], forSourceID: source) }
        try await super.tearDown()
    }

    /// 一行歌(给的字段之外都是固定值,两边一样)。
    static func row(
        _ id: String, _ title: String, album: String?, artist: String?, path: String, source: String = sourceA,
        size: Int64 = 0, modified: TimeInterval? = nil, genre: String? = "Pop", duration: TimeInterval = 200
    ) -> Song {
        var song = Song(
            id: id, title: title, albumTitle: album, artistName: artist, trackNumber: 1, discNumber: 1,
            duration: duration, fileFormat: .flac, filePath: path, sourceID: source, genre: genre, year: 2010
        )
        song.fileSize = size
        song.lastModified = modified.map { Date(timeIntervalSince1970: $0) }
        song.dateAdded = Date(timeIntervalSince1970: 1_700_500_000)
        return song
    }

    /// 一个装好、落了盘、目录停下的库目录(旧库像启动过那样标好);`setup` 在落盘之前改小状态。
    func fixtureDirectory(
        _ name: String, songs: [Song], setup: (MusicLibrary) throws -> Void = { _ in }
    ) async throws -> URL {
        let (library, storage) = try makeLaunchedTwin(name, songs: songs)
        try setup(library)
        await library.waitForPendingIndex()
        await assertShadowMatches(library, "\(name) fixture")
        library.markPortableSnapshotDirtyForTesting()
        guard case .success = await library.persistNowAndWait(materializePortableSnapshot: true) else {
            throw XCTSkip("the fixture did not persist")
        }
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        return storage
    }

    struct Trio {
        let loaded: MusicLibrary
        let released: MusicLibrary
        let neverLoaded: MusicLibrary
        let releasedBefore: MusicLibrary.SongModelResidencyStatistics
        let neverBefore: MusicLibrary.SongModelResidencyStatistics
        let storages: [URL]

        var outside: [MusicLibrary] { [released, neverLoaded] }
        var all: [MusicLibrary] { [loaded, released, neverLoaded] }
    }

    /// 从同一份目录的三份拷贝启动:装着的、装好后真放掉的、从没装过的。
    func launchTrio(_ storage: URL, _ name: String) async throws -> Trio {
        let loadedStorage = try copyOfDirectory(storage, "\(name)-loaded")
        let releasedStorage = try copyOfDirectory(storage, "\(name)-released")
        let neverStorage = try copyOfDirectory(storage, "\(name)-never")
        let loaded = await launch(loadedStorage, unloaded: false)
        try await waitUntilReady(loaded)
        let released = await launch(releasedStorage, unloaded: false)
        try await waitUntilReady(released)
        for library in [loaded, released] {
            await library.waitForPendingIndex()
            await library.waitForCatalogMirror()
        }
        let releasedBefore = try await releaseForReal(released)
        // 不装模型的启动里目录 5 秒内读不了时会退回整份装载(`finishUnloadedLaunch`);整包测试机器很忙时会碰上。
        // 那一次不是「从没装过」:换一份拷贝再启动,最多三次。
        var neverDirectory = neverStorage
        var neverLoaded = await launch(neverDirectory, unloaded: true)
        try await waitUntilUsable(neverLoaded)
        for attempt in 2...3 where neverLoaded.isReady {
            print("REPORT_S7A_UNLOADED_LAUNCH_FELL_BACK \(name) attempt=\(attempt - 1)")
            await neverLoaded.stopCatalogMirror()
            neverDirectory = try copyOfDirectory(storage, "\(name)-never-\(attempt)")
            neverLoaded = await launch(neverDirectory, unloaded: true)
            try await waitUntilUsable(neverLoaded)
        }
        XCTAssertFalse(neverLoaded.isReady)
        await neverLoaded.waitForCatalogMirror()
        MusicLibrary.songModelHoldRequestsForTesting = []
        return Trio(
            loaded: loaded, released: released, neverLoaded: neverLoaded, releasedBefore: releasedBefore,
            neverBefore: neverLoaded.songModelResidencyStatistics, storages: [loadedStorage, releasedStorage, neverDirectory]
        )
    }

    /// 一次落地看得见的结果:交给旧库与目录的改动、发出去的通知、替换令牌、按源计数。
    struct Landing {
        var changeSets: [LibraryPersistedSongChangeSet] = []
        var notes: [String] = []
        var removedSongs: [[Song]] = []
        var replacedIDs: [String] = []
        var replacedSongID: String?
        var listRevisionMoved = false
        var tokenMoved = false
        var counts: [String: Int] = [:]
    }

    func land(_ library: MusicLibrary, _ work: () async throws -> Void) async rethrows -> Landing {
        let recorder = IncomingNotificationRecorder(library: ObjectIdentifier(library))
        let names: [Notification.Name] = [
            .primuseSongsRemoved, .primuseSourceCatalogPruned, .primuseSongContentChanged, .primuseSongLocationChanged,
        ]
        let observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { recorder.record($0) }
        }
        defer { observers.forEach { NotificationCenter.default.removeObserver($0) } }
        library.persistedSongChangeSetsForTesting = []
        let revision = library.songListSnapshotInvalidationRevision
        let token = library.songReplacementToken
        try await work()
        var landing = Landing()
        landing.changeSets = library.persistedSongChangeSetsForTesting ?? []
        landing.notes = recorder.notes
        landing.removedSongs = recorder.removedSongs
        landing.replacedIDs = library.lastReplacedSongIDs.sorted()
        landing.replacedSongID = library.lastReplacedSong?.id
        landing.listRevisionMoved = library.songListSnapshotInvalidationRevision != revision
        landing.tokenMoved = library.songReplacementToken != token
        landing.counts = library.songCountsBySourceID()
        return landing
    }

    func assertSameSongs(
        _ actual: [Song], _ expected: [Song], _ message: @autoclosure () -> String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard actual.map(\.id) == expected.map(\.id) else {
            return XCTFail("\(message()): ids \(actual.map(\.id)) vs \(expected.map(\.id))", file: file, line: line)
        }
        for (left, right) in zip(actual, expected) where !ScanExistingSongsCatalogShadow.sameAtStorePrecision(left, right) {
            XCTFail("\(message()) \(left.id): \(ScanExistingSongsCatalogShadow.difference(catalog: left, array: right))",
                    file: file, line: line)
        }
    }

    /// 两次落地相同:改动(每一次交的行逐字段、先后,删的 id)、通知、替换令牌、按源计数。
    func assertSameLanding(
        _ actual: Landing, _ expected: Landing, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(actual.changeSets.count, expected.changeSets.count, "\(step): change sets", file: file, line: line)
        for (index, (left, right)) in zip(actual.changeSets, expected.changeSets).enumerated() {
            assertSameSongs(left.upserts, right.upserts, "\(step): upserts #\(index)", file: file, line: line)
            XCTAssertEqual(left.deletingIDs, right.deletingIDs, "\(step): deletes #\(index)", file: file, line: line)
            XCTAssertEqual(left.renaming, right.renaming, "\(step): renames #\(index)", file: file, line: line)
        }
        XCTAssertEqual(actual.notes, expected.notes, "\(step): notifications", file: file, line: line)
        XCTAssertEqual(actual.removedSongs.count, expected.removedSongs.count, "\(step): removal notes", file: file, line: line)
        for (left, right) in zip(actual.removedSongs, expected.removedSongs) {
            assertSameSongs(left, right, "\(step): removed songs", file: file, line: line)
        }
        XCTAssertEqual(actual.replacedIDs, expected.replacedIDs, "\(step): rows to redraw", file: file, line: line)
        XCTAssertEqual(actual.replacedSongID, expected.replacedSongID, "\(step): the single replaced row", file: file, line: line)
        XCTAssertEqual(actual.listRevisionMoved, expected.listRevisionMoved, "\(step): list snapshot revision", file: file, line: line)
        XCTAssertEqual(actual.tokenMoved, expected.tokenMoved, "\(step): replacement token", file: file, line: line)
        XCTAssertEqual(actual.counts, expected.counts, "\(step): songs by source", file: file, line: line)
    }

    /// 没装模型的两个:不排队、不占用、不装、不读整库数组。
    func assertOutsideTheModel(_ trio: Trio, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        for (library, before) in [(trio.released, trio.releasedBefore), (trio.neverLoaded, trio.neverBefore)] {
            XCTAssertFalse(library.isReady, "\(step): still out", file: file, line: line)
            XCTAssertEqual(library.deferredMutationCountForTesting, 0, "\(step): nothing queued", file: file, line: line)
            XCTAssertEqual(songModelHolds(of: library), [], "\(step): no hold", file: file, line: line)
            assertNoLoadAndNoArrayRead(library, since: before, step, file: file, line: line)
        }
        XCTAssertEqual(MusicLibrary.incomingRowsRefusalsForTesting ?? [], [], "\(step): nothing refused", file: file, line: line)
    }

    /// 目录这一层(各页在模型不在时读的):行(库内顺序、几个字段)、类别、各源歌数、可见的专辑、艺人、流派。
    func catalogPicture(_ library: MusicLibrary) async throws -> [String: [String]] {
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        let acknowledged = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(20))
        XCTAssertTrue(acknowledged, "the catalog acknowledged every write")
        await host.mirror.waitUntilIdle()
        let catalog = try XCTUnwrap(host.mirror.caughtUpCatalog)
        var ids: [String] = []
        try catalog.forEachSongIdentity(.everything) { _, id, _ in
            ids.append(id)
            return true
        }
        var picture: [String: [String]] = ["songs": ids]
        picture["rows"] = try catalog.songs(ids: ids).map {
            "\($0.id)|\($0.title)|\($0.filePath)|\($0.albumTitle ?? "-")|\($0.artistName ?? "-")|\($0.fileSize)|\($0.genre ?? "-")"
        }
        picture["kinds"] = try ids.map { "\($0) \(String(describing: try catalog.contentKind(songID: $0)))" }
        picture["sources"] = try catalog.songCountsBySource(.everything).map { "\($0.key)=\($0.value)" }.sorted()
        picture["albums"] = try catalog.albums(keys: catalog.albumKeys().keys).map { "\($0.id) \($0.title) \($0.songCount)" }
        picture["artists"] = try catalog.artists(keys: catalog.artistKeys().keys).map { "\($0.id) \($0.name) \($0.songCount)" }
        picture["genres"] = try catalog.genres().map { "\($0.id) \($0.songCount) \($0.albumCount)" }
        return picture
    }

    /// 比较整库快照:`songs` 逐字段原样比;别的(小状态)里的时刻是落地那一刻才写的(撤销墓碑、建占位),两边不同,换成记号;
    /// 待认领占位的 id 是随机的,换成它代替的那首;墓碑那一列按集合比。
    func normalizedExport(_ export: MusicLibrary.PortableSnapshotExport, _ step: String) throws -> NSDictionary {
        guard case .snapshot(let data) = export else {
            XCTFail("\(step): not exported: \(export)")
            throw CancellationError()
        }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let tombstones = object["deletedSongIdentities"] as? [String] { object["deletedSongIdentities"] = tombstones.sorted() }
        var pendingNames: [String: String] = [:]
        if let entries = object["playlistPendingEntries"] as? [String: Any] {
            for (id, value) in entries {
                let entry = value as? [String: Any]
                pendingNames[id] = "pending(\(entry?["formerSongID"] as? String ?? entry?["title"] as? String ?? "?"))"
            }
        }
        func scrub(_ value: Any) -> Any {
            if let text = value as? String {
                if let name = pendingNames[text] { return name }
                return text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}"#, options: .regularExpression) != nil ? "<date>" : text
            }
            if let list = value as? [Any] { return list.map(scrub) }
            if let dictionary = value as? [String: Any] {
                var scrubbed: [String: Any] = [:]
                // 歌单每改一次带一个随机的同步操作 id(测试在三个库上各改一次),也换成记号。
                for (key, inner) in dictionary { scrubbed[pendingNames[key] ?? key] = key == "syncOperationID" ? "<operation>" : scrub(inner) }
                return scrubbed
            }
            return value
        }
        for key in object.keys where key != "songs" { object[key] = scrub(object[key] as Any) }
        return object as NSDictionary
    }

    /// 小状态的样子(两边按同样的读法取):歌单(名字、成员,占位换成它代替的那首)、喜欢、最近播放、带走的标记、墓碑、本机移除。
    func smallStatePicture(_ library: MusicLibrary, songIDs: [String]) -> [String] {
        func member(_ id: String) -> String {
            guard let entry = library.playlistPendingEntries[id] else { return id }
            return "pending(\(entry.formerSongID ?? entry.title))"
        }
        var lines = library.allPlaylists.sorted { $0.id < $1.id }.map { playlist in
            "playlist \(playlist.name) deleted=\(playlist.isDeleted): " + library.rawSongIDs(forPlaylist: playlist.id).map(member).joined(separator: ",")
        }
        lines.append("liked " + songIDs.filter { library.isLiked(songID: $0) }.joined(separator: ","))
        lines.append("recent " + library.recentPlaybackSongIDsForSync.joined(separator: ","))
        lines.append("carried " + library.carriedSongMarksForTesting.values.sorted { $0.id < $1.id }
            .map { "\($0.id) liked=\($0.liked) rating=\($0.rating.map(String.init) ?? "-") \($0.origin.rawValue)" }.joined(separator: ","))
        lines.append("tombstones " + library.deletedSongIdentities.sorted().joined(separator: ","))
        lines.append("revived " + library.deletedSongIdentityDetails.filter { $0.value.revivedAt != nil }.keys.sorted().joined(separator: ","))
        lines.append("exclusions " + library.deviceLocalExcludedSongIdentities.sorted().joined(separator: ","))
        lines.append("retained " + [Self.sourceA, Self.sourceB, Self.appleMusic].map { library.locallyRemovedSongIDs(forSourceID: $0).sorted().joined(separator: ",") }.joined(separator: ";"))
        return lines
    }

    /// 装着模型的库剪掉行之后欠着的那一次清理:`addSongs` 里紧接着的歌单与最近播放清理按 id 问的是可见缓存,可见缓存要等随后的
    /// 整库重建才换,所以刚剪掉的(启用源里的)歌还留在「我喜欢」与最近播放里,要到下一次清理(下一次走到它的突变、下一次启动)
    /// 才去掉。没装模型的两个按 id 问目录,当场就去掉了 —— 那正是装着的库下一次清理之后的样子。比小状态之前让装着的库把这一次
    /// 清理做掉;先把它此刻多留着的记一行。装回来之后三个库各做一次(排队等模型、装好后重放的那一批也是装着模型落地的)。
    func settleLoadedCleanup(_ trio: Trio, songIDs: [String], _ step: String) async {
        await settleOwedCleanup(trio.loaded, songIDs: songIDs, "\(step) loaded")
    }

    func settleOwedCleanup(_ library: MusicLibrary, songIDs: [String], _ step: String) async {
        await library.waitForPendingIndex()
        let before = smallStatePicture(library, songIDs: songIDs)
        library.cleanPlaylistAndHistoryEntriesForTesting()
        let after = smallStatePicture(library, songIDs: songIDs)
        if before != after {
            print("REPORT_S7A_LOADED_CLEANUP_OWED \(step): \(Set(before).subtracting(after).sorted()) → \(Set(after).subtracting(before).sorted())")
        }
    }

    /// 两个没装模型的装回来之后与一直装着的那个逐项相同;旧库里的行也相同(装回来时整库重新分组纠正的专辑 id 写回了旧库)。
    func assertEverythingEqualAfterLoading(_ trio: Trio, songIDs: [String], _ step: String) async throws {
        for library in trio.outside {
            let hold = await library.holdSongModel(.userAction)
            XCTAssertTrue(library.isReady, "\(step): loaded again")
            await library.waitForPendingIndex()
            await library.waitForCatalogMirror()
            hold.end()
        }
        for (index, library) in trio.all.enumerated() {
            await settleOwedCleanup(library, songIDs: songIDs, "\(step) #\(index)")
            if !library.playlistPendingEntries.isEmpty { library.resolvePlaylistPendingEntriesForTesting() }
            await library.waitForCatalogMirror()
        }
        let expectedExport = try normalizedExport(await trio.loaded.portableSnapshotIncludingSongs(byteLimit: 64 << 20), "\(step) loaded")
        let expectedStore = try IncrementalSongStore(path: trio.storages[0].appendingPathComponent("library-songs.sqlite").path).loadSongs()
        for (index, library) in trio.outside.enumerated() {
            let name = index == 0 ? "released" : "never loaded"
            assertSameSongs(library.songs, trio.loaded.songs, "\(step) \(name): the songs")
            XCTAssertEqual(modelPicture(library), modelPicture(trio.loaded), "\(step) \(name): the model")
            XCTAssertEqual(smallStatePicture(library, songIDs: songIDs), smallStatePicture(trio.loaded, songIDs: songIDs), "\(step) \(name): small state")
            let export = try normalizedExport(await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20), "\(step) \(name)")
            XCTAssertEqual(export, expectedExport, "\(step) \(name): the whole-library snapshot")
            let store = try IncrementalSongStore(path: trio.storages[index + 1].appendingPathComponent("library-songs.sqlite").path).loadSongs()
            assertSameSongs(store, expectedStore, "\(step) \(name): the song store")
            let catalog = try await catalogPicture(library)
            let expectedCatalog = try await catalogPicture(trio.loaded)
            XCTAssertEqual(catalog, expectedCatalog, "\(step) \(name): the catalog after the load")
            await assertShadowMatches(library, "\(step) \(name)")
        }
    }
}

/// 让一次装载停在读完、发布之前(`songModelLoadDidReadForTesting`),测试在这段时间里交一批。
actor IncomingLoadPauseGate {
    private var started = false
    private var released = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        if !released { await withCheckedContinuation { releaseWaiter = $0 } }
    }

    func waitUntilStarted() async {
        if !started { await withCheckedContinuation { startWaiter = $0 } }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

/// 观察者的闭包不在主 actor 上:记下的通知加锁存。`library` 只收这个库发的删除与剪枝(另两种 `object` 是 nil)。
final class IncomingNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let library: ObjectIdentifier
    private var recorded: [String] = []
    private var removed: [[Song]] = []

    init(library: ObjectIdentifier) {
        self.library = library
    }

    func record(_ note: Notification) {
        let sender = note.object.map { ObjectIdentifier($0 as AnyObject) }
        let info = note.userInfo ?? [:]
        func ids(_ key: String) -> String {
            ((info[key] as? [Song]) ?? []).map { "\($0.id)@\($0.filePath)" }.joined(separator: ",")
        }
        var line: String?
        var songs: [Song]?
        switch note.name {
        case .primuseSongsRemoved where sender == library:
            let sources = ((info["sourceIDs"] as? [String]) ?? []).sorted().joined(separator: ",")
            line = "removed " + ((info["songIDs"] as? Set<String>) ?? []).sorted().joined(separator: ",") + " sources " + sources
            songs = info["songs"] as? [Song]
        case .primuseSourceCatalogPruned where sender == library:
            line = "pruned " + ((info["sourceIDs"] as? Set<String>) ?? []).sorted().joined(separator: ",")
        case .primuseSongContentChanged:
            line = "content " + ids("songs")
        case .primuseSongLocationChanged:
            line = "moved " + ids("previousSongs") + " → " + ids("songs")
        default:
            break
        }
        lock.lock()
        if let line { recorded.append(line) }
        if let songs { removed.append(songs) }
        lock.unlock()
    }

    var notes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var removedSongs: [[Song]] {
        lock.lock()
        defer { lock.unlock() }
        return removed
    }
}

@MainActor
final class IncomingRowsWithoutTheModelTests: IncomingRowsTwinTestCase {
    /// 扫描用的夹具:样例库加一首删了的(墓碑带证据)、两首「从本机移除」的、一首改内容用的;歌单、喜欢、最近播放、评分。
    private func scanFixture(_ prefix: String) -> (songs: [Song], tomb: Song, keptX: Song, keptY: Song) {
        var songs = Self.fixture(prefix: prefix)
        songs[4].fileSize = 3_000
        songs[4].lastModified = Date(timeIntervalSince1970: 1_700_000_100)
        let tomb = Self.row("\(prefix)-tomb", "Tomb", album: "Gone", artist: "Ghost", path: "/Music/Ghost/tomb.flac",
                            size: 1_000, modified: 1_700_000_000)
        let keptX = Self.row("\(prefix)-kept-x", "Kept X", album: "Shelf", artist: "Keeper", path: "/Music/Keeper/x.flac",
                             size: 500, modified: 1_700_000_000)
        let keptY = Self.row("\(prefix)-kept-y", "Kept Y", album: "Shelf", artist: "Keeper", path: "/Music/Keeper/y.flac",
                             size: 600, modified: 1_700_000_000)
        return (songs + [tomb, keptX, keptY], tomb, keptX, keptY)
    }

    private func scanFixtureSetup(_ songs: [Song], tomb: Song, kept: [Song]) -> (MusicLibrary) throws -> Void {
        { library in
            _ = library.createPlaylist(name: "Mix", songIDs: [songs[0].id, songs[9].id, songs[4].id])
            library.setLiked(songID: songs[1].id, isLiked: true, propagatesServerMutation: false)
            library.recordPlayback(of: songs[2].id)
            library.recordPlayback(of: songs[9].id)
            library.updateLibraryReview(for: .song(songs[5].id), rating: 4, comment: "")
            _ = library.deleteSong(tomb, sourceFileDeleted: true)
            _ = try library.removeSongsFromThisDevice(kept)
        }
    }

    /// 扫描的十几次中间提交(只合并、不剪枝)交给三个库:新行(一首交来两次)、内容变了的、光秃的一行(留元数据)、搬了文件的、
    /// 改了标题(换分组)的、带证据的墓碑遇到换了的文件(撤销)、本机移除让路给换了的文件、本机移除的同一个文件(挡下)、停用源里的行、
    /// 服务端目录合并的一批、立即维护的一批。每一批之后三个库落地相同;没装模型的两个不排队、不占用、不装、不读整库数组;
    /// 目录相同;装回来之后一切相同。
    func testScanFlushesWhileTheModelIsOutLandLikeTheLoadedLibrary() async throws {
        let (songs, tomb, keptX, keptY) = scanFixture("s7f")
        let storage = try await fixtureDirectory("s7f", songs: songs, setup: scanFixtureSetup(songs, tomb: tomb, kept: [keptX, keptY]))
        let trio = try await launchTrio(storage, "s7f")
        for library in trio.all { library.deviceExclusionsYieldToReplacedFiles = true }
        XCTAssertFalse(trio.released.deletedSongIdentities.isEmpty)
        XCTAssertEqual(trio.released.locallyRemovedSongIDs(forSourceID: Self.sourceA), [keptX.id, keptY.id])

        var flushes: [(name: String, rows: [Song], prepared: Bool, serverMerge: Bool, maintenance: LibraryMaintenanceDisposition)] = []
        var first: [Song] = (1...3).map { n in
            Self.row("s7f-n\(n)", "New \(n)", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/\(n).flac", size: 100 + Int64(n))
        }
        first.append(Self.row("s7f-n4", "夜曲", album: "十一月", artist: "周", path: "/Music/周/十一月/夜曲.flac"))
        var again = first[0]
        again.genre = "Rock"
        first.append(again)
        var content = songs[4]
        content.fileSize = 3_100
        content.lastModified = Date(timeIntervalSince1970: 1_700_000_200)
        var bare = Song(id: songs[5].id, title: songs[5].title, duration: 0, fileFormat: .flac, filePath: songs[5].filePath, sourceID: Self.sourceA)
        bare.lastModified = Date(timeIntervalSince1970: 1_700_000_300)
        bare.fileSize = 77
        var moved = songs[6]
        moved.filePath = "/Music/Mixtape/3-moved.flac"
        var retitled = songs[3]
        retitled.title = "Blue 4 (Live)"
        var replacedTomb = tomb
        replacedTomb.fileSize = 2_000
        var replacedKept = keptX
        replacedKept.fileSize = 999
        var disabledRow = songs[7]
        disabledRow.genre = "Jazz"
        first += [content, bare, moved, retitled, replacedTomb, replacedKept, keptY, disabledRow]
        flushes.append(("flush 1", first, true, false, .deferredIncremental))
        for flush in 2...13 {
            var rows: [Song] = (1...8).map { n in
                let album = "Album \(flush % 5)"
                return Self.row("s7f-f\(flush)-\(n)", "Track \(flush)-\(n)", album: album, artist: "Artist \(flush % 3)",
                                path: "/Music/Artist \(flush % 3)/\(album)/\(flush)-\(n).flac", size: Int64(flush * 10 + n))
            }
            if flush == 3 {
                var lyric = first[1]
                lyric.lyricsText = "la la la"
                rows.append(lyric)
            }
            if flush == 5 {
                rows.append(Song(id: "s7f-n3", title: "New 3", duration: 0, fileFormat: .flac,
                                 filePath: "/Music/Nova/Fresh/3.flac", sourceID: Self.sourceA))
            }
            flushes.append(("flush \(flush)", rows, flush % 2 == 0, flush == 7, .deferredIncremental))
        }
        flushes.append(("rows read before the scan stopped", [Self.row("s7f-last", "Last", album: "End", artist: "Nova", path: "/Music/Nova/End/1.flac")], false, false, .immediate))

        for flush in flushes {
            var landings: [Landing] = []
            for library in trio.all {
                // 装着的那个上一批的延后维护(整库重建、纠正专辑 id 写回旧库)先落定,不混进这一批的改动里。
                await library.waitForPendingIndex()
                let landing = await land(library) {
                    if flush.prepared {
                        let prepared = await library.prepareIncomingSongsOffMain(flush.rows)
                        library.addSongs(prepared, affectedSourceIDs: [Self.sourceA], mergeServerCatalogRows: false,
                                         indexMaintenance: flush.maintenance)
                    } else {
                        library.addSongs(flush.rows, affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false,
                                         mergeServerCatalogRows: flush.serverMerge, indexMaintenance: flush.maintenance)
                    }
                }
                landings.append(landing)
            }
            assertSameLanding(landings[1], landings[0], "\(flush.name) released")
            assertSameLanding(landings[2], landings[0], "\(flush.name) never loaded")
            assertOutsideTheModel(trio, flush.name)
            if flush.name == "flush 1" {
                XCTAssertTrue(landings[0].notes.contains { $0.hasPrefix("moved ") }, "the move is announced")
                XCTAssertTrue(landings[0].notes.contains { $0.hasPrefix("content ") }, "the content change is announced")
                XCTAssertEqual(landings[0].changeSets.flatMap(\.upserts).filter { $0.id == tomb.id || $0.id == keptX.id }.count, 2,
                               "the revoked tombstone and the released exclusion land")
            }
        }
        for library in trio.outside {
            XCTAssertEqual(smallStatePicture(library, songIDs: songs.map(\.id)), smallStatePicture(trio.loaded, songIDs: songs.map(\.id)),
                           "small state while the model is out")
            XCTAssertNil(library.storedSong(id: keptY.id), "the unchanged excluded file stays out")
            XCTAssertEqual(library.storedSong(id: retitled.id)?.title, retitled.title)
        }
        let expected = try await catalogPicture(trio.loaded)
        for library in trio.outside {
            let picture = try await catalogPicture(library)
            XCTAssertEqual(picture, expected, "the catalog while the model is out")
        }
        assertOutsideTheModel(trio, "after the flushes")
        try await assertEverythingEqualAfterLoading(trio, songIDs: songs.map(\.id) + flushes.flatMap { $0.rows.map(\.id) }, "scan")
    }

    /// 仅歌单的歌:新来的入库(登记成仅歌单,目录里归到仅歌单那一类,不进歌曲列表);之后没人引用的放掉(按 id 从旧库删,
    /// 发删除与剪枝的通知),被歌单引用的留下。三个库相同;没装模型的两个不排队、不占用、不装。
    func testCollectionOnlySongsAdmittedAndReleasedWhileTheModelIsOutLikeTheLoadedLibrary() async throws {
        let songs = Self.fixture(prefix: "s7c")
        let storage = try await fixtureDirectory("s7c", songs: songs) { library in
            _ = library.createPlaylist(name: "Server picks", songIDs: [songs[0].id])
        }
        let trio = try await launchTrio(storage, "s7c")
        let playlistID = try XCTUnwrap(trio.loaded.allPlaylists.first { $0.name == "Server picks" }?.id)
        let incoming = (1...4).map { n in
            Self.row("s7c-only-\(n)", "Only \(n)", album: "Plugin", artist: "Online", path: "online/\(n)", size: Int64(n))
        } + [songs[1]]
        let start = CollectionOnlySongStore.shared.songIDs(forSourceID: Self.sourceA)
        var admitted: [Landing] = []
        for library in trio.all {
            CollectionOnlySongStore.shared.replace(start, forSourceID: Self.sourceA)
            admitted.append(await land(library) {
                library.admitCollectionOnlySongs(incoming, sourceID: Self.sourceA, indexMaintenance: .immediate)
            })
        }
        XCTAssertEqual(admitted[0].changeSets.flatMap(\.upserts).map(\.id), (1...4).map { "s7c-only-\($0)" }, "the four new rows")
        assertSameLanding(admitted[1], admitted[0], "admitted released")
        assertSameLanding(admitted[2], admitted[0], "admitted never loaded")
        assertOutsideTheModel(trio, "admitting")
        XCTAssertEqual(CollectionOnlySongStore.shared.songIDs(forSourceID: Self.sourceA), Set((1...4).map { "s7c-only-\($0)" }))
        let expectedAdmitted = try await catalogPicture(trio.loaded)
        XCTAssertTrue(expectedAdmitted["kinds"]?.contains { $0.hasPrefix("s7c-only-1 ") && $0.contains("collectionOnly") } == true,
                      "the loaded library's catalog files them as collection-only: \(expectedAdmitted["kinds"] ?? [])")
        for library in trio.outside {
            let picture = try await catalogPicture(library)
            XCTAssertEqual(picture, expectedAdmitted, "the catalog after admitting")
        }

        // 一首被歌单引用(留下),其余三首放掉。
        for library in trio.all { library.replacePlaylistSongs(playlistID: playlistID, songIDs: [songs[0].id, "s7c-only-2"]) }
        let before = CollectionOnlySongStore.shared.songIDs(forSourceID: Self.sourceA)
        var released: [Landing] = []
        var after: [Set<String>] = []
        for library in trio.all {
            CollectionOnlySongStore.shared.replace(before, forSourceID: Self.sourceA)
            released.append(await land(library) { library.releaseUnreferencedCollectionOnlySongs(sourceID: Self.sourceA) })
            after.append(CollectionOnlySongStore.shared.songIDs(forSourceID: Self.sourceA))
        }
        XCTAssertEqual(released[0].changeSets.flatMap(\.deletingIDs).sorted(), ["s7c-only-1", "s7c-only-3", "s7c-only-4"])
        XCTAssertEqual(after, Array(repeating: ["s7c-only-2"], count: 3), "only the referenced one stays registered")
        assertSameLanding(released[1], released[0], "released released")
        assertSameLanding(released[2], released[0], "released never loaded")
        assertOutsideTheModel(trio, "releasing")
        let expectedReleased = try await catalogPicture(trio.loaded)
        for library in trio.outside {
            let picture = try await catalogPicture(library)
            XCTAssertEqual(picture, expectedReleased, "the catalog after releasing")
        }
        // 再来一次:没有要放的,什么都不做。
        for library in trio.outside {
            let again = await land(library) { library.releaseUnreferencedCollectionOnlySongs(sourceID: Self.sourceA) }
            XCTAssertTrue(again.changeSets.isEmpty && again.notes.isEmpty)
        }
        try await assertEverythingEqualAfterLoading(trio, songIDs: songs.map(\.id) + incoming.map(\.id), "collection-only")
    }

    /// 先后:装载进行中来的一批排队,装好后按原顺序重放;排着一个等模型的突变时,之后来的一批跟在它后面排;目录答不了时
    /// 照旧排队、把模型装回来,不按 id 盲写。三种情形各自落完,与一直装着的库相同。
    func testABatchQueuesBehindALoadAndBehindQueuedMutationsAndWhenTheCatalogCannotAnswer() async throws {
        let (songs, tomb, keptX, keptY) = scanFixture("s7o")
        let storage = try await fixtureDirectory("s7o", songs: songs, setup: scanFixtureSetup(songs, tomb: tomb, kept: [keptX, keptY]))
        let trio = try await launchTrio(storage, "s7o")
        let flush = (1...3).map { n in
            Self.row("s7o-n\(n)", "Queued \(n)", album: "Wait", artist: "Line", path: "/Music/Line/Wait/\(n).flac", size: Int64(n))
        }
        var replacedKept = keptX
        replacedKept.fileSize = 501
        let second = (4...5).map { n in
            Self.row("s7o-n\(n)", "Queued \(n)", album: "Wait", artist: "Line", path: "/Music/Line/Wait/\(n).flac", size: Int64(n))
        } + [replacedKept]
        func addFlush(_ library: MusicLibrary, _ rows: [Song]) {
            library.addSongs(rows, affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false,
                             indexMaintenance: .deferredIncremental)
        }

        // 1. 装载进行中:排队(请求的是那一次装载),装好后重放。
        let released = trio.released
        let gate = IncomingLoadPauseGate()
        released.songModelLoadDidReadForTesting = { await gate.pause() }
        let load = Task { await released.holdSongModel(.userAction) }
        await gate.waitUntilStarted()
        XCTAssertTrue(released.isLoadingSongModelForTesting, "a load is running")
        released.persistedSongChangeSetsForTesting = []
        addFlush(released, flush)
        XCTAssertEqual(released.deferredMutationCountForTesting, 1, "the batch waits for the running load")
        XCTAssertTrue((released.persistedSongChangeSetsForTesting ?? []).isEmpty, "nothing written by id meanwhile")
        await gate.release()
        let hold = await load.value
        released.songModelLoadDidReadForTesting = nil
        XCTAssertTrue(released.isReady)
        XCTAssertEqual(released.deferredMutationCountForTesting, 0, "replayed after the publish")
        hold.end()
        addFlush(trio.loaded, flush)
        await released.waitForPendingIndex()
        await trio.loaded.waitForPendingIndex()
        assertSameSongs(released.songs, trio.loaded.songs, "replayed after the load")

        // 2. 从没装过的那个先按 id 落同一批(不排队);再排一个等模型的突变(恢复「从本机移除」的歌,用户操作,照旧排队):
        // 之后来的一批跟在它后面排,装好后按原顺序重放 —— 与装着的库先恢复、再落这一批相同。
        let never = trio.neverLoaded
        let neverBefore = never.songModelResidencyStatistics
        addFlush(never, flush)
        XCTAssertEqual(never.deferredMutationCountForTesting, 0, "applied by id")
        assertNoLoadAndNoArrayRead(never, since: neverBefore, "the first batch")
        _ = try never.restoreSongsRemovedFromThisDevice([keptX.id])
        XCTAssertEqual(never.deferredMutationCountForTesting, 1)
        addFlush(never, second)
        XCTAssertEqual(never.deferredMutationCountForTesting, 2, "the batch queues behind the queued mutation")
        try await waitUntilReady(never)
        XCTAssertEqual(never.songModelResidencyStatistics.loads, neverBefore.loads + 1, "one load for both")
        XCTAssertEqual(never.deferredMutationCountForTesting, 0)
        _ = try trio.loaded.restoreSongsRemovedFromThisDevice([keptX.id])
        addFlush(trio.loaded, second)
        await never.waitForPendingIndex()
        await trio.loaded.waitForPendingIndex()
        assertSameSongs(never.songs, trio.loaded.songs, "queued in order")
        XCTAssertNotNil(never.storedSong(id: keptX.id))

        // 3. 目录答不了(不再跟写):排队、请求装载,不按 id 写。
        var blind = await launch(try copyOfDirectory(storage, "s7o-blind"), unloaded: true)
        try await waitUntilUsable(blind)
        for attempt in 2...3 where blind.isReady {
            print("REPORT_S7A_UNLOADED_LAUNCH_FELL_BACK s7o-blind attempt=\(attempt - 1)")
            await blind.stopCatalogMirror()
            blind = await launch(try copyOfDirectory(storage, "s7o-blind-\(attempt)"), unloaded: true)
            try await waitUntilUsable(blind)
        }
        XCTAssertFalse(blind.isReady, "a launch that never loaded the model")
        let blindBefore = blind.songModelResidencyStatistics
        blind.catalogHost?.pendingWrites.suspend()
        blind.persistedSongChangeSetsForTesting = []
        addFlush(blind, flush)
        XCTAssertTrue((blind.persistedSongChangeSetsForTesting ?? []).isEmpty, "no blind write by id")
        XCTAssertEqual(blind.deferredMutationCountForTesting, 1, "queued for the model")
        try await waitUntilReady(blind)
        XCTAssertGreaterThan(blind.songModelResidencyStatistics.loads, blindBefore.loads, "the model is loaded to apply it")
        for id in flush.map(\.id) { XCTAssertNotNil(blind.storedSong(id: id), "applied after the load: \(id)") }
    }
}
