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

    /// 目录的日志超过 `minimumBytes` 时做一次截断式检查点。正好这么大不算超过:日志重启时 SQLite 就把文件截到
    /// 这个大小(`journal_size_limit`),里面多半已经没有要写回的内容,再截只是每隔几分钟白等读者一次。
    /// 冻结视图或长读者钉着日志时不可能截断:隔一小会儿再试,最多等读者 `readerWait` 秒,还不行就返回 `blocked`,
    /// 调用方下次再来。两次之间写连接是空着的,等的时候不挡别的写入;`shouldYield` 每次再试之前问一次,要让路就不等了。
    public func truncateWriteAheadLogIfLarge(
        minimumBytes: Int64 = SQLiteDiskReclaim.walLimitBytes,
        readerWait: TimeInterval = 5,
        shouldYield: () -> Bool = { false }
    ) throws -> WriteAheadLogOutcome {
        if isFrozenView { return .frozen }
        let before = SQLiteDiskReclaim.fileSizes(atPath: path).wal
        guard before > minimumBytes else { return .belowThreshold(walBytes: before) }
        let deadline = ProcessInfo.processInfo.systemUptime + readerWait
        var checkpoint = try SQLiteDiskReclaim.truncateWAL(on: pool)
        while checkpoint.blocked, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
            if shouldYield() { break }
            checkpoint = try SQLiteDiskReclaim.truncateWAL(on: pool)
        }
        let after = SQLiteDiskReclaim.fileSizes(atPath: path).wal
        return .checkpointed(before: before, after: after, checkpoint: checkpoint)
    }
}
