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
    private(set) var failedSourceCount = 0
    private(set) var lastErrorMessage: String? = nil

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeSourceIDs: [String] = []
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
        failedSourceCount = 0
        lastErrorMessage = nil
        activeSourceIDs = []
    }

    func search(
        _ query: String,
        store: TVStore,
        featureEnabled: Bool = ServerSearchFeatureSettings.isEnabled,
        sourceOverridesRawValue: String = UserDefaults.standard.string(forKey: ServerSearchFeatureSettings.sourceOverridesKey) ?? ""
    ) {
        let activeSources = ServerSearchAvailabilityPolicy.activeSearchableSources(
            in: store.sourcesStore.sources,
            featureEnabled: featureEnabled,
            sourceOverridesRawValue: sourceOverridesRawValue
        )
        searchCatalog(
            query: query,
            sources: activeSources,
            catalogFetcher: { source, trimmed, songLimit, albumLimit in
                try await store.searchServerCatalog(
                    source: source,
                    query: trimmed,
                    songLimit: songLimit,
                    albumLimit: albumLimit
                )
            },
            isLocalSongIndexed: { song in
                if store.library.visibleSong(id: song.id) != nil { return true }
                return ServerSearchResultDeduplicator.alternateServerSongIDs(for: song).contains { altID in
                    store.library.visibleSong(id: altID) != nil
                }
            },
            isLocalAlbumIndexed: { candidate in
                guard let album = store.library.visibleAlbum(
                    titled: candidate.title,
                    artistName: candidate.artistName ?? ""
                ) else {
                    return false
                }
                if let remoteCount = candidate.songCount, remoteCount > album.songCount {
                    return false
                }
                return true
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
        if let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) {
            let candidateIDs = ServerSearchAvailabilityPolicy.searchableSources(in: sources).map(\.id)
            if isSearching, trimmed == activeQuery, candidateIDs == activeSourceIDs {
                return
            }
        }

        searchTask?.cancel()
        searchTask = nil
        generation &+= 1
        let myGen = generation

        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else {
            hits = []
            albumHits = []
            isSearching = false
            activeQuery = ""
            activeSourceIDs = []
            hasCompletedQuery = false
            failedSourceCount = 0
            lastErrorMessage = nil
            return
        }

        let targets = ServerSearchAvailabilityPolicy.searchableSources(in: sources)
        guard !targets.isEmpty else {
            hits = []
            albumHits = []
            isSearching = false
            activeQuery = trimmed
            activeSourceIDs = []
            hasCompletedQuery = true
            failedSourceCount = 0
            lastErrorMessage = nil
            return
        }

        activeQuery = trimmed
        activeSourceIDs = targets.map(\.id)
        isSearching = true
        hasCompletedQuery = false
        failedSourceCount = 0
        lastErrorMessage = nil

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
                fetcher: catalogFetcher,
                onPartial: { @MainActor [weak self] partial in
                    guard !Task.isCancelled, let self, self.generation == myGen else { return }
                    self.applyDeduplicatedOutcome(
                        hits: partial.hits,
                        albums: partial.albums,
                        isLocalSongIndexed: isLocalSongIndexed,
                        isLocalAlbumIndexed: isLocalAlbumIndexed,
                        onHitsUpdated: onHitsUpdated
                    )
                }
            )
            guard !Task.isCancelled, self.generation == myGen else { return }

            self.applyDeduplicatedOutcome(
                hits: merged.hits,
                albums: merged.albums,
                isLocalSongIndexed: isLocalSongIndexed,
                isLocalAlbumIndexed: isLocalAlbumIndexed,
                onHitsUpdated: onHitsUpdated
            )
            self.failedSourceCount = merged.failedCount
            self.lastErrorMessage = merged.firstErrorMessage
            self.hasCompletedQuery = true
        }
    }

    private func applyDeduplicatedOutcome(
        hits rawHits: [ServerSearchHit],
        albums rawAlbums: [ServerSearchAlbumHit],
        isLocalSongIndexed: (Song) -> Bool,
        isLocalAlbumIndexed: ((ServerSearchAlbumHit) -> Bool)?,
        onHitsUpdated: (([ServerSearchHit]) -> Void)?
    ) {
        var localIDs = Set<String>()
        var localPaths = Set<String>()
        var localSourceAlbums = Set<String>()
        for hit in rawHits where isLocalSongIndexed(hit.song) {
            localIDs.insert(hit.song.id)
            localPaths.insert(
                ServerSearchResultDeduplicator.sourcePathKey(
                    sourceID: hit.song.sourceID,
                    filePath: hit.song.filePath
                )
            )
        }

        if let isLocalAlbumIndexed {
            for album in rawAlbums where isLocalAlbumIndexed(album) {
                localSourceAlbums.insert(
                    ServerSearchResultDeduplicator.sourceAlbumKey(
                        sourceID: album.sourceID,
                        albumID: album.albumID
                    )
                )
            }
        }

        hits = ServerSearchResultDeduplicator.filterUnindexed(
            rawHits,
            localSongIDs: localIDs,
            localSourceFilePaths: localPaths
        )
        albumHits = ServerSearchResultDeduplicator.filterUnindexedAlbums(
            rawAlbums,
            localSourceAlbumKeys: localSourceAlbums
        )
        onHitsUpdated?(hits)
    }

    private struct SourceResult: Sendable {
        let index: Int
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
        let failed: Bool
        let errorMessage: String?
    }

    private struct SearchOutcome: Sendable {
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
        let failedCount: Int
        let firstErrorMessage: String?
    }

    nonisolated private static func executeSearch(
        query: String,
        sources: [MusicSource],
        limit: Int,
        albumLimit: Int,
        timeout: Duration,
        fetcher: @escaping @Sendable (MusicSource, String, Int, Int) async throws -> ServerCatalogSearchPayload,
        onPartial: (@MainActor @Sendable (SearchOutcome) -> Void)? = nil
    ) async -> SearchOutcome {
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
                                sourceType: source.type,
                                isLikedOnServer: payload.likedOnServer?.contains($0.id)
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
                        return SourceResult(index: index, hits: hits, albums: albums, failed: false, errorMessage: nil)
                    } catch is CancellationError {
                        return SourceResult(index: index, hits: [], albums: [], failed: false, errorMessage: nil)
                    } catch {
                        let message = error.localizedDescription
                        plog("🔎 TV server search failed source=\(LogRedactionPolicy.digest(source.id)) type=\(source.type.rawValue): \(message)")
                        return SourceResult(index: index, hits: [], albums: [], failed: true, errorMessage: message)
                    }
                }
            }

            var ordered: [SourceResult] = []
            ordered.reserveCapacity(sources.count)
            for await entry in group {
                ordered.append(entry)
                ordered.sort { $0.index < $1.index }
                if let onPartial, !entry.hits.isEmpty || !entry.albums.isEmpty {
                    let partialOutcome = SearchOutcome(
                        hits: ordered.flatMap(\.hits),
                        albums: ordered.flatMap(\.albums),
                        failedCount: ordered.filter(\.failed).count,
                        firstErrorMessage: ordered.compactMap(\.errorMessage).first
                    )
                    await onPartial(partialOutcome)
                }
            }
            return SearchOutcome(
                hits: ordered.flatMap(\.hits),
                albums: ordered.flatMap(\.albums),
                failedCount: ordered.filter(\.failed).count,
                firstErrorMessage: ordered.compactMap(\.errorMessage).first
            )
        }
    }
}
#endif
