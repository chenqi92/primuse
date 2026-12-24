import Foundation
import Observation
import PrimuseKit

/// 并发向所有已启用的媒体服务器发起标准曲库实时搜索，过滤掉本地已入库曲目与专辑。
@MainActor
@Observable
final class ServerSongSearchService {
    private(set) var hits: [ServerSearchHit] = []
    private(set) var albumHits: [ServerSearchAlbumHit] = []
    private(set) var isSearching = false
    private(set) var activeQuery = ""
    private(set) var hasCompletedQuery = false
    private(set) var failedSourceCount = 0
    private(set) var searchedSourceCount = 0
    private(set) var lastErrorMessage: String? = nil
    /// 服务器的结果一摆上来就叫,叫过就清掉。点了「打开服务器搜索」「重试」的人,那一行原地换成了歌。
    @ObservationIgnored var onNextHits: (@MainActor () -> Void)?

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

extension ServerSongSearchService {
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
        searchedSourceCount = 0
        lastErrorMessage = nil
        activeSourceIDs = []
        onNextHits = nil
    }

    func search(
        query: String,
        sources: [MusicSource],
        disabledSourceIDs: Set<String> = [],
        featureEnabled: Bool = ServerSearchFeatureSettings.isEnabled,
        sourceOverridesRawValue: String = UserDefaults.standard.string(forKey: ServerSearchFeatureSettings.sourceOverridesKey) ?? "",
        library: MusicLibrary,
        sourceManager: SourceManager
    ) {
        let activeSources = ServerSearchAvailabilityPolicy.activeSearchableSources(
            in: sources,
            featureEnabled: featureEnabled,
            sourceOverridesRawValue: sourceOverridesRawValue,
            disabledSourceIDs: disabledSourceIDs
        ).filter { !sourceManager.isSourceManuallyOffline($0.id) }
        searchWithAsyncProviders(
            query: query,
            sources: activeSources,
            disabledSourceIDs: disabledSourceIDs,
            connectorProvider: { source in
                let resolved = await sourceManager.connectorForDirectoryBrowsing(fallback: source)
                return resolved.connector as? any ServerSongSearchingConnector
            },
            isLocalSongIndexed: { song in
                if library.visibleSong(id: song.id) != nil { return true }
                return ServerSearchResultDeduplicator.alternateServerSongIDs(for: song).contains { altID in
                    library.visibleSong(id: altID) != nil
                }
            },
            isLocalAlbumIndexed: { candidate in
                guard let album = library.visibleAlbum(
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
            // 搜到就登记：菜单一打开就知道喜欢没有，点过之后也跟着变。
            onHitsUpdated: { hits in
                guard let store = library.searchSources else { return }
                library.searchFavorites.register(hits: hits, sources: store)
            }
        )
    }

    func search(
        query: String,
        sources: [MusicSource],
        disabledSourceIDs: Set<String> = [],
        connectorProvider: @escaping @MainActor (MusicSource) -> (any ServerSongSearchingConnector)?,
        isLocalSongIndexed: @escaping @MainActor (Song) -> Bool,
        isLocalAlbumIndexed: (@MainActor (ServerSearchAlbumHit) -> Bool)? = nil
    ) {
        searchWithAsyncProviders(
            query: query,
            sources: sources,
            disabledSourceIDs: disabledSourceIDs,
            connectorProvider: { source in connectorProvider(source) },
            isLocalSongIndexed: isLocalSongIndexed,
            isLocalAlbumIndexed: isLocalAlbumIndexed
        )
    }

    private func searchWithAsyncProviders(
        query: String,
        sources: [MusicSource],
        disabledSourceIDs: Set<String> = [],
        connectorProvider: @escaping @MainActor (MusicSource) async -> (any ServerSongSearchingConnector)?,
        isLocalSongIndexed: @escaping @MainActor (Song) -> Bool,
        isLocalAlbumIndexed: (@MainActor (ServerSearchAlbumHit) -> Bool)? = nil,
        onHitsUpdated: (@MainActor ([ServerSearchHit]) -> Void)? = nil
    ) {
        if let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) {
            let candidateIDs = ServerSearchAvailabilityPolicy.searchableSources(
                in: sources,
                disabledSourceIDs: disabledSourceIDs
            ).map(\.id)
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
            searchedSourceCount = 0
            lastErrorMessage = nil
            return
        }

        let targets = ServerSearchAvailabilityPolicy.searchableSources(
            in: sources,
            disabledSourceIDs: disabledSourceIDs
        )
        guard !targets.isEmpty else {
            hits = []
            albumHits = []
            isSearching = false
            activeQuery = trimmed
            activeSourceIDs = []
            hasCompletedQuery = true
            failedSourceCount = 0
            searchedSourceCount = 0
            lastErrorMessage = nil
            return
        }

        activeQuery = trimmed
        activeSourceIDs = targets.map(\.id)
        isSearching = true
        hasCompletedQuery = false
        failedSourceCount = 0
        searchedSourceCount = targets.count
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

            var pairs: [(source: MusicSource, connector: any ServerSongSearchingConnector)] = []
            pairs.reserveCapacity(targets.count)
            for source in targets {
                guard !Task.isCancelled, self.generation == myGen else { return }
                if let connector = await connectorProvider(source) {
                    pairs.append((source, connector))
                }
            }
            self.searchedSourceCount = pairs.count
            guard !pairs.isEmpty else {
                self.hits = []
                self.albumHits = []
                self.hasCompletedQuery = true
                return
            }

            let outcome = await Self.executeSearch(
                query: trimmed,
                pairs: pairs,
                limit: limit,
                albumLimit: albumLimit,
                timeout: timeout,
                onPartial: { @MainActor [weak self] partial in
                    guard !Task.isCancelled, let self, self.generation == myGen else { return }
                    self.applyOutcome(
                        partial,
                        isLocalSongIndexed: isLocalSongIndexed,
                        isLocalAlbumIndexed: isLocalAlbumIndexed,
                        onHitsUpdated: onHitsUpdated
                    )
                }
            )
            guard !Task.isCancelled, self.generation == myGen else { return }
            self.applyOutcome(
                outcome,
                isLocalSongIndexed: isLocalSongIndexed,
                isLocalAlbumIndexed: isLocalAlbumIndexed,
                onHitsUpdated: onHitsUpdated
            )
            self.hasCompletedQuery = true
        }
    }

