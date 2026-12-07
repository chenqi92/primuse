import Foundation

/// 服务器上的收藏交给「我喜欢」时的先后。
///
/// 新收藏的歌接在「我喜欢」末尾(`PlaylistMemberOrderPolicy.syncingSourceMembers`),「我喜欢」默认最近喜欢的在前
/// (整份倒过来看,车机同一份),所以一次同步进来的一批要按收藏的先后、早的在前交过去。照服务器按歌名排好的清单交,
/// 第一次同步进来的一大批在手机和车机上就成了倒过来的字母序。
///
/// - 服务器记了收藏时间的按它排(Plex 的评分时间 `lastRatedAt`、Subsonic 的 `starred`)。
/// - 没记的按这首歌进服务器曲库的时间排(Plex 的 `addedAt`、Subsonic 的 `created`);Jellyfin、Emby 不记收藏时间,
///   直接请服务器按入库时间排(`SortBy=DateCreated`),不经过这里。
/// - 两样都没有的当作最早的,排在最前,彼此保持服务器给的先后。
///
/// 只决定新进来的那几首接在末尾的先后:已经在「我喜欢」里的歌位置不动。
public enum ServerFavoriteOrderPolicy {
    public struct Entry: Equatable, Sendable {
        public let id: String
        public let favoritedAt: Date?
        public let addedAt: Date?

        public init(id: String, favoritedAt: Date?, addedAt: Date?) {
            self.id = id
            self.favoritedAt = favoritedAt
            self.addedAt = addedAt
        }

        /// 排序用的时间:有收藏时间用它,没有就用入库时间。
        var sortDate: Date? { favoritedAt ?? addedAt }
    }

    /// 早的在前;时间相同或都不知道时保持原来的先后。
    public static func oldestFirst(_ entries: [Entry]) -> [String] {
        entries.enumerated().sorted { lhs, rhs in
            switch (lhs.element.sortDate, rhs.element.sortDate) {
            case let (left?, right?) where left != right: return left < right
            case (nil, _?): return true
            case (_?, nil): return false
            default: return lhs.offset < rhs.offset
            }
        }.map(\.element.id)
    }

    /// 服务器给的秒数(数字或数字字符串)。0 和负数当作没有。
    public static func date(epochSeconds value: Double?) -> Date? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }
}
