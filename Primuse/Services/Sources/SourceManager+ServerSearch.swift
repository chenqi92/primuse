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

protocol RoutedServerAlbumSearchingForwarding: RoutedConnectorProxy, ServerAlbumSearchingConnector {}

extension RoutedServerAlbumSearchingForwarding {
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

    func fetchServerAlbumSongs(albumID: String) async throws -> ServerCatalogSearchPayload {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerAlbumSearchingConnector else {
                return ServerCatalogSearchPayload()
            }
            return try await provider.fetchServerAlbumSongs(albumID: albumID)
        }
    }
}

extension RoutedSubsonicConnector: RoutedServerAlbumSearchingForwarding {}
extension RoutedMediaServerConnector: RoutedServerAlbumSearchingForwarding {}

extension RoutedSubsonicConnector: SubsonicSearchFavoriteConnector {
    func setSearchFavorite(itemID: String, isFavorite: Bool) async throws -> Song? {
        try await routing.withMutation { connector in
            guard let provider = connector as? any SubsonicSearchFavoriteConnector else {
                throw URLError(.unsupportedURL)
            }
            return try await provider.setSearchFavorite(itemID: itemID, isFavorite: isFavorite)
        }
    }
}

extension SourceManager {
    func setSearchFavorite(source: MusicSource, itemID: String, desired: Bool) async throws -> Song? {
        let scope = MusicSourceSecurityRevision.scopedFingerprint(for: source)
        guard await sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope) else { throw CancellationError() }
        guard !isSourceManuallyOffline(source) else {
            throw SourceConnectionTerminalError(
                message: String(format: String(localized: "playback_error_source_offline_format"), source.name)
            )
        }
        guard let provider = connector(for: source) as? any SubsonicSearchFavoriteConnector else {
            throw SourceError.connectionFailed(String(localized: "source_unavailable"))
        }
        return try await provider.setSearchFavorite(itemID: itemID, isFavorite: desired)
    }
}

struct ResolvedServerCueTrackWindow: Sendable, Equatable {
    let songID: String
    let cueStartTime: TimeInterval
    let cueEndTime: TimeInterval?
}

protocol ServerCueWindowResolvingConnector: MusicSourceConnector {
    func resolveServerCueWindows(for path: String) async throws -> [ResolvedServerCueTrackWindow]
}

protocol RoutedServerCueWindowForwarding: RoutedConnectorProxy, ServerCueWindowResolvingConnector {}

extension RoutedServerCueWindowForwarding {
    func resolveServerCueWindows(for path: String) async throws -> [ResolvedServerCueTrackWindow] {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerCueWindowResolvingConnector else { return [] }
            return try await provider.resolveServerCueWindows(for: path)
        }
    }
}

extension RoutedFnMusicConnector: RoutedServerCueWindowForwarding {}

extension SourceManager {
    /// 未定位的服务端 CUE 分轨起播前按需查一次所属专辑时间线，返回同一整轨镜像全部已定位歌曲的起止区间。
    func resolveMissingServerCueWindows(for song: Song) async -> [String: (start: TimeInterval, end: TimeInterval?)] {
        guard song.isCueTrack,
              song.cueStartTime == nil,
              FnMusicAPIProtocol.trackGUID(from: song.filePath) != nil,
              !isSourceManuallyOffline(song.sourceID),
              let source = (try? await sourcesProvider())?.first(where: {
                  $0.id == song.sourceID && !$0.isDeleted && $0.isEnabled
              }),
              let provider = connector(for: source) as? any ServerCueWindowResolvingConnector else {
            return [:]
        }
        guard let windows = try? await provider.resolveServerCueWindows(for: song.filePath),
              !windows.isEmpty else {
            return [:]
        }
        var bySongID: [String: (start: TimeInterval, end: TimeInterval?)] = [:]
        bySongID.reserveCapacity(windows.count)
        for window in windows {
            bySongID[window.songID] = (window.cueStartTime, window.cueEndTime)
        }
        return bySongID
    }
}
