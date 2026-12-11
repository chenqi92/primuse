import Foundation

/// 搜索结果「歌单」一块里，除了名字对得上的歌单，再列出收着搜到的歌的那几张。
///
/// 只看「歌曲」一块排在最前的几首，最多列出几张：大曲库里一首常见的歌可能在几十张歌单里，
/// 全列出来就把名字对得上的歌单挤到下面去了。在主线程外按歌单的成员 id 逐张找，每张只认排得最靠前的那一首。
public enum SearchPlaylistMembershipPolicy {
    /// 只看「歌曲」里排在最前的这么多首。
    public static let maximumSongs = 5
    /// 最多列出这么多张。
    public static let maximumPlaylists = 8

    /// 一张候选歌单和它的成员 id（存着的顺序）。
    public struct Candidate: Sendable {
        public let playlistID: String
        public let memberIDs: [String]

        public init(playlistID: String, memberIDs: [String]) {
            self.playlistID = playlistID
            self.memberIDs = memberIDs
        }
    }

    /// 这张歌单收着搜到的哪一首（点开时定位到它）。
    public struct Hit: Equatable, Sendable {
        public let playlistID: String
        public let songID: String

        public init(playlistID: String, songID: String) {
            self.playlistID = playlistID
            self.songID = songID
        }
    }

    /// 收着搜到的歌的歌单：先按收着的那首在搜索结果里的名次，同名次按候选的先后（歌单页的顺序）。
    /// `songIDs` 是「歌曲」一块的顺序，只看前 `maximumSongs` 首；`excludingPlaylistIDs` 是已经按名字列出来的。
    /// 中途取消时返回空。
    public static func hits(
        songIDs: [String],
        candidates: [Candidate],
        excludingPlaylistIDs: Set<String> = [],
        isCancelled: () -> Bool = { false }
    ) -> [Hit] {
        var ranks: [String: Int] = [:]
        for songID in songIDs where ranks[songID] == nil {
            guard ranks.count < maximumSongs else { break }
            ranks[songID] = ranks.count
        }
        guard !ranks.isEmpty else { return [] }

        var found: [(rank: Int, order: Int, hit: Hit)] = []
        var seen = Set<String>()
        for (order, candidate) in candidates.enumerated() {
            if isCancelled() { return [] }
            guard !excludingPlaylistIDs.contains(candidate.playlistID),
                  seen.insert(candidate.playlistID).inserted else { continue }
            var best: (rank: Int, songID: String)?
            for memberID in candidate.memberIDs {
                guard let rank = ranks[memberID], rank < (best?.rank ?? .max) else { continue }
                best = (rank, memberID)
                if rank == 0 { break }
            }
            if let best {
                found.append((best.rank, order, Hit(playlistID: candidate.playlistID, songID: best.songID)))
            }
        }
        found.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return found.prefix(maximumPlaylists).map { $0.hit }
    }
}
