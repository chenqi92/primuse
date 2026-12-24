import Foundation
import PrimuseKit

private struct MediaServerSearchedAlbumItem: Decodable {
    let id: String
    let name: String
    let albumArtist: String?
    let albumArtists: [MediaServerArtistItem]?
    let artists: [String]?
    let productionYear: Int?
    let dateCreated: Date?
    let childCount: Int?
    let recursiveItemCount: Int?
    let imageTags: [String: String]?
    let primaryImageTag: String?
    let parentId: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case itemId = "ItemId"
        case name = "Name"
        case albumArtist = "AlbumArtist"
        case albumArtists = "AlbumArtists"
        case artists = "Artists"
        case productionYear = "ProductionYear"
        case dateCreated = "DateCreated"
        case childCount = "ChildCount"
        case recursiveItemCount = "RecursiveItemCount"
        case imageTags = "ImageTags"
        case primaryImageTag = "PrimaryImageTag"
        case parentId = "ParentId"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let resolvedID = MediaServerFlexibleJSON.stringID(container, forKey: .id)
            ?? MediaServerFlexibleJSON.stringID(container, forKey: .itemId) else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing album Id")
            )
        }
        id = resolvedID
        name = MediaServerFlexibleJSON.string(container, forKey: .name)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? resolvedID
        albumArtist = MediaServerFlexibleJSON.string(container, forKey: .albumArtist)
        albumArtists = MediaServerFlexibleJSON.lossyElements(container, forKey: .albumArtists, as: MediaServerArtistItem.self)
        if let list = try? container.decodeIfPresent([String].self, forKey: .artists) {
            artists = list
        } else if let single = MediaServerFlexibleJSON.string(container, forKey: .artists) {
            artists = [single]
        } else {
            artists = nil
        }
        productionYear = MediaServerFlexibleJSON.int(container, forKey: .productionYear)
        dateCreated = MediaServerFlexibleJSON.date(container, forKey: .dateCreated)
        childCount = MediaServerFlexibleJSON.int(container, forKey: .childCount)
        recursiveItemCount = MediaServerFlexibleJSON.int(container, forKey: .recursiveItemCount)
        imageTags = try? container.decodeIfPresent([String: String].self, forKey: .imageTags)
        primaryImageTag = MediaServerFlexibleJSON.string(container, forKey: .primaryImageTag)
        parentId = MediaServerFlexibleJSON.stringID(container, forKey: .parentId)
    }
}

private struct MediaServerSearchedAlbumResponse: Decodable {
    let items: [MediaServerSearchedAlbumItem]

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case searchHints = "SearchHints"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let primary = MediaServerFlexibleJSON.lossyElements(container, forKey: .items, as: MediaServerSearchedAlbumItem.self)
        if !primary.isEmpty {
            items = primary
        } else {
            items = MediaServerFlexibleJSON.lossyElements(container, forKey: .searchHints, as: MediaServerSearchedAlbumItem.self)
        }
    }
}

/// Emby / Jellyfin `/Search/Hints` 返回的轻量条目。Emby 的第三方在线音乐插件
/// (`ISearchProvider`)以及部分在线转 Emby 桥接源只挂在 `/Search/Hints` 上。
private struct MediaServerSearchHintItem: Decodable {
    let id: String
    let name: String
    let type: String?
    let mediaType: String?
    let album: String?
    let albumId: String?
    let albumArtist: String?
    let artists: [String]?
    let runTimeTicks: Int?
    let productionYear: Int?
    let indexNumber: Int?
    let parentIndexNumber: Int?
    let songCount: Int?
    let primaryImageTag: String?
    let path: String?