    private func applyOutcome(
        _ outcome: BatchOutcome,
        isLocalSongIndexed: @MainActor (Song) -> Bool,
        isLocalAlbumIndexed: (@MainActor (ServerSearchAlbumHit) -> Bool)?,
        onHitsUpdated: (@MainActor ([ServerSearchHit]) -> Void)?
    ) {
        var localIDs = Set<String>()
        var localPaths = Set<String>()
        var localSourceAlbums = Set<String>()
        for hit in outcome.hits where isLocalSongIndexed(hit.song) {
            localIDs.insert(hit.song.id)
            localPaths.insert(
                ServerSearchResultDeduplicator.sourcePathKey(
                    sourceID: hit.song.sourceID,
                    filePath: hit.song.filePath
                )
            )
        }

        if let isLocalAlbumIndexed {
            for album in outcome.albums where isLocalAlbumIndexed(album) {
                localSourceAlbums.insert(
                    ServerSearchResultDeduplicator.sourceAlbumKey(
                        sourceID: album.sourceID,
                        albumID: album.albumID
                    )
                )
            }
        }

        self.hits = ServerSearchResultDeduplicator.filterUnindexed(
            outcome.hits,
            localSongIDs: localIDs,
            localSourceFilePaths: localPaths
        )
        self.albumHits = ServerSearchResultDeduplicator.filterUnindexedAlbums(
            outcome.albums,
            localSourceAlbumKeys: localSourceAlbums
        )
        self.failedSourceCount = outcome.failedCount
        self.lastErrorMessage = outcome.firstErrorMessage
        onHitsUpdated?(hits)
        if let announce = onNextHits, !hits.isEmpty || !albumHits.isEmpty {
            onNextHits = nil
            announce()
        }
    }

