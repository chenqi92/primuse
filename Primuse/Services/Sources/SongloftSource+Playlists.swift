import Foundation
import PrimuseKit

struct SongloftPlaylistTarget: Sendable {
    let source: MusicSource
    let id: Int64
    let scope: String

    @MainActor
    static func find(_ playlistID: String, in store: SourcesStore) -> Self? {
        guard ServerPlaylistIdentity.isMirrorPlaylist(playlistID),
              !ServerPlaylistMirror.readOnlyPlaylistIDs.contains(playlistID) else { return nil }
        for source in store.sources where source.type == .songloft && source.isEnabled && !source.isDeleted {
            guard let raw = ServerPlaylistWritebackPolicy.serverPlaylistID(
                fromMirrorPlaylistID: playlistID, sourceID: source.id
            ), let id = Int64(raw), id > 1, String(id) == raw else { continue }
            return Self(source: source, id: id, scope: MusicSourceSecurityRevision.scopedFingerprint(for: source))
        }
        return nil
    }
}

struct SongloftPlaylistEdit: Sendable {
    let playlist: SongloftPlaylist
    let canMarkAudiobook: Bool
}

protocol SongloftPlaylistEditingConnector: MusicSourceConnector {
    func editableSongloftPlaylist(id: Int64) async throws -> SongloftPlaylistEdit
    func updateSongloftPlaylist(
        editing: SongloftPlaylistEdit, name: String, audiobook: Bool
    ) async throws -> ServerPlaylist
}

extension SongloftSource: ServerPlaylistCreatingConnector, ServerPlaylistRemovingConnector,
    ServerPlaylistReorderingConnector, ServerPlaylistDescriptionConnector, SongloftPlaylistEditingConnector {

    func createServerPlaylist(named name: String) async throws -> ServerPlaylist {
        let created = try await playlistRequest { try await client.createPlaylist(named: name) }
        return ServerPlaylist(
            id: String(created.id), name: created.name, coverArtReference: created.coverReference,
            trackIDs: [], reportedTrackCount: 0, descriptionText: created.description
        )
    }

    func editableSongloftPlaylist(id: Int64) async throws -> SongloftPlaylistEdit {
        let playlist = try await playlistRequest { try await client.editablePlaylist(id: id) }
        let supported = (try? await client.supportsPlaylistProgress()) == true
        try Task.checkCancellation()
        return SongloftPlaylistEdit(playlist: playlist, canMarkAudiobook: supported)
    }

    func updateSongloftPlaylist(
        editing: SongloftPlaylistEdit, name: String, audiobook: Bool
    ) async throws -> ServerPlaylist {
        let original = editing.playlist
        let toggle = editing.canMarkAudiobook && original.isAudiobook != audiobook ? audiobook : nil
        let updated = try await playlistRequest {
            try await client.updatePlaylist(
                id: original.id, name: name == original.name ? nil : name,
                audiobook: toggle, expected: original
            )
        }
        if toggle != nil || updated.isAudiobook { SongloftAudiobookIndex.invalidate(sourceID: sourceID) }
        return try await serverPlaylistForReordering(id: String(updated.id))
    }

    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist {
        let key = try playlistID(id)
        _ = try await playlistRequest {
            try await client.updatePlaylist(id: key, description: PlaylistDescriptionPolicy.normalized(description))
        }
        return try await serverPlaylistForReordering(id: id)
    }

    func removeFromServerPlaylist(id: String, itemIDs: Set<String>) async throws -> ServerPlaylistRemovalResult {
        let key = try playlistID(id)
        let targets = Set(try itemIDs.map(trackID))
        do {
            let result = try await playlistRequest { try await client.removeSongs(targets, fromPlaylist: key) }
            if result.playlist.isAudiobook { SongloftAudiobookIndex.invalidate(sourceID: sourceID) }
            return .updated(try await mirror(result))
        } catch ServerPlaylistAppendError.readOnly {
            return .readOnly(try await serverPlaylistForReordering(id: id).withReadOnly(true))
        }
    }

    func serverPlaylistForReordering(id: String) async throws -> ServerPlaylist {
        let key = try playlistID(id)
        let contents = try await playlistRequest { try await client.playlistContents(id: key) }
        return try await mirror(contents)
    }

    func reorderServerPlaylist(
        id: String, expectedTrackIDs: [String], orderedTrackIDs: [String]
    ) async throws -> ServerPlaylistReorderResult {
        let key = try playlistID(id)
        let expected = try expectedTrackIDs.map(trackID)
        let ordered = try orderedTrackIDs.map(trackID)
        do {
            let result = try await playlistRequest {
                try await client.reorderPlaylist(id: key, expected: expected, ordered: ordered)
            }
            if result.playlist.isAudiobook { SongloftAudiobookIndex.invalidate(sourceID: sourceID) }
            return .updated(try await mirror(result))
        } catch ServerPlaylistReorderError.changedOnServer {
            return .changed(try await serverPlaylistForReordering(id: id))
        } catch ServerPlaylistAppendError.readOnly {
            return .readOnly(try await serverPlaylistForReordering(id: id).withReadOnly(true))
        }
    }

    private func mirror(_ contents: SongloftPlaylistContents) async throws -> ServerPlaylist {
        let playlist = contents.playlist
        return ServerPlaylist(
            id: String(playlist.id), name: playlist.name, coverArtReference: playlist.coverReference,
            trackIDs: contents.ids.map(String.init),
            tracks: try await client.playlistTracks(ids: contents.ids, playlistID: playlist.id),
            reportedTrackCount: contents.ids.count, descriptionText: playlist.description
        )
    }

    private func playlistRequest<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch SongloftPlaylistWriteError.readOnly, SongloftServiceError.badServerResponse(403) {
            throw ServerPlaylistAppendError.readOnly
        } catch SongloftPlaylistWriteError.changed {
            throw ServerPlaylistReorderError.changedOnServer
        } catch SongloftPlaylistWriteError.notConfirmed {
            throw SongloftServiceError.invalidResponse
        }
    }

    private func playlistID(_ text: String) throws -> Int64 {
        guard let key = Int64(text), key > 1, String(key) == text else { throw ServerPlaylistAppendError.readOnly }
        return key
    }

    private func trackID(_ text: String) throws -> Int64 {
        guard let key = Int64(text), key > 0, String(key) == text else { throw SongloftServiceError.invalidResponse }
        return key
    }
}

