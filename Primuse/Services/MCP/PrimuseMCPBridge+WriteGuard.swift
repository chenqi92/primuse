#if os(macOS)
import Foundation
import PrimuseKit

/// Which playlists MCP can see and edit.
///
/// A playlist the user hid, or whose group is hidden, does not exist for MCP: it is answered with
/// the same "not found" as an unknown id, including while hidden playlists are unlocked in the app.
/// Apple Music playlists are treated the same way.
struct MCPPlaylistAccess: Sendable {
    var isHidden: @MainActor @Sendable (_ playlistID: String, _ smart: Bool) -> Bool
    /// Whether changes to the playlist are passed on to a server.
    var isLinked: @MainActor @Sendable (_ playlistID: String) -> Bool

    static let live = MCPPlaylistAccess(
        isHidden: { id, smart in
            PlaylistHiddenState.shared.isHidden(PlaylistGrouping.reference(id: id, smart: smart))
        },
        isLinked: { id in !PlaylistServerLinkStore.shared.links(forPlaylist: id).isEmpty }
    )

    static func notFound(_ id: String) -> MCPToolError {
        MCPToolError.notFound("Playlist '\(id)' was not found.", hint: "Call search(kind='playlist') to list valid playlist IDs.")
    }

    private static func isAppleMusic(_ id: String) -> Bool {
        AppleMusicLibraryIdentity.isMirrorPlaylist(id) || id == AppleMusicLibraryIdentity.notInPlaylistCollectionID
    }

    // MARK: Reading

    @MainActor
    func playlists(in library: MusicLibrary) -> [Playlist] {
        library.playlists.filter { !$0.isDeleted && !Self.isAppleMusic($0.id) && !isHidden($0.id, false) }
    }

    @MainActor
    func smartPlaylists(in library: MusicLibrary) -> [SmartPlaylist] {
        library.smartPlaylists.filter { !$0.isDeleted && !isHidden($0.id, true) && !referencesHiddenPlaylist($0) }
    }

    /// Only what `playlists(in:)` lists. `library.playlist(id:)` would also find records that are
    /// not playlists to the user, such as the disliked songs.
    @MainActor
    func playlist(id: String, in library: MusicLibrary) -> Playlist? {
        playlists(in: library).first { $0.id == id }
    }

    @MainActor
    func smartPlaylist(id: String, in library: MusicLibrary) -> SmartPlaylist? {
        smartPlaylists(in: library).first { $0.id == id }
    }

    /// A smart playlist built on a hidden playlist would show what is in it.
    @MainActor
    private func referencesHiddenPlaylist(_ smart: SmartPlaylist) -> Bool {
        smart.mcpRules.contains { rule in
            rule.field == .isInPlaylist && (isHidden(rule.value, false) || isHidden(rule.value, true))
        }
    }

    // MARK: Writing

    /// The playlist when MCP may edit it. Call on the main actor in the same step as the edit, so
    /// a link made or a playlist hidden while the request was running still counts.
    @MainActor
    func editablePlaylist(id: String, in library: MusicLibrary) throws -> Playlist {
        guard let playlist = library.playlist(id: id), !playlist.isDeleted,
              !Self.isAppleMusic(id), !isHidden(id, false),
              !MusicLibrary.recordPlaylistIDs.contains(id) else {
            throw Self.notFound(id)
        }
        if MirrorPlaylistIdentity.isMirrorPlaylist(id) || id == ServerPlaylistWritebackPolicy.starredPseudoPlaylistID {
            throw MCPToolError.readOnlyMirrorPlaylist(id)
        }
        if id == MusicLibrary.likedSongsPlaylistID {
            throw MCPToolError.serverWriteBlocked(
                "'\(playlist.name)' is kept in step with favorites on connected servers and cannot be edited through MCP."
            )
        }
        if isLinked(id) {
            throw MCPToolError.serverWriteBlocked(
                "Playlist '\(playlist.name)' is linked to a server playlist, so an edit here would change it on the server too."
            )
        }
        return playlist
    }
}

extension SmartPlaylist {
    /// Every rule, including those in nested groups and the flat list older versions read.
    var mcpRules: [SmartPlaylistRule] {
        var found = rules
        var pending = ruleGroups ?? []
        while let group = pending.popLast() {
            found += group.rules
            pending += group.subgroups
        }
        return found
    }

    func authorizeMCPAccess(_ scope: MCPAccessScope) throws {
        let subject = "Smart playlist '\(name)'"
        if mcpDependsOnHistory { try scope.authorize([.history], subject: subject) }
        if mcpRules.contains(where: { $0.field == .directory }) {
            try scope.authorize([.folders], subject: subject)
        }
    }

    /// Whether its songs or their order follow from what the user has played.
    var mcpDependsOnHistory: Bool {
        sortField == .playCount || sortField == .lastPlayedAt
            || mcpRules.contains { $0.field == .playCount || $0.field == .lastPlayedAt }
    }
}

/// Favorites that would leave this Mac.
///
/// A favorite can travel further than the server it came from: it reaches the user's other devices
/// through iCloud, and each of them passes it on to the servers it knows. What decides is therefore
/// whether a source is of a kind that takes favorites, not whether this Mac would send it now.
enum MCPFavoriteGuard {
    /// - Parameter likedSongsAreLinked: The Liked Songs list itself is linked to a server playlist.
    static func blocksSong(sourceType: MusicSourceType?, likedSongsAreLinked: Bool) -> Bool {
        guard !likedSongsAreLinked, let sourceType else { return true }
        if ServerFavoriteWritebackPolicy.supports(sourceType) { return true }
        // Likes are also written into album.nfo next to the music. In a folder on this Mac that is
        // a local file; on a share or a file server it is a change on that server.
        return sourceType != .local && LibraryFolderMarksPolicy.supports(sourceType)
    }

    /// Albums and artists are matched by name across every source, so one server that takes them is enough.
    static func blocksCollections(sources: [MusicSource]) -> Bool {
        sources.contains { !$0.isDeleted && $0.type.supportsServerCollectionFavorites }
    }
}
#endif
