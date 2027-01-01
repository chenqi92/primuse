import Foundation
import os
import PrimuseKit
import SQLite3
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
        MusicLibrary.incomingRowsRefusalsForTesting = []
    }

    override func tearDown() async throws {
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
        let releasedBefore: TwinBaseline
        let neverBefore: TwinBaseline
        let storages: [URL]

        var outside: [MusicLibrary] { [released, neverLoaded] }
        var all: [MusicLibrary] { [loaded, released, neverLoaded] }
    }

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
        let neverLoaded = await launch(neverStorage, unloaded: true)
        try await waitUntilUsable(neverLoaded)
        await neverLoaded.waitForCatalogMirror()
        return Trio(
            loaded: loaded, released: released, neverLoaded: neverLoaded, releasedBefore: releasedBefore,
            neverBefore: TwinBaseline(), storages: [loadedStorage, releasedStorage, neverStorage]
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

    func assertOutsideTheModel(_ trio: Trio, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        for (library, before) in [(trio.released, trio.releasedBefore), (trio.neverLoaded, trio.neverBefore)] {
            XCTAssertEqual(library.deferredMutationCountForTesting, 0, "\(step): nothing queued", file: file, line: line)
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

    func assertEverythingEqualAfterLoading(_ trio: Trio, songIDs: [String], _ step: String) async throws {
        for (index, library) in trio.all.enumerated() {
            await library.waitForPendingIndex()
            await library.waitForCatalogMirror()
            await settleOwedCleanup(library, songIDs: songIDs, "\(step) #\(index)")
            if !library.playlistPendingEntries.isEmpty { library.resolvePlaylistPendingEntriesForTesting() }
            await library.waitForCatalogMirror()
        }
        let expectedExport = try normalizedExport(await trio.loaded.portableSnapshotIncludingSongs(byteLimit: 64 << 20), "\(step) loaded")
        let expectedCatalogDB = try LibraryCatalog(path: trio.storages[0].appendingPathComponent("library-catalog.sqlite").path)
        let expectedStored = try MusicLibrary.loadAllSongsFromCatalog(expectedCatalogDB)
        for (index, library) in trio.outside.enumerated() {
            let name = index == 0 ? "released" : "never loaded"
            assertSameSongs(library.songs, trio.loaded.songs, "\(step) \(name): the songs")
            XCTAssertEqual(modelPicture(library), modelPicture(trio.loaded), "\(step) \(name): the model")
            XCTAssertEqual(smallStatePicture(library, songIDs: songIDs), smallStatePicture(trio.loaded, songIDs: songIDs), "\(step) \(name): small state")
            let export = try normalizedExport(await library.portableSnapshotIncludingSongs(byteLimit: 64 << 20), "\(step) \(name)")
            XCTAssertEqual(export, expectedExport, "\(step) \(name): the whole-library snapshot")
            let catalogDB = try LibraryCatalog(path: trio.storages[index + 1].appendingPathComponent("library-catalog.sqlite").path)
            let stored = try MusicLibrary.loadAllSongsFromCatalog(catalogDB)
            assertSameSongs(stored, expectedStored, "\(step) \(name): the catalog store")
            let catalog = try await catalogPicture(library)
            let expectedCatalog = try await catalogPicture(trio.loaded)
            XCTAssertEqual(catalog, expectedCatalog, "\(step) \(name): the catalog after the load")
        }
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
        first.append(Self.row("s7f-n4", "晚风", album: "纸船集", artist: "陈", path: "/Music/陈/纸船集/晚风.flac"))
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

    func testPruneRechecksRestoredPlaylistAndCommitsAllRemovalsInLibraryOrder() async throws {
        let source = "s7a-prune"
        let replaced = Self.row("z-match", "First Light", album: "Morning", artist: "Ada", path: "/z.flac", source: source)
        let kept = Self.row("kept", "Stay", album: "Present", artist: "Ada", path: "/k.flac", source: source)
        let rated = Self.row("a-rated", "Only Rated", album: "  Other  ", artist: "Bea", path: "/a.flac", source: source)
        let missing = Self.row("m-gone", "Missing", album: nil, artist: "Cai", path: "/m.flac", source: source)
        let copy = Self.row("copy", replaced.title, album: replaced.albumTitle, artist: replaced.artistName, path: "/copy.flac")
        let disabled = Self.row("disabled", missing.title, album: nil, artist: missing.artistName,
                                path: "/disabled.flac", source: Self.sourceB)
        let (library, _) = try makeLaunchedTwin("prune", songs: [copy, disabled], extra: [replaced, kept, rated, missing])
        let members = [missing.id, kept.id, replaced.id]
        let playlist = library.createPlaylist(name: "Restore", songIDs: members)
        library.deletePlaylist(id: playlist.id)
        library.updateLibraryReview(for: .song(rated.id), rating: 4, comment: "Remember")
        library.recordPlayback(of: rated.id)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        let prepared = await library.prepareIncomingSongsOffMain([])
        func prepare() async throws -> MusicLibrary.IncomingSongsPreparation {
            let result = await library.prepareScanCommitWithoutTheModel(
                prepared, sourceID: source, prunes: true, authoritativeIncomingIDs: [kept.id]
            )
            return try XCTUnwrap(result)
        }

        XCTAssertFalse(library.manualPlaylistMemberIDs().contains(replaced.id))
        let stale = try await prepare()
        library.restorePlaylist(id: playlist.id)
        XCTAssertTrue(library.manualPlaylistMemberIDs().contains(replaced.id))
        let rejected = await land(library) {
            XCTAssertFalse(library.applyPreparedIncomingSongs(stale))
        }
        XCTAssertTrue(rejected.changeSets.isEmpty && rejected.notes.isEmpty)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: playlist.id), members)
        XCTAssertTrue(library.carriedSongMarksForTesting.isEmpty)
        XCTAssertTrue(library.recentPlaybackSongIDsForSync.contains(rated.id))

        let fresh = try await prepare()
        let removed = [replaced.id, rated.id, missing.id]
        library.dirtyAlbumInferenceTitles.removeAll()
        let applied = await land(library) {
            XCTAssertTrue(library.applyPreparedIncomingSongs(fresh))
            XCTAssertEqual(library.dirtyAlbumInferenceTitles, ["Morning", "Other"])
        }
        XCTAssertEqual(applied.changeSets.count, 1)
        XCTAssertEqual(applied.changeSets.first?.deletingIDs, Set(removed))
        XCTAssertEqual(applied.removedSongs.map { $0.map(\.id) }, [removed])
        XCTAssertEqual(applied.notes.map { $0.components(separatedBy: " ")[0] }, ["removed", "pruned"])
        let after = library.rawSongIDs(forPlaylist: playlist.id)
        let pending = try XCTUnwrap(after.first)
        XCTAssertEqual(library.playlistPendingEntries[pending]?.formerSongID, missing.id)
        XCTAssertEqual(after, [pending, kept.id, copy.id])
        XCTAssertEqual(library.carriedSongMarksForTesting[rated.id]?.rating, 4)
        XCTAssertFalse(library.recentPlaybackSongIDsForSync.contains(rated.id))
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.songs.map(\.id), [copy.id, disabled.id, kept.id])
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
        XCTAssertEqual(released[0].removedSongs.flatMap { $0.map(\.id) }.sorted(), ["s7c-only-1", "s7c-only-3", "s7c-only-4"])
        XCTAssertFalse(released[0].notes.contains { $0.hasPrefix("pruned ") }, "Releasing collection rows must keep online queue entries")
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
}

/// 客串歌手的那一首按自己的署名算出的专辑 id 不对,随后要按同一张专辑的别的歌纠正、写回歌曲那一行。
@MainActor
final class AlbumIDReconcileTests: XCTestCase {
    override func tearDown() async throws {
        MusicLibrary.albumIDCorrectionsReadyForTesting = nil
        try await super.tearDown()
    }

    /// 平时没有人等 `waitForPendingIndex()`,只有到点自己跑的这一趟。
    func testTheScheduledPassWritesTheCorrection() async throws {
        let library = libraryWithAGuestTrack()
        let scheduled = try XCTUnwrap(library.albumIDReconcileTask, "an import schedules a pass")
        await scheduled.value
        try assertTheGuestTrackIsCorrected(library)
    }

    /// 前一趟已经领走标题、还没写回去时再等一次:返回时纠正要已经在了。
    func testWaitingJoinsThePassThatAlreadyTookTheTitles() async throws {
        let library = libraryWithAGuestTrack()
        let taken = expectation(description: "the running pass took the titles")
        let (gate, open) = AsyncStream<Void>.makeStream()
        MusicLibrary.albumIDCorrectionsReadyForTesting = {
            taken.fulfill()
            for await _ in gate {}
        }
        let running = Task { await library.reconcileDirtyAlbumIDsInCatalog() }
        await fulfillment(of: [taken], timeout: 30)
        MusicLibrary.albumIDCorrectionsReadyForTesting = nil
        XCTAssertTrue(library.dirtyAlbumInferenceTitles.isEmpty)
        // 放行之前让主线程转很多轮:不等那一趟就返回的话几轮之内就回来了,那时还没放行,下面读到的一定是没纠正的。
        Task {
            for _ in 0..<200 { await Task.yield() }
            open.finish()
        }
        await library.reconcileDirtyAlbumIDsInCatalog()
        try assertTheGuestTrackIsCorrected(library)
        await running.value
    }

    func testAnEditMadeWhileThePassRunsIsKept() async throws {
        let library = libraryWithAGuestTrack()
        let edited = expectation(description: "the row changed before the correction was written")
        MusicLibrary.albumIDCorrectionsReadyForTesting = {
            MusicLibrary.albumIDCorrectionsReadyForTesting = nil
            if var song = library.storedSong(id: "2") {
                song.serverPlayCount = 9
                library.addSongs([song], notifyRemovals: false, pruneMissingSongs: false, mergeServerCatalogRows: true)
            }
            edited.fulfill()
        }
        await library.reconcileDirtyAlbumIDsInCatalog()
        await fulfillment(of: [edited], timeout: 30)
        XCTAssertEqual(library.storedSong(id: "2")?.serverPlayCount, 9)
        try assertTheGuestTrackIsCorrected(library)
    }

    private func libraryWithAGuestTrack() -> MusicLibrary {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root))
        library.addSongs(["李测浩", "李测浩", "李测浩 & 张演梅"].enumerated().map { index, artist in
            Song(id: "\(index)", title: "Track \(index)", albumTitle: "纸船夜航", artistName: artist, albumArtistName: artist,
                 duration: 180, fileFormat: .mp3, filePath: "\(index).mp3", sourceID: "server")
        })
        return library
    }

    private func assertTheGuestTrackIsCorrected(
        _ library: MusicLibrary, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let host = try XCTUnwrap(library.storedSong(id: "0"), file: file, line: line)
        let guest = try XCTUnwrap(library.storedSong(id: "2"), file: file, line: line)
        var alone = guest
        MusicLibrary.fillDerivedIDs(&alone)
        XCTAssertNotEqual(alone.albumID, host.albumID, "the fixture needs a correction", file: file, line: line)
        XCTAssertEqual(guest.albumID, host.albumID, file: file, line: line)
    }
}

