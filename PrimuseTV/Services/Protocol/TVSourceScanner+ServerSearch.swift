#if os(tvOS)
import Foundation
import PrimuseKit

extension TVSourceScanner {
    /// 调用已添加媒体服务器的标准曲库搜索接口（含多线路自动切换）。
    func searchServerSongs(
        source: MusicSource,
        credential: SourceCredential?,
        query: String,
        limit: Int
    ) async throws -> [Song] {
        let payload = try await searchServerCatalog(
            source: source,
            credential: credential,
            query: query,
            songLimit: limit,
            albumLimit: 0
        )
        return payload.songs
    }

    func searchServerCatalog(
        source: MusicSource,
        credential: SourceCredential?,
        query: String,
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else {
            return ServerCatalogSearchPayload()
        }
        let capped = max(1, min(songLimit, 500))
        let cappedAlbums = max(0, min(albumLimit, 100))
        return try await withRoutedSource(source) { routedSource in
            switch routedSource.type {
            case .jellyfin, .emby, .plex,
                 .subsonic, .navidrome, .airsonic, .gonic, .zspace,
                 .songloft:
                let raw = TVServerCatalogConnectorFactory.make(
                    source: routedSource,
                    credential: credential
                )
                if cappedAlbums > 0, let albumConnector = raw as? any ServerAlbumSearchingConnector {
                    return try await albumConnector.searchServerCatalog(
                        query: trimmed,
                        songLimit: capped,
                        albumLimit: cappedAlbums
                    )
                }
                guard let connector = raw as? any ServerSongSearchingConnector else {
                    return ServerCatalogSearchPayload()
                }
                let songs = try await connector.searchServerSongs(query: trimmed, limit: capped)
                return ServerCatalogSearchPayload(songs: songs)

            case .fnMusic:
                let client = fnMusicClient(source: routedSource, credential: credential)
                var seen = Set<String>()
                let tracks = try await client.searchTracks(query: trimmed, limit: capped).filter { seen.insert($0.guid).inserted }
                // 和手机同一口径：CUE 分轨按专辑补上起点，不然点开每首都从整轨开头放。
                let located = (try? await FnMusicCueTrackGroups.resolveSubset(tracks, using: client.library)) ?? tracks
                let songs = located.compactMap { $0.makeSong(sourceID: source.id, albumArtistName: nil) }
                return ServerCatalogSearchPayload(songs: songs)

            case .daoliyu:
                guard let baseURL = DaoLiYuAPIProtocol.serverBaseURL(
                    host: routedSource.host ?? "",
                    port: routedSource.port,
                    useSSL: routedSource.useSsl,
                    basePath: routedSource.basePath
                ) else {
                    throw DaoLiYuServiceError.invalidURL
                }
                let client = DaoLiYuServiceClient(source: routedSource, credential: credential)
                let tracks = try await client.searchTracks(query: trimmed, limit: capped)
                var seen = Set<String>()
                let songs = tracks.compactMap { track -> Song? in
                    guard seen.insert(track.id).inserted else { return nil }
                    return track.makeSong(sourceID: source.id, serverBaseURL: baseURL)
                }
                return ServerCatalogSearchPayload(songs: songs)

            case .synologyAudioStation:
                let deviceName = routedSource.deviceId?.isEmpty == false
                    ? SynologyAudioStationStreamResolver.trustedDeviceName
                    : nil
                let client = SynologyAudioStationClient(
                    source: routedSource,
                    credential: credential,
                    deviceName: deviceName
                )
                let tracks = try await client.searchSongs(keyword: trimmed, limit: capped)
                var seen = Set<String>()
                let songs = tracks.compactMap { track -> Song? in
                    guard seen.insert(track.id).inserted else { return nil }
                    return track.makeSong(sourceID: source.id)
                }
                return ServerCatalogSearchPayload(songs: songs)

            default:
                return ServerCatalogSearchPayload()
            }
        }
    }

    func fetchServerAlbumSongs(
        source: MusicSource,
        credential: SourceCredential?,
        albumID: String
    ) async throws -> ServerCatalogSearchPayload {
        try await withRoutedSource(source) { routedSource in
            guard let connector = TVServerCatalogConnectorFactory.make(
                source: routedSource,
                credential: credential
            ) as? any ServerAlbumSearchingConnector else {
                return ServerCatalogSearchPayload()
            }
            return try await connector.fetchServerAlbumSongs(albumID: albumID)
        }
    }
}
#endif