    enum CodingKeys: String, CodingKey {
        case itemId = "ItemId"
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case mediaType = "MediaType"
        case album = "Album"
        case albumId = "AlbumId"
        case albumArtist = "AlbumArtist"
        case artists = "Artists"
        case runTimeTicks = "RunTimeTicks"
        case productionYear = "ProductionYear"
        case indexNumber = "IndexNumber"
        case parentIndexNumber = "ParentIndexNumber"
        case childCount = "ChildCount"
        case songCount = "SongCount"
        case primaryImageTag = "PrimaryImageTag"
        case path = "Path"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let resolvedID = MediaServerFlexibleJSON.stringID(c, forKey: .itemId)
            ?? MediaServerFlexibleJSON.stringID(c, forKey: .id) else {
            throw DecodingError.keyNotFound(
                CodingKeys.itemId,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing SearchHint ItemId/Id")
            )
        }
        id = resolvedID
        name = MediaServerFlexibleJSON.string(c, forKey: .name) ?? resolvedID
        type = MediaServerFlexibleJSON.string(c, forKey: .type)
        mediaType = MediaServerFlexibleJSON.string(c, forKey: .mediaType)
        album = MediaServerFlexibleJSON.string(c, forKey: .album)
        albumId = MediaServerFlexibleJSON.stringID(c, forKey: .albumId)
        albumArtist = MediaServerFlexibleJSON.string(c, forKey: .albumArtist)
        if let list = try? c.decodeIfPresent([String].self, forKey: .artists) {
            artists = list
        } else if let single = MediaServerFlexibleJSON.string(c, forKey: .artists) {
            artists = [single]
        } else {
            artists = nil
        }
        runTimeTicks = MediaServerFlexibleJSON.int(c, forKey: .runTimeTicks)
        productionYear = MediaServerFlexibleJSON.int(c, forKey: .productionYear)
        indexNumber = MediaServerFlexibleJSON.int(c, forKey: .indexNumber)
        parentIndexNumber = MediaServerFlexibleJSON.int(c, forKey: .parentIndexNumber)
        songCount = MediaServerFlexibleJSON.int(c, forKey: .childCount)
            ?? MediaServerFlexibleJSON.int(c, forKey: .songCount)
        primaryImageTag = MediaServerFlexibleJSON.string(c, forKey: .primaryImageTag)
        path = MediaServerFlexibleJSON.string(c, forKey: .path)
    }

    var isAlbumHint: Bool {
        guard let normalized = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return normalized == "musicalbum" || normalized == "album"
    }

    var isAudioHint: Bool {
        if let normalized = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !normalized.isEmpty {
            return normalized == "audio" || normalized == "song" || normalized == "track"
        }
        if let media = mediaType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !media.isEmpty {
            return media == "audio"
        }
        return true
    }
}

private struct MediaServerSearchHintsResponse: Decodable {
    let searchHints: [MediaServerSearchHintItem]

    enum CodingKeys: String, CodingKey {
        case searchHints = "SearchHints"
        case items = "Items"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let hints = MediaServerFlexibleJSON.lossyElements(c, forKey: .searchHints, as: MediaServerSearchHintItem.self)
        if !hints.isEmpty {
            searchHints = hints
        } else {
            searchHints = MediaServerFlexibleJSON.lossyElements(c, forKey: .items, as: MediaServerSearchHintItem.self)
        }
    }
}

