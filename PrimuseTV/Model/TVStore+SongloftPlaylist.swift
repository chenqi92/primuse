#if os(tvOS)
import Foundation
import PrimuseKit

extension TVStore {
    func loadSongloftEdit(_ target: SongloftPlaylistTarget) async throws -> SongloftPlaylistEdit {
        let connector = try await songloftConnector(source: target.source, scope: target.scope)
        defer { Task { await connector.disconnect() } }
        let result = try await connector.editableSongloftPlaylist(id: target.id)
        try checkSongloftScope(source: target.source, scope: target.scope)
        return result
    }

    func saveSongloftEdit(
        _ target: SongloftPlaylistTarget, editing: SongloftPlaylistEdit, name: String, audiobook: Bool
    ) async throws {
        let connector = try await songloftConnector(source: target.source, scope: target.scope)
        defer { Task { await connector.disconnect() } }
        let result = try await connector.updateSongloftPlaylist(editing: editing, name: name, audiobook: audiobook)
        try checkSongloftScope(source: target.source, scope: target.scope)
        ServerPlaylistMirror.applyAppended(result, source: target.source, library: library)
        if audiobook || editing.playlist.isAudiobook {
            Task {
                guard (try? checkSongloftScope(source: target.source, scope: target.scope)) != nil else { return }
                _ = await runServerCatalogScan(source: target.source)
            }
        }
    }

    enum SongloftMemberAction { case up, down, remove }

    func changeSongloftMember(
        _ action: SongloftMemberAction, trackID: Int64, target: SongloftPlaylistTarget
    ) async throws {
        let source = target.source
        let id = String(target.id)
        let connector = try await songloftConnector(source: source, scope: target.scope)
        defer { Task { await connector.disconnect() } }
        let changed: ServerPlaylist
        switch action {
        case .remove:
            switch try await connector.removeFromServerPlaylist(id: id, itemIDs: [String(trackID)]) {
            case .updated(let result): changed = result
            case .readOnly: throw ServerPlaylistAppendError.readOnly
            }
        case .up, .down:
            let current = try await connector.serverPlaylistForReordering(id: id)
            try checkSongloftScope(source: source, scope: target.scope)
            guard let index = current.trackIDs.firstIndex(of: String(trackID)) else {
                throw ServerPlaylistReorderError.changedOnServer
            }
            let destination = index + (action == .up ? -1 : 1)
            guard current.trackIDs.indices.contains(destination) else { return }
            var ordered = current.trackIDs
            ordered.swapAt(index, destination)
            switch try await connector.reorderServerPlaylist(
                id: id, expectedTrackIDs: current.trackIDs, orderedTrackIDs: ordered
            ) {
            case .updated(let result): changed = result
            case .readOnly: throw ServerPlaylistReorderError.readOnly
            case .changed(let result):
                try checkSongloftScope(source: source, scope: target.scope)
                ServerPlaylistMirror.applyAppended(result, source: source, library: library)
                throw ServerPlaylistReorderError.changedOnServer
            }
        }
        try checkSongloftScope(source: source, scope: target.scope)
        ServerPlaylistMirror.applyAppended(changed, source: source, library: library)
    }

    func addSongloftSongs(
        _ pending: TVAddToPlaylistRequest, source: MusicSource, scope: String, playlistID: String?
    ) async throws {
        try checkSongloftScope(source: source, scope: scope)
        guard !pending.songIDs.isEmpty else { return }
        func itemID(_ song: Song) throws -> String {
            guard song.sourceID == source.id, let id = SongloftAPIProtocol.trackID(from: song.filePath) else {
                throw ServerPlaylistAppendError.readOnly
            }
            return String(id)
        }
        var itemIDs: [String] = []
        if pending.songIDs.count == 1, let song = playableSong(id: pending.songIDs[0]) {
            itemIDs.append(try itemID(song))
        } else {
            let limit = LibraryScale.maxMaterializedRows
            for start in stride(from: 0, to: pending.songIDs.count, by: limit) {
                try Task.checkCancellation()
                let batch = Array(pending.songIDs[start...].prefix(limit))
                guard let songs = await library.visibleSongsOffTheMain(ids: batch), songs.count == batch.count else {
                    throw ServerPlaylistAppendError.notConfirmed
                }
                for song in songs { itemIDs.append(try itemID(song)) }
            }
        }
        let connector = try await songloftConnector(source: source, scope: scope)
        defer { Task { await connector.disconnect() } }
        let id: String
        if let playlistID {
            id = playlistID
        } else {
            let created = try await connector.createServerPlaylist(named: pending.title)
            try checkSongloftScope(source: source, scope: scope)
            ServerPlaylistMirror.applyCreated(created, source: source, library: library)
            id = created.id
        }
        let updated = try await connector.appendToServerPlaylist(id: id, itemIDs: itemIDs)
        try checkSongloftScope(source: source, scope: scope)
        ServerPlaylistMirror.applyAppended(updated, source: source, library: library)
    }

    private func checkSongloftScope(source: MusicSource, scope: String) throws {
        try Task.checkCancellation()
        guard source.type == .songloft, let current = sourcesStore.source(id: source.id),
              current.isEnabled, !current.isDeleted, !MusicSourceSecurityRevision.hasPendingChange(for: source.id),
              MusicSourceSecurityRevision.scopedFingerprint(for: current) == scope else { throw CancellationError() }
    }

    /// 只在建立连接时切换地址，写请求即使超时也不向第二个地址重放。
    func songloftConnector(source: MusicSource, scope: String) async throws -> SongloftSource {
        try checkSongloftScope(source: source, scope: scope)
        let credential = TVCredentialStore.credential(for: source, bundle: credentialBundle)
        let connector = try await scanner.withRoutedSource(source) { routed in
            guard let connector = TVServerCatalogConnectorFactory.make(source: routed, credential: credential)
                as? SongloftSource else { throw ServerPlaylistAppendError.readOnly }
            try await connector.connect()
            return connector
        }
        try checkSongloftScope(source: source, scope: scope)
        return connector
    }
}
#endif
