import Foundation
import PrimuseKit

/// 多线路的 Subsonic 源经代理转发;增量一整轮在同一条线路上做完。
extension RoutedSubsonicConnector: IncrementalSongCatalogConnector, AlbumLedgerSignatureProviding {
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

    func albumLedgerSignatures(onPage: AlbumLedgerPageHandler? = nil) async throws -> [String: String]? {
        try await routing.withRead { connector in
            guard let provider = connector as? any AlbumLedgerSignatureProviding else { return nil }
            return try await provider.albumLedgerSignatures(onPage: onPage)
        }
    }
}
