#if os(macOS)
import Foundation
import PrimuseKit

extension PrimuseMCPBridge {
    // MARK: - History

    func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse {
        let services = try await requireServices()
        let policy = await Self.sharingPolicy(services: services)
        let recorded = await MainActor.run { Self.recordedEntries(for: request.range) }

        // Older plays do not say where they came from; the library may still know the song.
        let unnamed = Set(recorded.lazy.filter { MCPSharingPolicy.recordedSourceID(of: $0) == nil }.map(\.songID))
        let found = await sourceIDs(ofSongs: Array(unnamed), services: services)
        let shared = Self.shareableEntries(recorded, librarySources: found, policy: policy)

        return await MainActor.run {
            let entries = Self.filterHistoryEntries(shared, space: request.space)
            return Self.historyResponse(request, entries: entries)
        }
    }

    @MainActor
    private static func recordedEntries(for range: MCPHistoryRange) -> [PlayHistoryStore.Entry] {
        let store = PlayHistoryStore.shared
        let now = Date()
        guard range == .today else { return store.entries(in: historyRange(for: range), now: now) }
        let startOfDay = ListeningCalendar.current.startOfDay(for: now).timeIntervalSinceReferenceDate
        return store.entries(in: .week, now: now).filter {
            $0.playedAt.timeIntervalSinceReferenceDate >= startOfDay
        }
    }

    /// Empty when the library cannot answer, which leaves those plays out.
    private func sourceIDs(ofSongs ids: [String], services: AppServices) async -> [String: String] {
        guard !ids.isEmpty, let reader = try? await requireCatalogReader(services: services) else { return [:] }
        let found = try? await reader.read { catalog -> [String: String] in
            var sources: [String: String] = [:]
            var start = 0
            while start < ids.count {
                let end = min(start + MCPCatalogView.chunkSize, ids.count)
                sources.merge(try catalog.sourceIDs(forIDs: Array(ids[start..<end]))) { first, _ in first }
                start = end
            }
            return sources
        }
        return found ?? [:]
    }

    /// The plays whose source is known and may be shared.
    static func shareableEntries(
        _ entries: [PlayHistoryStore.Entry],
        librarySources: [String: String] = [:],
        policy: MCPSharingPolicy
    ) -> [PlayHistoryStore.Entry] {
        entries.filter { entry in
            policy.allowsHistory(sourceID: MCPSharingPolicy.recordedSourceID(of: entry) ?? librarySources[entry.songID])
        }
    }

    private static func historyResponse(
        _ request: MCPHistoryRequest,
        entries: [PlayHistoryStore.Entry]
    ) -> MCPHistoryResponse {
        let items: [MCPHistoryEntryItem]
        switch request.view {
        case .recent:
            items = entries
                .sorted { $0.playedAt.timeIntervalSinceReferenceDate > $1.playedAt.timeIntervalSinceReferenceDate }
                .prefix(request.limit)
                .map { entry in
                    MCPHistoryEntryItem(
                        id: entry.songID,
                        title: entry.songTitle,
                        subtitle: [entry.artistName, entry.albumTitle]
                            .filter { !$0.isEmpty }
                            .joined(separator: " · "),
                        playCount: 1,
                        totalSeconds: entry.listenedSec,
                        playedAtISO8601: entry.playedAt.formatted(.iso8601)
                    )
                }
        case .summary:
            items = rankHistory(entries, by: .songs, limit: min(request.limit, 10))
        case .topSongs:
            items = rankHistory(entries, by: .songs, limit: request.limit)
        case .topArtists:
            items = rankHistory(entries, by: .artists, limit: request.limit)
        case .topAlbums:
            items = rankHistory(entries, by: .albums, limit: request.limit)
        }
        return MCPHistoryResponse(
            view: request.view,
            range: request.range,
            totalPlayCount: entries.count,
            totalListeningSeconds: entries.reduce(0.0) { $0 + $1.listenedSec },
            items: items
        )
    }

