import Foundation
import PrimuseKit

struct SongloftCatalogLayout: Sendable {
    let books: SongloftAudiobookIndex
    let snapshot: SongloftCatalogSnapshot
    let root: String?
}

extension SongloftSource: IncrementalSongCatalogConnector {
    private func refreshLayout() async throws -> SongloftCatalogLayout {
        try await connect()
        let books: SongloftAudiobookIndex
        if let existing = catalogLayout, try await client.audiobookRevisionHint() == existing.books.revision {
            books = existing.books
        } else {
            books = try await client.audiobookIndex()
        }
        let snapshot = try await client.catalogSnapshot(books: books.revision)
        let root = try? await client.libraryRoot()
        try Task.checkCancellation()
        let layout = SongloftCatalogLayout(books: books, snapshot: snapshot, root: root)
        catalogLayout = layout
        return layout
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await refreshLayout().snapshot.revision
    }

    func preferredSongCatalogPageSize() async throws -> Int { SongloftAPIProtocol.pageSize }

    func expectedSongCatalogCount() async throws -> Int? { catalogLayout?.snapshot.total }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset, pageSize: SongloftAPIProtocol.pageSize)
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        let layout: SongloftCatalogLayout
        if let catalogLayout { layout = catalogLayout } else { layout = try await refreshLayout() }
        let limit = min(pageSize, SongloftAPIProtocol.pageSize)
        let page = try await client.trackPage(offset: offset, limit: limit)
        var pagination = SongloftCatalogPagination(offset: offset)
        let result = try pagination.accept(page, requestedLimit: limit)
        let songs = try result.tracks.compactMap {
            try Task.checkCancellation()
            return try Self.scannedSong(track: $0, books: layout.books, root: layout.root, sourceID: sourceID)
        }
        return PagedSongCatalogPage(
            songs: songs, itemIDs: page.tracks.map { String($0.id) },
            nextOffset: result.finished ? nil : pagination.offset,
            withholdsRemovals: pagination.driftObserved || page.total != layout.snapshot.total
        )
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)],
        index: SourceSyncIndex, progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await compare(since: marker, count: knownEntries.count, progress: progress) { id in
            index["hierarchy-song:\(id)"]?.revision
        }
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)],
        progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        // 没有行修订就不能区分同一秒内多次编辑，交给分页走查。
        throw PagedSongCatalogError.unavailable
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        guard knownSongs.count <= LibraryScale.maxMaterializedRows else { throw PagedSongCatalogError.unavailable }
        let entries = Dictionary(knownSongs.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        return try await compare(since: marker, count: knownSongs.count, progress: progress) { id in
            entries[id] ?? nil
        }
    }

    private func compare(
        since marker: ServerCatalogSyncMarker, count: Int, progress: SongCatalogChangeProgress?,
        revision: (String) -> String?
    ) async throws -> SongCatalogChanges {
        guard let old = SongloftCatalogSnapshot(revision: marker.catalogRevision),
              marker.itemCount == old.total, count <= old.total else { throw PagedSongCatalogError.unavailable }
        let layout = try await refreshLayout()
        guard let rows = try await client.changedTracks(
            since: old, through: layout.snapshot, books: layout.books.revision
        ) else { throw PagedSongCatalogError.unavailable }
        var changes = [ConnectorScannedSong]()
        for row in rows {
            try Task.checkCancellation()
            guard let entry = try Self.scannedSong(
                track: row, books: layout.books, root: layout.root, sourceID: sourceID
            ) else {
                // 音频变为视频或电台时也需要核对原有目录，不能直接跳过。
                if revision(SongloftAPIProtocol.digest("\(sourceID):songloft:\(row.id)")) != nil {
                    throw PagedSongCatalogError.unavailable
                }
                continue
            }
            let prior = revision(entry.song.id)
            if row.id > old.newestID {
                guard prior == nil else { throw PagedSongCatalogError.unavailable }
            } else if prior == nil {
                throw PagedSongCatalogError.unavailable
            }
            if prior != entry.song.revision { changes.append(entry) }
        }
        progress?(rows.count, rows.count)
        return SongCatalogChanges(
            upserts: changes, authoritativeSongIDs: nil, hierarchyItems: changes.flatMap(\.providerHierarchyItems),
            marker: ServerCatalogSyncMarker(catalogRevision: layout.snapshot.revision,
                modifiedSince: layout.snapshot.newestUpdate ?? marker.modifiedSince, itemCount: layout.snapshot.total)
        )
    }
}

extension RoutedSongloftConnector: IncrementalSongCatalogConnector {
    private func readCatalog<T: Sendable>(
        _ read: @Sendable (SongloftSource) async throws -> T
    ) async throws -> T {
        try await routing.withRead { connector in
            guard let source = connector as? SongloftSource else { throw PagedSongCatalogError.unavailable }
            return try await read(source)
        }
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await readCatalog { try await $0.stableSongCatalogRevision() }
    }

    func preferredSongCatalogPageSize() async throws -> Int { SongloftAPIProtocol.pageSize }

    func expectedSongCatalogCount() async throws -> Int? {
        try await readCatalog { try await $0.expectedSongCatalogCount() }
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset, pageSize: SongloftAPIProtocol.pageSize)
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await readCatalog { try await $0.songCatalogPage(from: path, offset: offset, pageSize: pageSize) }
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)],
        index: SourceSyncIndex, progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await readCatalog {
            try await $0.songCatalogChanges(since: marker, knownEntries: knownEntries, index: index, progress: progress)
        }
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)],
        progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        throw PagedSongCatalogError.unavailable
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await readCatalog {
            try await $0.songCatalogChanges(since: marker, knownSongs: knownSongs, progress: progress)
        }
    }
}
