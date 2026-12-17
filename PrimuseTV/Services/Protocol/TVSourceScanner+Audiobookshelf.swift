import Foundation
import PrimuseKit

extension TVSourceScanner {
    func audiobookshelfStatus(for source: MusicSource, credential: SourceCredential?) async throws -> ServerCatalogScanStatus {
        try await withRoutedSource(source) { route in
            let client = AudiobookshelfServiceClient(source: route, credential: credential)
            let excluded = Set(source.excludedServerLibraryIDs)
            let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
            let snapshot = try await client.catalogChangeStatus(libraries: libraries)
            return ServerCatalogScanStatus(
                isScanning: false, itemCount: Int64(snapshot.itemCount),
                lastCompletedScanAt: nil, contentRevision: snapshot.contentRevision
            )
        }
    }

    func scanAudiobookshelf(
        source: MusicSource, credential: SourceCredential?, existing: [Song], reread: Bool,
        keep: (Song) -> Void, onSong: (Song) async throws -> Void
    ) async throws {
        let client = AudiobookshelfServiceClient(source: source, credential: credential)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
        let hints = audiobookEventHints[source.id] ?? []
        if !reread, !existing.isEmpty {
            let delta: AudiobookshelfCatalogDelta?
            do {
                delta = try await client.catalogDelta(libraries: libraries, localCount: existing.count, forced: hints) {
                    (existing[$0].filePath, existing[$0].revision)
                }
            } catch AudiobookshelfDeltaError.needsFullWalk {
                delta = nil
            }
            if let delta {
                for song in existing {
                    try Task.checkCancellation()
                    if let id = AudiobookshelfAPIProtocol.itemID(fromTrackPath: song.filePath),
                       !delta.affectedItems.contains(id) { keep(song) }
                }
                let progress: [AudiobookshelfMediaProgress] = delta.replacements.isEmpty ? [] : (try? await client.mediaProgress()) ?? []
                for change in delta.replacements {
                    try await publish(change.item, in: change.library, signature: change.signature,
                                      sourceID: source.id, progress: progress, onSong: onSong)
                }
                indexed = delta.trackCount
                audiobookEventHints.removeValue(forKey: source.id)
                return
            }
        }

        // Bound expansion by the number of tracks, not the number of books.
        let progress = (try? await client.mediaProgress()) ?? []
        for library in libraries {
            var walk = CatalogWalkDriftTracker()
            var received = 0, page = 0
            defer { if walk.driftObserved { catalogDriftObserved = true } }
            let size = AudiobookshelfServiceClient.pageSize
            while true {
                try Task.checkCancellation()
                let block = try await client.libraryItemBlock(libraryID: library.id, blockIndex: page, blockSize: size)
                walk.observeTotal(block.total)
                let previousCount = walk.admittedCount
                var start = 0
                while start < block.rows.count {
                    try Task.checkCancellation()
                    let n = AudiobookshelfCatalogPaging.itemCount(
                        reportedSongCounts: block.rows[start...].map(\.reportedSongCount),
                        isFirstPage: false, songTarget: AudiobookshelfCatalogPaging.Configuration.standard.pageSongTarget,
                        maximumItems: size
                    )
                    let rows = Array(block.rows[start..<(start + n)])
                    let details = try await client.expandedCatalogItems(for: rows)
                    if details.missingCount != 0 { catalogDriftObserved = true }
                    for row in rows where walk.admit(row.id) {
                        guard let item = row.needsExpandedFetch ? details.items[row.id] : row else { continue }
                        if let count = row.reportedSongCount, count != item.reportedSongCount { catalogDriftObserved = true }
                        try await publish(item, in: library, signature: row.catalogSignature(in: library),
                                          sourceID: source.id, progress: progress, onSong: onSong)
                    }
                    start += n
                }
                received += block.rows.count
                if !block.rows.isEmpty, previousCount == walk.admittedCount { walk.markStalled(); break }
                guard SubsonicCatalogPagingPolicy.isWithinSongLimit(received) else {
                    throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
                }
                if walk.isFinished(offset: received, rawCount: block.rows.count, pageSize: size) { break }
                page += 1
            }
        }
        if !catalogDriftObserved { audiobookEventHints.removeValue(forKey: source.id) }
    }

    private func publish(
        _ item: AudiobookshelfCatalogItem, in library: AudiobookshelfLibrary, signature: String,
        sourceID: String, progress: [AudiobookshelfMediaProgress], onSong: (Song) async throws -> Void
    ) async throws {
        let tracks = await Task.detached(priority: .utility) {
            item.catalogSongs(sourceID: sourceID, libraryID: library.id, signature: signature)
        }.value
        for track in tracks { try await onSong(track) }
        for record in progress where record.libraryItemID == item.id {
            try Task.checkCancellation()
            guard let stamp = record.lastUpdate else { continue }
            let entries: [SpokenWordStore.ServerProgress] = item.trackProgress(from: record).map { track in
                let id = AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: item.id, kind: track.kind)
                return (id, track.position, track.duration, track.isFinished, stamp)
            }
            await Self.adoptListeningProgress(entries, service: "Audiobookshelf")
        }
    }
}
