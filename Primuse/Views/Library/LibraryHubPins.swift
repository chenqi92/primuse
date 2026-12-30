import Foundation
import PrimuseKit

/// 收藏按保存的顺序显示。首次进入先展示能确认的条目，只有完整结果才可用于计数或替换上一份。
@MainActor
enum LibraryHubPins {
    struct Shelf {
        let pins: [LibraryPinReference]
        let isComplete: Bool

        var complete: [LibraryPinReference]? { isComplete ? pins : nil }

        func showing(previous: [LibraryPinReference]?) -> [LibraryPinReference]? {
            if isComplete { return pins }
            if let previous, !previous.isEmpty { return previous }
            return pins.isEmpty ? previous : pins
        }
    }

    static func visible(
        library: MusicLibrary,
        playlists: [Playlist],
        folderIndex: LibraryFolderIndex?,
        store: FavoriteCollectionStore = .shared
    ) -> [LibraryPinReference]? {
        shelf(library: library, playlists: playlists, folderIndex: folderIndex, store: store).complete
    }

    static func shelf(
        library: MusicLibrary, playlists: [Playlist], folderIndex: LibraryFolderIndex?,
        store: FavoriteCollectionStore = .shared
    ) -> Shelf {
        guard library.isUsable else { return Shelf(pins: [], isComplete: false) }
        let references = store.references(library: library)
        let membership = store.membership(library: library)
        var complete = membership.isComplete
        var awaitingBook = false
        var shown: [LibraryPinReference] = []
        for pin in references {
            if !membership.isComplete, pin.kind == .album || pin.kind == .artist { continue }
            // 每本书都要读章节。首轮只启动一本，已读过的书和其他收藏仍然可以展示。
            if pin.kind == .book, awaitingBook, FavoriteBookCatalog.shared.books[pin.itemID] == nil { continue }
            guard let present = exists(
                pin, library: library, playlists: playlists, folderIndex: folderIndex, membership: membership
            ) else {
                complete = false
                if pin.kind == .book, FavoriteBookCatalog.shared.isReading([pin.itemID]) { awaitingBook = true }
                continue
            }
            if present { shown.append(pin) }
        }
        return Shelf(pins: shown, isComplete: complete)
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
