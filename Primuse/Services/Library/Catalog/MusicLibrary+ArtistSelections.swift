import Foundation
import PrimuseKit

/// 只在编辑期间保留这一份歌单的顺序。未下载、停用源和待匹配的成员在原位置保留。
struct ArtistSelectionDraft: Identifiable {
    enum Cover {
        case unchanged, automatic, image(Data)
    }

    let id: String
    let original: Playlist?
    let artistID: String
    let artistKey: String
    var name: String
    var cover: Cover = .unchanged
    // crash-pattern: allow song-id-collection-property 单份精选的编辑前成员，关闭编辑器即释放
    let originalIDs: [String]
    // crash-pattern: allow song-id-collection-property 用户在当前精选中明确选中的成员
    var ids: [String]

    @MainActor
    init(artistID: String, artistName: String, playlist: Playlist?, library: MusicLibrary) {
        self.artistID = artistID
        artistKey = LibraryFavoritesStore.shared.favoriteID(forArtistNamed: artistName)
        original = playlist
        id = playlist?.id ?? UUID().uuidString
        name = playlist?.name ?? ""
        originalIDs = playlist.map { library.playlistMemberIDs($0.id) } ?? []
        ids = originalIDs
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSave: Bool { !trimmedName.isEmpty && !ids.isEmpty }
    var isModified: Bool {
        guard case .unchanged = cover else { return true }
        return name != (original?.name ?? "") || ids != originalIDs
    }

    mutating func toggle(_ id: String) {
        if ids.contains(id) { ids.removeAll { $0 == id } }
        else { ids.append(id) }
    }

    mutating func move(_ id: String, by offset: Int) {
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.insert(ids.remove(at: index), at: index + offset)
    }
}

/// 与普通艺人页使用同一个合作艺人索引，范围限定为已启用的音乐，搜索仍覆盖所有页。
struct ArtistSelectionQuery: LibraryListQuery {
    let artistID: String?
    let search: String
    var libraryScope: LibrarySongScope = .visible
    /// 只列这一组(专辑、艺人、歌单成员)里落在 `libraryScope` 内的歌。
    var group: LibrarySongPickerGroup? = nil

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        var rows: LibraryRowList
        if let group {
            rows = try catalog.songPickerRowList(group, scope: libraryScope)
        } else if let artistID {
            rows = try catalog.artistSelectionRowList(artistID: artistID)
        } else {
            rows = try catalog.rowList(libraryScope)
        }
        if let query = LibraryFindPolicy.query(search) {
            rows = group == nil
                ? try catalog.songRowList(rows, matching: query)
                : try catalog.songPickerRowList(rows, matching: query)
        }
        return LibraryListRows(ids: rows.rowids, sections: [], revision: rows.revision)
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Song] {
        try LibrarySongListQuery(.scope(libraryScope)).materialize(ids, catalog: catalog, rowCache: rowCache)
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool {
        if change.invalidatesEverything { return true }
        // 限定在一个源上时,别的源在扫描不用重查。
        if let sourceID = libraryScope.sourceID, let touched = change.touchedSourceIDs, !touched.contains(sourceID) { return false }
        // 歌单成员是给定的几行,没在查找时歌改了内容也还是这几行;多过一批上限的连增删都不重查(`songPickerRowList` 照原样给)。
        if case .rows(let rowids)? = group, LibraryFindPolicy.query(search) == nil {
            return change.changesMembership && rowids.count <= LibraryScale.maxMaterializedRows
        }
        return change.changesMembership || !change.updatedRowids.isEmpty
    }
}

extension MusicLibrary {
    func artistSelections(for name: String) -> [Playlist] {
        let key = LibraryFavoritesStore.shared.favoriteID(forArtistNamed: name)
        return allPlaylists.filter {
            $0.artistSelectionKey == key && Self.allowsRename($0) && $0.allowsManualSongMembership
        }
    }

    /// 只校验新选中的歌。编辑过程中源暂不可用时，保留旧成员，避免从可见列表反推删除。
    func saveArtistSelection(_ draft: ArtistSelectionDraft) async throws {
        guard draft.canSave, let reader = readableCatalogReader else { throw LibraryCatalogReaderError.unavailable }
        let additions = Set(draft.ids).subtracting(draft.originalIDs)
        if !additions.isEmpty {
            let artistID = draft.artistID
            let valid = try await reader.read { catalog in
                let rows = try catalog.artistSelectionRowList(artistID: artistID)
                var needed = Set<Int32>()
                let ids = Array(additions)
                for start in stride(from: 0, to: ids.count, by: LibraryScale.maxMaterializedRows) {
                    let end = min(ids.count, start + LibraryScale.maxMaterializedRows)
                    needed.formUnion(try catalog.rowids(forIDs: Array(ids[start..<end])).compactMap { $0 })
                }
                guard needed.count == additions.count else { return false }
                for row in rows.rowids {
                    needed.remove(row)
                    if needed.isEmpty { break }
                }
                return needed.isEmpty
            }
            guard valid else { throw LibraryCatalogReaderError.unavailable }
        }

        var uploadedID: String?
        if case .image(let data) = draft.cover {
            guard let saved = await MetadataAssetStore.shared.storeCustomArtwork(data) else {
                throw CocoaError(.fileWriteUnknown)
            }
            uploadedID = saved
        }
        try Task.checkCancellation()
        let index = allPlaylists.firstIndex { $0.id == draft.id }
        let current = index.map { allPlaylists[$0] }
        guard isReady, current == draft.original,
              playlistMemberIDs(draft.id) == draft.originalIDs,
              current.map({ Self.allowsRename($0) && $0.artistSelectionKey == draft.artistKey }) ?? true else {
            throw LibraryCatalogReaderError.unavailable
        }
        let owner = LibraryArtworkOwner(kind: .playlist, id: draft.id)
        if let uploadedID {
            guard setUploadedArtwork(contentID: uploadedID, for: owner) else { throw CocoaError(.fileWriteUnknown) }
        } else if case .automatic = draft.cover, current != nil {
            guard setAutomaticArtwork(for: owner) else { throw CocoaError(.fileWriteUnknown) }
        }
        var playlist = current ?? Playlist(id: draft.id, name: draft.trimmedName)
        playlist.name = draft.trimmedName
        playlist.artistSelectionKey = draft.artistKey
        if current == nil || draft.ids != draft.originalIDs {
            // 显式改序以编辑器的顺序为准，仍位于开头的置顶曲目继续置顶。
            let pinned = Set(playlist.pinnedSongIDs)
            playlist.pinnedSongIDs = Array(draft.ids.prefix { pinned.contains($0) })
            playlistSongIDs[draft.id] = draft.ids
        }
        if let index { allPlaylists[index] = stampedPlaylist(playlist) }
        else { allPlaylists.append(stampedPlaylist(playlist)) }
        commitPlaylistEdits([draft.id])
    }
}
