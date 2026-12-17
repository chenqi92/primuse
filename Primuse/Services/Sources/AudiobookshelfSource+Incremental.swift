import Foundation
import PrimuseKit

/// A routed read must keep the entire comparison on one endpoint. A connection switch restarts it.
protocol AudiobookshelfCatalogConnector: IncrementalSongCatalogConnector {
    func connectedAudiobookshelf() async throws -> AudiobookshelfSource
}

extension AudiobookshelfCatalogConnector {
    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        let connector = try await connectedAudiobookshelf()
        return try await connector.compareBooks(
            localCount: knownSongs.count, progress: progress,
            local: { (knownSongs[$0].id, knownSongs[$0].filePath) }, revision: { knownSongs[$0].revision }
        )
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        throw PagedSongCatalogError.unavailable
    }
}

extension RoutedAudiobookshelfConnector: AudiobookshelfCatalogConnector {
    func connectedAudiobookshelf() async throws -> AudiobookshelfSource {
        try await routing.withRead { connector in
            guard let source = connector as? AudiobookshelfSource else { throw PagedSongCatalogError.unavailable }
            return source
        }
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)],
        index: SourceSyncIndex, progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await routing.withRead { connector in
            guard let source = connector as? AudiobookshelfSource else { throw PagedSongCatalogError.unavailable }
            return try await source.songCatalogChanges(since: marker, knownEntries: knownEntries, index: index, progress: progress)
        }
    }
}

extension AudiobookshelfSource: AudiobookshelfCatalogConnector {
    func noteChangedItems(_ ids: Set<String>) {
        eventHints.formUnion(ids.prefix(max(0, 256 - eventHints.count)))
        recentItems.removeAll()
    }

    func connectedAudiobookshelf() async throws -> AudiobookshelfSource {
        try await connect()
        return self
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)],
        index: SourceSyncIndex, progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await compareBooks(
            localCount: knownEntries.count, progress: progress,
            local: { (knownEntries[$0].id, knownEntries[$0].filePath) },
            revision: { index["hierarchy-song:\(knownEntries[$0].id)"]?.revision }
        )
    }

    fileprivate func compareBooks(
        localCount: Int, progress: SongCatalogChangeProgress?,
        local: @Sendable (Int) -> (id: String, path: String), revision: @Sendable (Int) -> String?
    ) async throws -> SongCatalogChanges {
        try await connect()
        let libraries = try await scannedLibraries()
        let delta: AudiobookshelfCatalogDelta
        let hints = eventHints
        do {
            delta = try await client.catalogDelta(
                libraries: libraries, localCount: localCount, blockSize: catalogPaging.listBlockSize,
                forced: hints, progress: progress
            ) { i in
                (local(i).path, revision(i))
            }
        } catch AudiobookshelfDeltaError.needsFullWalk {
            throw PagedSongCatalogError.unavailable
        }
        try Task.checkCancellation()
        var upserts = [ConnectorScannedSong]()
        for change in delta.replacements {
            upserts += scannedSongs(for: change.item, in: change.library, signature: change.signature)
        }
        let present = Set(upserts.map(\.song.id))
        guard present.count == upserts.count else { throw PagedSongCatalogError.snapshotChangedDuringPagination }
        var removed = Set<String>()
        if !delta.affectedItems.isEmpty {
            for i in 0..<localCount {
                if i.isMultiple(of: 500) { try Task.checkCancellation() }
                let entry = local(i)
                if let id = AudiobookshelfAPIProtocol.itemID(fromTrackPath: entry.path),
                   delta.affectedItems.contains(id), !present.contains(entry.id) { removed.insert(entry.id) }
            }
            recentItems.removeAll()
            catalogLayout = nil
            catalogTrackTotal = nil
        }
        if !removed.isEmpty {
            guard try await scannedLibraries().sorted(by: { $0.id < $1.id }) == libraries.sorted(by: { $0.id < $1.id })
            else { throw AudiobookshelfDeltaError.unstableListing }
        }
        eventHints.subtract(hints)
        observedLibraries = libraries.map(\.descriptor)
        return SongCatalogChanges(
            upserts: upserts, authoritativeSongIDs: nil, hierarchyItems: upserts.flatMap(\.providerHierarchyItems),
            marker: ServerCatalogSyncMarker(catalogRevision: delta.revision, modifiedSince: Date(), itemCount: delta.trackCount),
            verifiedDeletedSongIDs: removed
        )
    }
}
