#if os(macOS)
import Foundation
import PrimuseKit

extension PrimuseMCPBridge {
    // MARK: - Song

    /// The song a client named, or the same "not found" for one that may not be shared as for one
    /// that does not exist.
    func sharedSong(id: String, services: AppServices, policy: MCPSharingPolicy) async throws -> Song {
        if id == "current" {
            let current = await MainActor.run {
                (
                    song: services.playerService.currentSong,
                    isShareable: Self.currentItemIsShareable(services: services, policy: policy)
                )
            }
            if current.isShareable == false { throw MCPToolError.contentNotShared("The loaded item is not shared over MCP.") }
            guard let song = current.song, policy.allows(song) else {
                throw MCPToolError.notFound("No track is currently loaded in the player.")
            }
            return song
        }
        let reader = try await requireCatalogReader(services: services)
        guard let song = try await reader.song(id: id), policy.allows(song) else {
            throw MCPToolError.notFound("Song '\(id)' was not found.")
        }
        return song
    }

    func fetchSong(
        _ request: MCPFetchRequest,
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws -> MCPFetchResponse {
        let song = try await sharedSong(id: request.id, services: services, policy: policy)
        var lyrics: (text: String, truncated: Bool)?
        if request.include.contains(.lyrics) { lyrics = await Self.lyrics(of: song) }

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

            let similar = request.include.contains(.similar)
                ? Self.similarSongs(to: song, in: library, policy: policy, limit: request.limit)
                : nil
            return (meta, similar?.map { Self.songItem($0, library: library, detailed: false) })
        }

        let subtitle = [song.artistName, song.albumTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return MCPFetchResponse(
            id: song.id,
            kind: .song,
            title: song.title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            metadata: metadata,
            lyrics: lyrics?.text,
            lyricsTruncated: lyrics?.truncated,
            similar: similarItems
        )
    }

    private static func lyrics(of song: Song) async -> (text: String, truncated: Bool)? {
        if let lines = await MetadataAssetStore.shared.lyrics(named: song.lyricsFileName), !lines.isEmpty {
            let rendered = lines.map { line in
                guard line.isSynchronized else { return line.text }
                let seconds = Int(line.timestamp)
                return String(format: "[%02d:%02d] %@", seconds / 60, seconds % 60, line.text)
            }.joined(separator: "\n")
            return MCPBounds.truncateText(rendered, maxCharacters: MCPBounds.maxLyricsCharacters)
        }
        guard let plain = song.lyricsText, !plain.isEmpty else { return nil }
        return MCPBounds.truncateText(plain, maxCharacters: MCPBounds.maxLyricsCharacters)
    }

    /// Songs like `seed`, or nil while the table they are found with is still being built.
    ///
    /// The app's own list avoids what was played recently, which would let a client work out the
    /// history from what is missing. This one is worked out without looking at the history at all.
    @MainActor
    private static func similarSongs(
        to seed: Song,
        in library: MusicLibrary,
        policy: MCPSharingPolicy,
        limit: Int
    ) -> [Song]? {
        guard let catalog = library.discoveryCatalogNow else { return nil }
        guard let table = MusicDiscoveryCatalogTable.cachedTable(for: catalog) else {
            // The table is not built for a library this large, so there is nothing to wait for.
            guard let count = try? catalog.songCount(.visibleMusic), count <= LibraryScale.maxMaterializedRows else {
                return []
            }
            Task { _ = await MusicDiscoveryCatalogTable.table(for: catalog) }
            return nil
        }
        // Asks for more than needed, since some may have to be left out.
        let found = try? MusicDiscoveryCatalogPass(table: table, catalog: catalog).similarSongs(
            to: seed,
            recentIDs: [],
            excluding: library.dislikedSongIDs,
            limit: min(limit * 2, MCPBounds.maxPageLimit * 2)
        )
        return found.map { Array($0.lazy.map(\.song).filter { policy.allows($0) }.prefix(limit)) }
    }

    // MARK: - Album and Artist

    private static func nextCursor(offset: Int, returned: Int?, total: Int) -> String? {
        guard let returned, returned > 0, offset + returned < total else { return nil }
        return MCPCursorCodec.encode(offset: offset + returned)
    }

    static func executeAlbumFetch(
        request: MCPFetchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPFetchResponse {
        let payload: (album: Album, tracks: [MCPSearchItem]?, total: Int) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            guard let album = try catalog.visibleAlbum(id: request.id).flatMap(view.album) else {
                throw MCPToolError.notFound("Album '\(request.id)' was not found.")
            }
            guard request.include.contains(.tracks) else { return (album, nil, album.songCount) }
            let page = try view.page(
                of: catalog.albumSongRowList(albumID: album.id).rowids, offset: request.offset, limit: request.limit
            )
            return (album, page.songs.map { Self.songItem($0, detailed: false) }, page.total)
        }

        let album = payload.album
        var meta: [String: MCPJSONValue] = [
            "song_count": .int(Int64(album.songCount)),
            "total_duration_seconds": .double(album.totalDuration),
        ]
        if let artistName = album.artistName { meta["artist"] = .string(artistName) }
        if let artistID = album.artistID { meta["artist_id"] = .string(artistID) }
        if let year = album.year { meta["year"] = .int(Int64(year)) }
        if let genre = album.genre { meta["genre"] = .string(genre) }

        return MCPFetchResponse(
            id: album.id,
            kind: .album,
            title: album.title,
            subtitle: album.artistName,
            metadata: meta,
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor(offset: request.offset, returned: payload.tracks?.count, total: payload.total)
        )
    }

    static func executeArtistFetch(
        request: MCPFetchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPFetchResponse {
        let payload: (artist: Artist, tracks: [MCPSearchItem]?, total: Int) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            guard let artist = try catalog.visibleArtist(id: request.id).flatMap(view.artist) else {
                throw MCPToolError.notFound("Artist '\(request.id)' was not found.")
            }
            guard request.include.contains(.tracks) else { return (artist, nil, artist.songCount) }
            let page = try view.page(
                of: catalog.artistSongRowList(artistID: artist.id).rowids, offset: request.offset, limit: request.limit
            )
            return (artist, page.songs.map { Self.songItem($0, detailed: false) }, page.total)
        }

        let artist = payload.artist
        return MCPFetchResponse(
            id: artist.id,
            kind: .artist,
            title: artist.name,
            subtitle: Self.artistSummary(artist),
            metadata: [
                "album_count": .int(Int64(artist.albumCount)),
                "song_count": .int(Int64(artist.songCount)),
            ],
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor(offset: request.offset, returned: payload.tracks?.count, total: payload.total)
        )
    }

    // MARK: - Playlist and Book

    func fetchPlaylist(
        _ request: MCPFetchRequest,
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws -> MCPFetchResponse {
        let playlist = try await sharedPlaylist(id: request.id, services: services, scope: request.access)
        let reader = try await requireCatalogReader(services: services)
        let includesTracks = request.include.contains(.tracks)
        let payload: (total: Int, pageCount: Int, tracks: [MCPSearchItem]?) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            let limit = includesTracks ? request.limit : 0
            let page: (total: Int, ids: [String])
            if view.sharesEverything {
                page = (playlist.memberIDs.count, Array(playlist.memberIDs.dropFirst(request.offset).prefix(limit)))
            } else {
                page = try view.memberPage(playlist.memberIDs, offset: request.offset, limit: limit)
            }
            guard includesTracks else { return (page.total, 0, nil) }
            let songs = try catalog.songs(ids: page.ids).filter { policy.allows($0) }
            return (page.total, page.ids.count, songs.map { Self.songItem($0, detailed: false) })
        }

        var meta: [String: MCPJSONValue] = [
            "song_count": .int(Int64(payload.total)),
            "is_smart": .bool(playlist.isSmart),
            "is_mirror": .bool(playlist.isMirror),
            "editable": .bool(playlist.isEditable),
        ]
        if !playlist.details.isEmpty {
            meta["description"] = .string(MCPBounds.truncateText(playlist.details, maxCharacters: MCPBounds.maxDescriptionCharacters).text)
        }

        return MCPFetchResponse(
            id: request.id,
            kind: .playlist,
            title: playlist.title,
            subtitle: "\(payload.total) tracks",
            metadata: meta,
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: Self.nextCursor(offset: request.offset, returned: payload.pageCount, total: payload.total)
        )
    }

    static func executeBookFetch(
        request: MCPFetchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPFetchResponse {
        let payload: (title: String, total: Int, tracks: [MCPSearchItem]?) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            guard let book = try Self.sharedBook(id: request.id, in: view) else {
                throw MCPToolError.notFound("Audiobook '\(request.id)' was not found.")
            }
            let title = SpokenWordNaming.title(of: book)
            guard request.include.contains(.tracks) else { return (title, book.items.count, nil) }
            let page = try view.page(
                of: catalog.bookRowList(bookID: book.id).rowids, offset: request.offset, limit: request.limit
            )
            return (title, page.total, page.songs.map { Self.songItem($0, detailed: false) })
        }

        return MCPFetchResponse(
            id: request.id,
            kind: .book,
            title: payload.title,
            subtitle: "\(payload.total) chapters",
            metadata: ["chapter_count": .int(Int64(payload.total))],
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor(offset: request.offset, returned: payload.tracks?.count, total: payload.total)
        )
    }

    // MARK: - Podcast and Radio

    func fetchPodcast(_ request: MCPFetchRequest) async throws -> MCPFetchResponse {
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
                return MCPFetchResponse(
                    id: show.id,
                    kind: .podcast,
                    title: show.title,
                    subtitle: show.author,
                    metadata: meta,
                    tracks: page,
                    tracksTotal: episodes.count,
                    tracksNextCursor: Self.nextCursor(offset: request.offset, returned: page?.count, total: episodes.count)
                )
            }
            if let found = store.episode(id: request.id) {
                var meta: [String: MCPJSONValue] = [
                    "show_id": .string(found.show.id),
                    "show_title": .string(found.show.title),
                ]
                // How far an episode was heard is listening history.
                if request.include.contains(.stats) {
                    let state = store.state(for: found.episode)
                    meta["position_seconds"] = .double(state.position ?? 0)
                    meta["played"] = .bool(state.isFinished)
                }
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

    func fetchRadio(_ request: MCPFetchRequest, services: AppServices) async throws -> MCPFetchResponse {
        try await MainActor.run {
            guard let station = services.radioStationsStore.station(id: request.id) else {
                throw MCPToolError.notFound("Radio station '\(request.id)' was not found.")
            }
            var meta: [String: MCPJSONValue] = [
                "tags": .array((station.tagNames ?? []).map { .string($0) }),
                "stream_format": .string(station.streamFormat.rawValue),
            ]
            let folder = request.access.folders ? station.folderName : nil
            if let folder { meta["folder"] = .string(folder) }
            if let bitrate = station.bitRate { meta["bitrate_kbps"] = .int(Int64(bitrate)) }
            return MCPFetchResponse(
                id: station.id,
                kind: .radio,
                title: station.name,
                subtitle: folder ?? station.sourceName,
                metadata: meta
            )
        }
    }

    // MARK: - Folder

    static func executeFolderFetch(
        request: MCPFetchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPFetchResponse {
        try request.authorizeOptions()
        let parts = request.id.split(separator: "::", maxSplits: 1)
        guard parts.count == 2 else {
            throw MCPToolError.invalidArgument("Folder ID must have format '<source_id>::<path>' from search(kind='folder').")
        }
        let sourceID = String(parts[0])
        let path = String(parts[1])
        guard policy.allows(sourceID: sourceID) else {
            throw MCPToolError.notFound("Folder '\(request.id)' was not found.")
        }

        let payload: (total: Int, tracks: [MCPSearchItem]) = try await reader.read { catalog in
            let rowids = try catalog.rowList(sourceID: sourceID, directory: path, recursive: false).rowids
            let songs = try catalog.songs(rowids: rowids.dropFirst(request.offset).prefix(request.limit))
            return (rowids.count, songs.map { Self.songItem($0, detailed: false) })
        }
        return MCPFetchResponse(
            id: request.id,
            kind: .folder,
            title: (path as NSString).lastPathComponent,
            subtitle: path,
            metadata: ["source_id": .string(sourceID), "path": .string(path)],
            tracks: payload.tracks,
            tracksTotal: payload.total,
            tracksNextCursor: nextCursor(offset: request.offset, returned: payload.tracks.count, total: payload.total)
        )
    }
}
#endif
