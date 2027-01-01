import Foundation
import PrimuseKit

extension PrimuseMCPBridge {
    // MARK: - History

    func history(_ request: MCPHistoryRequest) async throws -> MCPHistoryResponse {
        _ = try await requireServices()
        return await MainActor.run {
            let store = PlayHistoryStore.shared
            let now = Date()
            let range = Self.historyRange(for: request.range)
            let rawEntries: [PlayHistoryStore.Entry]
            if request.range == .today {
                let startOfDay = ListeningCalendar.current.startOfDay(for: now).timeIntervalSinceReferenceDate
                rawEntries = store.entries(in: .week, now: now).filter {
                    $0.playedAt.timeIntervalSinceReferenceDate >= startOfDay
                }
            } else {
                rawEntries = store.entries(in: range, now: now)
            }
            let filteredEntries = Self.filterHistoryEntries(rawEntries, space: request.space)
            let totalSeconds = filteredEntries.reduce(0.0) { $0 + $1.listenedSec }

            let items: [MCPHistoryEntryItem]
            switch request.view {
            case .recent:
                items = filteredEntries
                    .sorted { $0.playedAt > $1.playedAt }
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
                items = Self.rankHistory(filteredEntries, by: .songs, limit: min(request.limit, 10))
            case .topSongs:
                items = Self.rankHistory(filteredEntries, by: .songs, limit: request.limit)
            case .topArtists:
                items = Self.rankHistory(filteredEntries, by: .artists, limit: request.limit)
            case .topAlbums:
                items = Self.rankHistory(filteredEntries, by: .albums, limit: request.limit)
            }

            return MCPHistoryResponse(
                view: request.view,
                range: request.range,
                totalPlayCount: filteredEntries.count,
                totalListeningSeconds: totalSeconds,
                items: items
            )
        }
    }

    // MARK: - Playlist & Favorite Curate

    func editPlaylist(_ request: MCPPlaylistEditRequest) async throws -> MCPPlaylistEditResponse {
        let services = try await requireServices()
        let reader = try await requireCatalogReader(services: services)
        return try await Self.executeEditPlaylist(request: request, reader: reader, library: services.musicLibrary)
    }

