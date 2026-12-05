import Foundation

/// 一台设备在「最近删除」里清除过的一个音乐源。只记在这台设备上:电视的清除不往云端写任何删除。
public struct ClearedSourceMark: Codable, Equatable, Sendable {
    public var sourceID: String
    /// 清除时那次删除的时间;只在这台设备上移除的源没有删除时间,是 nil。
    public var deletedAt: Date?
    public var clearedAt: Date

    public init(sourceID: String, deletedAt: Date?, clearedAt: Date) {
        self.sourceID = sourceID
        self.deletedAt = deletedAt
        self.clearedAt = clearedAt
    }
}

/// Apple TV「最近删除」里哪些音乐源已经清除、哪些到期该自动清除。
///
/// 电视不能真的去掉别的设备删掉的那一行:它还在 iCloud 的音乐源快照和删除账本里,装快照时会回来。
/// 所以清除是「这台电视不再显示它、并删掉它在这台电视上的歌和登录信息」,用一条本机记录挡住。
public enum RecentlyDeletedSourceClearPolicy {
    /// 清除过的不再显示。同一个源后来被恢复、又在别处删了一次(删除时间比记下的晚)就重新出现。
    public static func isCleared(
        sourceID: String,
        deletedAt: Date?,
        marks: [String: ClearedSourceMark]
    ) -> Bool {
        guard let mark = marks[sourceID] else { return false }
        guard let markedDeletion = mark.deletedAt, let deletedAt else { return true }
        return deletedAt <= markedDeletion
    }
}
