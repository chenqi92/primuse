import Foundation
import GRDB
import PrimuseKit

extension LibrarySearchIndex {
    /// 搜索库此刻能不能整理:库开着、没在做(或欠着)索引准备。在 actor 上问一下就走,压实本身不在 actor 里做
    /// (一次 `VACUUM` 可能几分钟,放在 actor 里搜索会一直排队)。
    func diskReclaimTarget() -> DatabasePool? {
        guard !isPreparing, !Self.isPreparationPending() else { return nil }
        return dbPool
    }

    /// 写连接上的日志上限:逐连接的设置,所以对写连接设一次。
    nonisolated static func applyJournalLimit(to pool: DatabasePool) throws {
        try pool.writeWithoutTransaction { db in try SQLiteDiskReclaim.applyJournalSizeLimit(on: db) }
    }
}
