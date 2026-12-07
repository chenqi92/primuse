import Foundation

/// 音乐源更换账号或音乐目录后，旧缓存迁入隔离区保留一段时间供误操作排查，
/// 到期或同一音乐源产生新的完整隔离记录后自动淘汰。纯函数，不访问文件系统。
public enum AudioCacheQuarantineRetentionPolicy {
    public static let retentionInterval: TimeInterval = 7 * 24 * 60 * 60

    public struct Record: Sendable, Equatable {
        public let id: String
        public let sourceID: String
        public let quarantinedAt: Date
        /// `metadata.json` 已落盘才算完整记录；正在迁入、尚未写完元数据的目录不淘汰同源旧记录，也不在保留期内被当作冗余删掉。
        public let hasMetadata: Bool

        public init(
            id: String,
            sourceID: String,
            quarantinedAt: Date,
            hasMetadata: Bool
        ) {
            self.id = id
            self.sourceID = sourceID
            self.quarantinedAt = quarantinedAt
            self.hasMetadata = hasMetadata
        }
    }

    public static func expiredRecordIDs(
        from records: [Record],
        now: Date = Date(),
        retentionInterval: TimeInterval = retentionInterval
    ) -> Set<String> {
        let maxAge = max(0, retentionInterval)
        var expired: Set<String> = []
        var activeCompletedBySource: [String: [Record]] = [:]

        for record in records {
            if now.timeIntervalSince(record.quarantinedAt) >= maxAge {
                expired.insert(record.id)
                continue
            }
            if record.hasMetadata {
                activeCompletedBySource[record.sourceID, default: []].append(record)
            }
        }

        for completed in activeCompletedBySource.values where completed.count > 1 {
            let sorted = completed.sorted { lhs, rhs in
                if lhs.quarantinedAt != rhs.quarantinedAt {
                    return lhs.quarantinedAt > rhs.quarantinedAt
                }
                return lhs.id > rhs.id
            }
            for redundant in sorted.dropFirst() {
                expired.insert(redundant.id)
            }
        }

        return expired
    }
}
