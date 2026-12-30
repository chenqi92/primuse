import Foundation

/// 车机「歌单」标签页与「资料库 › 歌单」:普通歌单在前(最近改过的在前,同以前),智能歌单另起一组接在后面
/// (同手机歌单页,AI 歌单在前、规则歌单在后,各自最近改过的在前)。两组加起来不超过车机给的条数上限;放不下时
/// 各保底一半,一组用不完的名额让给另一组,智能歌单多的人也看得到自己的普通歌单,反过来也一样。
public enum CarPlayPlaylistListPolicy {
    public struct Arrangement: Equatable, Sendable {
        public let playlists: [Playlist]
        public let smartPlaylists: [SmartPlaylist]
    }

    /// 两组各放几条。
    public struct Budget: Equatable, Sendable {
        public let playlists: Int
        public let smart: Int

        public init(playlists: Int, smart: Int) {
            self.playlists = playlists
            self.smart = smart
        }
    }

    /// 都放得下时全放;放不下时各保底一半(单数那一条给普通歌单),一组用不完的让给另一组。
    public static func budget(playlistCount: Int, smartCount: Int, limit: Int) -> Budget {
        let playlistCount = max(0, playlistCount), smartCount = max(0, smartCount), limit = max(0, limit)
        let smart = min(smartCount, max(limit / 2, limit - playlistCount))
        return Budget(playlists: min(playlistCount, limit - smart), smart: smart)
    }

    /// 排好、截好的两组。已删除(回收站里)的不列。
    public static func arrange(playlists: [Playlist], smartPlaylists: [SmartPlaylist], limit: Int) -> Arrangement {
        guard limit > 0 else { return Arrangement(playlists: [], smartPlaylists: []) }
        var ordinaryIDs = Set<String>()
        var smartIDs = Set<String>()
        let ordinary = playlists.filter { !$0.isDeleted && !$0.isPurged }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { ordinaryIDs.insert($0.id).inserted }
        let smart = orderedSmartPlaylists(smartPlaylists).filter { smartIDs.insert($0.id).inserted }
        let counts = budget(playlistCount: ordinary.count, smartCount: smart.count, limit: limit)
        return Arrangement(playlists: Array(ordinary.prefix(counts.playlists)), smartPlaylists: Array(smart.prefix(counts.smart)))
    }

    /// AI 歌单在前、规则歌单在后,各自最近改过的在前(改的时间一样时保持原来的先后)。
    public static func orderedSmartPlaylists(_ smartPlaylists: [SmartPlaylist]) -> [SmartPlaylist] {
        let live = smartPlaylists.enumerated().filter { !$0.element.isDeleted }
        return live.sorted { lhs, rhs in
            let lhsAI = lhs.element.effectiveKind == .ai, rhsAI = rhs.element.effectiveKind == .ai
            if lhsAI != rhsAI { return lhsAI }
            if lhs.element.updatedAt != rhs.element.updatedAt { return lhs.element.updatedAt > rhs.element.updatedAt }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}