    // MARK: - Playlist & Favorite Curate

    func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse {
        let services = try await requireServices()
        let reader = try await requireCatalogReader(services: services)
        return try await Self.executeEditPlaylist(
            request: request,
            reader: reader,
            library: services.musicLibrary,
            policy: Self.sharingPolicy(services: services)
        )
    }

    /// Edits a playlist kept only in Primuse. See `MCPPlaylistAccess.editablePlaylist` for the ones
    /// that are refused.
    static func executeEditPlaylist(
        request: MCPPlaylistEditRequest,
        reader: LibraryCatalogReader,
        library: MusicLibrary,
        policy: MCPSharingPolicy = MCPSharingPolicy(),
        access: MCPPlaylistAccess = .live
    ) async throws -> MCPPlaylistEditResponse {
        let requested = Array(request.songIDs.prefix(MCPBounds.maxMutationBatchSize))
        let sources = try await reader.read { try $0.sourceIDs(forIDs: requested) }
        // A song that may not be shared is answered like one that does not exist.
        let withheld = Set(requested.filter { id in sources[id].map { !policy.allows(sourceID: $0) } ?? false })
        let batch = SongBatch(
            valid: requested.filter { sources[$0] != nil && !withheld.contains($0) },
            invalid: requested.filter { sources[$0] == nil || withheld.contains($0) },
            named: requested.filter { !withheld.contains($0) }
        )

        var response = try await MainActor.run {
            try Self.applyEdit(request, batch: batch, library: library, access: access)
        }
        response.songCount = try await sharedSongCount(
            ofPlaylist: response.playlistID, library: library, reader: reader, policy: policy, fallback: response.songCount
        )
        return response
    }

    /// The song ids of one edit, at most `MCPBounds.maxMutationBatchSize`.
    private struct SongBatch: Sendable {
        let valid: [String]
        let invalid: [String]
        /// Everything the client may refer to, including songs that have left the library.
        let named: [String]
    }

    /// Checks and edits in one step on the main actor, so nothing can be linked or hidden in between.
    @MainActor
    private static func applyEdit(
        _ request: MCPPlaylistEditRequest,
        batch: SongBatch,
        library: MusicLibrary,
        access: MCPPlaylistAccess
    ) throws -> MCPPlaylistEditResponse {
        try Task.checkCancellation()
        guard request.action != .create else { return try createPlaylist(request, batch: batch, library: library) }
        let playlist = try access.editablePlaylist(id: request.playlistID ?? "", in: library)

        func response(applied: Int, skipped: Int = 0, invalid: [String] = [], removed: [String] = []) -> MCPPlaylistEditResponse {
            MCPPlaylistEditResponse(
                playlistID: playlist.id,
                name: library.playlist(id: playlist.id)?.name ?? playlist.name,
                songCount: library.songCount(forPlaylist: playlist.id),
                appliedCount: applied,
                skippedCount: skipped,
                invalidIDs: invalid,
                removedSongIDs: removed
            )
        }
        func requireManualMembership() throws {
            guard playlist.allowsManualSongMembership else {
                throw MCPToolError.invalidArgument("Folder-bound playlist '\(playlist.name)' manages membership automatically.")
            }
        }

        switch request.action {
        case .append:
            try requireManualMembership()
            let existing = library.songIDs(forPlaylist: playlist.id)
            var pending = Set(batch.valid)
            pending.subtract(existing)
            let added = batch.valid.filter { pending.remove($0) != nil }
            if !added.isEmpty {
                library.add(songIDs: added, toPlaylist: playlist.id)
            }
            return response(
                applied: added.count,
                skipped: batch.valid.count - added.count + batch.invalid.count,
                invalid: batch.invalid
            )

        case .remove:
            try requireManualMembership()
            let existing = library.songIDs(forPlaylist: playlist.id)
            let unwanted = Set(batch.named)
            let removed = existing.filter { unwanted.contains($0) }
            if !removed.isEmpty {
                library.remove(songIDs: removed, fromPlaylist: playlist.id)
            }
            return response(
                applied: removed.count,
                skipped: max(0, request.songIDs.count - removed.count),
                removed: removed
            )

        case .reorder:
            guard playlist.allowsManualSongOrder else {
                throw MCPToolError.readOnlyMirrorPlaylist(playlist.id)
            }
            let current = library.songIDs(forPlaylist: playlist.id)
            let requested = Set(batch.valid)
            var members = Set(current.lazy.filter(requested.contains))
            let listed = batch.valid.filter { members.remove($0) != nil }
            if !listed.isEmpty {
                library.reorderPlaylistSongs(playlistID: playlist.id, listedOrder: listed)
            }
            return response(applied: listed.count, skipped: request.songIDs.count - listed.count)

        case .pin:
            _ = library.pinSongs(batch.valid, inPlaylist: playlist.id)
            return response(applied: batch.valid.count, skipped: batch.invalid.count, invalid: batch.invalid)

        case .unpin:
            _ = library.unpinSongs(batch.named, inPlaylist: playlist.id)
            return response(applied: batch.named.count)

        case .updateMeta:
            var applied = 0
            if let name = request.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               library.renamePlaylist(id: playlist.id, to: name) { applied += 1 }
            if let description = request.description,
               library.updatePlaylistDescription(id: playlist.id, description: description) { applied += 1 }
            return response(applied: applied)

        case .create:
            throw MCPToolError.invalidArgument("A new playlist has no 'playlist_id'.")
        }
    }

