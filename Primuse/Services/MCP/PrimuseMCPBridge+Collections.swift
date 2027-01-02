#if os(macOS)
import Foundation
import PrimuseKit

/// A playlist as MCP may see it. `memberIDs` still has to be filtered by source.
struct MCPSharedPlaylist: Sendable {
    let title: String
    let details: String
    let isSmart: Bool
    let isMirror: Bool
    let isEditable: Bool
    // crash-pattern: allow song-id-collection-property members of the one playlist a call names, shared with the library's own storage
    let memberIDs: [String]
}

extension PrimuseMCPBridge {
    // MARK: - Playlists

    /// Members looked up to count what may be shared, over one page of playlists. Past this the
    /// count is left out instead of reading on.
    private static let countedMemberBudget = 20_000

    private struct PlaylistRow: Sendable {
        let id: String
        let title: String
        let details: String
        let isSmart: Bool
        let isMirror: Bool
        let isEditable: Bool
        var songCount: Int?
        /// Set when the count has to be worked out from the members.
        var uncounted: [String]?
    }

    func searchPlaylists(
        _ request: MCPSearchRequest,
        services: AppServices,
        policy: MCPSharingPolicy
    ) async throws -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reader = try await requireCatalogReader(services: services)
        let sharesEverything = try await reader.read { try MCPCatalogView($0, policy: policy).sharesEverything }

