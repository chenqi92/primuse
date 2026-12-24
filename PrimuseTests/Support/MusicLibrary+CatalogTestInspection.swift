import Darwin
import Foundation
import PrimuseKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

enum LibraryTestMemoryMeasurement {
    nonisolated static func physFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }
}

@MainActor
extension MusicLibrary {
    private func flushedTestInspectionCatalog() -> (host: LibraryCatalogHost, catalog: LibraryCatalog)? {
        guard isUsable, let host = catalogHost else { return nil }
        syncCatalogInputs()
        host.flushAuthoritativeWritesSync()
        guard let catalog = host.mirror.caughtUpCatalog else { return nil }
        return (host, catalog)
    }

    private func allSongsInScope(_ scope: LibrarySongScope) -> [Song] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.songs
        _ = host.revisions.isReadable
        var result: [Song] = []
        do {
            try catalog.forEachSong(scope) { _, song in
                if !scope.includesDisabledSources, disabledSourceIDs.contains(song.sourceID) {
                    return true
                }
                if !isExcludedOnThisDevice(song) {
                    result.append(song)
                }
                return true
            }
        } catch {
            return []
        }
        return result
    }

    private func allSongsAtRowids(_ rowids: ContiguousArray<Int32>, in catalog: LibraryCatalog) throws -> [Song] {
        guard !rowids.isEmpty else { return [] }
        let chunkSize = LibraryScale.maxMaterializedRows
        var result: [Song] = []
        result.reserveCapacity(rowids.count)
        var start = 0
        while start < rowids.count {
            let end = min(rowids.count, start + chunkSize)
            let batch = try catalog.songs(rowids: rowids[start..<end])
            for song in batch where !disabledSourceIDs.contains(song.sourceID) && !isExcludedOnThisDevice(song) {
                result.append(song)
            }
            start = end
        }
        return result
    }

    var songs: [Song] {
        allSongsInScope(.everything)
    }

    var visibleSongs: [Song] {
        _ = visibleSongCollectionRevision
        return allSongsInScope(.visible)
    }

    var musicSongs: [Song] {
        _ = spokenWordClassificationRevision
        _ = visibleSongCollectionRevision
        return allSongsInScope(.visibleMusic)
    }

    var spokenWordSongs: [Song] {
        _ = spokenWordContentRevision
        return allSongsInScope(LibrarySongScope(kinds: [.spokenWord]))
    }

    var ambientSongs: [Song] {
        _ = ambientContentRevision
        return allSongsInScope(LibrarySongScope(kinds: [.ambient]))
    }

    var localPodcastSongs: [Song] {
        _ = localPodcastContentRevision
        return allSongsInScope(LibrarySongScope(kinds: [.podcast]))
    }

    var musicVideoSongs: [Song] {
        _ = musicVideoContentRevision
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.songs
        _ = host.revisions.isReadable
        do {
            let rowids = try catalog.musicVideoRowList().rowids
            return try allSongsAtRowids(rowids, in: catalog).filter(\.hasMusicVideo)
        } catch {
            return []
        }
    }

    var albums: [Album] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.albums
        _ = host.revisions.isReadable
        do {
            let keys = try catalog.albumKeys(visibleOnly: false).keys
            return try materializeAlbums(keys: keys, visibleCounts: false, in: catalog)
        } catch {
            return []
        }
    }

    var visibleAlbums: [Album] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.albums
        _ = host.revisions.isReadable
        do {
            let keys = try catalog.albumKeys(visibleOnly: true).keys
            return try materializeAlbums(keys: keys, visibleCounts: true, in: catalog)
        } catch {
            return []
        }
    }

    var artists: [Artist] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let keys = try catalog.artistKeys(visibleOnly: false).keys
            return try materializeArtists(keys: keys, visibleCounts: false, in: catalog)
        } catch {
            return []
        }
    }

    var visibleArtists: [Artist] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let keys = try catalog.artistKeys(visibleOnly: true).keys
            return try materializeArtists(keys: keys, visibleCounts: true, in: catalog)
        } catch {
            return []
        }
    }

    var visibleAlbumArtists: [Artist] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.albums
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let browse = try catalog.albumArtistBrowse(order: .library, keeping: nil)
            let chunkSize = LibraryScale.maxMaterializedRows
            var result: [Artist] = []
            result.reserveCapacity(browse.keys.count)
            var start = 0
            while start < browse.keys.count {
                let end = min(browse.keys.count, start + chunkSize)
                let slice = browse.keys[start..<end]
                let byKey = try catalog.albumArtists(keys: slice, in: browse)
                result.append(contentsOf: slice.compactMap { byKey[$0] })
                start = end
            }
            return result
        } catch {
            return []
        }
    }

    var visibleGenres: [LibraryGenre] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.genres
        _ = host.revisions.isReadable
        guard let genres = try? catalog.genres() else { return [] }
        let representatives = (try? catalog.genreRepresentativeSongIDs()) ?? [:]
        return genres.map { genre in
            LibraryGenre(
                id: genre.id,
                name: genre.name,
                songCount: genre.songCount,
                albumCount: genre.albumCount,
                representativeSongIDs: representatives[genre.id] ?? []
            )
        }
    }

    func songs(forAlbum albumID: String) -> [Song] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.songs
        _ = host.revisions.albums
        _ = host.revisions.isReadable
        do {
            let rowids = try catalog.albumSongRowList(albumID: albumID).rowids
            return try allSongsAtRowids(rowids, in: catalog)
        } catch {
            return []
        }
    }

    func songs(forArtist artistID: String) -> [Song] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.songs
        _ = host.revisions.artists
        _ = host.revisions.isReadable
        do {
            let rowids = try catalog.artistSongRowList(artistID: artistID).rowids
            if !rowids.isEmpty {
                return try allSongsAtRowids(rowids, in: catalog)
            }
            let albumIDs = try catalog.albumOnlyArtistAlbumIDs(id: artistID)
            var combined: [Song] = []
            for albumID in albumIDs {
                let albumRowids = try catalog.albumSongRowList(albumID: albumID).rowids
                combined.append(contentsOf: try allSongsAtRowids(albumRowids, in: catalog))
            }
            return combined
        } catch {
            return []
        }
    }

    func songs(forGenre genreID: String) -> [Song] {
        guard let (host, catalog) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.songs
        _ = host.revisions.genres
        _ = host.revisions.isReadable
        do {
            let rowids = try catalog.genreSongRowList(genreID: genreID).rowids
            return try allSongsAtRowids(rowids, in: catalog)
        } catch {
            return []
        }
    }

    func albums(forGenre genreID: String) -> [Album] {
        var seen = Set<String>()
        let ids = songs(forGenre: genreID).compactMap(\.albumID).filter { seen.insert($0).inserted }
        guard let (_, catalog) = flushedTestInspectionCatalog() else { return [] }
        return (try? catalog.albums(visibleIDs: ids)) ?? []
    }

    func songs(forPlaylist playlistID: String) -> [Song] {
        guard let (host, _) = flushedTestInspectionCatalog() else { return [] }
        _ = host.revisions.songs
        _ = host.revisions.isReadable
        return playlistSongs(playlistID, limit: .max)
    }

    var musicSongIDsExcludingDisliked: [String] {
        let disliked = dislikedSongIDs
        guard !disliked.isEmpty else { return musicSongs.map(\.id) }
        return musicSongs.compactMap { disliked.contains($0.id) ? nil : $0.id }
    }

    /// 菜单读的是目录已经写进去的那一版,不在主线程上等排队的写入:先让写入落下再问。
    func settledAutomaticReleaseCategories(for album: Album) -> Set<AlbumReleaseCategory> {
        catalogHost?.flushAuthoritativeWritesSync()
        return automaticReleaseCategories(for: album)
    }

    var releaseCategorySnapshot: AlbumReleaseMetadataIndex {
        _ = releaseCategoryRevision
        var index = AlbumReleaseMetadataIndex()
        for song in visibleSongs {
            index.include(song)
        }
        index.prepare(albums: visibleAlbums)
        return index
    }

    private func materializeAlbums(
        keys: ContiguousArray<Int32>,
        visibleCounts: Bool,
        in catalog: LibraryCatalog
    ) throws -> [Album] {
        guard !keys.isEmpty else { return [] }
        let chunkSize = LibraryScale.maxMaterializedRows
        var result: [Album] = []
        result.reserveCapacity(keys.count)
        var start = 0
        while start < keys.count {
            let end = min(keys.count, start + chunkSize)
            result.append(contentsOf: try catalog.albums(keys: keys[start..<end], visibleCounts: visibleCounts))
            start = end
        }
        return result
    }

    private func materializeArtists(
        keys: ContiguousArray<Int32>,
        visibleCounts: Bool,
        in catalog: LibraryCatalog
    ) throws -> [Artist] {
        guard !keys.isEmpty else { return [] }
        let chunkSize = LibraryScale.maxMaterializedRows
        var result: [Artist] = []
        result.reserveCapacity(keys.count)
        var start = 0
        while start < keys.count {
            let end = min(keys.count, start + chunkSize)
            result.append(contentsOf: try catalog.artists(keys: keys[start..<end], visibleCounts: visibleCounts))
            start = end
        }
        return result
    }
}