    static func executeEditPlaylist(
        request: MCPPlaylistEditRequest,
        reader: LibraryCatalogReader,
        library: MusicLibrary
    ) async throws -> MCPPlaylistEditResponse {
        var validSongIDs: [String] = []
        var invalidIDs: [String] = []
        if !request.songIDs.isEmpty {
            let existing = try await reader.existingSongIDs(request.songIDs)
            for id in request.songIDs {
                if existing.contains(id) {
                    validSongIDs.append(id)
                } else {
                    invalidIDs.append(id)
                }
            }
        }

        return try await MainActor.run {

            switch request.action {
            case .create:
                let title = (request.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else {
                    throw MCPToolError.invalidArgument("Playlist name cannot be empty.")
                }
                let created = library.createPlaylist(name: title, descriptionText: request.description ?? "")
                var uniqueAdded: [String] = []
                var seen = Set<String>()
                var skipped = 0
                for id in validSongIDs {
                    if seen.insert(id).inserted {
                        uniqueAdded.append(id)
                    } else {
                        skipped += 1
                    }
                }
                if !uniqueAdded.isEmpty {
                    library.replacePlaylistSongs(playlistID: created.id, songIDs: uniqueAdded)
                }
                return MCPPlaylistEditResponse(
                    playlistID: created.id,
                    name: created.name,
                    songCount: library.songCount(forPlaylist: created.id),
                    appliedCount: uniqueAdded.count,
                    skippedCount: skipped + invalidIDs.count,
                    invalidIDs: invalidIDs
                )

            default:
                guard let playlistID = request.playlistID, let playlist = library.playlist(id: playlistID), !playlist.isDeleted else {
                    throw MCPToolError.notFound("Playlist '\(request.playlistID ?? "")' was not found.", hint: "Call search(kind='playlist') to list valid playlist IDs.")
                }
                if MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id) {
                    throw MCPToolError.readOnlyMirrorPlaylist(playlist.id)
                }

                switch request.action {
                case .append:
                    guard playlist.allowsManualSongMembership else {
                        throw MCPToolError.invalidArgument("Folder-bound playlist '\(playlist.name)' manages membership automatically.")
                    }
                    let existing = library.songIDs(forPlaylist: playlist.id)
                    var existingSet = Set(existing)
                    var toAppend: [String] = []
                    var skipped = 0
                    for id in validSongIDs {
                        if existingSet.insert(id).inserted {
                            toAppend.append(id)
                        } else {
                            skipped += 1
                        }
                    }
                    if !toAppend.isEmpty {
                        library.replacePlaylistSongs(playlistID: playlist.id, songIDs: existing + toAppend)
                    }
                    return MCPPlaylistEditResponse(
                        playlistID: playlist.id,
                        name: playlist.name,
                        songCount: library.songCount(forPlaylist: playlist.id),
                        appliedCount: toAppend.count,
                        skippedCount: skipped + invalidIDs.count,
                        invalidIDs: invalidIDs
                    )

                case .remove:
                    guard playlist.allowsManualSongMembership else {
                        throw MCPToolError.invalidArgument("Folder-bound playlist '\(playlist.name)' manages membership automatically.")
                    }
                    let existing = library.songIDs(forPlaylist: playlist.id)
                    let removeSet = Set(request.songIDs)
                    let removed = existing.filter { removeSet.contains($0) }
                    let remaining = existing.filter { !removeSet.contains($0) }
                    if !removed.isEmpty {
                        library.replacePlaylistSongs(playlistID: playlist.id, songIDs: remaining)
                    }
                    return MCPPlaylistEditResponse(
                        playlistID: playlist.id,
                        name: playlist.name,
                        songCount: library.songCount(forPlaylist: playlist.id),
                        appliedCount: removed.count,
                        skippedCount: max(0, request.songIDs.count - removed.count),
                        invalidIDs: [],
                        removedSongIDs: removed
                    )

                case .reorder:
                    guard playlist.allowsManualSongOrder else {
                        throw MCPToolError.readOnlyMirrorPlaylist(playlist.id)
                    }
                    let current = library.songIDs(forPlaylist: playlist.id)
                    let currentSet = Set(current)
                    var ordered: [String] = []
                    var seen = Set<String>()
                    for id in request.songIDs where currentSet.contains(id) && seen.insert(id).inserted {
                        ordered.append(id)
                    }
                    for id in current where seen.insert(id).inserted {
                        ordered.append(id)
                    }
                    library.reorderPlaylistSongs(playlistID: playlist.id, listedOrder: ordered)
                    return MCPPlaylistEditResponse(
                        playlistID: playlist.id,
                        name: playlist.name,
                        songCount: ordered.count,
                        appliedCount: ordered.count
                    )

                case .pin:
                    _ = library.pinSongs(validSongIDs, inPlaylist: playlist.id)
                    return MCPPlaylistEditResponse(
                        playlistID: playlist.id,
                        name: playlist.name,
                        songCount: library.songCount(forPlaylist: playlist.id),
                        appliedCount: validSongIDs.count,
                        skippedCount: invalidIDs.count,
                        invalidIDs: invalidIDs
                    )

                case .unpin:
                    _ = library.unpinSongs(request.songIDs, inPlaylist: playlist.id)
                    return MCPPlaylistEditResponse(
                        playlistID: playlist.id,
                        name: playlist.name,
                        songCount: library.songCount(forPlaylist: playlist.id),
                        appliedCount: request.songIDs.count
                    )

                case .updateMeta:
                    var applied = 0
                    if let name = request.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if library.renamePlaylist(id: playlist.id, to: name) { applied += 1 }
                    }
                    if let description = request.description {
                        if library.updatePlaylistDescription(id: playlist.id, description: description) { applied += 1 }
                    }
                    let updated = library.playlist(id: playlist.id) ?? playlist
                    return MCPPlaylistEditResponse(
                        playlistID: updated.id,
                        name: updated.name,
                        songCount: library.songCount(forPlaylist: updated.id),
                        appliedCount: applied
                    )

                case .create:
                    fatalError("Unreachable")
                }
            }
        }
    }

    func setFavorite(_ request: MCPFavoriteRequest) async throws -> MCPFavoriteResponse {
        let services = try await requireServices()
        switch request.targetType {
        case .song:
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
            await MainActor.run {
                if services.musicLibrary.isLiked(songID: song.id) != request.liked {
                    services.musicLibrary.setLiked(songID: song.id, isLiked: request.liked, propagatesServerMutation: true)
                    services.playerService.republishNowPlayingSurfaces()
                }
            }
            return MCPFavoriteResponse(targetType: .song, id: song.id, title: song.title, liked: request.liked)

        case .album:
            let reader = try await requireCatalogReader(services: services)
            guard let album = try await reader.read({ try $0.visibleAlbum(id: request.id) }) else {
                throw MCPToolError.notFound("Album '\(request.id)' was not found.")
            }
            await MainActor.run {
                LibraryFavoritesStore.shared.setLiked(request.liked, album: album)
            }
            return MCPFavoriteResponse(targetType: .album, id: album.id, title: album.title, liked: request.liked)

        case .artist:
            let reader = try await requireCatalogReader(services: services)
            let artistName: String
            let artistID: String
            if let artist = try await reader.read({ try $0.visibleArtist(id: request.id) }) {
                artistID = artist.id
                artistName = artist.name
            } else {
                artistID = request.id
                artistName = request.id
            }
            await MainActor.run {
                LibraryFavoritesStore.shared.setLiked(request.liked, artistNamed: artistName)
            }
            return MCPFavoriteResponse(targetType: .artist, id: artistID, title: artistName, liked: request.liked)
        }
    }

    // MARK: - Admin

    func performAdmin(_ request: MCPAdminRequest) async throws -> MCPAdminResponse {
        let services = try await requireServices()
        switch request.action {
        case .setSetting:
            guard let settingID = request.settingID, let boolValue = request.boolValue else {
                throw MCPToolError.invalidArgument("action='set_setting' requires both 'setting_id' and 'bool_value'.")
            }
            return try await MainActor.run {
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
                guard let source = services.sourcesStore.source(id: sourceID), !source.isDeleted else {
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
        let spokenIDs = SpokenWordStore.shared.overrides
            .filter { $0.value == .spokenWord }
            .map(\.key)
        let spokenSet = Set(spokenIDs)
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
