import Foundation
import PrimuseKit

extension TVSourceScanner {
    func audiobookshelfStatus(for source: MusicSource, credential: SourceCredential?) async throws -> ServerCatalogScanStatus {
        try await withRoutedSource(source) { route in
            let client = AudiobookshelfServiceClient(source: route, credential: credential)
            let excluded = Set(source.excludedServerLibraryIDs)
            let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
            let snapshot = try await client.catalogChangeStatus(libraries: libraries)
            // 清单没变时,上次读不出来的书也该再试:隔一天只问那几本,有一本能读了才值得刷新一次。
            let unread = AudiobookshelfUnreadBooks(sourceID: source.id)
            let due = unread.dueForRetry().map(\.id)
            let readable = due.isEmpty ? [] : await client.readableItemIDs(among: due)
            if !due.isEmpty, readable.isEmpty { unread.noteRetry() }
            return ServerCatalogScanStatus(
                isScanning: false, itemCount: Int64(snapshot.itemCount),
                lastCompletedScanAt: nil, contentRevision: snapshot.contentRevision,
                changedItemCount: readable.isEmpty ? nil : readable.count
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
        source: MusicSource, credential: SourceCredential?, existing: [Song], reread: Bool,
        transport: AudiobookshelfRequestTransport? = nil,
        keep: (Song) -> Void, onSong: (Song) async throws -> Void
    ) async throws {
        let client = AudiobookshelfServiceClient(source: source, credential: credential, transport: transport)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
        let hints = audiobookEventHints[source.id] ?? []
        let unread = AudiobookshelfUnreadBooks(sourceID: source.id)
        if !reread, !existing.isEmpty {
            let delta: AudiobookshelfCatalogDelta?
            do {
                delta = try await client.catalogDelta(
                    libraries: libraries, localCount: existing.count, forced: hints, avoiding: unread.books, legacyTitle: { existing[$0].albumTitle }
                ) {
                    (existing[$0].filePath, existing[$0].revision)
                }
            } catch AudiobookshelfDeltaError.needsFullWalk {
                delta = nil
            }
            if let delta {
                unread.replace(with: delta.unreadBooks)
                if !delta.unreadBooks.isEmpty { plog("⚠️ TV abs refresh skipped \(delta.unreadBooks.count) unreadable item(s)") }
                for start in stride(from: 0, to: existing.count, by: 500) {
                    try Task.checkCancellation()
                    let slice = existing[start...].prefix(500)
                    let kept = try await Task.detached(priority: .utility) {
                        let rows = slice.compactMap { song -> (Song, String)? in
                            guard let id = AudiobookshelfAPIProtocol.itemID(fromTrackPath: song.filePath),
                                  !delta.affectedItems.contains(id) else { return nil }
                            return (song, id)
                        }
                        let signatures = try delta.upgradedSignatures(for: Set(rows.map(\.1)))
                        return rows.map { song, id in
                            var kept = song
                            if let signature = signatures[id] { kept.revision?.append(":" + signature) }
                            return kept
                        }
                    }.value
                    for song in kept { keep(song) }
                }
                let progress = delta.replacements.isEmpty ? [:] : await client.progressByItem()
                for change in delta.replacements {
                    try await publish(change.item, in: change.library, signature: change.signature,
                                      sourceID: source.id, progress: progress[change.item.id] ?? [], onSong: onSong)
                }
                indexed = delta.trackCount
                audiobookEventHints.removeValue(forKey: source.id)
                return
            }
        }

        // Bound expansion by the number of tracks, not the number of books.
        let progress = await client.progressByItem()
        unread.replace(with: [])
        var unreadRun = AudiobookshelfUnreadRun()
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
                var start = 0
                while start < block.rows.count {
                    try Task.checkCancellation()
                    let n = AudiobookshelfCatalogPaging.expansionCount(
                        rows: block.rows[start...], isFirstPage: false,
                        songTarget: AudiobookshelfCatalogPaging.Configuration.standard.pageSongTarget,
                        maximumItems: await client.catalogExpansionPageLimit
                    )
                    let rows = Array(block.rows[start..<(start + n)])
                    let details = try await askingAgain { try await client.expandedCatalogItems(for: rows) }
                    try unreadRun.note(details)
                    if details.missingCount != 0 {
                        catalogDriftObserved = true
                        unread.add(details.unreadBooks(among: rows, in: library))
                        plog("⚠️ TV abs skipped \(details.missingCount) unreadable item(s) reason=\(details.unreadReason)")
                    }
                    for row in rows where walk.admit(row.id) {
                        guard let item = row.needsExpandedFetch ? details.items[row.id] : row else { continue }
                        if let count = row.reportedSongCount, count != item.reportedSongCount { catalogDriftObserved = true }
                        try await publish(item, in: library, signature: row.catalogSignature(in: library),
                                          sourceID: source.id, progress: progress[item.id] ?? [], onSong: onSong)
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
        let episodeIndex = item.episodeIndex(forProgressCount: progress.count)
        for record in progress {
            try Task.checkCancellation()
            guard let stamp = record.lastUpdate else { continue }
            let entries: [SpokenWordStore.ServerProgress] = item.trackProgress(from: record, episodeIndex: episodeIndex).map { track in
                let id = AudiobookshelfAPIProtocol.songID(sourceID: sourceID, itemID: item.id, kind: track.kind)
                return (TVScanPipelinePolicy.canonicalSongID(id), track.position, track.duration, track.isFinished, stamp)
            }
            await Self.adoptListeningProgress(entries, service: "Audiobookshelf")
        }
    }
}

private extension AudiobookshelfServiceClient {
    func progressByItem() async -> [String: [AudiobookshelfMediaProgress]] {
        Dictionary(grouping: (try? await mediaProgress()) ?? [], by: \.libraryItemID)
    }
}