@MainActor
extension MusicLibrary {
    /// 刮到的封面、歌词引用是攒着的补丁,窗口到了(`pendingAssetPatchFlushDelay`,0.3 秒)才一起落地:先让它们落地并写进目录,
    /// 再等索引。只等索引(`waitForPendingIndex`)的话,机器忙时窗口还没到,读到的仍是补丁之前的那一行。
    func waitForAssetPatchesAndPendingIndex() async {
        await waitForCatalogMirror()
        await waitForPendingIndex()
    }

    /// 加歌并等它们都写进目录:后台按目录遍历的流程(补标签、封面队列)要看得见全部的行。只调 `addSongs` 就去遍历,
    /// 目录的写入还在路上时只看得到已经落地的那几批,机器一忙结果就不定(整包测试里见过 501 行只看到 76 行)。
    func addSongsAndWaitForCatalog(_ songs: [Song]) async {
        addSongs(songs)
        await waitForCatalogMirror()
    }
}

#if !os(tvOS)
extension XCTestCase {
    /// 同一目录可能还会重开一次验证落盘结果。按打开的逆序停写、关闭连接，再由最先登记的清理删除目录。
    @MainActor
    func makePlaylistFixtureLibrary(at folder: URL, startsPreparing: Bool = false,
                                    searchIndexDefaults: UserDefaults = LibrarySearchIndex.maintenanceDefaults) -> MusicLibrary {
        let library = MusicLibrary(storageDirectory: folder, searchIndexDefaults: searchIndexDefaults, startsPreparing: startsPreparing)
        addTeardownBlock { @MainActor in await stopAndClose(library) }
        return library
    }

