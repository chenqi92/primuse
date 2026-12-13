import Foundation
import PrimuseKit

/// 资料库收藏按保存的顺序显示。专辑、艺人复用对账结果，目录和书等待各自的索引。
/// 暂时答不全时返回 nil，入口保留上一份，不能把读不到当成已删除。
@MainActor
enum LibraryHubPins {
    static func visible(
        library: MusicLibrary,
        playlists: [Playlist],
        folderIndex: LibraryFolderIndex?,
        store: FavoriteCollectionStore = .shared
    ) -> [LibraryPinReference]? {
        let references = store.references(library: library)
        let membership = store.membership(library: library)
        guard library.isUsable, membership.isComplete else { return nil }
        var shown: [LibraryPinReference] = []
        for pin in references {
            guard let present = exists(
                pin, library: library, playlists: playlists, folderIndex: folderIndex, membership: membership
            ) else { return nil }
            if present { shown.append(pin) }
        }
        return shown
    }

    /// 这一项此刻在不在资料库里;nil:目录此刻答不了。
    static func exists(
        _ pin: LibraryPinReference, library: MusicLibrary, playlists: [Playlist], folderIndex: LibraryFolderIndex?,
        membership: FavoriteCollectionStore.Membership
    ) -> Bool? {
        switch pin.kind {
        case .album: return membership.albums[pin.itemID] != nil
        case .artist: return membership.artists[pin.itemID] != nil
        case .playlist:
            return pin.itemID == MusicLibrary.likedSongsPlaylistID || playlists.contains { $0.id == pin.itemID }
        case .folder:
            guard let folderIndex else { return library.catalogHost == nil ? false : nil }
            return pin.folderNodeID.flatMap { folderIndex.node(withID: $0) } != nil
        case .book:
            if library.catalogHost == nil { return library.spokenWordBookIDs.values.contains(pin.itemID) }
            return FavoriteBookCatalog.shared.contains(id: pin.itemID, library: library)
        }
    }
}

extension FavoriteBookCatalog {
    /// 收藏的书在不在书架上(模型不在内存里时):问到了这本书为真;问过了、不是书架上的书为假;
    /// 还在第一次问、读失败为 nil(答不了)。再问的时候照旧给上一次的答案,同卡片。
    func contains(id: String, library: MusicLibrary) -> Bool? {
        if book(id: id, library: library) != nil { return true }
        if case .some(.none) = books[id] { return false }
        return nil
    }
}

/// 资料库导航栈里按值压进来的详情页怎么等曲库(U3c):专辑页、艺人页从曲库目录答(详情页单元),歌单页的歌按 id 取、
/// 计数与摘要不读整库数组(19a,Mac 的 `.playlistDetail` 同),都随「曲库可用」就画,不占用模型。
enum LibraryStackDetail: CaseIterable {
    case album, artist, playlist

    var readiness: LibraryPageReadiness { .catalog }
}
