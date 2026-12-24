import Foundation
import PrimuseKit

@MainActor
enum HomeFolderSongs {
    enum Wait {
        case page
        case action
    }

    struct Ordered: Equatable {
        let ids: [String]
        let rowids: ContiguousArray<Int32>?
    }

    static var catalogSongLimit = LibraryScale.maxMaterializedRows
}

extension HomeFolderSongs {
    static func ordered(
        in nodeID: LibraryFolderNodeID,
        scope: LibraryFolderCatalogSongOrder.Scope,
        index: LibraryFolderIndex,
        order: HomeFolderSongOrder,
        spokenWordSongIDs: Set<String>,
        library: MusicLibrary,
        wait: Wait = .page
    ) async -> Ordered? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            let limit = max(catalogSongLimit, LibraryScale.maxMaterializedRows)
            let answer = try await reader.readCancellable { catalog, cancellation -> LibraryFolderCatalogSongOrder.Ordered? in
                try LibraryFolderCatalogSongOrder.ordered(
                    in: nodeID, scope: scope, index: index, order: order, spokenWordSongIDs: spokenWordSongIDs,
                    catalog: catalog, songLimit: limit, isCancelled: { cancellation.isCancelled }
                )
            }
            guard let answer else { return nil }
            return Ordered(ids: answer.ids, rowids: answer.rowids)
        } catch is CancellationError {
            return nil
        } catch {
            plog("⚠️ Folder song order from the catalog failed: \(error)")
            return nil
        }
    }

    static func offlineRequest(
        node: LibraryFolderNode,
        index: LibraryFolderIndex,
        library: MusicLibrary,
        source: MusicSource?,
        cloudBackedLocalSourceIDs: Set<String>
    ) async -> HomeFolderDownloadRequest?? {
        let nodeID = node.id
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            let pageSize = OfflineSourceCachePages.pageSize
            let rowids = try await reader.readCancellable { catalog, cancellation in
                try FolderOfflineDownloadPlan.rowids(
                    nodeID: nodeID, index: index, source: source, cloudBackedLocalSourceIDs: cloudBackedLocalSourceIDs,
                    catalog: catalog, pageSize: pageSize, isCancelled: { cancellation.isCancelled }
                )
            }
            guard !rowids.isEmpty else { return .some(nil) }
            return .some(.pages(nodeID, OfflineSourceCachePages(sourceID: nodeID.sourceID, rowids: rowids, reader: reader)))
        } catch is CancellationError {
            return nil
        } catch {
            plog("⚠️ Folder download songs from the catalog failed: \(error)")
            return nil
        }
    }

    static func selectBatch(
        ids: [String],
        library: MusicLibrary,
        apply: @escaping @MainActor (BatchSongSelection) -> Void
    ) {
        Task { @MainActor in
            let songs = await batchSongs(library: library, catalogIDs: { _, _ in ids })
            if let songs { apply(BatchSongSelection(songs: songs)) }
        }
    }

    static func selectBatch(
        in nodeID: LibraryFolderNodeID,
        index: LibraryFolderIndex?,
        library: MusicLibrary,
        apply: @escaping @MainActor (BatchSongSelection) -> Void
    ) {
        guard let index else { return selectBatch(ids: [], library: library, apply: apply) }
        Task { @MainActor in
            let songs = await batchSongs(library: library, catalogIDs: { catalog, cancellation in
                try LibraryFolderCatalogSongOrder.songIDs(
                    in: nodeID, scope: .descendants, index: index, catalog: catalog, isCancelled: { cancellation.isCancelled }
                )
            })
            if let songs { apply(BatchSongSelection(songs: songs)) }
        }
    }

    private static func batchSongs(
        library: MusicLibrary,
        catalogIDs: @escaping @Sendable (LibraryCatalog, LibraryCatalogScanCancellation) throws -> [String]
    ) async -> [Song]? {
        guard let reader = library.readableCatalogReader else { return nil }
        do {
            return try await reader.readCancellable { catalog, cancellation in
                try catalogSongs(catalogIDs(catalog, cancellation), catalog: catalog, cancellation: cancellation)
            }
        } catch {
            plog("⚠️ Folder album metadata songs from the catalog failed: \(error)")
            return nil
        }
    }

    nonisolated private static func catalogSongs(
        _ ids: [String], catalog: LibraryCatalog, cancellation: LibraryCatalogScanCancellation
    ) throws -> [Song] {
        var songs: [Song] = []
        songs.reserveCapacity(ids.count)
        var start = 0
        while start < ids.count {
            try cancellation.check()
            let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
            songs.append(contentsOf: try catalog.songs(ids: Array(ids[start..<end]), scope: .visible))
            start = end
        }
        return songs
    }
}

extension HomeDiscoveryModel {
    /// 页面还没有目录可画,第一份索引没建出来就得接着建。首页自己的索引被内存告警放掉后不算:有放掉前的卡片可画,
    /// 不必马上重建(正开着的目录页要用,照样算)。
    func awaitsFirstIndex(requiresIndex: Bool) -> Bool {
        index == nil && (requiresIndex || !hasPublishedIndex)
    }

    /// 建索引的任务跟着哪些内容重来。第一份建好之前只跟音乐源:整库建一次要好几秒,扫描期间曲库每提交一批就取消重来,
    /// 目录页会一直转圈,已经建了一半的也白做;建好之后全都跟,差的那点马上补上。
    func rebuildContent(_ request: Request, requiresIndex: Bool) -> Request {
        guard awaitsFirstIndex(requiresIndex: requiresIndex) else { return request }
        return Request(collection: 0, playlists: 0, hierarchy: 0, names: 0, sources: request.sources)
    }
}
