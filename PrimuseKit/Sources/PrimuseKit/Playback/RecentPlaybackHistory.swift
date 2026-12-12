import Foundation

public struct RecentPlaybackItem: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case song, album, playlist, artist }
    public let kind: Kind
    public let entityID: String
    public var playedAt: Date
    public var id: String { "\(kind.rawValue):\(entityID)" }

    public init(kind: Kind, entityID: String, playedAt: Date = Date()) {
        self.kind = kind
        self.entityID = entityID
        self.playedAt = playedAt
    }
}

public enum RecentPlaybackHistory {
    public static let limit = 40

    public static func merging(_ items: [RecentPlaybackItem], limit: Int = limit) -> [RecentPlaybackItem] {
        var seen = Set<String>()
        return Array(items.sorted {
            $0.playedAt == $1.playedAt ? $0.id < $1.id : $0.playedAt > $1.playedAt
        }.filter { !$0.entityID.isEmpty && seen.insert($0.id).inserted }.prefix(max(0, limit)))
    }
}

/// 首页「最近播放」那一块与它的「全部」页共用的排法。两处只是看的听歌记录条数与截下的条数不同。
extension RecentPlaybackHistory {
    /// 首页那一块看听歌记录里最近的这么多条(排好的至多 `limit` 条)。
    public static let sectionHistoryWindow = 100
    /// 「全部」页至多列这么多条。
    public static let pageLimit = 200
    /// 「全部」页看听歌记录里最近的这么多条。
    public static let pageHistoryWindow = 500

    /// 听歌记录里的一首,已经认成本机能放的音乐:它和它所在的专辑都算那一刻放过。
    public struct HeardSong: Equatable, Sendable {
        public let songID: String
        public let albumID: String?
        public let playedAt: Date

        public init(songID: String, albumID: String?, playedAt: Date) {
            self.songID = songID
            self.albumID = albumID
            self.playedAt = playedAt
        }
    }

    /// 明确入口记下的(歌、专辑、歌单、艺人)与听歌记录里的歌(连同它的专辑)按最近放过的先后排在一起,
    /// 同一个条目只留最近那一次。只看歌曲时先去掉专辑、歌单、艺人再截,截下的 `limit` 条都是歌。
    public static func merging(
        recorded: [RecentPlaybackItem], heard: [HeardSong], songsOnly: Bool, limit: Int
    ) -> [RecentPlaybackItem] {
        var items = songsOnly ? recorded.filter { $0.kind == .song } : recorded
        items.reserveCapacity(items.count + heard.count * (songsOnly ? 1 : 2))
        for song in heard {
            items.append(RecentPlaybackItem(kind: .song, entityID: song.songID, playedAt: song.playedAt))
            if !songsOnly, let albumID = song.albumID {
                items.append(RecentPlaybackItem(kind: .album, entityID: albumID, playedAt: song.playedAt))
            }
        }
        return merging(items, limit: limit)
    }
}
