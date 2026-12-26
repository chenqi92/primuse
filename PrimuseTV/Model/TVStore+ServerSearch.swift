#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    func toggleSearchFavorite(_ song: Song) -> Bool {
        guard let target = library.searchFavorites.target(for: song, library: library) else { return false }
        let desired = !library.searchFavorites.isLiked(song.id, library: library)
        Task { @MainActor [weak self] in
            guard let self, canMutateLibrary else { return }
            do {
                try await library.searchFavorites.setLiked(desired, target: target, song: song, library: library, readFavorites: { source in
                    let credential = TVCredentialStore.credential(for: source, bundle: self.credentialBundle)
                    let snapshot = try await self.scanner.fetchServerFavorites(source: source, credential: credential)
                    guard self.canMutateLibrary else { throw CancellationError() }
                    return snapshot
                }) {
                    source, itemID, liked in
                    let credential = TVCredentialStore.credential(for: source, bundle: self.credentialBundle)
                    // 只在连接阶段选线路，提交后即使响应丢失也不换线重发。
                    let connector = try await self.scanner.withRoutedSource(source) { routed in
                        guard let provider = TVServerCatalogConnectorFactory.make(source: routed, credential: credential)
                            as? any SubsonicSearchFavoriteConnector else { throw TVScanError.unsupported }
                        try await provider.connect()
                        return provider
                    }
                    defer { Task { await connector.disconnect() } }
                    guard self.canMutateLibrary, let current = self.sourcesStore.source(id: source.id),
                          current.isEnabled, !current.isDeleted,
                          MusicSourceSecurityRevision.scopedFingerprint(for: current) == target.scope else {
                        throw CancellationError()
                    }
                    return try await connector.setSearchFavorite(itemID: itemID, isFavorite: liked)
                }
            } catch {
                guard !OperationCancellationPolicy.isCancellation(error) else { return }
                playbackIssue = .failed(error.localizedDescription)
            }
        }
        return true
    }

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
        guard !Task.isCancelled, !hasPendingSnapshotRecovery,
              let source = sourcesStore.source(id: hit.sourceID),
              source.isEnabled, !source.isDeleted,
              !locallyRemovedSourceIDs.contains(source.id) else { return false }
        let connection = Self.connectionIdentity(source)
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        guard let album = try? await scanner.fetchServerAlbumSongs(
            source: source,
            credential: credential,
            albumID: hit.albumID
        ), !album.songs.isEmpty else { return false }
        guard !Task.isCancelled, !hasPendingSnapshotRecovery,
              let currentSource = sourcesStore.source(id: hit.sourceID),
              currentSource.isEnabled, !currentSource.isDeleted,
              !locallyRemovedSourceIDs.contains(currentSource.id),
              Self.connectionIdentity(currentSource) == connection else { return false }
        library.searchFavorites.register(album.songs, sources: sourcesStore, likedOnServer: album.likedOnServer)
        let hits = album.songs.map { ServerSearchHit(song: $0, sourceName: hit.sourceName, sourceType: hit.sourceType) }
        playServerSearchHit(hits[0], in: hits)
        return true
    }
}
#endif
