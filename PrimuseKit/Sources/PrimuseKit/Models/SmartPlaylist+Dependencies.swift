import Foundation

/// 一张智能歌单的命中结果除了曲库本身还跟着哪些东西变:记命中结果的地方据此决定什么时候重算。
extension SmartPlaylist {
    /// 有「在某个歌单里」「我喜欢」规则:歌单成员变了要重算。
    public var readsPlaylistMembership: Bool {
        allRules.contains { $0.field == .isInPlaylist || $0.field == .isFavorite }
    }

    /// 有「评分」规则:打分、改分、清掉评分都要重算。
    public var readsRatings: Bool {
        allRules.contains { $0.field == .rating }
    }

    /// 按播放次数、最后播放时间筛选或排序:播放历史变了要重算。
    public var readsPlayStatistics: Bool {
        allRules.contains { $0.field == .playCount || $0.field == .lastPlayedAt }
            || sortField == .playCount || sortField == .lastPlayedAt
    }

    /// 有「最近 N 天」这类相对日期规则:时间往前走了要重算。
    public var usesRelativeDates: Bool {
        allRules.contains { $0.value.hasPrefix("days:") }
    }
}
