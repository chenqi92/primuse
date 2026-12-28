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
                isScanning: false,
                itemCount: Int64(snapshot.itemCount),
                lastCompletedScanAt: nil,
                contentRevision: snapshot.contentRevision,
                changedItemCount: nil
            )
        }
    }

    /// 服务器目录翻到一半,这一页没要到、隔一会儿多半就好的(见 `ScanTemporaryFailurePolicy`):原地再要几次,不从第一页重来。
    func askingAgain<Value>(_ operation: () async throws -> Value) async throws -> Value {
        try await ScanRequestRetryPolicy.asking(pauses: listingPauses.short, willAskAgain: { failures, wait, error in
            plog("↻ TV scan catalog page failed \(failures)x; asking again in \(wait)s: \(error.localizedDescription)")
        }, operation)
    }

    func scanAudiobookshelf(
        source: MusicSource,
        credential: SourceCredential?,
        existing: TVScanExistingSongCatalog,
        reread: Bool,
        retainsResultSongs: Bool = false,
        transport: AudiobookshelfRequestTransport? = nil,
        keepID: (String) -> Void,
        keepSong: (Song) -> Void,
        onSong: (Song) async throws -> Void
    ) async throws {
        let client = AudiobookshelfServiceClient(source: source, credential: credential, transport: transport)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
        let hints = audiobookEventHints[source.id] ?? []
        let unread = AudiobookshelfUnreadBooks(sourceID: source.id)
        unread.replace(with: [])
        let existingCount = try await Task.detached(priority: .utility) { try existing.songCount() }.value
        if !reread, existingCount > 0 {
            let deltaRows = try await Task.detached(priority: .utility) {
                try existing.audiobookshelfDeltaRows(isCancelled: { Task.isCancelled })
            }.value
            let delta: AudiobookshelfCatalogDelta?
            do {
                delta = try await client.catalogDelta(
                    libraries: libraries,
                    localCount: deltaRows.count,
                    forced: hints,
                    legacyTitle: { deltaRows[$0].albumTitle }
                ) {
                    (deltaRows[$0].filePath, deltaRows[$0].revision)
                }
            } catch AudiobookshelfDeltaError.needsFullWalk {
                delta = nil
            }
            if let delta {
                for start in stride(from: 0, to: deltaRows.count, by: 500) {
                    try Task.checkCancellation()
                    let slice = Array(deltaRows[start..<min(deltaRows.count, start + 500)])
                    let keptIDs = try await Task.detached(priority: .utility) { () -> [String] in
                        slice.compactMap { row -> String? in
                            guard let itemID = AudiobookshelfAPIProtocol.itemID(fromTrackPath: row.filePath),
                                  AudiobookshelfAPIProtocol.catalogEntryReference(from: row.filePath) != nil,
                                  !delta.affectedItems.contains(itemID) else { return nil }
                            return row.id
                        }
                    }.value
                    if retainsResultSongs {
                        let fetched = try await Task.detached(priority: .utility) {
                            try existing.songs(ids: keptIDs)
                        }.value
                        let fetchedByID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                        for id in keptIDs {
                            if let song = fetchedByID[id] { keepSong(song) } else { keepID(id) }
                        }
                    } else {
                        for id in keptIDs { keepID(id) }
                    }
                }
                let progress = delta.replacements.isEmpty ? [:] : await client.progressByItem()
                for change in delta.replacements {
                    try await publishBookEntry(
                        change.item,
                        in: change.library,
                        signature: change.signature,
                        sourceID: source.id,
                        progress: progress[change.item.id] ?? [],
                        onSong: onSong
                    )
                }
                indexed = delta.trackCount
                audiobookEventHints.removeValue(forKey: source.id)
                return
            }
        }

        let progress = await client.progressByItem()
        for library in libraries {
            var walk = CatalogWalkDriftTracker()
            var received = 0, page = 0
            defer { if walk.driftObserved { catalogDriftObserved = true } }
            let size = AudiobookshelfServiceClient.pageSize
            while true {
                try Task.checkCancellation()
                let block = try await askingAgain {
                    try await client.libraryItemBlock(libraryID: library.id, blockIndex: page, blockSize: size)
                }
                walk.observeTotal(block.total)
                let previousCount = walk.admittedCount
                for row in block.rows where walk.admit(row.id) {
                    try Task.checkCancellation()
                    try await publishBookEntry(
                        row,
                        in: library,
                        signature: row.catalogSignature(in: library),
                        sourceID: source.id,
                        progress: progress[row.id] ?? [],
                        onSong: onSong
                    )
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

    private func publishBookEntry(
        _ item: AudiobookshelfCatalogItem,
        in library: AudiobookshelfLibrary,
        signature: String,
        sourceID: String,
        progress: [AudiobookshelfMediaProgress],
        onSong: (Song) async throws -> Void
    ) async throws {
        let entries = item.catalogBookEntries(sourceID: sourceID, libraryID: library.id, signature: signature)
        for entry in entries {
            try await onSong(entry)
        }
        guard item.mediaType == .book else { return }
        let bookSongID = TVScanPipelinePolicy.canonicalSongID(
            AudiobookshelfAPIProtocol.catalogEntrySongID(sourceID: sourceID, itemID: item.id, kind: .book)
        )
        var adoptedEntries: [SpokenWordStore.ServerProgress] = []
        for record in progress where record.episodeID == nil {
            guard let stamp = record.lastUpdate else { continue }
            let totalDuration = item.duration > 0 ? item.duration : record.duration
            let position = record.isFinished ? totalDuration : record.currentTime
            adoptedEntries.append((bookSongID, position, totalDuration, record.isFinished, stamp))
        }
        if !adoptedEntries.isEmpty {
            await Self.adoptListeningProgress(adoptedEntries, service: "Audiobookshelf")
        }
    }
}

private extension AudiobookshelfServiceClient {
    func progressByItem() async -> [String: [AudiobookshelfMediaProgress]] {
        Dictionary(grouping: (try? await mediaProgress()) ?? [], by: \.libraryItemID)
    }
}
