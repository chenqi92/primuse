import Foundation
import PrimuseKit

/// 歌单页「添加歌曲」加到哪里:本机歌单直接写;服务器上的歌单经那台服务器写,只收它自己的歌。
enum PlaylistSongAdditionTarget: Equatable {
    case local
    case server(sourceID: String)

    /// nil:这张歌单加不了歌,页面不放按钮。
    /// 从本机歌单「保持同步」镜像过去的服务器歌单也算加不了:下一次对齐会把本机歌单里没有的歌删掉,加进去的歌过一会儿就没了。
    /// `links` 只有测试会传。
    @MainActor
    static func resolve(_ playlist: Playlist?, sources: [MusicSource], links: [PlaylistServerLink]? = nil) -> Self? {
        if PlaylistSongAdditionDraft.allows(playlist) { return .local }
        guard let playlist, !playlist.isDeleted, !playlist.isPurged,
              ServerPlaylistIdentity.isMirrorPlaylist(playlist.id),
              !ServerPlaylistMirror.readOnlyPlaylistIDs.contains(playlist.id) else { return nil }
        for source in sources
        where source.isEnabled && !source.isDeleted && ServerPlaylistWritebackPolicy.supports(source.type) {
            guard let serverID = ServerPlaylistWritebackPolicy.serverPlaylistID(
                fromMirrorPlaylistID: playlist.id, sourceID: source.id
            ) else { continue }
            let supportsRemoving = ServerPlaylistWritebackPolicy.supportsRemoving(source.type)
            let followsLocalPlaylist = (links ?? PlaylistServerLinkStore.shared.activeLinks).contains { link in
                link.sourceID == source.id && link.serverPlaylistID == serverID
                    && PlaylistServerLinkPolicy.effectiveMode(link.mode, supportsRemoving: supportsRemoving) == .mirror
            }
            return followsLocalPlaylist ? nil : .server(sourceID: source.id)
        }
        return nil
    }

    /// 能挑的歌。
    var scope: LibrarySongScope {
        switch self {
        case .local: .visibleMusic
        case .server(let sourceID): LibrarySongScope(kinds: [.music], sourceID: sourceID)
        }
    }

    var sourceID: String? {
        guard case .server(let sourceID) = self else { return nil }
        return sourceID
    }
}

/// 「添加歌曲」里勾着的歌。换页、换查找、进出专辑和歌单都留着,最后一次写进去。
struct PlaylistSongAdditionDraft {
    /// 整组里还能加的歌勾了多少。
    enum GroupState: Equatable {
        /// 都已经在歌单里,没有可加的。
        case nothingToAdd
        case someLeft
        case allChosen
    }

    /// 服务器歌单加完之后的首数。
    struct ServerOutcome: Equatable {
        let added: Int
        let skipped: Int
    }

    /// 一次「全选」最多这么多首:逐首的 id 要留在内存里,服务器歌单还要一百首一次地发。
    static let groupSelectionLimit = 20_000

    // crash-pattern: allow song-id-collection-property 当前目标歌单已有的成员，退出选歌界面即释放
    private(set) var existing: Set<String> = []
    // crash-pattern: allow song-id-collection-property 本次跨页勾选的顺序
    private(set) var ids: [String] = []
    private var sourceByID: [String: String] = [:]

    static func allows(_ playlist: Playlist?) -> Bool {
        guard let playlist, !playlist.isDeleted, !playlist.isPurged,
              playlist.allowsManualSongMembership, playlist.artistSelectionKey == nil else { return false }
        return playlist.id != MusicLibrary.likedSongsPlaylistID && !MusicLibrary.recordPlaylistIDs.contains(playlist.id)
    }

    mutating func updateExisting(_ members: Set<String>) {
        existing = members
        ids.removeAll { members.contains($0) }
        sourceByID = sourceByID.filter { !members.contains($0.key) }
    }

    func isSelected(_ id: String) -> Bool { sourceByID[id] != nil }

