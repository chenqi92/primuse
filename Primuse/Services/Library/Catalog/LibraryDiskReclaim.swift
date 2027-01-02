import Foundation
import GRDB
import PrimuseKit
import os
#if canImport(UIKit)
import UIKit
#endif

/// 曲库相关数据库文件的磁盘整理(搜索索引、各库的预写日志、遗留的快照临时文件),以及每次启动一行的体积日志。
/// 判断与每一步的实现在 `PrimuseKit/Catalog/SQLiteDiskReclaim.swift`;这里只决定「什么时候」:
/// 目录挂上、曲库能用之后再等一分钟,应用在前台、不是低电量模式,走 `SourceCacheReclamationQueue`(与其他回收串行,后台优先级)。
/// 没有「正在起播」的轻量信号可以接,靠这一分钟的延后和前台条件让路;被整理的几个库播放本身都不读写。
enum LibraryDiskReclaim {
    static let settleDelay: Duration = .seconds(60)
    static let searchIndexCheckInterval: TimeInterval = 24 * 60 * 60
    static let searchIndexLastCheckKey = "primuse.libraryDiskReclaim.searchIndexLastCheck.v1"
    private static let started = OSAllocatedUnfairLock(initialState: false)

    /// 数据库与快照临时文件所在的目录(与 `MusicLibrary`、`LibrarySnapshotSync` 用的同一个)。
    nonisolated static var directory: URL {
        #if os(tvOS)
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return base.appendingPathComponent("Primuse", isDirectory: true)
    }