extension MediaServerSource: ServerAlbumSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        let payload = try await searchServerCatalog(
            query: query,
            songLimit: limit,
            albumLimit: 0
        )
        return payload.songs
    }

    func searchServerCatalog(
        query: String,
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else {
            return ServerCatalogSearchPayload()
        }
        let cappedSongs = max(1, min(songLimit, 500))
        let cappedAlbums = max(0, min(albumLimit, 100))
        try await connect()

        let available = (try? await fetchLibraries()) ?? []
        let libraries = preferredLibraries(from: available)
            .filter { $0.contentKind != .audiobooks }

        switch kind {
        case .jellyfin, .emby:
            return try await searchJellyfinOrEmbyCatalog(
                query: trimmed,
                libraries: libraries,
                songLimit: cappedSongs,
                albumLimit: cappedAlbums
            )
        case .plex:
            guard !libraries.isEmpty else { return ServerCatalogSearchPayload() }
            let songs = try await searchPlexSongs(query: trimmed, libraries: libraries, limit: cappedSongs)
            return ServerCatalogSearchPayload(songs: songs)
        }
    }

    func fetchServerAlbumSongs(albumID: String) async throws -> ServerCatalogSearchPayload {
        let trimmedID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return ServerCatalogSearchPayload() }
        try await connect()

        let songs = switch kind {
        case .jellyfin, .emby:
            try await fetchJellyfinOrEmbyAlbumSongs(albumID: trimmedID)
        case .plex:
            try await fetchPlexAlbumSongs(albumID: trimmedID)
        }
        return ServerCatalogSearchPayload(songs: songs)
    }

    private var primarySearchTermQueryName: String {
        kind == .emby ? "SearchTerm" : "searchTerm"
    }

    private var secondarySearchTermQueryName: String {
        kind == .emby ? "searchTerm" : "SearchTerm"
    }

    private func searchJellyfinOrEmbyCatalog(
        query: String,
        libraries: [Library],
        songLimit: Int,
        albumLimit: Int
    ) async throws -> ServerCatalogSearchPayload {
        guard let userID else { throw SourceError.authenticationFailed }
        let hasExclusions = !excludedLibraryIDs.isEmpty
        let fallbackLibrary = libraries.first ?? Self.syntheticCollectionLibrary
        var songs: [Song] = []
        var seenItemIDs = Set<String>()
        var lastError: Error?

        // 未设置排除库时直接从用户根路径检索：既能一次覆盖所有音乐库，也不会因为本地收藏视图
        // 命中了 1 首已入库歌曲就跳过无 ParentId 的在线桥接曲目。
        if !hasExclusions {
            try Task.checkCancellation()
            do {
                let rootItems = try await queryJellyfinOrEmbyAudioSearch(
                    userID: userID,
                    query: query,
                    parentID: nil,
                    limit: songLimit
                )
                appendSearchedSongs(rootItems, library: fallbackLibrary, limit: songLimit, into: &songs, seen: &seenItemIDs)
            } catch is CancellationError {
                throw CancellationError()
            } catch SourceError.authenticationFailed {
                throw SourceError.authenticationFailed
            } catch {
                lastError = error
            }
        }

        if hasExclusions || songs.isEmpty {
            for library in libraries {
                try Task.checkCancellation()
                let remaining = songLimit - songs.count
                guard remaining > 0 else { break }
                do {
                    let items = try await queryJellyfinOrEmbyAudioSearch(
                        userID: userID,
                        query: query,
                        parentID: library.id,
                        limit: remaining
                    )
                    appendSearchedSongs(items, library: library, limit: songLimit, into: &songs, seen: &seenItemIDs)
                } catch is CancellationError {
                    throw CancellationError()
                } catch SourceError.authenticationFailed {
                    throw SourceError.authenticationFailed
                } catch {
                    lastError = error
                }
            }
        }

        // 有排除库但库内未填满（尤其在线转 Emby 桥接源把在线结果挂在无 ParentId 根上）时，补查根路径并过滤已排除库。
        if hasExclusions, (kind == .emby || songs.isEmpty), songs.count < songLimit {
            try Task.checkCancellation()
            if let rootItems = try? await queryJellyfinOrEmbyAudioSearch(
                userID: userID,
                query: query,
                parentID: nil,
                limit: songLimit - songs.count
            ) {
                let filtered = rootItems.filter { item in
                    guard let parent = item.parentId else { return true }
                    return !excludedLibraryIDs.contains(parent)
                }
                appendSearchedSongs(filtered, library: fallbackLibrary, limit: songLimit, into: &songs, seen: &seenItemIDs)
            }
        }

        let requestedAlbumLimit = max(albumLimit, songs.isEmpty ? 2 : 0)
        var albums: [ServerCatalogSearchPayload.AlbumCandidate] = []
        var seenAlbumIDs = Set<String>()
        if requestedAlbumLimit > 0 {
            albums = await searchJellyfinOrEmbyAlbums(
                userID: userID,
                query: query,
                libraries: libraries,
                hasExclusions: hasExclusions,
                limit: requestedAlbumLimit,
                seenIDs: &seenAlbumIDs
            )
        }

        // Emby 在线搜索插件(`ISearchProvider`)与部分在线桥接服务仅在 `/Search/Hints` 返回在线曲目与专辑；
        // 即便 `/Items` 已返回少量本地收藏命中，在 Emby 上仍补查一次 `/Search/Hints` 合并未入库在线结果。
        if (kind == .emby && (songs.count < songLimit || albums.count < requestedAlbumLimit))
            || (songs.isEmpty && albums.isEmpty) {
            try Task.checkCancellation()
            await mergeSearchHintsIfAvailable(
                userID: userID,
                query: query,
                fallbackLibrary: fallbackLibrary,
                songLimit: songLimit,
                albumLimit: requestedAlbumLimit,
                songs: &songs,
                seenItemIDs: &seenItemIDs,
                albums: &albums,
                seenAlbumIDs: &seenAlbumIDs
            )
        }

        if songs.isEmpty, !albums.isEmpty {
            for candidate in albums.prefix(2) {
                try Task.checkCancellation()
                guard songs.count < songLimit else { break }
                if let albumTracks = try? await fetchJellyfinOrEmbyAlbumSongs(albumID: candidate.albumID) {
                    for track in albumTracks {
                        let rawID = track.filePath
                        guard seenItemIDs.insert(rawID).inserted else { continue }
                        songs.append(track)
                        if songs.count >= songLimit { break }
                    }
                }
            }
        }

        if songs.isEmpty, albums.isEmpty, let lastError {
            throw lastError
        }

        let returnedAlbums = albumLimit > 0 ? Array(albums.prefix(albumLimit)) : []
        return ServerCatalogSearchPayload(songs: songs, albums: returnedAlbums)
    }

    private func queryJellyfinOrEmbyAudioSearch(
        userID: String,
        query: String,
        parentID: String?,
        limit: Int
    ) async throws -> [AudioItem] {
        // 1. 标准 `/Users/{userID}/Items`（含完整元数据字段）
        var lastFailure: Error?
        for termKey in [primarySearchTermQueryName, secondarySearchTermQueryName] {
            do {
                let items = try await performAudioSearchRequest(
                    path: "/Users/\(userID)/Items",
                    userIDQuery: nil,
                    termKey: termKey,
                    query: query,
                    parentID: parentID,
                    includeFields: true,
                    limit: limit
                )
                if !items.isEmpty { return items }
            } catch is CancellationError {
                throw CancellationError()
            } catch SourceError.authenticationFailed {
                throw SourceError.authenticationFailed
            } catch {
                lastFailure = error
                // 某些非典型桥接端不支持完整 `Fields` 参数列表，退回精简参数重试。
                if let minimal = try? await performAudioSearchRequest(
                    path: "/Users/\(userID)/Items",
                    userIDQuery: nil,
                    termKey: termKey,
                    query: query,
                    parentID: parentID,
                    includeFields: false,
                    limit: limit
                ), !minimal.isEmpty {
                    return minimal
                }
            }
            // Jellyfin 标准服务端大小写无关，首次为空无须换大小写重查；Emby 桥接端常区分大小写。
            if kind == .jellyfin, lastFailure == nil { break }
        }

        // 2. 顶层 `/Items?UserId=...` 兜底（部分轻量 Emby/Jellyfin 桥接只注册顶层 `/Items` 搜索路由）
        if parentID == nil || lastFailure != nil {
            for termKey in [primarySearchTermQueryName, secondarySearchTermQueryName] {
                if let topLevel = try? await performAudioSearchRequest(
                    path: "/Items",
                    userIDQuery: userID,
                    termKey: termKey,
                    query: query,
                    parentID: parentID,
                    includeFields: false,
                    limit: limit
                ), !topLevel.isEmpty {
                    return topLevel
                }
                if kind == .jellyfin { break }
            }
        }

        if let lastFailure {
            throw lastFailure
        }
        return []
    }

    private func performAudioSearchRequest(
        path: String,
        userIDQuery: String?,
        termKey: String,
        query: String,
        parentID: String?,
        includeFields: Bool,
        limit: Int
    ) async throws -> [AudioItem] {
        var queryItems: [URLQueryItem] = []
        if let userIDQuery, !userIDQuery.isEmpty {
            queryItems.append(URLQueryItem(name: "UserId", value: userIDQuery))
        }
        if let parentID, !parentID.isEmpty {
            queryItems.append(URLQueryItem(name: "ParentId", value: parentID))
        }
        queryItems.append(contentsOf: [
            URLQueryItem(name: "IncludeItemTypes", value: "Audio"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: termKey, value: query),
        ])
        if includeFields {
            queryItems.append(URLQueryItem(name: "Fields", value: Self.catalogItemFields))
            queryItems.append(URLQueryItem(name: "EnableUserData", value: "true"))
        }
        queryItems.append(URLQueryItem(name: "Limit", value: String(limit)))
        let data = try await performRequest(path: path, queryItems: queryItems)
        return try decoder.decode(ItemResponse.self, from: data).items
    }

    private func appendSearchedSongs(
        _ items: [AudioItem],
        library: Library,
        limit: Int,
        into songs: inout [Song],
        seen: inout Set<String>
    ) {
        let now = Date()
        for item in items {
            guard !item.id.isEmpty, seen.insert(item.id).inserted else { continue }
            if kind == .emby {
                embyLyricsProbedItemIDs.insert(item.id)
                embyLyricsStreams[item.id] = item.embyLyricsStream
            }
            songs.append(buildSong(from: item, dateAddedFallback: now, library: library))
            if songs.count >= limit { break }
        }
    }

    private func searchJellyfinOrEmbyAlbums(
        userID: String,
        query: String,
        libraries: [Library],
        hasExclusions: Bool,
        limit: Int,
        seenIDs: inout Set<String>
    ) async -> [ServerCatalogSearchPayload.AlbumCandidate] {
        var candidates: [ServerCatalogSearchPayload.AlbumCandidate] = []

        if !hasExclusions {
            await collectSearchedJellyfinOrEmbyAlbums(
                userID: userID,
                query: query,
                parentID: nil,
                limit: limit,
                into: &candidates,
                seenIDs: &seenIDs
            )
        }

        if hasExclusions || candidates.isEmpty {
            for library in libraries {
                if Task.isCancelled || candidates.count >= limit { break }
                await collectSearchedJellyfinOrEmbyAlbums(
                    userID: userID,
                    query: query,
                    parentID: library.id,
                    limit: limit,
                    into: &candidates,
                    seenIDs: &seenIDs
                )
            }
        }

        if hasExclusions, (kind == .emby || candidates.isEmpty), candidates.count < limit, !Task.isCancelled {
            await collectSearchedJellyfinOrEmbyAlbums(
                userID: userID,
                query: query,
                parentID: nil,
                limit: limit,
                excludesHiddenParents: true,
                into: &candidates,
                seenIDs: &seenIDs
            )
        }
        return candidates
    }

    private func collectSearchedJellyfinOrEmbyAlbums(
        userID: String,
        query: String,
        parentID: String?,
        limit: Int,
        excludesHiddenParents: Bool = false,
        into candidates: inout [ServerCatalogSearchPayload.AlbumCandidate],
        seenIDs: inout Set<String>
    ) async {
        let remaining = limit - candidates.count
        guard remaining > 0 else { return }

        let attempts: [(path: String, userIDQuery: String?, termKey: String)] = kind == .emby
            ? [
                ("/Users/\(userID)/Items", nil, "SearchTerm"),
                ("/Users/\(userID)/Items", nil, "searchTerm"),
                ("/Items", userID, "SearchTerm"),
            ]
            : [
                ("/Users/\(userID)/Items", nil, "searchTerm"),
                ("/Items", userID, "searchTerm"),
            ]

        for attempt in attempts {
            if Task.isCancelled || candidates.count >= limit { break }
            var queryItems: [URLQueryItem] = []
            if let userIDQuery = attempt.userIDQuery {
                queryItems.append(URLQueryItem(name: "UserId", value: userIDQuery))
            }
            if let parentID, !parentID.isEmpty {
                queryItems.append(URLQueryItem(name: "ParentId", value: parentID))
            }
            queryItems.append(contentsOf: [
                URLQueryItem(name: "IncludeItemTypes", value: "MusicAlbum"),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: attempt.termKey, value: query),
                URLQueryItem(name: "Fields", value: "AlbumArtist,AlbumArtists,Artists,ProductionYear,DateCreated,ChildCount,RecursiveItemCount,ImageTags,ParentId"),
                URLQueryItem(name: "Limit", value: String(limit - candidates.count)),
            ])
            guard let data = try? await performRequest(path: attempt.path, queryItems: queryItems),
                  let response = try? decoder.decode(MediaServerSearchedAlbumResponse.self, from: data),
                  !response.items.isEmpty else {
                continue
            }
            let before = candidates.count
            for item in response.items where !item.id.isEmpty {
                if excludesHiddenParents, let itemParent = item.parentId, excludedLibraryIDs.contains(itemParent) {
                    continue
                }
                guard seenIDs.insert(item.id).inserted else { continue }
                let title = MediaMetadataTextRepair.repaired(item.name) ?? item.name
                let artist = MediaMetadataTextRepair.repaired(item.albumArtist)
                    ?? item.albumArtists?.lazy.compactMap { MediaMetadataTextRepair.repaired($0.name) }.first
                    ?? item.artists?.lazy.compactMap(MediaMetadataTextRepair.repaired).first
                let year = item.productionYear ?? item.dateCreated.map { Calendar.current.component(.year, from: $0) }
                let count = item.childCount ?? item.recursiveItemCount
                let primaryTag = item.imageTags?["Primary"] ?? item.primaryImageTag
                let coverURL = searchedAlbumCoverArtURL(albumID: item.id, primaryTag: primaryTag)
                candidates.append(
                    ServerCatalogSearchPayload.AlbumCandidate(
                        albumID: item.id,
                        title: title.isEmpty ? item.id : title,
                        artistName: artist,
                        year: year,
                        songCount: count.flatMap { $0 > 0 ? $0 : nil },
                        coverArtReference: coverURL?.absoluteString
                    )
                )
                if candidates.count >= limit { break }
            }
            if candidates.count > before { break }
        }
    }

    private func mergeSearchHintsIfAvailable(
        userID: String,
        query: String,
        fallbackLibrary: Library,
        songLimit: Int,
        albumLimit: Int,
        songs: inout [Song],
        seenItemIDs: inout Set<String>,
        albums: inout [ServerCatalogSearchPayload.AlbumCandidate],
        seenAlbumIDs: inout Set<String>
    ) async {
        let hintLimit = max(songLimit + albumLimit, 25)
        let termKeys = kind == .emby ? ["SearchTerm", "searchTerm"] : ["searchTerm"]
        var decodedHints: [MediaServerSearchHintItem] = []

        for termKey in termKeys {
            if Task.isCancelled { return }
            let queryItems = [
                URLQueryItem(name: termKey, value: query),
                URLQueryItem(name: "UserId", value: userID),
                URLQueryItem(name: "IncludeItemTypes", value: "Audio,MusicAlbum"),
                URLQueryItem(name: "Limit", value: String(hintLimit)),
            ]
            if let data = try? await performRequest(path: "/Search/Hints", queryItems: queryItems),
               let response = try? decoder.decode(MediaServerSearchHintsResponse.self, from: data),
               !response.searchHints.isEmpty {
                decodedHints = response.searchHints
                break
            }
        }
        guard !decodedHints.isEmpty else { return }

        let now = Date()
        for hint in decodedHints {
            if hint.isAlbumHint {
                guard albumLimit > 0, albums.count < albumLimit,
                      !hint.id.isEmpty, seenAlbumIDs.insert(hint.id).inserted else { continue }
                let title = MediaMetadataTextRepair.repaired(hint.name) ?? hint.name
                let artist = MediaMetadataTextRepair.repaired(hint.albumArtist)
                    ?? hint.artists?.lazy.compactMap(MediaMetadataTextRepair.repaired).first
                let coverURL = searchedAlbumCoverArtURL(albumID: hint.id, primaryTag: hint.primaryImageTag)
                albums.append(
                    ServerCatalogSearchPayload.AlbumCandidate(
                        albumID: hint.id,
                        title: title.isEmpty ? hint.id : title,
                        artistName: artist,
                        year: hint.productionYear,
                        songCount: hint.songCount.flatMap { $0 > 0 ? $0 : nil },
                        coverArtReference: coverURL?.absoluteString
                    )
                )
            } else if hint.isAudioHint {
                guard songs.count < songLimit,
                      !hint.id.isEmpty, seenItemIDs.insert(hint.id).inserted else { continue }
                songs.append(buildSongFromSearchHint(hint, dateAddedFallback: now, library: fallbackLibrary))
            }
        }
    }

    private func buildSongFromSearchHint(
        _ hint: MediaServerSearchHintItem,
        dateAddedFallback: Date,
        library: Library
    ) -> Song {
        let ext: String
        if let rawPath = hint.path {
            let candidate = URL(fileURLWithPath: rawPath).pathExtension.lowercased()
            ext = PrimuseConstants.supportedAudioExtensions.contains(candidate) ? candidate : "mp3"
        } else {
            ext = "mp3"
        }
        let format = AudioFormat.from(fileExtension: ext) ?? .mp3
        let relativePath = "/items/\(hint.id).\(ext)"
        let songID = hash("\(sourceID):\(relativePath)")
        let title = MediaMetadataTextRepair.repaired(hint.name) ?? hint.name
        let artistList = (hint.artists ?? []).compactMap(MediaMetadataTextRepair.repaired)
        let explicitAlbumArtist = MediaMetadataTextRepair.repaired(hint.albumArtist)
        let artist = artistList.isEmpty ? explicitAlbumArtist : artistList.joined(separator: "; ")
        let album = MediaMetadataTextRepair.repaired(hint.album)
        let albumID = album == nil ? nil : hint.albumId
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: explicitAlbumArtist,
            trackArtistName: artist
        )
        let duration = Double(hint.runTimeTicks ?? 0) / 10_000_000
        let coverURL: URL?
        if let tag = hint.primaryImageTag, !tag.isEmpty {
            coverURL = searchedAlbumCoverArtURL(albumID: hint.id, primaryTag: tag)
        } else if let albumID, !albumID.isEmpty {
            coverURL = searchedAlbumCoverArtURL(albumID: albumID, primaryTag: nil)
        } else {
            coverURL = nil
        }

        return Song(
            id: songID,
            title: title.isEmpty ? hint.id : title,
            albumID: albumID,
            albumTitle: album,
            artistName: artist,
            sourceArtistNames: artistList.isEmpty ? nil : artistList,
            albumArtistName: albumArtist,
            trackNumber: hint.indexNumber,
            discNumber: hint.parentIndexNumber,
            duration: duration,
            fileFormat: format,
            filePath: relativePath,
            sourceID: sourceID,
            fileSize: 0,
            year: hint.productionYear,
            dateAdded: dateAddedFallback,
            coverArtFileName: coverURL?.absoluteString,
            serverLibraryID: library.id.isEmpty ? nil : library.id,
            serverCatalogAlbum: albumID.map { ServerCatalogAlbumReference(id: $0, taggedArtist: explicitAlbumArtist) },
            isExternal: ExternalProgressiveStreamPolicy.isRemoteStreamPath(hint.path) ? true : nil,
            serverFilePath: SongPathPresentationPolicy.providerPath(hint.path)
        )
    }

    private func searchedAlbumCoverArtURL(albumID: String, primaryTag: String?) -> URL? {
        guard accessToken != nil else { return nil }
        var query: [URLQueryItem] = [
            URLQueryItem(name: "maxWidth", value: "480"),
            URLQueryItem(name: "format", value: "png"),
        ]
        if let primaryTag, !primaryTag.isEmpty {
            query.append(URLQueryItem(name: "tag", value: primaryTag))
        }
        query.append(contentsOf: tokenQueryItems)
        return buildURL(path: "/Items/\(albumID)/Images/Primary", queryItems: query)
    }

    private func fetchJellyfinOrEmbyAlbumSongs(albumID: String) async throws -> [Song] {
        guard let userID else { throw SourceError.authenticationFailed }
        var items = try await queryAlbumAudioItems(path: "/Users/\(userID)/Items", userIDQuery: nil, filterKey: "ParentId", albumID: albumID, sorted: true)
        if items.isEmpty {
            items = try await queryAlbumAudioItems(path: "/Users/\(userID)/Items", userIDQuery: nil, filterKey: "AlbumIds", albumID: albumID, sorted: false)
        }
        if items.isEmpty {
            items = try await queryAlbumAudioItems(path: "/Items", userIDQuery: userID, filterKey: "ParentId", albumID: albumID, sorted: false)
        }
        if items.isEmpty {
            items = try await queryAlbumAudioItems(path: "/Items", userIDQuery: userID, filterKey: "AlbumIds", albumID: albumID, sorted: false)
        }
        guard !items.isEmpty else { return [] }
        let fallbackLibrary = Self.syntheticCollectionLibrary
        let now = Date()
        var seen = Set<String>()
        let unsorted = items.compactMap { item -> Song? in
            guard !item.id.isEmpty, seen.insert(item.id).inserted else { return nil }
            if kind == .emby {
                embyLyricsProbedItemIDs.insert(item.id)
                embyLyricsStreams[item.id] = item.embyLyricsStream
            }
            return buildSong(from: item, dateAddedFallback: now, library: fallbackLibrary)
        }
        return unsorted.enumerated().sorted { lhs, rhs in
            let lDisc = lhs.element.discNumber ?? 1
            let rDisc = rhs.element.discNumber ?? 1
            if lDisc != rDisc { return lDisc < rDisc }
            let lTrack = lhs.element.trackNumber ?? Int.max
            let rTrack = rhs.element.trackNumber ?? Int.max
            if lTrack != rTrack { return lTrack < rTrack }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func queryAlbumAudioItems(
        path: String,
        userIDQuery: String?,
        filterKey: String,
        albumID: String,
        sorted: Bool
    ) async throws -> [AudioItem] {
        var queryItems: [URLQueryItem] = []
        if let userIDQuery, !userIDQuery.isEmpty {
            queryItems.append(URLQueryItem(name: "UserId", value: userIDQuery))
        }
        queryItems.append(contentsOf: [
            URLQueryItem(name: filterKey, value: albumID),
            URLQueryItem(name: "IncludeItemTypes", value: "Audio"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "Fields", value: Self.catalogItemFields),
            URLQueryItem(name: "EnableUserData", value: "true"),
            URLQueryItem(name: "Limit", value: "500"),
        ])
        if sorted {
            queryItems.append(URLQueryItem(name: "SortBy", value: "ParentIndexNumber,IndexNumber,SortName"))
            queryItems.append(URLQueryItem(name: "SortOrder", value: "Ascending"))
        }
        do {
            let data = try await performRequest(path: path, queryItems: queryItems)
            return try decoder.decode(ItemResponse.self, from: data).items
        } catch is CancellationError {
            throw CancellationError()
        } catch SourceError.authenticationFailed {
            throw SourceError.authenticationFailed
        } catch {
            guard sorted else { return [] }
            return try await queryAlbumAudioItems(path: path, userIDQuery: userIDQuery, filterKey: filterKey, albumID: albumID, sorted: false)
        }
    }

    private func fetchPlexAlbumSongs(albumID: String) async throws -> [Song] {
        let data = try await performRequest(path: "/library/metadata/\(albumID)/children")
        let response = try decoder.decode(PlexTrackResponse.self, from: data)
        let fallbackLibrary = Self.syntheticCollectionLibrary
        var seen = Set<String>()
        return response.mediaContainer.metadata.compactMap { item -> Song? in
            guard seen.insert(item.ratingKey).inserted else { return nil }
            plexItems[item.ratingKey] = item
            return buildSong(from: item, library: fallbackLibrary)
        }
    }

    private func searchPlexSongs(
        query: String,
        libraries: [Library],
        limit: Int
    ) async throws -> [Song] {
        let librariesByID = Dictionary(libraries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var songs: [Song] = []
        var seenIDs = Set<String>()

        do {
            let data = try await performRequest(
                path: "/hubs/search",
                queryItems: [
                    URLQueryItem(name: "query", value: query),
                    URLQueryItem(name: "limit", value: String(limit)),
                ]
            )
            let response = try decoder.decode(PlexHubSearchResponse.self, from: data)
            for hub in response.mediaContainer.hubs where hub.type?.lowercased() == "track" {
                for item in hub.metadata {
                    guard seenIDs.insert(item.ratingKey).inserted else { continue }
                    let resolvedLibrary: Library?
                    if let sectionID = item.librarySectionID, !sectionID.isEmpty {
                        resolvedLibrary = librariesByID[sectionID]
                    } else {
                        resolvedLibrary = libraries.first
                    }
                    guard let library = resolvedLibrary else { continue }
                    plexItems[item.ratingKey] = item
                    songs.append(buildSong(from: item, library: library))
                    if songs.count >= limit { return songs }
                }
            }
            return songs
        } catch is CancellationError {
            throw CancellationError()
        } catch SourceError.authenticationFailed {
            throw SourceError.authenticationFailed
        } catch {
            // Fall back to per-section title search when /hubs/search is unavailable.
        }

        for library in libraries {
            try Task.checkCancellation()
            let remaining = limit - songs.count
            guard remaining > 0 else { break }
            let data = try await performRequest(
                path: "/library/sections/\(library.id)/all",
                queryItems: [
                    URLQueryItem(name: "type", value: "10"),
                    URLQueryItem(name: "title", value: query),
                    URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
                    URLQueryItem(name: "X-Plex-Container-Size", value: String(remaining)),
                ]
            )
            let response = try decoder.decode(PlexTrackResponse.self, from: data)
            for item in response.mediaContainer.metadata {
                guard seenIDs.insert(item.ratingKey).inserted else { continue }
                plexItems[item.ratingKey] = item
                songs.append(buildSong(from: item, library: library))
                if songs.count >= limit { break }
            }
        }
        return songs
    }
}