/// 纠正专辑归属的那一趟一次读最多 64 个标题:读失败的、行数超过物化上限的都不能当成「没有要纠正的」丢掉。写没写进去看
/// 目录文件本身:另开一条只读连接读,经过曲库的读法会先看待写登记,还没落盘也像是有了。
@MainActor
final class AlbumIDReconcileRetryTests: XCTestCase {
    private struct ReadFailure: Error {}
    private struct TitleRead: Equatable {
        let titles: Set<String>
        /// nil:超过上限,一行没读。
        let rows: Int?
    }

    private struct PersistedRow {
        let title: String
        let albumID: String
    }

    private let reads = OSAllocatedUnfairLock<[TitleRead]>(initialState: [])
    private let unreadable = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    override func setUp() async throws {
        try await super.setUp()
        MusicLibrary.albumTitleRowsReadForTesting = { [reads, unreadable] titles, rows in
            reads.withLock { $0.append(TitleRead(titles: titles, rows: rows)) }
            if !unreadable.withLock({ $0.isDisjoint(with: titles) }) { throw ReadFailure() }
        }
    }

    override func tearDown() async throws {
        MusicLibrary.albumTitleRowsReadForTesting = nil
        MusicLibrary.sourceCountRecountSpacingForTesting = nil
        try await super.tearDown()
    }

