import Foundation
import GRDB

extension PagedSongCatalogStagingStore {
    /// 暂存库文件的路径(应用层记体积日志用;连接本身不出这个包)。
    public var databasePath: String { database.path }

    public enum DiskReclaimOutcome: Sendable, Equatable {
        /// 有扫描正拥有一份暂存:这时不碰文件。
        case stageInUse
        case compaction(SQLiteDiskReclaim.CompactOutcome)
        /// 空闲页没到门槛,但日志超过上限,做了截断式检查点。
        case checkpointed(SQLiteDiskReclaim.Checkpoint)
        case failed(String)
    }

    /// 上次启动留下、没有检查点能接着用的暂存(音乐源 → 会话)。启动时、任何扫描开始之前问一次,清理只删这几份。
    public func unresumableStages(keepingStageSessionIDs keep: [String: String]) throws -> [String: String] {
        try database.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT sourceID, stageSessionID FROM pagedCatalogStages WHERE ownerGeneration = ?",
                arguments: [Self.unownedGeneration]
            )
            var unresumable: [String: String] = [:]
            for row in rows {
                let sourceID: String = row["sourceID"]
                let stageSessionID: String = row["stageSessionID"]
                if keep[sourceID] != stageSessionID { unresumable[sourceID] = stageSessionID }
            }
            return unresumable
        }
    }

    /// 某一份暂存此刻被本次启动的扫描拥有(没被 `releaseOwnershipFromEarlierLaunch` 放掉)。读不出来就抛,
    /// 调用方不能把「读不到」当成「没有」。
    public func hasOwnedStage() throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM pagedCatalogStages WHERE ownerGeneration <> ?)",
                arguments: [Self.unownedGeneration]
            ) ?? true
        }
    }

    /// 最后一份暂存清掉之后文件回到接近空;还有暂存时只在空闲页大且占比高时压实。
    /// 没有暂存了,有效内容接近零,压实几乎白送,门槛降到 1 MiB。
    /// 暂存被扫描拥有时什么都不做。任何失败都只返回 `.failed`,库文件不动、下次再试。
    public func reclaimDiskIfIdle(
        availableDiskBytes: (@Sendable () -> Int64?)? = nil
    ) -> DiskReclaimOutcome {
        do {
            if try hasOwnedStage() { return .stageInUse }
            let hasStages = try database.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pagedCatalogStages)") ?? true
            }
            let outcome = try SQLiteDiskReclaim.compactIfWorthwhile(
                on: database, path: database.path,
                minimumFreeBytes: hasStages ? SQLiteDiskReclaim.compactMinimumFreeBytes : 1 << 20,
                availableDiskBytes: availableDiskBytes
            )
            if case .notNeeded = outcome,
               SQLiteDiskReclaim.fileSizes(atPath: database.path).wal >= SQLiteDiskReclaim.walLimitBytes {
                return .checkpointed(try SQLiteDiskReclaim.truncateWAL(on: database))
            }
            return .compaction(outcome)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// `discardInBatches` 之后顺手整理磁盘。清理本身成功与否不受整理影响。
    public func discardInBatchesThenReclaim(
        sourceID: String, stageSessionID: String,
        afterBatch: @Sendable (Int) async throws -> Void = { _ in },
        availableDiskBytes: (@Sendable () -> Int64?)? = nil
    ) async throws -> DiskReclaimOutcome {
        try await discardInBatches(sourceID: sourceID, stageSessionID: stageSessionID, afterBatch: afterBatch)
        return reclaimDiskIfIdle(availableDiskBytes: availableDiskBytes)
    }
}
