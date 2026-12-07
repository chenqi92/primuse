#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    /// 供电视端搜索页向单个媒体服务器发起标准曲库实时搜索。
    func searchServerSongs(source: MusicSource, query: String, limit: Int) async throws -> [Song] {
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        return try await scanner.searchServerSongs(
            source: source,
            credential: credential,
            query: query,
            limit: limit
        )
    }

    func searchServerCatalog(
        source: MusicSource,
        query: String,
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload {
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        return try await scanner.searchServerCatalog(
            source: source,
            credential: credential,
            query: query,
            songLimit: songLimit,
            albumLimit: albumLimit
        )
    }

    func playServerSearchAlbumHit(_ hit: ServerSearchAlbumHit) async -> Bool {
        guard !hasPendingSnapshotRecovery,
              let source = sourcesStore.source(id: hit.sourceID) else { return false }
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        guard let songs = try? await scanner.fetchServerAlbumSongs(
            source: source,
            credential: credential,
            albumID: hit.albumID
        ), !songs.isEmpty else { return false }
        let hits = songs.map { ServerSearchHit(song: $0, sourceName: hit.sourceName, sourceType: hit.sourceType) }
        playServerSearchHit(hits[0], in: hits)
        return true
    }
}
#endif