    /// 两批里有一批读失败:另一批照常纠正,失败的那批这一趟不重试、留着脏,下一趟写回去。
    func testAFailedReadKeepsItsTitlesForTheNextPass() async throws {
        let titles = Self.titles(70)
        let (library, catalog) = makeLibrary(titles.map { ($0, 3) })
        let failed = Set(titles.prefix(64))
        unreadable.withLock { $0 = [titles[0]] }

        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(takeReads().map(\.titles), [failed, Set(titles.dropFirst(64))], "every batch is read once")
        XCTAssertEqual(library.dirtyAlbumInferenceTitles, failed)
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), Set(titles.dropFirst(64)))

        unreadable.withLock { $0 = [] }
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(takeReads().map(\.titles), [failed], "only what failed is read again")
        XCTAssertTrue(library.dirtyAlbumInferenceTitles.isEmpty)
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), Set(titles))
    }

    /// 64 个标题合起来超过上限:按整个标题拆开读,每次读出的行都不超过上限,一趟里全部纠正。
    func testABatchOverTheCapIsSplitByWholeTitle() async throws {
        let perTitle = LibraryScale.maxMaterializedRows / 64 + 1
        let titles = Self.titles(64)
        let (library, catalog) = makeLibrary(titles.map { ($0, perTitle) })

        await library.reconcileDirtyAlbumIDsInCatalog()
        let reads = takeReads()
        XCTAssertEqual(reads.first, TitleRead(titles: Set(titles), rows: nil), "the fixture is over the cap")
        let answered = reads.filter { $0.rows != nil }
        XCTAssertEqual(answered.map(\.titles.count), [32, 32])
        XCTAssertEqual(answered.reduce(into: Set()) { $0.formUnion($1.titles) }, Set(titles))
        for read in answered {
            XCTAssertEqual(read.rows, read.titles.count * perTitle, "every row of each title, in one read")
            XCTAssertLessThanOrEqual(read.rows ?? .max, LibraryScale.maxMaterializedRows)
        }
        XCTAssertTrue(library.dirtyAlbumInferenceTitles.isEmpty)
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), Set(titles))
    }

    /// 单独一个标题就超过上限:它的行一行不读、留着脏,同一批里别的标题照常纠正;每一趟都停得下来,不自己再来。
    func testATitleOverTheCapStaysDirtyAndHoldsUpNothing() async throws {
        let titles = Self.titles(3)
        let big = titles[1], small = Set([titles[0], titles[2]])
        let (library, catalog) = makeLibrary([(titles[0], 3), (big, LibraryScale.maxMaterializedRows + 1), (titles[2], 3)])

        await library.reconcileDirtyAlbumIDsInCatalog()
        let reads = takeReads()
        XCTAssertEqual(Set(reads.map(\.titles)).count, reads.count, "no batch is read twice")
        XCTAssertTrue(reads.filter { $0.titles.contains(big) }.allSatisfy { $0.rows == nil })
        XCTAssertEqual(library.dirtyAlbumInferenceTitles, [big])
        XCTAssertNil(library.albumIDReconcileTask, "the pass does not schedule itself again")
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), small)

        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(takeReads(), [TitleRead(titles: [big], rows: nil)])
        XCTAssertEqual(library.dirtyAlbumInferenceTitles, [big])
    }

    /// 一次交来的新歌比物化上限多一首(Apple Music 第一次同步就是整份一次交):写之前不逐首比新旧,归属照样要纠正。
    /// 接着一次删掉这五千多首、换上一张新专辑,那一批同样不逐首比。
    func testNewSongsInABatchOverTheCapAreCorrected() async throws {
        let (library, catalog) = try await assertOneBatchIsCorrected(songs: LibraryScale.maxMaterializedRows + 1)
        let fresh = "纸船归港"
        library.addSongs(Self.songs([(fresh, 3)]), affectedSourceIDs: ["server"])
        XCTAssertTrue(library.dirtyAlbumInferenceTitles.contains(fresh))
        await library.waitForCatalogMirror()
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(try correctedTitles(in: catalog, of: [fresh]), [fresh])
    }

    /// 对照:少一首,刚好到上限,逐首比新旧的那条路。
    func testNewSongsInABatchAtTheCapAreCorrected() async throws {
        _ = try await assertOneBatchIsCorrected(songs: LibraryScale.maxMaterializedRows)
    }

    func testAMoveBetweenAlbumsInASmallRescanRegroupsBothSides() async throws {
        try await assertARescanRegroupsOnlyTheMove(songs: 20)
    }

    func testAMoveBetweenAlbumsInARescanOverTheCapRegroupsBothSides() async throws {
        try await assertARescanRegroupsOnlyTheMove(songs: LibraryScale.maxMaterializedRows + 1)
    }

    /// 整源重扫三遍:一点没变的、每首只改播放次数的都不记、不读;第三遍里两首搬进第二张专辑,只读搬动涉及的三张。
    private func assertARescanRegroupsOnlyTheMove(songs count: Int) async throws {
        let titles = Self.titles(10), (pair, target, donor) = (titles[0], titles[1], titles[2])
        // 第一张只有原唱和客串各一首:原唱搬走,剩下的客串要回到自己名下。
        let albums = titles.map { ($0, $0 == pair ? 2 : (count - 2) / 9 + ($0 == target ? (count - 2) % 9 : 0)) }
        let (library, catalog) = makeLibrary(albums)
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), Set(titles))
        _ = takeReads()

        var rows = Self.songs(albums)
        func rescan(plays: Int?) -> [Int] {
            for index in rows.indices { rows[index].serverPlayCount = plays }
            library.persistedSongChangeSetsForTesting = []
            library.addSongs(rows, notifyRemovals: false, pruneMissingSongs: false)
            return (library.persistedSongChangeSetsForTesting ?? []).map(\.upserts.count)
        }
        XCTAssertEqual(rescan(plays: nil), [], "an unchanged rescan writes nothing")
        XCTAssertEqual(rescan(plays: 7), [count])
        XCTAssertTrue(library.dirtyAlbumInferenceTitles.isEmpty)
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(takeReads(), [])

        let host = "\(pair)/0", left = "\(pair)/1", guest = try XCTUnwrap(rows.last { $0.albumTitle == donor }?.id)
        for index in rows.indices where [host, guest].contains(rows[index].id) { rows[index].albumTitle = target }
        XCTAssertEqual(rescan(plays: 8), [count], "one batch")
        XCTAssertEqual(library.dirtyAlbumInferenceTitles, [pair, target, donor])
        await library.waitForCatalogMirror()
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(takeReads().map(\.titles), [[pair, target, donor]], "no other album is read")
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), Set(titles))
        let stored = try persistedRows(in: catalog)
        XCTAssertEqual([host, guest].map { stored[$0]?.title }, [target, target])
        XCTAssertEqual(stored[host]?.albumID, stored["\(target)/0"]?.albumID)
        var alone = try XCTUnwrap(rows.first { $0.id == left })
        MusicLibrary.fillDerivedIDs(&alone)
        XCTAssertEqual(stored[left]?.albumID, alone.albumID, "left alone, it is back under its own credit")
        XCTAssertEqual(library.storedSong(id: guest)?.serverPlayCount, 8)
    }

    /// 手动改过专辑的歌留在改成的那张:重扫仍报原来的专辑时不搬、不记;别的歌搬进来时跟着一起归,改过的字段不动。
    func testARescanKeepsAManuallyChosenAlbum() async throws {
        let (scanned, chosen, editedAt) = ("纸船夜航", "纸船精选", Date(timeIntervalSince1970: 1_700_600_000))
        for (source, merges) in [("server", true), (AppleMusicLibraryIdentity.sourceID, false)] {
            var rows = Self.songs([(scanned, 3), (chosen, 2)], source: source)
            var edited = rows[2]
            (edited.albumTitle, edited.userMetadataEditedAt) = (chosen, editedAt)
            let (library, catalog) = makeLibrary(rows: [rows[0], rows[1], edited, rows[3], rows[4]])
            await library.reconcileDirtyAlbumIDsInCatalog()
            let before = try persistedRows(in: catalog)
            XCTAssertEqual(before[edited.id]?.albumID, before["\(chosen)/0"]?.albumID, source)

            for index in rows.indices { rows[index].serverPlayCount = 7 }
            library.addSongs(rows, notifyRemovals: false, pruneMissingSongs: false, mergeServerCatalogRows: merges)
            XCTAssertTrue(library.dirtyAlbumInferenceTitles.isEmpty, source)
            rows[0].albumTitle = chosen
            library.addSongs(rows, notifyRemovals: false, pruneMissingSongs: false, mergeServerCatalogRows: merges)
            XCTAssertEqual(library.dirtyAlbumInferenceTitles, [scanned, chosen], source)
            await library.waitForCatalogMirror()
            await library.reconcileDirtyAlbumIDsInCatalog()
            let after = try persistedRows(in: catalog)
            XCTAssertEqual(after.filter { $0.value.title == chosen }.count, 4, source)
            XCTAssertEqual(try correctedTitles(in: catalog, of: [scanned, chosen]), [scanned, chosen], source)
            XCTAssertEqual(after[edited.id]?.albumID, before[edited.id]?.albumID, source)
            XCTAssertEqual(library.storedSong(id: edited.id)?.userMetadataEditedAt, editedAt, source)
        }
    }

    /// 标签里的署名末尾带空格:重扫时文字对不上,专辑 id 按它自己重算;去掉空格后又和库里一样。一点没变的重扫不能把它拆出去。
    func testARescanWithUntrimmedTagsKeepsTheAlbumTogether() async throws {
        let title = "纸船夜航"
        var rows = Self.songs([(title, 3)])
        rows[2].artistName? += " "
        rows[2].albumArtistName? += " "
        let (library, catalog) = makeLibrary(rows: rows)
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(library.storedSong(id: rows[2].id)?.artistName, "李测浩 & 张演梅", "trimmed on import")
        library.addSongs(rows, notifyRemovals: false, pruneMissingSongs: false)
        await library.waitForCatalogMirror()
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertEqual(try correctedTitles(in: catalog, of: [title]), [title])
    }

    /// 读到的只剩一首也要重新归:和它归在一起的原唱没了。
    func testTheOnlySongLeftInAnAlbumIsRegrouped() async throws {
        let rows = Self.songs([("纸船夜航", 2)])
        let (library, catalog) = makeLibrary(rows: rows)
        await library.reconcileDirtyAlbumIDsInCatalog()
        var alone = rows[1]
        MusicLibrary.fillDerivedIDs(&alone)
        XCTAssertNotEqual(try persistedRows(in: catalog)[alone.id]?.albumID, alone.albumID)
        library.addSongs([rows[1]], affectedSourceIDs: ["server"], notifyRemovals: false)
        await library.waitForCatalogMirror()
        await library.reconcileDirtyAlbumIDsInCatalog()
        let stored = try persistedRows(in: catalog)
        XCTAssertEqual(stored.mapValues(\.albumID), [alone.id: alone.albumID])
    }

    /// 十张专辑一次交完。每源歌数照旧:超过上限的一批算不出增量,只认「有可播放的歌」,总数等重数。
    private func assertOneBatchIsCorrected(songs count: Int) async throws -> (library: MusicLibrary, catalog: URL) {
        MusicLibrary.sourceCountRecountSpacingForTesting = .milliseconds(20)
        let titles = Self.titles(10)
        let albums = titles.map { ($0, $0 == titles[0] ? count - 9 * (count / 10) : count / 10) }
        let (library, catalog) = makeLibrary(albums, batchSize: count)
        addTeardownBlock { await library.waitForSourceCountRecount() }
        let counts = library.capturePrePersistSongChangeDelta(upserts: Self.songs(albums), deletingIDs: [], renaming: [:]).sourceCounts
        XCTAssertEqual(counts.isKnown, count <= LibraryScale.maxMaterializedRows)
        XCTAssertEqual(counts.gainedPlayable, ["server"])

        // 先等歌本身写进文件:漏记的标题读出来是「没纠正」,不是「没有这张专辑」。
        await library.waitForCatalogMirror()
        await library.reconcileDirtyAlbumIDsInCatalog()
        XCTAssertTrue(library.dirtyAlbumInferenceTitles.isEmpty)
        XCTAssertEqual(try correctedTitles(in: catalog, of: titles), Set(titles))
        await library.waitForSourceCountRecount()
        XCTAssertEqual(library.songCountsBySourceID()["server"], count)
        return (library, catalog)
    }

    private static func titles(_ count: Int) -> [String] {
        (0..<count).map { String(format: "纸船夜航 %03d", $0) }
    }

    /// 每个标题一张专辑,最后一首多一位客串歌手,要纠正的就是它。
    private static func songs(_ albums: [(title: String, songs: Int)], source: String = "server") -> [Song] {
        albums.flatMap { title, count in
            (0..<count).map { index in
                let artist = index == count - 1 ? "李测浩 & 张演梅" : "李测浩"
                return Song(id: "\(title)/\(index)", title: "Track \(index)", albumTitle: title, artistName: artist,
                            albumArtistName: artist, duration: 180, fileFormat: .mp3, filePath: "\(title)-\(index).mp3",
                            sourceID: source, dateAdded: Date(timeIntervalSince1970: 1_700_500_000))
            }
        }
    }

    private func makeLibrary(
        _ albums: [(title: String, songs: Int)] = [], rows: [Song]? = nil, batchSize: Int = 2_000
    ) -> (library: MusicLibrary, catalog: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root))
        let songs = rows ?? Self.songs(albums)
        for start in stride(from: 0, to: songs.count, by: batchSize) {
            library.addSongs(Array(songs[start..<min(songs.count, start + batchSize)]), notifyRemovals: false, pruneMissingSongs: false)
        }
        XCTAssertEqual(library.dirtyAlbumInferenceTitles, Set(songs.compactMap(\.albumTitle)))
        return (library, root.appendingPathComponent("library-catalog.sqlite"))
    }

    private func takeReads() -> [TitleRead] {
        reads.withLock { reads in
            defer { reads = [] }
            return reads
        }
    }

    /// 目录文件里整张专辑只剩一个专辑 id 的标题。
    private func correctedTitles(in catalog: URL, of titles: [String]) throws -> Set<String> {
        let albums = Dictionary(grouping: try persistedRows(in: catalog).values, by: \.title).mapValues { Set($0.map(\.albumID)) }
        XCTAssertEqual(Set(albums.keys), Set(titles), "every album is in the file")
        return Set(albums.filter { $0.value.count == 1 }.keys)
    }

    private func persistedRows(in catalog: URL) throws -> [String: PersistedRow] {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(catalog.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw ReadFailure() }
        sqlite3_busy_timeout(database, 5_000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT id, albumTitle, albumID FROM song NOT INDEXED"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw ReadFailure() }
        var rows: [String: PersistedRow] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let columns = (0..<3).map { sqlite3_column_text(statement, $0).map { String(cString: $0) } }
            guard let id = columns[0], let title = columns[1], let albumID = columns[2] else { throw ReadFailure() }
            rows[id] = PersistedRow(title: title, albumID: albumID)
        }
        return rows
    }
}