    /// 测试自己建的曲库:删目录之前先等写完、停写、关连接。开着就删,排着的写入会报 SQLite 的 I/O 错误,和写盘真的出错
    /// 分不开。等写完时目录还在,那时记下的写入失败照样让用例不过。「删目录」要登记在它前面:登记得晚的先做。
    @MainActor
    func closingAtTeardown(_ library: MusicLibrary, file: StaticString = #filePath, line: UInt = #line) -> MusicLibrary {
        addTeardownBlock { @MainActor in
            await library.waitForPendingIndex()
            XCTAssertEqual(library.catalogHost?.mirror.statistics.failures ?? 0, 0,
                           "a catalog write failed while the test's folder was still there", file: file, line: line)
            await stopAndClose(library)
        }
        return library
    }

    /// 测试自己建的补读:先停下,等它的账(`maintenance`)没人拿着了,才轮到关曲库。账自己另开了一条到目录文件的只读连接,
    /// 只随它释放才关,关曲库关不到;停下之后排着的落库还会拿着它最多一秒,赶上目录已经关了、删了就一直重试,再也不放手。
    /// 要登记在曲库后面:登记得晚的先做。到时候还有人拿着就让用例不过。
    @MainActor
    func stoppingAtTeardown(_ backfill: MetadataBackfillService, file: StaticString = #filePath, line: UInt = #line) -> MetadataBackfillService {
        let released = expectRelease(of: backfill.maintenance)
        addTeardownBlock { @MainActor [weak backfill] in
            if let backfill {
                backfill.stop()
                await backfill.waitUntilIdle()
                while let walk = backfill.oneTimeRepairs.walk { await walk.value }
            }
            let result = await XCTWaiter.fulfillment(of: [released], timeout: 120)
            XCTAssertEqual(result, .completed, "something still holds the tag reader after it was stopped, and with it an open catalog file",
                           file: file, line: line)
        }
        return backfill
    }

