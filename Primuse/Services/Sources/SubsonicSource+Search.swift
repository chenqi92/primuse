import Foundation
import PrimuseKit

private struct RealtimeSearch3Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let searchResult3: RealtimeSearchResult3?
}

private struct RealtimeSearch2Container: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let searchResult2: RealtimeSearchResult3?
}

private struct RealtimeSearchResult3: Decodable, Sendable {
    let artist: SubsonicLossyList<SubsonicArtistID3>?
    let album: SubsonicLossyList<AlbumSummary>?
    let song: SubsonicLossyList<SubsonicChild>?
}

extension SubsonicSource: ServerAlbumSearchingConnector {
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
        let cappedSongs = max(1, min(songLimit, SubsonicCatalogPagingPolicy.pageSize))
        let cappedAlbums = max(0, min(albumLimit, SubsonicCatalogPagingPolicy.pageSize))
        // 即使上层只取单曲，也请求少量专辑候选用于兜底那些 `song` 只匹配曲目标题的 OpenSubsonic 服务。
        let requestedAlbumCount = max(cappedAlbums, SubsonicSearch3Policy.defaultRealtimeAlbumCount)

        try await connect()
        try? await prepareLibraryScope(refreshing: false)

        let folderIDs: [String?]
        if let included = libraryScope?.includedLibraryIDs {
            if included.isEmpty { return ServerCatalogSearchPayload() }
            folderIDs = included.map(Optional.some)
        } else {
            folderIDs = [nil]
        }

        var songs: [Song] = []
        var albums: [ServerCatalogSearchPayload.AlbumCandidate] = []
        var fallbackAlbums: [AlbumSummary] = []
        var fallbackArtistIDs: [String] = []
        var seenSongIDs = Set<String>()
        var seenAlbumIDs = Set<String>()
        var seenArtistIDs = Set<String>()

        for folderID in folderIDs {
            try Task.checkCancellation()
            let remainingSongs = max(0, cappedSongs - songs.count)
            let remainingAlbums = max(0, cappedAlbums - albums.count)
            if remainingSongs == 0, remainingAlbums == 0 { break }

            let result = try await requestRealtimeSearch(
                query: trimmed,
                songLimit: max(1, remainingSongs),
                albumLimit: max(remainingAlbums, requestedAlbumCount),
                artistLimit: SubsonicSearch3Policy.defaultRealtimeArtistCount,
                musicFolderID: folderID
            )

            for child in result.song?.values ?? [] {
                guard child.isVideo != true, child.isDir != true else { continue }
                guard seenSongIDs.insert(child.id).inserted else { continue }
                if songs.count < cappedSongs {
                    songs.append(buildSong(from: child))
                }
            }

            for summary in result.album?.values ?? [] {
                guard !summary.id.isEmpty else { continue }
                if fallbackAlbums.count < SubsonicSearch3Policy.fallbackAlbumExpansionLimit,
                   !fallbackAlbums.contains(where: { $0.id == summary.id }) {
                    fallbackAlbums.append(summary)
                }
                guard cappedAlbums > 0, albums.count < cappedAlbums else { continue }
                guard seenAlbumIDs.insert(summary.id).inserted else { continue }
                let title = Self.cleaned(summary.name, unknown: "[Unknown Album]") ?? summary.id
                let artist = Self.cleaned(summary.artist, unknown: "[Unknown Artist]")
                albums.append(
                    ServerCatalogSearchPayload.AlbumCandidate(
                        albumID: summary.id,
                        title: title,
                        artistName: artist,
                        year: summary.year,
                        songCount: summary.songCount,
                        coverArtReference: summary.coverArt.flatMap { coverArtURLString(for: $0) }
                    )
                )
            }

            for artist in result.artist?.values ?? [] {
                guard let id = artist.id, !id.isEmpty, seenArtistIDs.insert(id).inserted else { continue }
                if fallbackArtistIDs.count < SubsonicSearch3Policy.fallbackAlbumExpansionLimit {
                    fallbackArtistIDs.append(id)
                }
            }
        }

