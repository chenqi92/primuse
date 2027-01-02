#if os(macOS)
import Foundation
import PrimuseKit

extension PrimuseMCPBridge {
    // MARK: - Search

    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        // The server has checked this already; a request put together elsewhere has not been.
        try request.authorizeOptions()
        let services = try await requireServices()
        let policy = await Self.sharingPolicy(services: services)
        switch request.kind {
        case .song:
            return try await searchSongs(request, services: services, policy: policy)
        case .album:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeAlbumSearch(request: request, reader: reader, policy: policy)
        case .artist:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeArtistSearch(request: request, reader: reader, policy: policy)
        case .playlist:
            return try await searchPlaylists(request, services: services, policy: policy)
        case .book:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeBookSearch(request: request, reader: reader, policy: policy)
        case .podcast:
            return await searchPodcasts(request)
        case .radio:
            return await searchRadio(request, services: services)
        case .folder:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeFolderSearch(request: request, reader: reader, policy: policy)
        }
    }

    // MARK: - Fetch

    func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
        try request.authorizeOptions()
        let services = try await requireServices()
        let policy = await Self.sharingPolicy(services: services)
        switch request.kind {
        case .song:
            return try await fetchSong(request, services: services, policy: policy)
        case .album:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeAlbumFetch(request: request, reader: reader, policy: policy)
        case .artist:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeArtistFetch(request: request, reader: reader, policy: policy)
        case .playlist:
            return try await fetchPlaylist(request, services: services, policy: policy)
        case .book:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeBookFetch(request: request, reader: reader, policy: policy)
        case .podcast:
            return try await fetchPodcast(request)
        case .radio:
            return try await fetchRadio(request, services: services)
        case .folder:
            let reader = try await requireCatalogReader(services: services)
            return try await Self.executeFolderFetch(request: request, reader: reader, policy: policy)
        }
    }

    // MARK: - Song Search (Indexed Fast Path + Pinyin/Fuzzy/Lyrics Index + Bounded Streaming)

    private func searchSongs(
        _ request: MCPSearchRequest,
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws -> MCPSearchResponse {
        let reader = try await requireCatalogReader(services: services)
        let filters = request.filters
        let context = await MainActor.run {
            let likedIDs: Set<String>? = filters?.likedOnly == true ? services.musicLibrary.likedSongIDSnapshot() : nil
            let playedCounts: [String: Int]? = filters?.unplayedOnly == true ? PlayHistoryStore.shared.playCountsBySongID : nil
            let sourceNames = Dictionary(services.sourcesStore.sources.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            let sourceTypes = Dictionary(services.sourcesStore.sources.map { ($0.id, $0.type) }, uniquingKeysWith: { first, _ in first })
            return (likedIDs: likedIDs, playedCounts: playedCounts, sourceNames: sourceNames, sourceTypes: sourceTypes)
        }
        return try await Self.executeSongSearch(
            request: request,
            reader: reader,
            likedIDs: context.likedIDs,
            playedCounts: context.playedCounts,
            sourceNames: context.sourceNames,
            sourceTypes: context.sourceTypes,
            policy: policy
        )
    }

    static func executeSongSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader,
        likedIDs: Set<String>? = nil,
        playedCounts: [String: Int]? = nil,
        sourceNames: [String: String] = [:],
        sourceTypes: [String: MusicSourceType] = [:],
        policy: MCPSharingPolicy = MCPSharingPolicy(),
        useSearchIndex: Bool = true
    ) async throws -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filters = request.filters
        let effectiveSort: MCPSearchSort = request.sort ?? (query.isEmpty ? .title : .relevance)
        let scope = LibrarySongScope(
            sourceID: filters?.sourceID,
            downloadedOnly: filters?.downloadedOnly ?? false
        )
        let detailed = request.responseFormat == .detailed
        let offset = request.offset
        let limit = request.limit
        let formatFilter = filters?.format?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let genreFilter = filters?.genre?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let artistFilter = filters?.artist?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let minSampleRate = filters?.minSampleRateHz

        @Sendable func matchesFilters(_ song: Song) -> Bool {
            guard policy.allows(song) else { return false }
            if let likedIDs, !likedIDs.contains(song.id) { return false }
            if let playedCounts, (playedCounts[song.id] ?? 0) > 0 { return false }
            if let formatFilter, !formatFilter.isEmpty,
               song.fileFormat.rawValue.lowercased() != formatFilter { return false }
            if let minSampleRate, (song.sampleRate ?? 0) < minSampleRate { return false }
            if let genreFilter, !genreFilter.isEmpty,
               !(song.genre?.lowercased().contains(genreFilter) ?? false) { return false }
            if let artistFilter, !artistFilter.isEmpty {
                let artistMatch = (song.artistName?.lowercased().contains(artistFilter) ?? false)
                    || (song.albumArtistName?.lowercased().contains(artistFilter) ?? false)
                if !artistMatch { return false }
            }
            return true
        }

        struct RankedCandidate: Sendable {
            let orderRank: Int
            let titleKey: String
            let dateAdded: TimeInterval
            let year: Int
            let duration: Double
            let item: MCPSearchItem
        }

        @Sendable func precedes(_ lhs: RankedCandidate, _ rhs: RankedCandidate) -> Bool {
            switch effectiveSort {
            case .relevance:
                break
            case .title:
                let cmp = lhs.titleKey.localizedStandardCompare(rhs.titleKey)
                if cmp != .orderedSame { return cmp == .orderedAscending }
            case .dateAddedDesc:
                if lhs.dateAdded != rhs.dateAdded { return lhs.dateAdded > rhs.dateAdded }
            case .yearDesc:
                if lhs.year != rhs.year { return lhs.year > rhs.year }
            case .durationDesc:
                if lhs.duration != rhs.duration { return lhs.duration > rhs.duration }
            }
            return lhs.orderRank < rhs.orderRank
        }

        struct ScanResult: Sendable {
            var totalMatched = 0
            var pageItems: [MCPSearchItem] = []
            var formatCounts: [String: Int] = [:]
            var genreCounts: [String: Int] = [:]
            var sourceCounts: [String: Int] = [:]
        }

        let keepBudget = min(max(offset + limit, MCPBounds.defaultPageLimit), LibraryScale.maxMaterializedRows)
        @Sendable func ingest(_ song: Song, rank: Int, into result: inout ScanResult, kept: inout TopKBuffer<RankedCandidate>) {
            result.totalMatched += 1
            result.formatCounts[song.fileFormat.rawValue.uppercased(), default: 0] += 1
            if let g = song.genre?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty,
               result.genreCounts.count < LibraryScale.maxMaterializedRows || result.genreCounts[g] != nil {
                result.genreCounts[g, default: 0] += 1
            }
            result.sourceCounts[sourceNames[song.sourceID] ?? song.sourceID, default: 0] += 1
            if effectiveSort == .relevance {
                if result.totalMatched - 1 >= offset && result.pageItems.count < limit {
                    result.pageItems.append(Self.songItem(song, detailed: detailed))
                }
                return
            }
            kept.insert(RankedCandidate(
                orderRank: rank,
                titleKey: song.title,
                dateAdded: song.dateAdded.timeIntervalSinceReferenceDate,
                year: song.year ?? 0,
                duration: song.duration,
                item: Self.songItem(song, detailed: detailed)
            ))
        }

        let scanned: ScanResult
        if !query.isEmpty {
            // Fast indexed SQLite path first; fall back to LibrarySearchIndex for pinyin/fuzzy/lyrics.
            //
            // The catalogue also matches file paths. Without the folders permission such a hit would
            // confirm what a path contains, so only songs whose own details match are kept.
            let matchesPaths = request.access.folders
            let literalMatches: @Sendable (Int) async throws -> (songs: [Song], isComplete: Bool) = { songLimit in
                let found = try await reader.read { catalog in
                    try catalog.literalSearchMatches(
                        query: query,
                        scope: scope,
                        artistLimit: 0,
                        albumLimit: 0,
                        songLimit: songLimit
                    ).songs
                }
                let kept = found.filter { song in
                    matchesFilters(song) && (matchesPaths || Self.detailsContain(query, song: song))
                }
                return (kept, found.count < songLimit)
            }
            let firstLimit = min(max((offset + limit) * 4, 480), LibraryScale.maxMaterializedRows)
            var literal = try await literalMatches(firstLimit)
            // Songs that were left out can fill the first read and hide the ones that may be shown.
            if literal.songs.count < offset + limit, !literal.isComplete, firstLimit < LibraryScale.maxMaterializedRows {
                literal = try await literalMatches(LibraryScale.maxMaterializedRows)
            }

            var filteredSongs: [Song] = []
            var seenIDs = Set<String>()
            for song in literal.songs where seenIDs.insert(song.id).inserted {
                filteredSongs.append(song)
            }

            var indexKinds: Set<LibrarySearchMatchKind> = []
            if request.searchLyrics {
                indexKinds.insert(.lyrics)
            }
            if filteredSongs.count < offset + limit {
                indexKinds.formUnion([.metadata, .fuzzy])
            }
            if useSearchIndex, !indexKinds.isEmpty {
                let snapshot = LibrarySearchSongSnapshot(sourceTypes: sourceTypes) { ids in
                    (try? await reader.read { catalog in
                        try LibraryCatalogReader.songsByID(Array(ids), scope: scope, in: catalog)
                    }) ?? [:]
                }
                let output = await LibrarySearchIndex.shared.search(
                    query: query,
                    snapshot: snapshot,
                    albums: [],
                    metadataRevisionKey: "mcp",
                    matchKinds: indexKinds,
                    songLimit: min(max((offset + limit) * 2, MCPBounds.maxPageLimit * 2), LibraryScale.maxMaterializedRows),
                    albumLimit: 0
                )
                if let matches = output?.output.songResults {
                    for hit in matches {
                        guard filteredSongs.count < LibraryScale.maxMaterializedRows else { break }
                        let song = hit.song
                        guard matchesFilters(song), seenIDs.insert(song.id).inserted else { continue }
                        filteredSongs.append(song)
                    }
                }
            }

            var result = ScanResult()
            var kept = TopKBuffer<RankedCandidate>(limit: keepBudget, by: precedes)
            for (rank, song) in filteredSongs.enumerated() {
                ingest(song, rank: rank, into: &result, kept: &kept)
            }
            if effectiveSort != .relevance {
                result.pageItems = kept.sorted().dropFirst(offset).prefix(limit).map(\.item)
            }
            scanned = result
        } else {
            // Pure structured filter browse streams row-by-row with bounded O(K) retention.
            scanned = try await reader.read { catalog in
                var result = ScanResult()
                var kept = TopKBuffer<RankedCandidate>(limit: keepBudget, by: precedes)
                var rank = 0
                try catalog.forEachSong(scope) { _, song in
                    try Task.checkCancellation()
                    guard matchesFilters(song) else { return true }
                    ingest(song, rank: rank, into: &result, kept: &kept)
                    rank += 1
                    return true
                }
                if effectiveSort != .relevance {
                    result.pageItems = kept.sorted().dropFirst(offset).prefix(limit).map(\.item)
                }
                return result
            }
        }

        let facets: MCPFacetSummary? = scanned.totalMatched > limit
            ? MCPFacetSummary(
                formats: Self.topFacets(scanned.formatCounts, limit: 6),
                genres: Self.topFacets(scanned.genreCounts, limit: 6),
                sources: Self.topFacets(scanned.sourceCounts, limit: 6)
            )
            : nil

        return MCPSearchResponse(
            totalMatched: scanned.totalMatched,
            items: scanned.pageItems,
            offset: offset,
            facetSummary: facets
        )
    }

    // MARK: - Album and Artist Search

    static func executeAlbumSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artistFilter = request.filters?.artist?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let genreFilter = request.filters?.genre?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasFilter = !(artistFilter?.isEmpty ?? true) || !(genreFilter?.isEmpty ?? true)
        let sort = request.sort
        let offset = request.offset
        let limit = request.limit

        @Sendable func formatAlbum(_ album: Album) -> MCPSearchItem {
            let sub = [album.artistName, album.year.map(String.init), "\(album.songCount) tracks"]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return MCPSearchItem(
                id: album.id,
                kind: .album,
                title: album.title,
                subtitle: sub,
                durationSeconds: album.totalDuration > 0 ? album.totalDuration : nil
            )
        }

        @Sendable func matchesAlbum(_ album: Album) -> Bool {
            if let artistFilter, !artistFilter.isEmpty,
               !(album.artistName?.lowercased().contains(artistFilter) ?? false) { return false }
            if let genreFilter, !genreFilter.isEmpty,
               !(album.genre?.lowercased().contains(genreFilter) ?? false) { return false }
            return true
        }

        let ranked = sort == .yearDesc || sort == .durationDesc || sort == .title
        @Sendable func precedes(_ lhs: Album, _ rhs: Album) -> Bool {
            if sort == .yearDesc, (lhs.year ?? 0) != (rhs.year ?? 0) { return (lhs.year ?? 0) > (rhs.year ?? 0) }
            if sort == .durationDesc, lhs.totalDuration != rhs.totalDuration { return lhs.totalDuration > rhs.totalDuration }
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            if !query.isEmpty {
                let literal = try catalog.literalSearchMatches(query: query, artistLimit: 0, albumLimit: 400, songLimit: 0)
                var filtered = try literal.albums.compactMap(view.album).filter(matchesAlbum)
                if ranked { filtered.sort(by: precedes) }
                let page = filtered.dropFirst(offset).prefix(limit).map(formatAlbum)
                return (filtered.count, Array(page))
            }

            let visibleKeys = (sort == .title)
                ? try catalog.albumKeysByStandardTitle()
                : try catalog.albumKeys(visibleOnly: true)
            let keys = try view.albumKeys(visibleKeys.keys)
            let needsFullScan = hasFilter || sort == .yearDesc || sort == .durationDesc
            if !needsFullScan {
                let albums = try view.albums(keys.shared.dropFirst(offset).prefix(limit), of: keys)
                return (keys.shared.count, albums.map(formatAlbum))
            }

            // Stream album key chunks with bounded Top-K retention so large libraries never truncate early.
            let chunkSize = 500
            let keepBudget = min(max(offset + limit, MCPBounds.defaultPageLimit), LibraryScale.maxMaterializedRows)
            var totalMatched = 0
            var kept = TopKBuffer<Album>(limit: keepBudget, by: precedes)
            var page: [MCPSearchItem] = []
            var idx = 0
            while idx < keys.shared.count {
                try Task.checkCancellation()
                let end = min(idx + chunkSize, keys.shared.count)
                let batch = try view.albums(keys.shared[idx..<end], of: keys)
                for album in batch where matchesAlbum(album) {
                    totalMatched += 1
                    if ranked {
                        kept.insert(album)
                    } else if totalMatched - 1 >= offset && page.count < limit {
                        page.append(formatAlbum(album))
                    }
                }
                idx = end
            }
            if ranked {
                page = kept.sorted().dropFirst(offset).prefix(limit).map(formatAlbum)
            }
            return (totalMatched, page)
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    static func executeArtistSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let offset = request.offset
        let limit = request.limit
        let sortByName = request.sort == .title

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            let total: Int
            let artists: [Artist]
            if !query.isEmpty {
                let literal = try catalog.literalSearchMatches(query: query, artistLimit: 200, albumLimit: 0, songLimit: 0)
                var matched = try literal.artists.compactMap(view.artist)
                if sortByName {
                    matched.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
                total = matched.count
                artists = Array(matched.dropFirst(offset).prefix(limit))
            } else {
                let visibleKeys = sortByName
                    ? try catalog.artistKeysByStandardName()
                    : try catalog.artistKeys(visibleOnly: true)
                let keys = try view.artistKeys(visibleKeys.keys)
                total = keys.shared.count
                artists = try view.artists(keys.shared.dropFirst(offset).prefix(limit), of: keys)
            }
            let page = artists.map { artist in
                MCPSearchItem(
                    id: artist.id,
                    kind: .artist,
                    title: artist.name,
                    subtitle: Self.artistSummary(artist)
                )
            }
            return (total, page)
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    // MARK: - Helpers

    /// Whether what MCP shows of a song contains the query, as opposed to only its file path.
    static func detailsContain(_ query: String, song: Song) -> Bool {
        let details = [song.title, song.artistName, song.albumTitle, song.albumArtistName]
        return details.contains { $0?.localizedCaseInsensitiveContains(query) == true }
            || song.sourceArtistNames?.contains { $0.localizedCaseInsensitiveContains(query) } == true
    }

    private static func topFacets(_ counts: [String: Int], limit: Int) -> [MCPFacetCount] {
        counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        .prefix(limit)
        .map { MCPFacetCount(value: $0.key, count: $0.value) }
    }
}
#endif
