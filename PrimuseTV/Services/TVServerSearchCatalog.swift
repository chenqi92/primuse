#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// Apple TV 上的媒体服务器实时搜索。并发请求所有已启用的自托管音乐服务器，
/// 过滤掉本地曲库中已有的曲目与专辑，点击结果即可直接流式播放。
@MainActor
@Observable
final class TVServerSearchCatalog {
    private(set) var hits: [ServerSearchHit] = []
    private(set) var albumHits: [ServerSearchAlbumHit] = []
    private(set) var isSearching = false
    private(set) var activeQuery = ""
    private(set) var hasCompletedQuery = false

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let perSourceLimit: Int
    @ObservationIgnored private let perSourceAlbumLimit: Int
    @ObservationIgnored private let perSourceTimeout: Duration

    init(
        debounce: Duration = ServerSearchAvailabilityPolicy.debounce,
        perSourceLimit: Int = ServerSearchAvailabilityPolicy.perSourceLimit,
        perSourceAlbumLimit: Int = ServerSearchAvailabilityPolicy.perSourceAlbumLimit,
        perSourceTimeout: Duration = ServerSearchAvailabilityPolicy.perSourceTimeout
    ) {
        self.debounce = debounce
        self.perSourceLimit = perSourceLimit
        self.perSourceAlbumLimit = perSourceAlbumLimit
        self.perSourceTimeout = perSourceTimeout
    }
}

extension TVServerSearchCatalog {
    func clear() {
        searchTask?.cancel()
        searchTask = nil
        generation &+= 1
        hits = []
        albumHits = []
        isSearching = false
        activeQuery = ""
        hasCompletedQuery = false
    }

    func search(_ query: String, store: TVStore) {
        searchCatalog(
            query: query,
            sources: store.sourcesStore.sources,
            catalogFetcher: { source, trimmed, songLimit, albumLimit in
                try await store.searchServerCatalog(
                    source: source,
                    query: trimmed,
                    songLimit: songLimit,
                    albumLimit: albumLimit
                )
            },
            isLocalSongIndexed: { song in
                store.library.song(id: song.id) != nil
            },
            isLocalAlbumIndexed: { candidate in
                guard let key = ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(
                    title: candidate.title,
                    artistName: candidate.artistName
                ) else { return false }
                return store.library.searchAlbums(query: candidate.title, limit: 12).contains { album in
                    ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(
                        title: album.title,
                        artistName: album.artistName
                    ) == key
                }
            },
            onHitsUpdated: { hits in
                store.registerServerSearchPreviewSongs(hits)
            }
        )
    }

    func search(
        query: String,
        sources: [MusicSource],
        fetcher: @escaping @Sendable (MusicSource, String, Int) async throws -> [Song],
        isLocalSongIndexed: @escaping @MainActor (Song) -> Bool,
        onHitsUpdated: (@MainActor ([ServerSearchHit]) -> Void)? = nil
    ) {
        searchCatalog(
            query: query,
            sources: sources,
            catalogFetcher: { source, trimmed, songLimit, _ in
                let songs = try await fetcher(source, trimmed, songLimit)
                return ServerCatalogSearchPayload(songs: songs)
            },
            isLocalSongIndexed: isLocalSongIndexed,
            isLocalAlbumIndexed: nil,
            onHitsUpdated: onHitsUpdated
        )
    }

    func searchCatalog(
        query: String,
        sources: [MusicSource],
        catalogFetcher: @escaping @Sendable (MusicSource, String, Int, Int) async throws -> ServerCatalogSearchPayload,
        isLocalSongIndexed: @escaping @MainActor (Song) -> Bool,
        isLocalAlbumIndexed: (@MainActor (ServerSearchAlbumHit) -> Bool)? = nil,
        onHitsUpdated: (@MainActor ([ServerSearchHit]) -> Void)? = nil
    ) {
        searchTask?.cancel()
        searchTask = nil
        generation &+= 1
        let myGen = generation

        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else {
            hits = []
            albumHits = []
            isSearching = false
            activeQuery = ""
            hasCompletedQuery = false
            return
        }

        let targets = ServerSearchAvailabilityPolicy.searchableSources(in: sources)
        guard !targets.isEmpty else {
            hits = []
            albumHits = []
            isSearching = false
            activeQuery = trimmed
            hasCompletedQuery = true
            return
        }

        activeQuery = trimmed
        isSearching = true
        hasCompletedQuery = false

        let debounce = self.debounce
        let limit = self.perSourceLimit
        let albumLimit = self.perSourceAlbumLimit
        let timeout = self.perSourceTimeout

        searchTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.generation == myGen {
                    self.isSearching = false
                }
            }
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled, let self, self.generation == myGen else { return }