        // 部分 OpenSubsonic 服务（如 Ampache）的 `search3.song` 只匹配曲目标题，搜艺人或专辑名时
        // `song` 为空而 `album` / `artist` 有命中。此时按需展开前两张命中专辑补齐可播曲目。
        if songs.isEmpty, cappedSongs > 0 {
            songs = try await expandFallbackSongsIfNeeded(
                matchedAlbums: fallbackAlbums,
                matchedArtistIDs: fallbackArtistIDs,
                limit: cappedSongs,
                seenSongIDs: &seenSongIDs
            )
        }

        return ServerCatalogSearchPayload(songs: songs, albums: albums)
    }

    func fetchServerAlbumSongs(albumID: String) async throws -> [Song] {
        let trimmedID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return [] }
        try await connect()
        let container: AlbumContainer = try await requestJSON(
            "getAlbum",
            query: [URLQueryItem(name: "id", value: trimmedID)]
        )
        guard let detail = container.album else { return [] }
        let summary = makeSummary(from: detail, fallbackID: trimmedID)
        var seen = Set<String>()
        return (detail.song ?? []).compactMap { child -> Song? in
            guard child.isVideo != true, child.isDir != true,
                  !child.id.isEmpty, seen.insert(child.id).inserted else { return nil }
            return buildSong(from: child, album: summary)
        }
    }

    private func expandFallbackSongsIfNeeded(
        matchedAlbums: [AlbumSummary],
        matchedArtistIDs: [String],
        limit: Int,
        seenSongIDs: inout Set<String>
    ) async throws -> [Song] {
        var candidateAlbums = matchedAlbums
        if candidateAlbums.isEmpty, let firstArtistID = matchedArtistIDs.first {
            if let artistDetail: SubsonicArtistAlbumsContainer = try? await requestJSON(
                "getArtist",
                query: [URLQueryItem(name: "id", value: firstArtistID)]
            ) {
                candidateAlbums = Array(
                    (artistDetail.artist?.album?.values ?? [])
                        .prefix(SubsonicSearch3Policy.fallbackAlbumExpansionLimit)
                )
            }
        }

        var collected: [Song] = []
        for summary in candidateAlbums.prefix(SubsonicSearch3Policy.fallbackAlbumExpansionLimit) {
            try Task.checkCancellation()
            guard collected.count < limit else { break }
            guard let detail: AlbumContainer = try? await requestJSON(
                "getAlbum",
                query: [URLQueryItem(name: "id", value: summary.id)]
            ), let album = detail.album else { continue }

            let mergedSummary = makeSummary(from: album, fallbackSummary: summary)
            for child in album.song ?? [] {
                guard child.isVideo != true, child.isDir != true,
                      !child.id.isEmpty, seenSongIDs.insert(child.id).inserted else { continue }
                collected.append(buildSong(from: child, album: mergedSummary))
                if collected.count >= limit { break }
            }
        }
        return collected
    }

    private func makeSummary(
        from detail: AlbumWithSongs,
        fallbackID: String = "",
        fallbackSummary: AlbumSummary? = nil
    ) -> AlbumSummary? {
        if var summary = fallbackSummary {
            if detail.releaseTypes?.value != nil { summary.releaseTypes = detail.releaseTypes }
            if detail.version?.value != nil { summary.version = detail.version }
            if let artists = detail.artists, !artists.isEmpty { summary.artists = artists }
            return summary
        }
        return nil
    }

    private func requestRealtimeSearch(
        query: String,
        songLimit: Int,
        albumLimit: Int,
        artistLimit: Int,
        musicFolderID: String?
    ) async throws -> RealtimeSearchResult3 {
        let items = SubsonicSearch3Policy.realtimeQueryItems(
            query: query,
            songLimit: songLimit,
            albumLimit: albumLimit,
            artistLimit: artistLimit,
            musicFolderID: musicFolderID
        )
        let useFormPost = SubsonicSearch3Policy.prefersFormPost(
            query: query,
            supportsFormPost: await supportsFormPost()
        )

        do {
            let container: RealtimeSearch3Container = try await sendRealtimeSearchRequest(
                method: "search3",
                query: items,
                useFormPost: useFormPost
            )
            if let result = container.searchResult3 {
                return result
            }
            if !SubsonicSearch3Policy.shouldFallbackToSearch2(
                isOpenSubsonic: isOpenSubsonic,
                serverType: serverType
            ) {
                return RealtimeSearchResult3(artist: nil, album: nil, song: nil)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch SourceError.authenticationFailed {
            throw SourceError.authenticationFailed
        } catch let failure as HTTPResponseFailure {
            guard SubsonicSearch3Policy.shouldFallbackToSearch2(
                isOpenSubsonic: isOpenSubsonic,
                serverType: serverType,
                httpStatusCode: failure.statusCode
            ) else {
                throw failure
            }
        } catch let statusError as SubsonicHTTPStatusError {
            if [401, 403].contains(statusError.statusCode) {
                throw SourceError.authenticationFailed
            }
            guard SubsonicSearch3Policy.shouldFallbackToSearch2(
                isOpenSubsonic: isOpenSubsonic,
                serverType: serverType,
                httpStatusCode: statusError.statusCode
            ) else {
                throw statusError.failure ?? SourceError.connectionFailed("HTTP \(statusError.statusCode)")
            }
        } catch let SourceError.connectionFailed(message) {
            guard SubsonicSearch3Policy.shouldFallbackToSearch2(
                isOpenSubsonic: isOpenSubsonic,
                serverType: serverType,
                errorMessage: message
            ) else {
                throw SourceError.connectionFailed(message)
            }
        } catch {
            guard !isOpenSubsonic, !SubsonicSearch3Policy.isNavidromeServer(serverType) else {
                throw error
            }
        }

        let fallback: RealtimeSearch2Container = try await requestJSON("search2", query: items)
        return fallback.searchResult2 ?? RealtimeSearchResult3(artist: nil, album: nil, song: nil)
    }

    private func sendRealtimeSearchRequest<C: SubsonicResponseContainer>(
        method: String,
        query: [URLQueryItem],
        useFormPost: Bool
    ) async throws -> C {
        if useFormPost {
            let container: C = try await formPostResponseJSON(method, form: query)
            guard container.status == "ok" else {
                throw Self.error(from: container.error)
            }
            return container
        }
        return try await requestJSON(method, query: query)
    }
}

private struct SubsonicArtistAlbumsContainer: SubsonicResponseContainer {
    struct ArtistWithAlbums: Decodable {
        let album: SubsonicLossyList<AlbumSummary>?
    }
    let status: String
    let error: SubsonicError?
    let artist: ArtistWithAlbums?
}

extension SubsonicSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let id = songID(from: path) else { return nil }
        try await connect()
        let response: GetSongContainer = try await requestJSON(
            "getSong",
            query: [URLQueryItem(name: "id", value: id)]
        )
        return SongPathPresentationPolicy.providerPath(response.song?.path)
    }
}

extension SubsonicSource {
    func fetchNowPlaying() async throws -> [ServerNowPlayingEntry] {
        try await connect()
        guard let url = buildRESTURL(method: "getNowPlaying", query: []) else {
            throw SourceError.connectionFailed("Invalid URL for getNowPlaying")
        }
        let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "subsonic:" + username)
        let (data, response) = try await executor.execute(replay: .idempotent) { [session] in
            try await TrustedHTTPTransport.data(from: url, session: session)
        }
        try validate(response)
        return try ServerNowPlayingParser.parse(data: data)
    }
}
