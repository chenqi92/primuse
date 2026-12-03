import Foundation

/// 歌单页上看到的先后(歌单页「排序」菜单里选的那一项)。歌单页自己,和照着它排的地方(车机的歌单列表与
/// 从那里起播的队列)都按这里排,不各写一份:
/// - 没选排序:歌单自己的顺序。
/// - 「添加日期」:歌单没记每首是哪天加的,但加歌一律接在末尾(「我喜欢」同步来的新红心、服务端歌单也一样),
///   存着的先后就是加入的先后,最新的在前就整份倒过来。文件夹歌单的成员按文件夹重算,先后与加入无关,
///   仍按歌曲入库的日子排。
/// - 其余维度按歌曲的值排(同曲库列表的比较规则)。
/// 不管哪种排序,置顶的歌都排在最上面,彼此按置顶的先后(`PlaylistPinnedSongsPolicy`)。
public enum PlaylistDisplayOrder: Hashable, Sendable {
    case playlist
    case added(newestFirst: Bool)
    case songValues(LibrarySongSortOrder)

    /// `order`:歌单页记着的排序(nil = 歌单顺序);`isFolderBound`:文件夹歌单。
    public init(_ order: LibrarySongSortOrder?, isFolderBound: Bool) {
        guard let order else {
            self = .playlist
            return
        }
        if order.criterion == .dateAdded, !isFolderBound {
            self = .added(newestFirst: !order.isAscending)
        } else {
            self = .songValues(order)
        }
    }

    /// 按值排时用到的排序维度;只看成员先后的两种是 nil。
    public var songSortOrder: LibrarySongSortOrder? {
        if case .songValues(let order) = self { return order }
        return nil
    }

    /// 整张歌单按 id 排好的先后(置顶在前),不必先把歌读出来。`members` 是歌单存着的成员先后
    /// (置顶的已经提到前面也一样)。要按歌曲的值排时是 nil:只能排读出来的那一段(`arranged`)。
    public func memberIDs(_ members: [String], pinned: [String]) -> [String]? {
        switch self {
        case .playlist:
            return PlaylistPinnedSongsPolicy.pinnedFirst(members, pinned: pinned) { $0 }
        case .added(let newestFirst):
            return PlaylistPinnedSongsPolicy.pinnedFirst(newestFirst ? Array(members.reversed()) : members, pinned: pinned) { $0 }
        case .songValues:
            return nil
        }
    }

    /// 读出来的一段歌排成看到的先后,置顶在前。`songs` 按歌单存着的先后(同 `memberIDs` 的 `members`);
    /// `sortValues` 只在按播放次数这类本机的值排时用得上。
    public func arranged(
        _ songs: [Song],
        pinned: [String],
        sortValues: SongListSortValues = .empty
    ) -> [Song] {
        let ordered: [Song]
        switch self {
        case .playlist:
            ordered = songs
        case .added(let newestFirst):
            ordered = newestFirst ? Array(songs.reversed()) : songs
        case .songValues(let order):
            ordered = SongListSnapshot.sortedSongs(songs, order: order, sortValues: sortValues)
        }
        return PlaylistPinnedSongsPolicy.pinnedFirst(ordered, pinned: pinned, id: \.id)
    }
}

public extension PlaylistSongSortOrderPreference {
    /// 歌单页记着的排序(同歌单页读的那一项);nil = 歌单顺序。「我喜欢」没选过时按添加日期、最新在前。
    static func load(
        forPlaylistID playlistID: String,
        isLikedSongs: Bool,
        from defaults: UserDefaults = .standard
    ) -> LibrarySongSortOrder? {
        resolve(
            defaults.string(forKey: storageKey(for: playlistID, isLikedSongs: isLikedSongs)),
            isLikedSongs: isLikedSongs
        )
    }
}