#if !os(tvOS)
extension RoutedSongloftConnector: ServerPlaylistCreatingConnector, ServerPlaylistRemovingConnector,
    ServerPlaylistReorderingConnector, ServerPlaylistDescriptionConnector, SongloftPlaylistEditingConnector {
    func editableSongloftPlaylist(id: Int64) async throws -> SongloftPlaylistEdit {
        try await routing.withRead { connector in
            guard let provider = connector as? any SongloftPlaylistEditingConnector else { throw ServerPlaylistAppendError.readOnly }
            return try await provider.editableSongloftPlaylist(id: id)
        }
    }

    func updateSongloftPlaylist(
        editing: SongloftPlaylistEdit, name: String, audiobook: Bool
    ) async throws -> ServerPlaylist {
        try await routing.withMutation { connector in
            guard let provider = connector as? any SongloftPlaylistEditingConnector else { throw ServerPlaylistAppendError.readOnly }
            return try await provider.updateSongloftPlaylist(editing: editing, name: name, audiobook: audiobook)
        }
    }

    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistDescriptionConnector else { throw ServerPlaylistAppendError.readOnly }
            return try await provider.updateServerPlaylistDescription(id: id, description: description)
        }
    }

    func removeFromServerPlaylist(id: String, itemIDs: Set<String>) async throws -> ServerPlaylistRemovalResult {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistRemovingConnector else { throw ServerPlaylistAppendError.readOnly }
            return try await provider.removeFromServerPlaylist(id: id, itemIDs: itemIDs)
        }
    }

    func serverPlaylistForReordering(id: String) async throws -> ServerPlaylist {
        try await routing.withRead { connector in
            guard let provider = connector as? any ServerPlaylistReorderingConnector else { throw ServerPlaylistReorderError.readOnly }
            return try await provider.serverPlaylistForReordering(id: id)
        }
    }

    func reorderServerPlaylist(
        id: String, expectedTrackIDs: [String], orderedTrackIDs: [String]
    ) async throws -> ServerPlaylistReorderResult {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistReorderingConnector else { throw ServerPlaylistReorderError.readOnly }
            return try await provider.reorderServerPlaylist(id: id, expectedTrackIDs: expectedTrackIDs, orderedTrackIDs: orderedTrackIDs)
        }
    }
}
#endif