            let merged = await Self.executeSearch(
                query: trimmed,
                sources: targets,
                limit: limit,
                albumLimit: albumLimit,
                timeout: timeout,
                fetcher: catalogFetcher
            )
            guard !Task.isCancelled, self.generation == myGen else { return }

            var localIDs = Set<String>()
            var localPaths = Set<String>()
            var localSourceAlbums = Set<String>()
            for hit in merged.hits where isLocalSongIndexed(hit.song) {
                localIDs.insert(hit.song.id)
                localPaths.insert(
                    ServerSearchResultDeduplicator.sourcePathKey(
                        sourceID: hit.song.sourceID,
                        filePath: hit.song.filePath
                    )
                )
                if let albumID = hit.song.albumID, !albumID.isEmpty {
                    localSourceAlbums.insert(
                        ServerSearchResultDeduplicator.sourceAlbumKey(
                            sourceID: hit.song.sourceID,
                            albumID: albumID
                        )
                    )
                }
            }

            if let isLocalAlbumIndexed {
                for album in merged.albums where isLocalAlbumIndexed(album) {
                    localSourceAlbums.insert(
                        ServerSearchResultDeduplicator.sourceAlbumKey(
                            sourceID: album.sourceID,
                            albumID: album.albumID
                        )
                    )
                }
            }

            self.hits = ServerSearchResultDeduplicator.filterUnindexed(
                merged.hits,
                localSongIDs: localIDs,
                localSourceFilePaths: localPaths
            )
            self.albumHits = ServerSearchResultDeduplicator.filterUnindexedAlbums(
                merged.albums,
                localSourceAlbumKeys: localSourceAlbums
            )
            onHitsUpdated?(self.hits)
            self.hasCompletedQuery = true
        }
    }

    private struct SourceResult: Sendable {
        let index: Int
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
    }

    nonisolated private static func executeSearch(
        query: String,
        sources: [MusicSource],
        limit: Int,
        albumLimit: Int,
        timeout: Duration,
        fetcher: @escaping @Sendable (MusicSource, String, Int, Int) async throws -> ServerCatalogSearchPayload
    ) async -> (hits: [ServerSearchHit], albums: [ServerSearchAlbumHit]) {
        await withTaskGroup(of: SourceResult.self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    do {
                        let payload = try await withThrowingTaskGroup(of: ServerCatalogSearchPayload.self) { timeoutGroup in
                            timeoutGroup.addTask {
                                try await fetcher(source, query, limit, albumLimit)
                            }
                            timeoutGroup.addTask {
                                try await Task.sleep(for: timeout)
                                throw TVScanError.connectFailed
                            }
                            defer { timeoutGroup.cancelAll() }
                            return try await timeoutGroup.next() ?? ServerCatalogSearchPayload()
                        }
                        let hits = payload.songs.map {
                            ServerSearchHit(
                                song: $0,
                                sourceName: source.name,
                                sourceType: source.type
                            )
                        }
                        let albums = payload.albums.map {
                            ServerSearchAlbumHit(
                                albumID: $0.albumID,
                                title: $0.title,
                                artistName: $0.artistName,
                                year: $0.year,
                                songCount: $0.songCount,
                                coverArtReference: $0.coverArtReference,
                                sourceID: source.id,
                                sourceName: source.name,
                                sourceType: source.type
                            )
                        }
                        return SourceResult(index: index, hits: hits, albums: albums)
                    } catch is CancellationError {
                        return SourceResult(index: index, hits: [], albums: [])
                    } catch {
                        plog("🔎 TV server search failed source=\(LogRedactionPolicy.digest(source.id)) type=\(source.type.rawValue): \(error.localizedDescription)")
                        return SourceResult(index: index, hits: [], albums: [])
                    }
                }
            }

            var ordered: [SourceResult] = []
            ordered.reserveCapacity(sources.count)
            for await entry in group {
                ordered.append(entry)
            }
            ordered.sort { $0.index < $1.index }
            return (ordered.flatMap(\.hits), ordered.flatMap(\.albums))
        }
    }
}
#endif
