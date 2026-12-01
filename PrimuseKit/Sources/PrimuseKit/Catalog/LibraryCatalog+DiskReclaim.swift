import Foundation
import GRDB

extension LibraryCatalog {
    public enum WriteAheadLogOutcome: Sendable, Equatable {
        /// 日志没到门槛,没动。
        case belowThreshold(walBytes: Int64)
        /// 这是冻结视图:日志被它钉着,不在它身上做检查点。
        case frozen
        /// 做了截断式检查点;`blocked` 时有读者挡着,日志没缩,等下一个时机。
        case checkpointed(before: Int64, after: Int64, checkpoint: SQLiteDiskReclaim.Checkpoint)
    }

    /// 日志文件的大小(只 stat)。
    public var writeAheadLogBytes: Int64 { SQLiteDiskReclaim.fileSizes(atPath: path).wal }

    /// 目录的日志超过 `minimumBytes` 时做一次截断式检查点。冻结视图或长读者钉着日志时不可能截断:
    /// 此时返回 `blocked`,不重试、不等,调用方在放掉冻结视图之后再来。
    public func truncateWriteAheadLogIfLarge(
        minimumBytes: Int64 = SQLiteDiskReclaim.walLimitBytes
    ) throws -> WriteAheadLogOutcome {
        if isFrozenView { return .frozen }
        let before = SQLiteDiskReclaim.fileSizes(atPath: path).wal
        guard before >= minimumBytes else { return .belowThreshold(walBytes: before) }
        let checkpoint = try SQLiteDiskReclaim.truncateWAL(on: pool)
        let after = SQLiteDiskReclaim.fileSizes(atPath: path).wal
        return .checkpointed(before: before, after: after, checkpoint: checkpoint)
    }
}