    mutating func toggle(_ song: Song) {
        guard !existing.contains(song.id) else { return }
        if sourceByID.removeValue(forKey: song.id) == nil {
            sourceByID[song.id] = song.sourceID
            ids.append(song.id)
        } else {
            ids.removeAll { $0 == song.id }
        }
    }

    /// 接在已经勾着的后面,先后同这一组;已经在歌单里的、勾过的跳过。
    mutating func select(_ picks: [LibrarySongPick]) {
        for pick in picks where !existing.contains(pick.id) && sourceByID[pick.id] == nil {
            sourceByID[pick.id] = pick.sourceID
            ids.append(pick.id)
        }
    }

    mutating func deselect(_ picks: [LibrarySongPick]) {
        let dropped = Set(picks.map(\.id))
        for id in dropped { sourceByID[id] = nil }
        ids.removeAll { dropped.contains($0) }
    }

    func groupState(_ picks: [LibrarySongPick]) -> GroupState {
        var state = GroupState.nothingToAdd
        for pick in picks where !existing.contains(pick.id) {
            guard isSelected(pick.id) else { return .someLeft }
            state = .allChosen
        }
        return state
    }

    /// 只复核这次勾选的 id。分页、搜索和同步都不能让没有出现在当前页的成员被移除。
    @MainActor
    func append(to playlistID: String, in library: MusicLibrary) async throws {
        guard !ids.isEmpty, Self.allows(library.playlist(id: playlistID)),
              let reader = library.readableCatalogReader else { throw LibraryCatalogReaderError.unavailable }
        let asked = ids
        let valid = try await reader.read { try $0.songIDs(asked, inScope: .visibleMusic) }
        try Task.checkCancellation()
        guard Self.allows(library.playlist(id: playlistID)) else { throw LibraryCatalogReaderError.unavailable }
        let disabled = library.disabledSourceIDs
        let additions = asked.filter { id in
            guard valid.contains(id), let source = sourceByID[id] else { return false }
            return !disabled.contains(source)
        }
        guard !additions.isEmpty else { throw LibraryCatalogReaderError.unavailable }
        library.add(songIDs: additions, toPlaylist: playlistID)
    }

    /// 写进服务器歌单,服务器确认才算加上。首数按动手那一刻勾着的算:写成之后镜像跟着变,勾选会被清掉。
    @MainActor
    func append(
        toServerPlaylist playlistID: String, sourceID: String, in library: MusicLibrary,
        sourcesStore: SourcesStore, sourceManager: SourceManager
    ) async throws -> ServerOutcome {
        let target = PlaylistSongAdditionTarget.server(sourceID: sourceID)
        func writableSource() throws -> MusicSource {
            if ServerPlaylistMirror.readOnlyPlaylistIDs.contains(playlistID) { throw ServerPlaylistAppendError.readOnly }
            guard PlaylistSongAdditionTarget.resolve(
                library.playlist(id: playlistID), sources: sourcesStore.sources
            ) == target, let source = sourcesStore.source(id: sourceID) else { throw ServerPlaylistTargetError.sourceUnavailable }
            return source
        }
        _ = try writableSource()
        let asked = ids
        guard !asked.isEmpty, let reader = library.readableCatalogReader else { throw LibraryCatalogReaderError.unavailable }
        let scope = target.scope
        let valid = try await reader.read { try $0.songIDs(asked, inScope: scope) }
        try Task.checkCancellation()
        let source = try writableSource()
        // 挑的时候在、现在不在曲库里的,和对不上服务端曲目的一样算没加进去,不悄悄少几首。
        let additions = asked.filter { valid.contains($0) }
        guard !additions.isEmpty else { return ServerOutcome(added: 0, skipped: asked.count) }
        let unmatched = try await ServerPlaylistAppendService.append(
            ids: additions, toMirrorPlaylist: playlistID, source: source, library: library, sourceManager: sourceManager
        )
        return ServerOutcome(added: additions.count - unmatched, skipped: asked.count - additions.count + unmatched)
    }
}
