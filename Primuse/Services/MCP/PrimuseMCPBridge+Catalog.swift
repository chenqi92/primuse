import Foundation
import PrimuseKit

extension PrimuseMCPBridge {
    // MARK: - Search

    func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        let services = try await requireServices()
        switch request.kind {
        case .song:
            return try await searchSongs(request, services: services)
        case .album:
            return try await searchAlbums(request, services: services)
        case .artist:
            return try await searchArtists(request, services: services)
        case .playlist:
            return await searchPlaylists(request, services: services)
        case .book:
            return try await searchBooks(request, services: services)
        case .podcast:
            return await searchPodcasts(request)
        case .radio:
            return await searchRadio(request, services: services)
        case .folder:
            return try await searchFolders(request, services: services)
        }
    }

    // MARK: - Fetch

    func fetch(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
        let services = try await requireServices()
        switch request.kind {
        case .song:
            return try await fetchSong(request, services: services)
        case .album:
            return try await fetchAlbum(request, services: services)
        case .artist:
            return try await fetchArtist(request, services: services)
        case .playlist:
            return try await fetchPlaylist(request, services: services)
        case .book:
            return try await fetchBook(request, services: services)
        case .podcast:
            return try await fetchPodcast(request)
        case .radio:
            return try await fetchRadio(request, services: services)
        case .folder:
            return try await fetchFolder(request, services: services)
        }
    }

    // MARK: - Song Search (Indexed Fast Path + Pinyin/Fuzzy/Lyrics Index + Bounded Streaming)

    private func searchSongs(_ request: MCPSearchRequest, services: AppServices) async throws -> MCPSearchResponse {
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
            sourceTypes: context.sourceTypes
        )
    }

    static func executeSongSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader,
        likedIDs: Set<String>? = nil,
        playedCounts: [String: Int]? = nil,
        sourceNames: [String: String] = [:],
        sourceTypes: [String: MusicSourceType] = [:],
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

        @Sendable func sortCandidates(_ list: inout [RankedCandidate]) {
            list.sort { lhs, rhs in
                switch effectiveSort {
                case .relevance:
                    return lhs.orderRank < rhs.orderRank
                case .title:
                    let cmp = lhs.titleKey.localizedStandardCompare(rhs.titleKey)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return lhs.orderRank < rhs.orderRank
                case .dateAddedDesc:
                    if lhs.dateAdded != rhs.dateAdded { return lhs.dateAdded > rhs.dateAdded }
                    return lhs.orderRank < rhs.orderRank
                case .yearDesc:
                    if lhs.year != rhs.year { return lhs.year > rhs.year }
                    return lhs.orderRank < rhs.orderRank
                case .durationDesc:
                    if lhs.duration != rhs.duration { return lhs.duration > rhs.duration }
                    return lhs.orderRank < rhs.orderRank
                }
            }
        }

        struct ScanResult: Sendable {
            var totalMatched = 0
            var pageItems: [MCPSearchItem] = []
            var formatCounts: [String: Int] = [:]
            var genreCounts: [String: Int] = [:]
            var sourceCounts: [String: Int] = [:]
        }

        let keepBudget = min(max(offset + limit, MCPBounds.defaultPageLimit), LibraryScale.maxMaterializedRows)
        @Sendable func ingest(_ song: Song, rank: Int, into result: inout ScanResult, kept: inout [RankedCandidate]) {
            result.totalMatched += 1
            result.formatCounts[song.fileFormat.rawValue.uppercased(), default: 0] += 1
            if let g = song.genre?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
                result.genreCounts[g, default: 0] += 1
            }
            result.sourceCounts[sourceNames[song.sourceID] ?? song.sourceID, default: 0] += 1
            if effectiveSort == .relevance {
                if result.totalMatched - 1 >= offset && result.pageItems.count < limit {
                    result.pageItems.append(Self.songItem(song, detailed: detailed))
                }
                return
            }
            kept.append(RankedCandidate(
                orderRank: rank,
                titleKey: song.title,
                dateAdded: song.dateAdded.timeIntervalSinceReferenceDate,
                year: song.year ?? 0,
                duration: song.duration,
                item: Self.songItem(song, detailed: detailed)
            ))
            if kept.count > keepBudget * 2 {
                sortCandidates(&kept)
                kept.removeSubrange(keepBudget..<kept.count)
            }
        }

        let scanned: ScanResult
        if !query.isEmpty {
            // Fast indexed SQLite path first; fall back to LibrarySearchIndex for pinyin/fuzzy/lyrics.
            let songLimit = min(max((offset + limit) * 4, 480), LibraryScale.maxMaterializedRows)
            let literalSongs: [Song] = try await reader.read { catalog in
                try catalog.literalSearchMatches(
                    query: query,
                    scope: scope,
                    artistLimit: 0,
                    albumLimit: 0,
                    songLimit: songLimit
                ).songs
            }

            var filteredSongs: [Song] = []
            var seenIDs = Set<String>()
            for song in literalSongs {
                guard seenIDs.insert(song.id).inserted, matchesFilters(song) else { continue }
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
                        let song = hit.song
                        guard seenIDs.insert(song.id).inserted, matchesFilters(song) else { continue }
                        filteredSongs.append(song)
                    }
                }
            }

            var result = ScanResult()
            var kept: [RankedCandidate] = []
            kept.reserveCapacity(min(filteredSongs.count, keepBudget + 1))
            for (rank, song) in filteredSongs.enumerated() {
                ingest(song, rank: rank, into: &result, kept: &kept)
            }
            if effectiveSort != .relevance {
                sortCandidates(&kept)
                result.pageItems = Array(kept.dropFirst(offset).prefix(limit).map(\.item))
            }
            scanned = result
        } else {
            // Pure structured filter browse streams row-by-row with bounded O(K) retention.
            scanned = try await reader.read { catalog in
                var result = ScanResult()
                var kept: [RankedCandidate] = []
                kept.reserveCapacity(min(keepBudget + 1, 512))
                var rank = 0
                try catalog.forEachSong(scope) { _, song in
                    guard matchesFilters(song) else { return true }
                    ingest(song, rank: rank, into: &result, kept: &kept)
                    rank += 1
                    return true
                }
                if effectiveSort != .relevance {
                    sortCandidates(&kept)
                    result.pageItems = Array(kept.dropFirst(offset).prefix(limit).map(\.item))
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

    // MARK: - Album, Artist, Playlist, Book, Podcast, Radio, Folder Search

    private func searchAlbums(_ request: MCPSearchRequest, services: AppServices) async throws -> MCPSearchResponse {
        let reader = try await requireCatalogReader(services: services)
        return try await Self.executeAlbumSearch(request: request, reader: reader)
    }

    static func executeAlbumSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader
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

        @Sendable func sortAlbums(_ list: inout [Album]) {
            guard let sort else { return }
            switch sort {
            case .relevance, .dateAddedDesc:
                break
            case .title:
                list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            case .yearDesc:
                list.sort {
                    if ($0.year ?? 0) != ($1.year ?? 0) { return ($0.year ?? 0) > ($1.year ?? 0) }
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
            case .durationDesc:
                list.sort {
                    if $0.totalDuration != $1.totalDuration { return $0.totalDuration > $1.totalDuration }
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
            }
        }

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            if !query.isEmpty {
                let literal = try catalog.literalSearchMatches(query: query, artistLimit: 0, albumLimit: 400, songLimit: 0)
                var filtered = literal.albums.filter(matchesAlbum)
                sortAlbums(&filtered)
                let page = filtered.dropFirst(offset).prefix(limit).map(formatAlbum)
                return (filtered.count, Array(page))
            }

            let keys = (sort == .title)
                ? try catalog.albumKeysByStandardTitle()
                : try catalog.albumKeys(visibleOnly: true)
            let needsFullScan = hasFilter || sort == .yearDesc || sort == .durationDesc
            if !needsFullScan {
                let slice = Array(keys.keys.dropFirst(offset).prefix(limit))
                let albums = slice.isEmpty ? [] : try catalog.albums(keys: slice, visibleCounts: true)
                return (keys.count, albums.map(formatAlbum))
            }

            // Stream album key chunks with bounded Top-K retention so large libraries never truncate early.
            let chunkSize = 500
            let keepBudget = min(max(offset + limit, MCPBounds.defaultPageLimit), LibraryScale.maxMaterializedRows)
            var totalMatched = 0
            var kept: [Album] = []
            kept.reserveCapacity(min(keepBudget + 1, 512))
            var idx = 0
            while idx < keys.count {
                try Task.checkCancellation()
                let end = min(idx + chunkSize, keys.count)
                let batch = try catalog.albums(keys: Array(keys.keys[idx..<end]), visibleCounts: true)
                for album in batch where matchesAlbum(album) {
                    totalMatched += 1
                    if sort == .yearDesc || sort == .durationDesc || sort == .title {
                        kept.append(album)
                        if kept.count > keepBudget * 2 {
                            sortAlbums(&kept)
                            kept.removeSubrange(keepBudget..<kept.count)
                        }
                    } else if totalMatched - 1 >= offset && kept.count < limit {
                        kept.append(album)
                    }
                }
                idx = end
            }
            if sort == .yearDesc || sort == .durationDesc || sort == .title {
                sortAlbums(&kept)
                return (totalMatched, Array(kept.dropFirst(offset).prefix(limit).map(formatAlbum)))
            }
            return (totalMatched, kept.map(formatAlbum))
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    private func searchArtists(_ request: MCPSearchRequest, services: AppServices) async throws -> MCPSearchResponse {
        let reader = try await requireCatalogReader(services: services)
        return try await Self.executeArtistSearch(request: request, reader: reader)
    }

    static func executeArtistSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader
    ) async throws -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let offset = request.offset
        let limit = request.limit
        let sortByName = request.sort == .title

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            let total: Int
            let artists: [Artist]
            if !query.isEmpty {
                let literal = try catalog.literalSearchMatches(query: query, artistLimit: 200, albumLimit: 0, songLimit: 0)
                var matched = literal.artists
                if sortByName {
                    matched.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
                total = matched.count
                artists = Array(matched.dropFirst(offset).prefix(limit))
            } else {
                let keys = sortByName
                    ? try catalog.artistKeysByStandardName()
                    : try catalog.artistKeys(visibleOnly: true)
                total = keys.count
                let slice = Array(keys.keys.dropFirst(offset).prefix(limit))
                artists = slice.isEmpty ? [] : try catalog.artists(keys: slice, visibleCounts: true)
            }
            let page = artists.map { artist in
                MCPSearchItem(
                    id: artist.id,
                    kind: .artist,
                    title: artist.name,
                    subtitle: "\(artist.albumCount) albums · \(artist.songCount) tracks"
                )
            }
            return (total, page)
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    private func searchPlaylists(_ request: MCPSearchRequest, services: AppServices) async -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let offset = request.offset
        let limit = request.limit

        return await MainActor.run {
            let library = services.musicLibrary
            var all: [MCPSearchItem] = []

            for playlist in library.playlists {
                if !query.isEmpty && !playlist.name.lowercased().contains(query) { continue }
                let count = library.songCount(forPlaylist: playlist.id)
                let isMirror = MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id)
                var extra: [String: MCPJSONValue] = [
                    "is_smart": false,
                    "is_mirror": .bool(isMirror),
                    "editable": .bool(playlist.allowsManualSongMembership),
                    "song_count": .int(Int64(count)),
                ]
                if !playlist.descriptionText.isEmpty {
                    extra["description"] = .string(MCPBounds.truncateText(playlist.descriptionText, maxCharacters: 200).text)
                }
                all.append(MCPSearchItem(
                    id: playlist.id,
                    kind: .playlist,
                    title: playlist.name,
                    subtitle: isMirror ? "\(count) tracks · Server Mirror (read-only)" : "\(count) tracks",
                    extra: request.responseFormat == .detailed ? extra : nil
                ))
            }

            for smart in library.smartPlaylists {
                if !query.isEmpty && !smart.name.lowercased().contains(query) { continue }
                all.append(MCPSearchItem(
                    id: smart.id,
                    kind: .playlist,
                    title: smart.name,
                    subtitle: "Smart Playlist",
                    extra: request.responseFormat == .detailed ? ["is_smart": true, "editable": false] : nil
                ))
            }

            let page = Array(all.dropFirst(offset).prefix(limit))
            return MCPSearchResponse(totalMatched: all.count, items: page, offset: offset)
        }
    }

    private func searchBooks(_ request: MCPSearchRequest, services: AppServices) async throws -> MCPSearchResponse {
        let reader = try await requireCatalogReader(services: services)
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let offset = request.offset
        let limit = request.limit

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            let books = try catalog.spokenWordBooks(kind: .spokenWord)
            let filtered = books.filter { book in
                let title = SpokenWordNaming.title(of: book)
                return query.isEmpty || title.lowercased().contains(query)
            }
            let page = filtered.dropFirst(offset).prefix(limit).map { book in
                MCPSearchItem(
                    id: book.id,
                    kind: .book,
                    title: SpokenWordNaming.title(of: book),
                    subtitle: "\(book.items.count) chapters",
                    durationSeconds: book.totalDuration > 0 ? book.totalDuration : nil
                )
            }
            return (filtered.count, Array(page))
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    private func searchPodcasts(_ request: MCPSearchRequest) async -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let offset = request.offset
        let limit = request.limit

        return await MainActor.run {
            let store = PodcastStore.shared
            store.loadIfNeeded()
            let shows = store.shows.filter { show in
                query.isEmpty
                    || show.title.lowercased().contains(query)
                    || (show.author?.lowercased().contains(query) ?? false)
            }
            let page = shows.dropFirst(offset).prefix(limit).map { show in
                let episodeCount = store.episodes(forShowID: show.id).count
                return MCPSearchItem(
                    id: show.id,
                    kind: .podcast,
                    title: show.title,
                    subtitle: [show.author, "\(episodeCount) episodes"].compactMap { $0 }.joined(separator: " · ")
                )
            }
            return MCPSearchResponse(totalMatched: shows.count, items: Array(page), offset: offset)
        }
    }

    private func searchRadio(_ request: MCPSearchRequest, services: AppServices) async -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let offset = request.offset
        let limit = request.limit

        return await MainActor.run {
            let stations = services.radioStationsStore.stations.filter { station in
                let tags = station.tagNames ?? []
                return query.isEmpty
                    || station.name.lowercased().contains(query)
                    || (station.folderName?.lowercased().contains(query) ?? false)
                    || tags.contains(where: { $0.lowercased().contains(query) })
            }
            let page = stations.dropFirst(offset).prefix(limit).map { station in
                let tags = (station.tagNames ?? []).prefix(3).joined(separator: ", ")
                return MCPSearchItem(
                    id: station.id,
                    kind: .radio,
                    title: station.name,
                    subtitle: [station.folderName, tags.isEmpty ? nil : tags]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                )
            }
            return MCPSearchResponse(totalMatched: stations.count, items: Array(page), offset: offset)
        }
    }

    private func searchFolders(_ request: MCPSearchRequest, services: AppServices) async throws -> MCPSearchResponse {
        guard let sourceID = request.filters?.sourceID, !sourceID.isEmpty else {
            throw MCPToolError.invalidArgument(
                "Browsing kind='folder' requires filters.source_id.",
                hint: "Call get_status(sections=['sources']) to obtain a valid source_id."
            )
        }
        let reader = try await requireCatalogReader(services: services)
        let parentPath = request.filters?.parentPath
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let offset = request.offset
        let limit = request.limit

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            let children = try catalog.folderChildren(sourceID: sourceID, path: parentPath)
            let filtered = children.filter { entry in
                query.isEmpty || entry.name.lowercased().contains(query)
            }
            let page = filtered.dropFirst(offset).prefix(limit).map { entry in
                MCPSearchItem(
                    id: "\(sourceID)::\(entry.path)",
                    kind: .folder,
                    title: entry.name,
                    subtitle: "\(entry.songCount) tracks · \(entry.path)"
                )
            }
            return (filtered.count, Array(page))
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    // MARK: - Fetch Implementations

    private func fetchSong(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        let song: Song
        if request.id == "current" {
            guard let current = await MainActor.run(body: { services.playerService.currentSong }) else {
                throw MCPToolError.notFound("No track is currently loaded in the player.")
            }
            song = current
        } else {
            let reader = try await requireCatalogReader(services: services)
            guard let found = try await reader.song(id: request.id) else {
                throw MCPToolError.notFound("Song '\(request.id)' was not found.")
            }
            song = found
        }

        var lyricsPair: (String?, Bool?) = (nil, nil)
        if request.include.contains(.lyrics) {
            if let lines = await MetadataAssetStore.shared.lyrics(named: song.lyricsFileName), !lines.isEmpty {
                let rendered = lines.map { line in
                    if line.isSynchronized {
                        let mins = Int(line.timestamp) / 60
                        let secs = Int(line.timestamp) % 60
                        return String(format: "[%02d:%02d] %@", mins, secs, line.text)
                    }
                    return line.text
                }.joined(separator: "\n")
                let clipped = MCPBounds.truncateText(rendered, maxCharacters: MCPBounds.maxLyricsCharacters)
                lyricsPair = (clipped.text, clipped.truncated)
            } else if let plain = song.lyricsText, !plain.isEmpty {
                let clipped = MCPBounds.truncateText(plain, maxCharacters: MCPBounds.maxLyricsCharacters)
                lyricsPair = (clipped.text, clipped.truncated)
            }
        }

        let (metadata, similarItems) = await MainActor.run { () -> ([String: MCPJSONValue], [MCPSearchItem]?) in
            let library = services.musicLibrary
            var meta: [String: MCPJSONValue] = [
                "source_id": .string(song.sourceID),
                "format": .string(song.fileFormat.rawValue),
                "audio_badge": .string(Self.formatAudioBadge(song)),
                "duration_seconds": .double(song.duration),
                "liked": .bool(library.isLiked(songID: song.id)),
            ]
            if let artist = library.artistDisplayName(for: song) ?? song.artistName { meta["artist"] = .string(artist) }
            if let album = song.albumTitle { meta["album"] = .string(album) }
            if let albumID = song.albumID { meta["album_id"] = .string(albumID) }
            if let artistID = song.artistID { meta["artist_id"] = .string(artistID) }
            if let genre = song.genre { meta["genre"] = .string(genre) }
            if let year = song.year { meta["year"] = .int(Int64(year)) }
            if let track = song.trackNumber { meta["track_number"] = .int(Int64(track)) }
            if let disc = song.discNumber { meta["disc_number"] = .int(Int64(disc)) }
            if let sampleRate = song.sampleRate { meta["sample_rate_hz"] = .int(Int64(sampleRate)) }
            if let bitDepth = song.bitDepth { meta["bit_depth"] = .int(Int64(bitDepth)) }
            if let bitRate = song.bitRate { meta["bit_rate_kbps"] = .int(Int64(bitRate)) }

            if request.include.contains(.stats) {
                let stats = PlayHistoryStore.shared.playbackStats(forSongID: song.id)
                meta["play_count"] = .int(Int64(stats.playCount))
                if let lastPlayed = stats.lastPlayedAt {
                    meta["last_played_at"] = .string(lastPlayed.formatted(.iso8601))
                }
            }

            var similar: [MCPSearchItem]? = nil
            if request.include.contains(.similar),
               let found = MusicDiscoveryEngine.similarSongsNow(
                   to: song, in: library, history: PlayHistoryStore.shared, limit: request.limit
               ) {
                similar = found.map { Self.songItem($0.song, library: library, detailed: false) }
            }

            return (meta, similar)
        }

        let subtitle = [song.artistName, song.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return MCPFetchResponse(
            id: song.id,
            kind: .song,
            title: song.title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            metadata: metadata,
            lyrics: lyricsPair.0,
            lyricsTruncated: lyricsPair.1,
            similar: similarItems
        )
    }

    private func fetchAlbum(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        let reader = try await requireCatalogReader(services: services)
        let offset = request.offset
        let limit = request.limit
        let includeTracks = request.include.contains(.tracks)

        let payload: (album: Album, tracks: [MCPSearchItem]?, total: Int?) = try await reader.read { catalog in
            guard let album = try catalog.visibleAlbum(id: request.id) else {
                throw MCPToolError.notFound("Album '\(request.id)' was not found.")
            }
            guard includeTracks else { return (album, nil, album.songCount) }
            let rowList = try catalog.albumSongRowList(albumID: album.id)
            let slice = Array(rowList.rowids.dropFirst(offset).prefix(limit))
            let songs = try catalog.songs(rowids: slice)
            let items = songs.map { Self.songItem($0, detailed: false) }
            return (album, items, rowList.count)
        }

        var meta: [String: MCPJSONValue] = [
            "song_count": .int(Int64(payload.album.songCount)),
            "total_duration_seconds": .double(payload.album.totalDuration),
        ]
        if let artistName = payload.album.artistName { meta["artist"] = .string(artistName) }
        if let artistID = payload.album.artistID { meta["artist_id"] = .string(artistID) }
        if let year = payload.album.year { meta["year"] = .int(Int64(year)) }
        if let genre = payload.album.genre { meta["genre"] = .string(genre) }

        let nextCursor: String?
        if let total = payload.total, let tracks = payload.tracks, offset + tracks.count < total {
            nextCursor = MCPCursorCodec.encode(offset: offset + tracks.count)
        } else {
            nextCursor = nil
        }

        return MCPFetchResponse(
            id: payload.album.id,
            kind: .album,
            title: payload.album.title,
            subtitle: payload.album.artistName,
            metadata: meta,
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor
        )
    }

    private func fetchArtist(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        let reader = try await requireCatalogReader(services: services)
        let offset = request.offset
        let limit = request.limit
        let includeTracks = request.include.contains(.tracks)

        let payload: (artist: Artist, tracks: [MCPSearchItem]?, total: Int?) = try await reader.read { catalog in
            guard let artist = try catalog.visibleArtist(id: request.id) else {
                throw MCPToolError.notFound("Artist '\(request.id)' was not found.")
            }
            guard includeTracks else { return (artist, nil, artist.songCount) }
            let rowList = try catalog.artistSongRowList(artistID: artist.id)
            let slice = Array(rowList.rowids.dropFirst(offset).prefix(limit))
            let songs = try catalog.songs(rowids: slice)
            let items = songs.map { Self.songItem($0, detailed: false) }
            return (artist, items, rowList.count)
        }

        let meta: [String: MCPJSONValue] = [
            "album_count": .int(Int64(payload.artist.albumCount)),
            "song_count": .int(Int64(payload.artist.songCount)),
        ]
        let nextCursor: String?
        if let total = payload.total, let tracks = payload.tracks, offset + tracks.count < total {
            nextCursor = MCPCursorCodec.encode(offset: offset + tracks.count)
        } else {
            nextCursor = nil
        }
        return MCPFetchResponse(
            id: payload.artist.id,
            kind: .artist,
            title: payload.artist.name,
            subtitle: "\(payload.artist.albumCount) albums · \(payload.artist.songCount) tracks",
            metadata: meta,
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor
        )
    }

    private func fetchPlaylist(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        let info = await MainActor.run { () -> (title: String, description: String, isSmart: Bool, isMirror: Bool, editable: Bool)? in
            if let playlist = services.musicLibrary.playlist(id: request.id), !playlist.isDeleted {
                return (
                    playlist.name,
                    playlist.descriptionText,
                    false,
                    MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id),
                    playlist.allowsManualSongMembership
                )
            }
            if let smart = services.musicLibrary.smartPlaylists.first(where: { $0.id == request.id }) {
                return (smart.name, "", true, false, false)
            }
            return nil
        }
        guard let info else {
            throw MCPToolError.notFound("Playlist '\(request.id)' was not found.")
        }

        let memberIDs = await services.musicLibrary.playbackMemberIDs(ofPlaylistOrSmart: request.id, shuffled: false) ?? []
        var tracks: [MCPSearchItem]? = nil
        if request.include.contains(.tracks) {
            let pageIDs = Array(memberIDs.dropFirst(request.offset).prefix(request.limit))
            if !pageIDs.isEmpty {
                let reader = try await requireCatalogReader(services: services)
                let songsByID = try await reader.songsByID(pageIDs, visibility: .includingDisabledSources)
                tracks = pageIDs.compactMap { songsByID[$0] }.map { Self.songItem($0, detailed: false) }
            } else {
                tracks = []
            }
        }

        let nextCursor = (tracks != nil && request.offset + (tracks?.count ?? 0) < memberIDs.count)
            ? MCPCursorCodec.encode(offset: request.offset + (tracks?.count ?? 0))
            : nil

        var meta: [String: MCPJSONValue] = [
            "song_count": .int(Int64(memberIDs.count)),
            "is_smart": .bool(info.isSmart),
            "is_mirror": .bool(info.isMirror),
            "editable": .bool(info.editable),
        ]
        if !info.description.isEmpty {
            meta["description"] = .string(MCPBounds.truncateText(info.description, maxCharacters: MCPBounds.maxDescriptionCharacters).text)
        }

        return MCPFetchResponse(
            id: request.id,
            kind: .playlist,
            title: info.title,
            subtitle: "\(memberIDs.count) tracks",
            metadata: meta,
            tracks: tracks,
            tracksTotal: memberIDs.count,
            tracksNextCursor: nextCursor
        )
    }

    private func fetchBook(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        let reader = try await requireCatalogReader(services: services)
        let offset = request.offset
        let limit = request.limit
        let includeTracks = request.include.contains(.tracks)

        let payload: (title: String, total: Int, tracks: [MCPSearchItem]?) = try await reader.read { catalog in
            let books = try catalog.spokenWordBooks(kind: .spokenWord)
            guard let book = books.first(where: { $0.id == request.id }) else {
                throw MCPToolError.notFound("Audiobook '\(request.id)' was not found.")
            }
            let title = SpokenWordNaming.title(of: book)
            guard includeTracks else { return (title, book.items.count, nil) }
            let rowList = try catalog.bookRowList(bookID: book.id)
            let slice = Array(rowList.rowids.dropFirst(offset).prefix(limit))
            let songs = try catalog.songs(rowids: slice)
            return (title, rowList.count, songs.map { Self.songItem($0, detailed: false) })
        }

        let nextCursor = (payload.tracks != nil && offset + (payload.tracks?.count ?? 0) < payload.total)
            ? MCPCursorCodec.encode(offset: offset + (payload.tracks?.count ?? 0))
            : nil

        return MCPFetchResponse(
            id: request.id,
            kind: .book,
            title: payload.title,
            subtitle: "\(payload.total) chapters",
            metadata: ["chapter_count": .int(Int64(payload.total))],
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor
        )
    }

    private func fetchPodcast(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
        try await MainActor.run {
            let store = PodcastStore.shared
            store.loadIfNeeded()
            if let show = store.show(id: request.id) {
                let episodes = store.episodes(forShowID: show.id)
                let page: [MCPSearchItem]? = request.include.contains(.tracks)
                    ? Array(episodes.dropFirst(request.offset).prefix(request.limit)).map { ep in
                        MCPSearchItem(id: ep.id, kind: .podcast, title: ep.title, subtitle: show.title, durationSeconds: ep.duration)
                    }
                    : nil
                var meta: [String: MCPJSONValue] = ["episode_count": .int(Int64(episodes.count))]
                if let author = show.author { meta["author"] = .string(author) }
                if let desc = show.summary, !desc.isEmpty {
                    meta["description"] = .string(MCPBounds.truncateText(desc, maxCharacters: MCPBounds.maxDescriptionCharacters).text)
                }
                let nextCursor = (page != nil && request.offset + (page?.count ?? 0) < episodes.count)
                    ? MCPCursorCodec.encode(offset: request.offset + (page?.count ?? 0))
                    : nil
                return MCPFetchResponse(
                    id: show.id,
                    kind: .podcast,
                    title: show.title,
                    subtitle: show.author,
                    metadata: meta,
                    tracks: page,
                    tracksTotal: episodes.count,
                    tracksNextCursor: nextCursor
                )
            }
            if let found = store.episode(id: request.id) {
                let state = store.state(for: found.episode)
                var meta: [String: MCPJSONValue] = [
                    "show_id": .string(found.show.id),
                    "show_title": .string(found.show.title),
                    "position_seconds": .double(state.position ?? 0),
                    "played": .bool(state.isFinished),
                ]
                if let notes = found.episode.showNotes ?? found.episode.subtitle, !notes.isEmpty {
                    meta["description"] = .string(MCPBounds.truncateText(notes, maxCharacters: MCPBounds.maxDescriptionCharacters).text)
                }
                return MCPFetchResponse(
                    id: found.episode.id,
                    kind: .podcast,
                    title: found.episode.title,
                    subtitle: found.show.title,
                    metadata: meta
                )
            }
            throw MCPToolError.notFound("Podcast show or episode '\(request.id)' was not found.")
        }
    }

    private func fetchRadio(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        try await MainActor.run {
            guard let station = services.radioStationsStore.station(id: request.id) else {
                throw MCPToolError.notFound("Radio station '\(request.id)' was not found.")
            }
            var meta: [String: MCPJSONValue] = [
                "tags": .array((station.tagNames ?? []).map { .string($0) }),
                "stream_format": .string(station.streamFormat.rawValue),
            ]
            if let folder = station.folderName { meta["folder"] = .string(folder) }
            if let bitrate = station.bitRate { meta["bitrate_kbps"] = .int(Int64(bitrate)) }
            return MCPFetchResponse(
                id: station.id,
                kind: .radio,
                title: station.name,
                subtitle: station.folderName ?? station.sourceName,
                metadata: meta
            )
        }
    }

    private func fetchFolder(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        let parts = request.id.split(separator: "::", maxSplits: 1)
        guard parts.count == 2 else {
            throw MCPToolError.invalidArgument("Folder ID must have format '<source_id>::<path>' from search(kind='folder').")
        }
        let sourceID = String(parts[0])
        let path = String(parts[1])
        let reader = try await requireCatalogReader(services: services)
        let offset = request.offset
        let limit = request.limit

        let payload: (total: Int, tracks: [MCPSearchItem]) = try await reader.read { catalog in
            let rowList = try catalog.rowList(sourceID: sourceID, directory: path, recursive: false)
            let slice = Array(rowList.rowids.dropFirst(offset).prefix(limit))
            let songs = try catalog.songs(rowids: slice)
            return (rowList.count, songs.map { Self.songItem($0, detailed: false) })
        }
        let nextCursor = (offset + payload.tracks.count < payload.total)
            ? MCPCursorCodec.encode(offset: offset + payload.tracks.count)
            : nil
        return MCPFetchResponse(
            id: request.id,
            kind: .folder,
            title: (path as NSString).lastPathComponent,
            subtitle: path,
            metadata: ["source_id": .string(sourceID), "path": .string(path)],
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor
        )
    }

    // MARK: - Facet Helpers

    private static func topFacets(_ counts: [String: Int], limit: Int) -> [MCPFacetCount] {
        counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        .prefix(limit)
        .map { MCPFacetCount(value: $0.key, count: $0.value) }
    }
}
