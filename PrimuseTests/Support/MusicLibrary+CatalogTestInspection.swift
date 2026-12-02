import Darwin
import Foundation
import PrimuseKit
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