    /// 测试自己建的扫描服务:它在自己的目录里另开着分页暂存库,启动时排进回收队列的清理也拿着这个库。等服务放掉、队列走到这里,
    /// 两边都松了手再删目录。启动清理之后的整理默认要睡一分钟再动这个文件,所以还要传 `reclaimDiscardedStages`,让它当场做完。
    @MainActor
    func finishingAtTeardown(_ scan: ScanService, file: StaticString = #filePath, line: UInt = #line) -> ScanService {
        let released = expectRelease(of: scan)
        addTeardownBlock { @MainActor in
            let reclaimed = XCTestExpectation(description: "the queued clean-up of the staging store is over")
            SourceCacheReclamationQueue.enqueue { reclaimed.fulfill() }
            let result = await XCTWaiter.fulfillment(of: [released, reclaimed], timeout: 120)
            XCTAssertEqual(result, .completed, "the scan service, or its queued clean-up, still holds the open staging store",
                           file: file, line: line)
        }
        return scan
    }
}

/// `object` 释放时完成:那一刻它自己的东西(包括数据库连接)已经放掉了。
private func expectRelease(of object: AnyObject) -> XCTestExpectation {
    let released = XCTestExpectation(description: "\(type(of: object)) was released")
    let signal = ReleaseSignal(released)
    objc_setAssociatedObject(object, Unmanaged.passUnretained(signal).toOpaque(), signal, .OBJC_ASSOCIATION_RETAIN)
    return released
}

private final class ReleaseSignal {
    private let released: XCTestExpectation
    init(_ released: XCTestExpectation) { self.released = released }
    deinit { released.fulfill() }
}

@MainActor
private func stopAndClose(_ library: MusicLibrary) async {
    await library.waitForPendingIndex()
    #if DEBUG
    await library.waitForCatalogFollowForTesting()
    #else
    await library.waitForCatalogMirror()
    #endif
    await closeCatalog(of: library)
}

/// 停写,再关掉这个曲库到目录文件的每一条连接。后台的索引检查自己另开一条,停写不等它,要等它自己关上;
/// 然后才不让读:还没停下来的任务再按 id 读,就不会又开一条新的。目录直接从镜像里取:此刻不可读时 `caughtUpCatalog` 是 nil。
/// 共用的播放记录(`PlayHistoryStore.shared`)在建曲库时就拿走了目录(可能是重新分组时的冻结视图,它自己另有连接),
/// 先睡一秒再用:让它放手、等它读完,再关。
@MainActor
func closeCatalog(of library: MusicLibrary) async {
    await library.stopCatalogMirror()
    guard let mirror = library.catalogHost?.mirror else { return }
    await mirror.waitForLocalizedIndexVerificationForTesting()
    let catalog = mirror.lock.withLock { mirror.state.catalog }
    mirror.setReadable(false)
    let history = PlayHistoryStore.shared
    history.archiveClassificationTask?.cancel()
    await history.archiveClassificationTask?.value
    await history.waitForClassificationRecovery()
    catalog?.close()
}
#endif
