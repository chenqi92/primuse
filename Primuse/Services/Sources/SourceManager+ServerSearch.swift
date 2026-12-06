import Foundation
import PrimuseKit

extension RoutedSubsonicConnector: RoutedServerAdminForwarding {}
extension RoutedMediaServerConnector: RoutedServerAdminForwarding {}

protocol RoutedServerSongPathForwarding: RoutedConnectorProxy, ServerSongPathProvidingConnector {}

extension RoutedServerSongPathForwarding {
    func fetchServerFilePath(for path: String) async throws -> String? {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerSongPathProvidingConnector else { return nil }
            return try await provider.fetchServerFilePath(for: path)
        }
    }
}

extension RoutedSubsonicConnector: RoutedServerSongPathForwarding {}
extension RoutedMediaServerConnector: RoutedServerSongPathForwarding {}
extension RoutedFnMusicConnector: RoutedServerSongPathForwarding {}
extension RoutedDaoLiYuConnector: RoutedServerSongPathForwarding {}
extension RoutedAudiobookshelfConnector: RoutedServerSongPathForwarding {}
extension RoutedTingReaderConnector: RoutedServerSongPathForwarding {}
extension RoutedSongloftConnector: RoutedServerSongPathForwarding {}
extension RoutedSynologyAudioStationConnector: RoutedServerSongPathForwarding {}

extension RoutedSubsonicConnector: ServerAlbumSearchingConnector {
    func searchServerCatalog(
        query: String,
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload {
        try await routing.withRead { connector in
            if let albumProvider = connector as? any ServerAlbumSearchingConnector {
                return try await albumProvider.searchServerCatalog(
                    query: query,
                    songLimit: songLimit,
                    albumLimit: albumLimit
                )
            }
            guard let songProvider = connector as? any ServerSongSearchingConnector else {
                return ServerCatalogSearchPayload()
            }
            let songs = try await songProvider.searchServerSongs(query: query, limit: songLimit)
            return ServerCatalogSearchPayload(songs: songs)
        }
    }

    func fetchServerAlbumSongs(albumID: String) async throws -> [Song] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerAlbumSearchingConnector else {
                return []
            }
            return try await provider.fetchServerAlbumSongs(albumID: albumID)
        }
    }
}