    @MainActor
    private static func createPlaylist(
        _ request: MCPPlaylistEditRequest,
        batch: SongBatch,
        library: MusicLibrary
    ) throws -> MCPPlaylistEditResponse {
        let title = (request.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw MCPToolError.invalidArgument("Playlist name cannot be empty.")
        }
        let created = library.createPlaylist(name: title, descriptionText: request.description ?? "")
        var seen = Set<String>()
        let added = batch.valid.filter { seen.insert($0).inserted }
        if !added.isEmpty {
            library.replacePlaylistSongs(playlistID: created.id, songIDs: added)
        }
        return MCPPlaylistEditResponse(
            playlistID: created.id,
            name: created.name,
            songCount: library.songCount(forPlaylist: created.id),
            appliedCount: added.count,
            skippedCount: batch.valid.count - added.count + batch.invalid.count,
            invalidIDs: batch.invalid
        )
    }

    /// A playlist can hold songs the user added in the app that MCP does not count.
    private static func sharedSongCount(
        ofPlaylist id: String,
        library: MusicLibrary,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy,
        fallback: Int
    ) async throws -> Int {
        let members = await MainActor.run { library.playlistMemberIDs(id) }
        return try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            return try view.sharesEverything ? fallback : view.memberPage(members).total
        }
    }

    func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse {
        let services = try await requireServices()
        let policy = await Self.sharingPolicy(services: services)
        switch request.targetType {
        case .song:
            let song = try await sharedSong(id: request.id, services: services, policy: policy)
            // A local folder can also be a mounted network share. Favorite marks may be
            // written beside the audio, so resolve the actual volume before permitting a write.
            let sourceType = await MainActor.run { services.sourcesStore.source(id: song.sourceID)?.type }
            if sourceType == .local {
                guard let url = await services.sourceManager.directLocalFileURL(for: song),
                      (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else {
                    throw MCPToolError.serverWriteBlocked("The location of this track could not be verified as a local volume.")
                }
            }
            try await MainActor.run {
                try Task.checkCancellation()
                guard services.musicLibrary.isLiked(songID: song.id) != request.liked else { return }
                let links = PlaylistServerLinkStore.shared.links(forPlaylist: MusicLibrary.likedSongsPlaylistID)
                guard services.sourcesStore.source(id: song.sourceID)?.type == sourceType,
                      !MCPFavoriteGuard.blocksSong(
                    sourceType: sourceType,
                    likedSongsAreLinked: !links.isEmpty
                ) else {
                    throw MCPToolError.serverWriteBlocked(
                        "Changing this favorite would also change it on a server or in files next to the music there."
                    )
                }
                services.musicLibrary.setLiked(songID: song.id, isLiked: request.liked, propagatesServerMutation: false)
                services.playerService.republishNowPlayingSurfaces()
            }
            return MCPFavoriteResponse(targetType: .song, id: song.id, title: song.title, liked: request.liked)

        case .album:
            let reader = try await requireCatalogReader(services: services)
            let found = try await reader.read { catalog in
                try catalog.visibleAlbum(id: request.id).flatMap(MCPCatalogView(catalog, policy: policy).album)
            }
            guard let album = found else {
                throw MCPToolError.notFound("Album '\(request.id)' was not found.")
            }
            try await MainActor.run {
                try Task.checkCancellation()
                guard LibraryFavoritesStore.shared.isLiked(album) != request.liked else { return }
                try Self.requireLocalCollectionFavorites(services: services)
                LibraryFavoritesStore.shared.setLiked(request.liked, album: album)
            }
            return MCPFavoriteResponse(targetType: .album, id: album.id, title: album.title, liked: request.liked)

        case .artist:
            let reader = try await requireCatalogReader(services: services)
            let found = try await reader.read { catalog in
                try Self.sharedArtist(named: request.id, in: MCPCatalogView(catalog, policy: policy))
            }
            guard let artist = found else {
                throw MCPToolError.notFound("Artist '\(request.id)' was not found.", hint: "Call search(kind='artist') to obtain a valid ID.")
            }
            try await MainActor.run {
                try Task.checkCancellation()
                guard LibraryFavoritesStore.shared.isLiked(artistNamed: artist.name) != request.liked else { return }
                try Self.requireLocalCollectionFavorites(services: services)
                LibraryFavoritesStore.shared.setLiked(request.liked, artistNamed: artist.name)
            }
            return MCPFavoriteResponse(targetType: .artist, id: artist.id, title: artist.name, liked: request.liked)
        }
    }

    @MainActor
    private static func requireLocalCollectionFavorites(services: AppServices) throws {
        guard !MCPFavoriteGuard.blocksCollections(sources: services.sourcesStore.sources) else {
            throw MCPToolError.serverWriteBlocked(
                "Favorite albums and artists are kept in step with a connected server, so changing one here would change it there too."
            )
        }
    }

    /// An artist by id, or by exact name. A name that is not in the library is not accepted: it
    /// would be stored and synced as a favorite all the same.
    private static func sharedArtist(named idOrName: String, in view: MCPCatalogView) throws -> Artist? {
        if let artist = try view.catalog.visibleArtist(id: idOrName) { return try view.artist(artist) }
        let named = try view.catalog.visibleArtistCandidates(named: idOrName).first {
            $0.name.localizedCaseInsensitiveCompare(idOrName) == .orderedSame
        }
        return try named.flatMap(view.artist)
    }

    // MARK: - Admin

    func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse {
        let services = try await requireServices()
        switch request.action {
        case .setSetting:
            guard let settingID = request.settingID, MCPAdminRequest.writableSettingIDs.contains(settingID),
                  let boolValue = request.boolValue else {
                throw MCPToolError.invalidArgument("action='set_setting' requires both 'setting_id' and 'bool_value'.")
            }
            return try await MainActor.run {
                try Task.checkCancellation()
                let actionService = SettingsActionService(playback: services.playbackSettingsStore)
                do {
                    let result = try actionService.setEnabled(boolValue, for: settingID)
                    return MCPAdminResponse(action: .setSetting, applied: true, detail: result.spokenDescription)
                } catch {
                    throw MCPToolError(code: .invalidArgument, message: error.localizedDescription)
                }
            }

        case .triggerScan:
            guard let sourceID = request.sourceID, !sourceID.isEmpty else {
                throw MCPToolError.invalidArgument("action='trigger_scan' requires 'source_id'.")
            }
            return try await MainActor.run {
                try Task.checkCancellation()
                guard let source = services.sourcesStore.source(id: sourceID), !source.isDeleted,
                      Self.sharingPolicy(services: services).allows(sourceID: sourceID) else {
                    throw MCPToolError.notFound("Source '\(sourceID)' was not found.", hint: "Call get_status(sections=['sources']) to list valid source IDs.")
                }
                guard source.isEnabled else {
                    throw MCPToolError(code: .sourceUnavailable, message: "Source '\(source.name)' is disabled.")
                }
                _ = services.scanService.scanSource(
                    source,
                    mode: .automatic,
                    sourceManager: services.sourceManager,
                    library: services.musicLibrary,
                    sourceStore: services.sourcesStore,
                    scraperService: services.scraperService
                )
                return MCPAdminResponse(action: .triggerScan, applied: true, detail: "Started incremental scan for '\(source.name)'.")
            }
        }
    }

    // MARK: - History Helpers

    private enum HistoryRankAxis { case songs, artists, albums }

    private static func historyRange(for range: MCPHistoryRange) -> PlayHistoryStore.Range {
        switch range {
        case .today, .week: return .week
        case .month: return .month
        case .year: return .year
        case .all: return .all
        }
    }

    @MainActor
    private static func filterHistoryEntries(
        _ entries: [PlayHistoryStore.Entry],
        space: MCPHistorySpace
    ) -> [PlayHistoryStore.Entry] {
        guard space != .all else { return entries }
        let overrides = SpokenWordStore.shared.overrides
        let spokenSet = Set(entries.lazy.map(\.songID).filter { overrides[$0] == .spokenWord })
        return entries.filter { entry in
            let detected = entry.listeningSpace(spokenWordSongIDs: spokenSet)
            switch space {
            case .all: return true
            case .music: return detected == .music
            case .spokenWord: return detected == .spokenWord
            case .podcast: return detected == .podcast
            }
        }
    }

    private static func rankHistory(
        _ entries: [PlayHistoryStore.Entry],
        by axis: HistoryRankAxis,
        limit: Int
    ) -> [MCPHistoryEntryItem] {
        struct Bucket {
            var id: String?
            var title: String
            var subtitle: String?
            var count: Int = 0
            var seconds: Double = 0
        }
        var buckets: [String: Bucket] = [:]
        for entry in entries {
            let key: String
            let title: String
            let subtitle: String?
            let id: String?
            switch axis {
            case .songs:
                key = entry.songID
                id = entry.songID
                title = entry.songTitle
                subtitle = entry.artistName.isEmpty ? nil : entry.artistName
            case .artists:
                let name = entry.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                key = name.lowercased()
                id = nil
                title = name
                subtitle = nil
            case .albums:
                let name = entry.albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                key = "\(entry.artistName.lowercased())|\(name.lowercased())"
                id = nil
                title = name
                subtitle = entry.artistName.isEmpty ? nil : entry.artistName
            }
            var bucket = buckets[key] ?? Bucket(id: id, title: title, subtitle: subtitle)
            bucket.count += 1
            bucket.seconds += entry.listenedSec
            buckets[key] = bucket
        }
        return buckets.values
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.seconds > rhs.seconds
            }
            .prefix(limit)
            .map {
                MCPHistoryEntryItem(
                    id: $0.id,
                    title: $0.title,
                    subtitle: $0.subtitle,
                    playCount: $0.count,
                    totalSeconds: $0.seconds
                )
            }
    }
}
#endif