    func fetchAlbumSongs(
        for hit: ServerSearchAlbumHit,
        sources: [MusicSource],
        sourceManager: SourceManager
    ) async -> ServerCatalogSearchPayload {
        guard let source = sources.first(where: { $0.id == hit.sourceID }) else {
            return ServerCatalogSearchPayload()
        }
        let resolved = await sourceManager.connectorForDirectoryBrowsing(fallback: source)
        guard let connector = resolved.connector as? any ServerAlbumSearchingConnector else {
            return ServerCatalogSearchPayload()
        }
        return (try? await connector.fetchServerAlbumSongs(albumID: hit.albumID)) ?? ServerCatalogSearchPayload()
    }

    private struct BatchOutcome: Sendable {
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
        let failedCount: Int
        let firstErrorMessage: String?

        static func aggregate(_ items: [SourceResult]) -> BatchOutcome {
            let sorted = items.sorted { $0.index < $1.index }
            var mergedHits: [ServerSearchHit] = []
            var mergedAlbums: [ServerSearchAlbumHit] = []
            var failures = 0
            var firstError: String?
            for item in sorted {
                if item.failed {
                    failures += 1
                    if firstError == nil { firstError = item.errorMessage }
                }
                mergedHits.append(contentsOf: item.hits)
                mergedAlbums.append(contentsOf: item.albums)
            }
            return BatchOutcome(
                hits: mergedHits,
                albums: mergedAlbums,
                failedCount: failures,
                firstErrorMessage: firstError
            )
        }
    }

    private struct SourceResult: Sendable {
        let index: Int
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
        let failed: Bool
        let errorMessage: String?
    }

    nonisolated private static func executeSearch(
        query: String,
        pairs: [(source: MusicSource, connector: any ServerSongSearchingConnector)],
        limit: Int,
        albumLimit: Int,
        timeout: Duration,
        onPartial: (@MainActor @Sendable (BatchOutcome) -> Void)? = nil
    ) async -> BatchOutcome {
        await withTaskGroup(of: SourceResult.self) { group in
            for (index, entry) in pairs.enumerated() {
                let source = entry.source
                let connector = entry.connector
                group.addTask {
                    do {
                        let payload = try await searchSingleSource(
                            connector: connector,
                            query: query,
                            limit: limit,
                            albumLimit: albumLimit,
                            timeout: timeout
                        )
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
                        let desc = error.localizedDescription
                        plog("🔎 Server search failed source=\(LogRedactionPolicy.digest(source.id)) type=\(source.type.rawValue): \(desc)")
                        return SourceResult(index: index, hits: [], albums: [], failed: true, errorMessage: desc)
                    }
                }
            }

            var completed: [SourceResult] = []
            completed.reserveCapacity(pairs.count)
            for await item in group {
                completed.append(item)
                if pairs.count > 1, completed.count < pairs.count, !item.hits.isEmpty || !item.albums.isEmpty {
                    let snapshot = BatchOutcome.aggregate(completed)
                    await onPartial?(snapshot)
                }
            }
            return BatchOutcome.aggregate(completed)
        }
    }

    nonisolated private static func searchSingleSource(
        connector: any ServerSongSearchingConnector,
        query: String,
        limit: Int,
        albumLimit: Int,
        timeout: Duration
    ) async throws -> ServerCatalogSearchPayload {
        try await withThrowingTaskGroup(of: ServerCatalogSearchPayload.self) { group in
            group.addTask {
                if albumLimit > 0, let albumConnector = connector as? any ServerAlbumSearchingConnector {
                    return try await albumConnector.searchServerCatalog(
                        query: query,
                        songLimit: limit,
                        albumLimit: albumLimit
                    )
                }
                let songs = try await connector.searchServerSongs(query: query, limit: limit)
                return ServerCatalogSearchPayload(songs: songs)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SourceError.connectionFailed("Server search timed out")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return ServerCatalogSearchPayload() }
            return first
        }
    }
}
