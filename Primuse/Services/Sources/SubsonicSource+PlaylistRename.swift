import Foundation
import PrimuseKit

private enum PlaylistRenameError: LocalizedError {
    case readOnly
    case changed(String)
    case notConfirmed

    var errorDescription: String? {
        switch self {
        case .readOnly: String(localized: "server_admin_error_rejected")
        case .changed(let latest): String(format: String(localized: "lyrics_sources_document_changed %@"), latest)
        case .notConfirmed: String(localized: "metadata_writeback_media_readback_mismatch")
        }
    }
}

protocol ServerPlaylistRenamingConnector: MusicSourceConnector {
    func renameServerPlaylist(id: String, from original: String, to name: String) async throws
}

/// getPlaylist 也会返回所有成员。改名只解码表头，避免重新匹配或替换曲目。
private struct PlaylistRenameResponse: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let playlist: SubsonicPlaylistSummary?
}

extension SubsonicSource: ServerPlaylistRenamingConnector {
    func applyingPlaylistPermissions(_ playlist: ServerPlaylist, isAdmin: inout Bool?) async -> ServerPlaylist {
        guard playlist.isReadOnly, !playlist.canRenameWithReadOnlyTracks,
              !playlist.isSmartPlaylist || sourceType == .navidrome else { return playlist }
        if isAdmin == nil { isAdmin = await currentUserIsAdmin() }
        guard isAdmin == true else { return playlist }
        if !playlist.isSmartPlaylist { return playlist.withReadOnly(false) }
        var result = playlist
        result.canRenameWithReadOnlyTracks = true
        return result
    }

    private func playlistHeader(id: String) async throws -> SubsonicPlaylistSummary {
        let result: PlaylistRenameResponse = try await requestJSON(
            "getPlaylist", query: [URLQueryItem(name: "id", value: id)]
        )
        guard let header = result.playlist, header.id == id, header.name != nil else {
            throw PlaylistRenameError.notConfirmed
        }
        return header
    }

    func renameServerPlaylist(id: String, from original: String, to name: String) async throws {
        guard sourceType == .navidrome, !id.isEmpty, id != ServerPlaylistWritebackPolicy.starredPseudoPlaylistID,
              let title = Self.cleaned(name, unknown: "") else { throw PlaylistRenameError.readOnly }
        try await connect()
        let current = try await playlistHeader(id: id)
        let ownsPlaylist = current.owner.map { $0.caseInsensitiveCompare(username) == .orderedSame }
        if !(ownsPlaylist ?? (current.readonly != true)), await !currentUserIsAdmin() {
            throw PlaylistRenameError.readOnly
        }
        if current.name == title { return }
        if let latest = current.name, latest != original { throw PlaylistRenameError.changed(latest) }

        try Task.checkCancellation()
        let response: PlaylistRenameResponse = try await responseJSON("updatePlaylist", query: [
            URLQueryItem(name: "playlistId", value: id),
            URLQueryItem(name: "name", value: title)
        ])
        guard response.status == "ok" else {
            if response.error?.code == 50 { throw PlaylistRenameError.readOnly }
            throw Self.error(from: response.error)
        }
        guard try await playlistHeader(id: id).name == title else { throw PlaylistRenameError.notConfirmed }
    }
}

@MainActor
struct NavidromePlaylistRename {
    let source: MusicSource
    private let scope: String
    private let localID: String
    private let serverID: String
    let original: String
    private static var inFlight = Set<String>()

    static func find(_ playlist: Playlist, in store: SourcesStore) -> Self? {
        guard !playlist.isDeleted, ServerPlaylistIdentity.isMirrorPlaylist(playlist.id),
              ServerPlaylistMirror.allowsRename(playlist.id) else { return nil }
        for source in store.sources where source.type == .navidrome && source.isEnabled && !source.isDeleted {
            guard let id = ServerPlaylistWritebackPolicy.serverPlaylistID(
                fromMirrorPlaylistID: playlist.id, sourceID: source.id
            ) else { continue }
            return Self(source: source, scope: MusicSourceSecurityRevision.scopedFingerprint(for: source),
                        localID: playlist.id, serverID: id, original: playlist.name)
        }
        return nil
    }

    fileprivate func check(in store: SourcesStore, library: MusicLibrary) throws {
        try Task.checkCancellation()
        guard let current = store.source(id: source.id), current.isEnabled, !current.isDeleted,
              !MusicSourceSecurityRevision.hasPendingChange(for: source.id),
              MusicSourceSecurityRevision.scopedFingerprint(for: current) == scope,
              library.playlist(id: localID)?.isDeleted == false else { throw CancellationError() }
    }

    func save(_ name: String, in store: SourcesStore, library: MusicLibrary,
              connector: any ServerPlaylistRenamingConnector) async throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != original else { return }
        try check(in: store, library: library)
        guard connector.sourceID == source.id, ServerPlaylistMirror.allowsRename(localID),
              Self.inFlight.insert(localID).inserted else { throw PlaylistRenameError.readOnly }
        defer { Self.inFlight.remove(localID) }
        do {
            try await connector.renameServerPlaylist(id: serverID, from: original, to: title)
        } catch PlaylistRenameError.changed(let latest) {
            try check(in: store, library: library)
            ServerPlaylistMirror.applyRename(localID: localID, name: latest, library: library)
            throw PlaylistRenameError.changed(latest)
        }
        try check(in: store, library: library)
        ServerPlaylistMirror.applyRename(localID: localID, name: title, library: library)
    }
}

#if os(tvOS)
extension TVStore {
    func renameNavidromePlaylist(_ target: NavidromePlaylistRename, to name: String) async throws {
        let source = target.source
        try target.check(in: sourcesStore, library: library)
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        let connector = try await scanner.withRoutedSource(source) { routed in
            guard let provider = TVServerCatalogConnectorFactory.make(source: routed, credential: credential)
                as? any ServerPlaylistRenamingConnector else { throw PlaylistRenameError.readOnly }
            try await provider.connect()
            return provider
        }
        defer { Task { await connector.disconnect() } }
        try await target.save(name, in: sourcesStore, library: library, connector: connector)
    }
}
#else
extension RoutedSubsonicConnector: ServerPlaylistRenamingConnector {
    func renameServerPlaylist(id: String, from original: String, to name: String) async throws {
        try await routing.withMutation { connector in
            guard let provider = connector as? any ServerPlaylistRenamingConnector else {
                throw PlaylistRenameError.readOnly
            }
            try await provider.renameServerPlaylist(id: id, from: original, to: name)
        }
    }
}

extension NavidromePlaylistRename {
    func save(_ name: String, in store: SourcesStore, library: MusicLibrary, manager: SourceManager) async throws {
        guard await manager.sourceScopeIsCurrent(sourceID: source.id, expectedScope: scope),
              let provider = manager.connector(for: source) as? any ServerPlaylistRenamingConnector else {
            throw CancellationError()
        }
        try await save(name, in: store, library: library, connector: provider)
    }
}
#endif
