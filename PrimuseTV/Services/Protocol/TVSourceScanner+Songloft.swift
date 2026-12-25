import Foundation
import PrimuseKit

/// 只复用本进程里完整扫过、且已实际落进当前曲库的那次走查。中断、切换源或撤回写入后回到分页。
struct TVSongloftBaseline {
    struct LocalSignature: Equatable, Sendable {
        private(set) var count = 0
        private var value = 0

        mutating func add(_ song: Song) {
            add(id: song.id, revision: song.revision)
        }

        mutating func add(id: String, revision: String?) {
            var hasher = Hasher()
            hasher.combine(id)
            hasher.combine(revision)
            value &+= hasher.finalize()
            count += 1
        }
    }

    let snapshot: SongloftCatalogSnapshot
    let local: LocalSignature
    let walked: Date
}

extension TVSourceScanner {
    func songloftStatus(for source: MusicSource, credential: SourceCredential?) async throws -> ServerCatalogScanStatus {
        try await withRoutedSource(source) { route in
            let client = SongloftServiceClient(source: route, credential: credential)
            let books = try await client.audiobookRevisionHint()
            let status = try await client.catalogSnapshot(books: books)
            return ServerCatalogScanStatus(
                isScanning: false, itemCount: Int64(status.total),
                lastCompletedScanAt: nil, contentRevision: status.revision
            )
        }
    }

    func scanSongloft(
        source: MusicSource,
        credential: SourceCredential?,
        existing: TVScanExistingSongCatalog,
        reread: Bool,
        retainsResultSongs: Bool,
        keepID: (String) -> Void,
        keepSong: (Song) -> Void,
        onSong: (Song) async throws -> Void
    ) async throws {
        let client = SongloftServiceClient(source: source, credential: credential)
        let books = try await client.audiobookIndex()
        let start = try await client.catalogSnapshot(books: books.revision)
        if !reread, let baseline = songloftBaselines[source.id],
           Date().timeIntervalSince(baseline.walked) < ServerCatalogIncrementalSyncPolicy.completeWalkInterval,
           baseline.local.count == existing.songCount(),
           try await applySongloftChanges(
                sourceID: source.id, existing: existing, client: client, books: books,
                from: baseline, through: start, retainsResultSongs: retainsResultSongs,
                keepID: keepID, keepSong: keepSong, onSong: onSong
           ) { return }

        let limit = SongloftAPIProtocol.pageSize
        var walk = SongloftCatalogPagination()
        var local = TVSongloftBaseline.LocalSignature()
        while true {
            try Task.checkCancellation()
            let page = try await client.trackPage(offset: walk.offset, limit: limit)
            let rows = try walk.accept(page, requestedLimit: limit)
            let songs = try await Self.songloftSongs(rows.tracks, books: books, sourceID: source.id)
            for song in songs {
                try await onSong(song)
                local.add(song)
            }
            if rows.finished { break }
        }
        let hint = try await client.audiobookRevisionHint()
        let end = try await client.catalogSnapshot(books: hint)
        if walk.driftObserved || start != end || walk.offset != end.total {
            catalogDriftObserved = true
            songloftBaselines[source.id] = nil
        } else {
            songloftBaselines[source.id] = TVSongloftBaseline(snapshot: end, local: local, walked: Date())
        }
    }

    private func applySongloftChanges(
        sourceID: String,
        existing: TVScanExistingSongCatalog,
        client: SongloftServiceClient,
        books: SongloftAudiobookIndex,
        from old: TVSongloftBaseline,
        through next: SongloftCatalogSnapshot,
        retainsResultSongs: Bool,
        keepID: (String) -> Void,
        keepSong: (Song) -> Void,
        onSong: (Song) async throws -> Void
    ) async throws -> Bool {
        let signature = try await Task.detached(priority: .utility) {
            try existing.songloftSignature(isCancelled: { Task.isCancelled })
        }.value
        guard signature == old.local,
              let changes = try await client.changedTracks(since: old.snapshot, through: next, books: books.revision),
              !changes.contains(where: { $0.id <= old.snapshot.newestID && ($0.isRadio || $0.isVideo == true) })
        else { return false }
        let songs = try await Self.songloftSongs(changes, books: books, sourceID: sourceID)
        var replacements = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard replacements.count == songs.count else { return false }
        var local = TVSongloftBaseline.LocalSignature()
        if let catalog = existing.catalog {
            let rows = try await Task.detached(priority: .utility) { () -> [LibraryCatalogScanIdentityRevision] in
                var list: [LibraryCatalogScanIdentityRevision] = []
                try catalog.forEachScanIdentityRevision(sourceID: sourceID) { row in
                    try Task.checkCancellation()
                    list.append(row)
                    return true
                }
                return list
            }.value
            var keptIDsForHydration: [String] = []
            for (index, prior) in rows.enumerated() {
                if index.isMultiple(of: 256) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                if let replacement = replacements.removeValue(forKey: prior.id), replacement.revision != prior.revision {
                    try await onSong(replacement)
                    local.add(replacement)
                } else {
                    keepID(prior.id)
                    if retainsResultSongs { keptIDsForHydration.append(prior.id) }
                    local.add(id: prior.id, revision: prior.revision)
                }
            }
            if retainsResultSongs, !keptIDsForHydration.isEmpty {
                for start in stride(from: 0, to: keptIDsForHydration.count, by: LibraryScale.importBatchSize) {
                    let slice = Array(keptIDsForHydration[start..<min(keptIDsForHydration.count, start + LibraryScale.importBatchSize)])
                    for song in existing.songs(ids: slice) { keepSong(song) }
                }
            }
        } else {
            for (index, prior) in existing.inlineSongs.enumerated() {
                if index.isMultiple(of: 256) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                if let replacement = replacements.removeValue(forKey: prior.id), replacement.revision != prior.revision {
                    try await onSong(replacement)
                    local.add(replacement)
                } else {
                    keepID(prior.id)
                    if retainsResultSongs { keepSong(prior) }
                    local.add(prior)
                }
            }
        }
        for song in songs.reversed() where replacements[song.id] != nil {
            try await onSong(song)
            local.add(song)
        }
        indexed = local.count
        songloftBaselines[sourceID] = TVSongloftBaseline(snapshot: next, local: local, walked: old.walked)
        return true
    }

    private nonisolated static func songloftSongs(
        _ rows: [SongloftTrack], books: SongloftAudiobookIndex, sourceID: String
    ) async throws -> [Song] {
        try await Task.detached(priority: .utility) {
            try rows.compactMap { row -> Song? in
                guard !row.isRadio, row.isVideo != true else { return nil }
                guard var song = row.makeSong(sourceID: sourceID, books: books) else {
                    throw SongloftServiceError.invalidResponse
                }
                song.id = TVScanPipelinePolicy.canonicalSongID(song.id)
                return song
            }
        }.value
    }
}
