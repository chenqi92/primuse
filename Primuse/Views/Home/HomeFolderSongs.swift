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
                if let ordered = try LibraryFolderCatalogSongOrder.ordered(
                    in: nodeID, scope: scope, index: index, order: order, spokenWordSongIDs: spokenWordSongIDs,
                    catalog: catalog, songLimit: limit, isCancelled: { cancellation.isCancelled }
                ) {
                    return ordered
                }
                if let listOrder = order.listOrder, listOrder.criterion == .genre {
                    return try catalog.folderGenreOrdered(
                        in: nodeID, scope: scope, index: index, ascending: listOrder.isAscending,
                        isCancelled: { cancellation.isCancelled }
                    )
                }
                return nil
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
