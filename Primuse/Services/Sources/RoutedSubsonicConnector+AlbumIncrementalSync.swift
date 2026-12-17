import Foundation
import PrimuseKit

/// 多线路的 Subsonic 源经代理转发;增量一整轮在同一条线路上做完。
extension RoutedSubsonicConnector: IncrementalSongCatalogConnector, AlbumLedgerSignatureProviding, PreviewCatalogEnrichmentProviding {
    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await routing.withRead { connector in
            guard let scanner = connector as? any IncrementalSongCatalogConnector else { throw PagedSongCatalogError.unavailable }
            return try await scanner.songCatalogChanges(since: marker, knownSongs: knownSongs, progress: progress)
        }
    }

    func songCatalogChanges(
        since marker: ServerCatalogSyncMarker,
        knownEntries: [(id: String, filePath: String)],
        progress: SongCatalogChangeProgress?
    ) async throws -> SongCatalogChanges {
        try await routing.withRead { connector in
            guard let scanner = connector as? any IncrementalSongCatalogConnector else { throw PagedSongCatalogError.unavailable }
            return try await scanner.songCatalogChanges(since: marker, knownEntries: knownEntries, progress: progress)
        }
    }

    func recordAlbumListing(ledger: SubsonicAlbumLedgerStore, generation: String, committed: String?,
                            serverCount: Int?, onPage: AlbumLedgerPageHandler?) async throws -> Int? {
        try await routing.withRead { connector in
            try await enrichmentContext.prepare(connector)
            guard let provider = connector as? any AlbumLedgerSignatureProviding else { return nil }
            return try await provider.recordAlbumListing(ledger: ledger, generation: generation, committed: committed,
                                                          serverCount: serverCount, onPage: onPage)
        }
    }

    func readyCatalogEnrichment(scanID: UUID) async -> ServerCatalogEnrichment? {
        try? await routing.withRead { connector in
            try await enrichmentContext.prepare(connector)
            return await (connector as? any PreviewCatalogEnrichmentProviding)?.readyCatalogEnrichment(scanID: scanID)
        }
    }
}