        let listed = await MainActor.run { () -> (total: Int, rows: [PlaylistRow]) in
            let access = MCPPlaylistAccess.live
            let library = services.musicLibrary
            func matches(_ name: String) -> Bool {
                query.isEmpty || name.localizedCaseInsensitiveContains(query)
            }
            let playlists = access.playlists(in: library).filter { matches($0.name) }
            let smartPlaylists = access.smartPlaylists(in: library).filter { matches($0.name) }

            var budget = Self.countedMemberBudget
            var rows: [PlaylistRow] = playlists.dropFirst(request.offset).prefix(request.limit).map { playlist -> PlaylistRow in
                var row = PlaylistRow(
                    id: playlist.id,
                    title: playlist.name,
                    details: playlist.descriptionText,
                    isSmart: false,
                    isMirror: MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id),
                    isEditable: playlist.allowsManualSongMembership
                        && (try? access.editablePlaylist(id: playlist.id, in: library)) != nil
                )
                if sharesEverything {
                    row.songCount = library.songCount(forPlaylist: playlist.id)
                } else {
                    let members = library.playlistMemberIDs(playlist.id)
                    if members.count <= budget {
                        budget -= members.count
                        row.uncounted = members
                    }
                }
                return row
            }
            let smartOffset = max(0, request.offset - playlists.count)
            rows += smartPlaylists.dropFirst(smartOffset).prefix(request.limit - rows.count).map { smart in
                PlaylistRow(id: smart.id, title: smart.name, details: "", isSmart: true, isMirror: false, isEditable: false)
            }
            return (playlists.count + smartPlaylists.count, rows)
        }

        let rows = try await reader.read { catalog -> [PlaylistRow] in
            guard !sharesEverything else { return listed.rows }
            let view = try MCPCatalogView(catalog, policy: policy)
            return try listed.rows.map { row -> PlaylistRow in
                guard let members = row.uncounted else { return row }
                var counted = row
                counted.uncounted = nil
                counted.songCount = try view.memberPage(members).total
                return counted
            }
        }
        let detailed = request.responseFormat == .detailed
        return MCPSearchResponse(
            totalMatched: listed.total,
            items: rows.map { Self.playlistItem($0, detailed: detailed) },
            offset: request.offset
        )
    }

    private static func playlistItem(_ row: PlaylistRow, detailed: Bool) -> MCPSearchItem {
        let subtitle: String
        if row.isSmart {
            subtitle = "Smart Playlist"
        } else {
            subtitle = [row.songCount.map { "\($0) tracks" }, row.isMirror ? "Server Mirror (read-only)" : nil]
                .compactMap { $0 }
                .joined(separator: " · ")
        }
        var extra: [String: MCPJSONValue]?
        if detailed {
            var fields: [String: MCPJSONValue] = [
                "is_smart": .bool(row.isSmart),
                "is_mirror": .bool(row.isMirror),
                "editable": .bool(row.isEditable),
            ]
            if let count = row.songCount { fields["song_count"] = .int(Int64(count)) }
            if !row.details.isEmpty {
                fields["description"] = .string(MCPBounds.truncateText(row.details, maxCharacters: 200).text)
            }
            extra = fields
        }
        return MCPSearchItem(
            id: row.id,
            kind: .playlist,
            title: row.title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            extra: extra
        )
    }

    /// One playlist or smart playlist with its members in the order the app plays them.
    ///
    /// A smart playlist that picks or sorts by plays is history under another name and needs that
    /// permission. An ordinary playlist sorted by plays is given in its own order instead.
    @MainActor
    func sharedPlaylist(
        id: String,
        services: AppServices,
        scope: MCPAccessScope,
        shuffled: Bool = false,
        access: MCPPlaylistAccess = .live
    ) async throws -> MCPSharedPlaylist {
        let library = services.musicLibrary
        if let playlist = access.playlist(id: id, in: library) {
            let criterion = library.playlistDisplayOrder(id).songSortOrder?.criterion
            let followsPlays = criterion == .playCount || criterion == .serverPlayCount
            let members: [String]
            if (followsPlays && !scope.history) || (criterion == .fileName && !scope.folders) {
                members = library.playlistMemberIDs(id)
            } else {
                members = await library.playbackMemberIDs(ofPlaylistOrSmart: id, shuffled: shuffled) ?? []
            }
            // It may have been hidden while its members were being read.
            guard access.playlist(id: id, in: library) != nil else { throw MCPPlaylistAccess.notFound(id) }
            return MCPSharedPlaylist(
                title: playlist.name,
                details: playlist.descriptionText,
                isSmart: false,
                isMirror: MirrorPlaylistIdentity.isMirrorPlaylist(id),
                isEditable: playlist.allowsManualSongMembership
                    && (try? access.editablePlaylist(id: id, in: library)) != nil,
                memberIDs: members
            )
        }
        guard let smart = access.smartPlaylist(id: id, in: library) else { throw MCPPlaylistAccess.notFound(id) }
        try smart.authorizeMCPAccess(scope)
        let members = await library.playbackMemberIDs(ofPlaylistOrSmart: id, shuffled: shuffled) ?? []
        guard let latest = access.smartPlaylist(id: id, in: library) else { throw MCPPlaylistAccess.notFound(id) }
        try latest.authorizeMCPAccess(scope)
        return MCPSharedPlaylist(
            title: smart.name, details: "", isSmart: true, isMirror: false, isEditable: false, memberIDs: members
        )
    }

    // MARK: - Books

    /// Reads the shelf one book at a time and keeps only as many as the page needs.
    static func executeBookSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let offset = request.offset
        let limit = request.limit

        let result: (total: Int, items: [MCPSearchItem]) = try await reader.read { catalog in
            let view = try MCPCatalogView(catalog, policy: policy)
            let budget = max(offset + limit, MCPBounds.defaultPageLimit)
            var total = 0
            var kept: [MCPSearchItem] = []
            func trim() {
                kept.sort { lhs, rhs in
                    let order = lhs.title.localizedStandardCompare(rhs.title)
                    return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
                }
                if kept.count > budget { kept.removeSubrange(budget...) }
            }
            try catalog.forEachSpokenWordBook(kind: .spokenWord) { book in
                guard view.allows(book) else { return }
                let title = SpokenWordNaming.title(of: book)
                guard query.isEmpty || title.localizedCaseInsensitiveContains(query) else { return }
                total += 1
                kept.append(MCPSearchItem(
                    id: book.id,
                    kind: .book,
                    title: title,
                    subtitle: "\(book.items.count) chapters",
                    durationSeconds: book.totalDuration > 0 ? book.totalDuration : nil
                ))
                if kept.count > budget * 2 { trim() }
            }
            trim()
            return (total, Array(kept.dropFirst(offset).prefix(limit)))
        }
        return MCPSearchResponse(totalMatched: result.total, items: result.items, offset: offset)
    }

    /// The book when MCP may see all of it.
    static func sharedBook(id: String, in view: MCPCatalogView) throws -> SpokenWordBook? {
        guard let book = try view.catalog.spokenWordBookDetails(id: id, kind: .spokenWord),
              view.allows(book) else { return nil }
        return book
    }

    // MARK: - Podcasts and Radio

    func searchPodcasts(_ request: MCPSearchRequest) async -> MCPSearchResponse {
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

    func searchRadio(_ request: MCPSearchRequest, services: AppServices) async -> MCPSearchResponse {
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let offset = request.offset
        let limit = request.limit

        return await MainActor.run {
            let stations = services.radioStationsStore.stations.filter { station in
                let tags = station.tagNames ?? []
                return query.isEmpty
                    || station.name.lowercased().contains(query)
                    || (request.access.folders && station.folderName?.lowercased().contains(query) == true)
                    || tags.contains(where: { $0.lowercased().contains(query) })
            }
            let page = stations.dropFirst(offset).prefix(limit).map { station in
                let tags = (station.tagNames ?? []).prefix(3).joined(separator: ", ")
                return MCPSearchItem(
                    id: station.id,
                    kind: .radio,
                    title: station.name,
                    subtitle: [request.access.folders ? station.folderName : nil, tags.isEmpty ? nil : tags]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                )
            }
            return MCPSearchResponse(totalMatched: stations.count, items: Array(page), offset: offset)
        }
    }

    // MARK: - Folders

    static func executeFolderSearch(
        request: MCPSearchRequest,
        reader: LibraryCatalogReader,
        policy: MCPSharingPolicy = MCPSharingPolicy()
    ) async throws -> MCPSearchResponse {
        try request.authorizeOptions()
        guard let sourceID = request.filters?.sourceID, !sourceID.isEmpty else {
            throw MCPToolError.invalidArgument(
                "Browsing kind='folder' requires filters.source_id.",
                hint: "Call get_status(sections=['sources']) to obtain a valid source_id."
            )
        }
        guard policy.allows(sourceID: sourceID) else {
            throw MCPToolError.notFound("Source '\(sourceID)' was not found.", hint: "Call get_status(sections=['sources']) to list valid source IDs.")
        }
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
}
#endif