    /// 目录挂上、曲库可用时调用一次(幂等)。单元测试进程里不跑,免得动测试宿主的真目录。
    nonisolated static func catalogDidAttach() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard started.withLock({ (state: inout Bool) -> Bool in
            let first = !state
            state = true
            return first
        }) else { return }
        Task.detached(priority: .background) {
            try? await Task.sleep(for: settleDelay)
            guard await waitUntilForeground() else { return }
            // 睡在队列外面:否则这一分钟会把用户删源之后的回收也挡住。电视端没有这条回收队列,直接在这个后台任务里做。
            #if os(tvOS)
            await runLaunchPass()
            #else
            await MainActor.run {
                SourceCacheReclamationQueue.enqueue(priority: .background) { await runLaunchPass() }
            }
            #endif
        }
    }

    nonisolated static func waitUntilForeground() async -> Bool {
        #if os(iOS)
        while await MainActor.run(body: { UIApplication.shared.applicationState != .active }) {
            // 在后台就等到回前台那一下,不隔几秒醒一次:放着歌的话这一等可能是几个小时。
            guard await AppBackgroundFlag.state.waitUntilCleared(after: .seconds(5)) else { return false }
        }
        #endif
        return !Task.isCancelled
    }

    nonisolated static func describe(_ path: String) -> String {
        let sizes = SQLiteDiskReclaim.fileSizes(atPath: path)
        return "\(sizes.database)/\(sizes.wal)"
    }

    /// 每次启动一行:这几个库的文件大小/日志大小(只 stat,字节)。
    nonisolated static func launchSizesLine(directory: URL) -> String {
        "🗄️ disk reclaim launch (bytes db/wal) catalog=\(describe(directory.appendingPathComponent("library-catalog.sqlite").path))"
            + " search=\(describe(directory.appendingPathComponent("library-search.sqlite").path))"
            + " staging=\(describe(directory.appendingPathComponent("paged-catalog-staging.sqlite").path))"
            + " albumLedger=\(describe(directory.appendingPathComponent(SubsonicAlbumLedgerStore.fileName).path))"
    }

    nonisolated static func runLaunchPass(directory: URL = LibraryDiskReclaim.directory) async {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        plog(launchSizesLine(directory: directory))
        sweepSnapshotStagingFiles(in: directory)
        await reclaimSearchIndex()
    }

    nonisolated static func sweepSnapshotStagingFiles(in directory: URL) {
        do {
            let removed = try SnapshotStagingFileSweeper.sweep(in: directory)
            if !removed.isEmpty { plog("🗄️ disk reclaim step=orphan-sync-files removed=\(removed.count)") }
        } catch {
            plog("🗄️ disk reclaim step=orphan-sync-files failed: \(error.localizedDescription)")
        }
    }

    /// 搜索索引:日志超限就截断,空闲页大且占比高就压实。一天最多问一次;库忙(在准备索引)时不记已问过。
    nonisolated static func reclaimSearchIndex(defaults: UserDefaults = .standard, now: Date = Date()) async {
        if let last = defaults.object(forKey: searchIndexLastCheckKey) as? Date,
           now.timeIntervalSince(last) < searchIndexCheckInterval { return }
        guard let pool = await LibrarySearchIndex.shared.diskReclaimTarget() else { return }
        let path = pool.path
        let before = SQLiteDiskReclaim.fileSizes(atPath: path)
        do {
            try LibrarySearchIndex.applyJournalLimit(to: pool)
            var outcome = try SQLiteDiskReclaim.compactIfWorthwhile(on: pool, path: path)
            if case .notNeeded = outcome, before.wal > SQLiteDiskReclaim.walLimitBytes {
                let checkpoint = try SQLiteDiskReclaim.truncateWAL(on: pool)
                let after = SQLiteDiskReclaim.fileSizes(atPath: path)
                plog("🗄️ disk reclaim step=search-wal wal=\(before.wal)->\(after.wal) blocked=\(checkpoint.blocked) "
                    + "logFrames=\(checkpoint.logFrames) checkpointedFrames=\(checkpoint.checkpointedFrames)")
                outcome = .notNeeded(try await pool.read { try SQLiteDiskReclaim.pageUsage(in: $0) })
            }
            let after = SQLiteDiskReclaim.fileSizes(atPath: path)
            switch outcome {
            case .notNeeded(let usage):
                plog("🗄️ disk reclaim step=search-compact skipped freeBytes=\(usage.freeBytes) totalBytes=\(usage.totalBytes)")
            case .skippedLowDisk(let needed, let available):
                plog("🗄️ disk reclaim step=search-compact skipped lowDisk needed=\(needed) available=\(available ?? -1)")
            case .compacted(_, _, let checkpoint):
                plog("🗄️ disk reclaim step=search-compact db=\(before.database)->\(after.database) "
                    + "wal=\(before.wal)->\(after.wal) logFrames=\(checkpoint?.logFrames ?? -1) "
                    + "checkpointedFrames=\(checkpoint?.checkpointedFrames ?? -1)")
            }
            defaults.set(now, forKey: searchIndexLastCheckKey)
        } catch {
            // 库文件没动,明天再试(不记已问过的时刻)。
            plog("🗄️ disk reclaim step=search-compact failed: \(error.localizedDescription)")
        }
    }

    /// 分页暂存库:清掉暂存之后整理。ScanService 的清理窗口调用;失败只记日志。
    nonisolated static func logStagingReclaim(_ outcome: PagedSongCatalogStagingStore.DiskReclaimOutcome, before: String, after: String) {
        switch outcome {
        case .stageInUse:
            break
        case .compaction(.notNeeded):
            break
        case .compaction(.skippedLowDisk(let needed, let available)):
            plog("🗄️ disk reclaim step=staging-compact skipped lowDisk needed=\(needed) available=\(available ?? -1)")
        case .compaction(.compacted(_, _, let checkpoint)):
            plog("🗄️ disk reclaim step=staging-compact (bytes db/wal) \(before)->\(after) "
                + "logFrames=\(checkpoint?.logFrames ?? -1) checkpointedFrames=\(checkpoint?.checkpointedFrames ?? -1)")
        case .checkpointed(let checkpoint):
            plog("🗄️ disk reclaim step=staging-wal (bytes db/wal) \(before)->\(after) blocked=\(checkpoint.blocked) "
                + "logFrames=\(checkpoint.logFrames) checkpointedFrames=\(checkpoint.checkpointedFrames)")
        case .failed(let message):
            plog("🗄️ disk reclaim step=staging-compact failed: \(message)")
        }
    }
}

extension PagedSongCatalogStagingStore {
    /// ScanService 的清理窗口里调用:整理一次并记日志(前后各 stat 一次)。低电量模式不整理。
    nonisolated func reclaimDiskLoggingSizes() {
        let path = databasePath
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let before = LibraryDiskReclaim.describe(path)
        let outcome = reclaimDiskIfIdle()
        LibraryDiskReclaim.logStagingReclaim(outcome, before: before, after: LibraryDiskReclaim.describe(path))
    }
}

#if !os(tvOS)
extension ScanService {
    /// 启动时的暂存清理做完之后:记下清掉了几份,再整理磁盘(清空之后文件回到接近空)。
    nonisolated static func noteDiscardedStagesAndReclaim(_ discarded: [String], store: PagedSongCatalogStagingStore) {
        if !discarded.isEmpty {
            plog("🗂️ Discarded \(discarded.count) unresumable catalogue stage(s)")
        }
        // 启动时的清理:曲库能用之前不整理,与其他整理一样等一分钟、等到前台;睡在回收队列之外。
        Task.detached(priority: .background) {
            try? await Task.sleep(for: LibraryDiskReclaim.settleDelay)
            guard await LibraryDiskReclaim.waitUntilForeground() else { return }
            store.reclaimDiskLoggingSizes()
        }
    }
}
#endif
