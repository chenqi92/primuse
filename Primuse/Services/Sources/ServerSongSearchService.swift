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
    }

    func search(
        query: String,
        sources: [MusicSource],
        disabledSourceIDs: Set<String> = [],
        library: MusicLibrary,
        sourceManager: SourceManager
    ) {
        search(
            query: query,
            sources: sources,
            disabledSourceIDs: disabledSourceIDs,
            connectorProvider: { source in
                sourceManager.connector(for: source) as? any ServerSongSearchingConnector
            },
            isLocalSongIndexed: { song in
                library.song(id: song.id) != nil
            },
            isLocalAlbumIndexed: { candidate in
                guard let key = ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(
                    title: candidate.title,
                    artistName: candidate.artistName
                ) else { return false }
                return library.searchAlbums(query: candidate.title, limit: 12).contains { album in
                    ServerSearchResultDeduplicator.normalizedAlbumTitleArtistKey(
                        title: album.title,
                        artistName: album.artistName
                    ) == key
                }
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
            failedSourceCount = 0
            searchedSourceCount = 0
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
            hasCompletedQuery = true
            failedSourceCount = 0
            searchedSourceCount = 0
            return
        }

        let pairs: [(source: MusicSource, connector: any ServerSongSearchingConnector)] = targets.compactMap { source in
            guard let connector = connectorProvider(source) else { return nil }
            return (source, connector)
        }
        guard !pairs.isEmpty else {
            hits = []
            albumHits = []
            isSearching = false
            activeQuery = trimmed
            hasCompletedQuery = true
            failedSourceCount = 0
            searchedSourceCount = 0
            return
        }

        activeQuery = trimmed
        isSearching = true
        hasCompletedQuery = false
        failedSourceCount = 0
        searchedSourceCount = pairs.count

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

            let outcome = await Self.executeSearch(
                query: trimmed,
                pairs: pairs,
                limit: limit,
                albumLimit: albumLimit,
                timeout: timeout
            )
            guard !Task.isCancelled, self.generation == myGen else { return }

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
            self.hasCompletedQuery = true
        }
    }

    func fetchAlbumSongs(
        for hit: ServerSearchAlbumHit,
        sources: [MusicSource],
        sourceManager: SourceManager
    ) async -> [Song] {
        guard let source = sources.first(where: { $0.id == hit.sourceID }),
              let connector = sourceManager.connector(for: source) as? any ServerAlbumSearchingConnector else {
            return []
        }
        return (try? await connector.fetchServerAlbumSongs(albumID: hit.albumID)) ?? []
    }

    private struct BatchOutcome: Sendable {
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
        let failedCount: Int
    }

    private struct SourceResult: Sendable {
        let index: Int
        let hits: [ServerSearchHit]
        let albums: [ServerSearchAlbumHit]
        let failed: Bool
    }

    nonisolated private static func executeSearch(
        query: String,
        pairs: [(source: MusicSource, connector: any ServerSongSearchingConnector)],
        limit: Int,
        albumLimit: Int,
        timeout: Duration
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
                        return SourceResult(index: index, hits: hits, albums: albums, failed: false)
                    } catch is CancellationError {
                        return SourceResult(index: index, hits: [], albums: [], failed: false)
                    } catch {
                        plog("🔎 Server search failed source=\(LogRedactionPolicy.digest(source.id)) type=\(source.type.rawValue): \(error.localizedDescription)")
                        return SourceResult(index: index, hits: [], albums: [], failed: true)
                    }
                }
            }

            var ordered: [SourceResult] = []
            ordered.reserveCapacity(pairs.count)
            for await item in group {
                ordered.append(item)
            }
            ordered.sort { $0.index < $1.index }

            var mergedHits: [ServerSearchHit] = []
            var mergedAlbums: [ServerSearchAlbumHit] = []
            var failures = 0
            for item in ordered {
                if item.failed { failures += 1 }
                mergedHits.append(contentsOf: item.hits)
                mergedAlbums.append(contentsOf: item.albums)
            }
            return BatchOutcome(hits: mergedHits, albums: mergedAlbums, failedCount: failures)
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
