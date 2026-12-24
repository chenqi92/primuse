import Foundation
import PrimuseKit

extension LibraryCatalogMirror {
    /// 两次尝试之间至少隔这么久(只 stat 一下日志文件,但没必要每圈都问)。
    static let walMaintenanceInterval: TimeInterval = 300

    /// 工作队列上的闲时整理:目录的日志文件超过上限就做一次截断式检查点。
    /// 冻结视图存在、升级导入在跑、用户在滑动、低电量模式时都不做;被读者挡住时最多等几秒,
    /// 其间来了写入或同步冲洗(调用方可能是主线程)、用户滑动就马上收手,不让它们排在后面等。
    /// 没截成只记一行 —— 冻结视图放掉时(`frozenViewReleasedForWriteAheadLogMaintenance`)会补上。
    func runWriteAheadLogMaintenance(catalog: LibraryCatalog, now: Date = Date()) {
        let proceed = lock.withLock { () -> Bool in
            guard state.ownerReady, state.frozenView == nil, !state.upgradeRunning, !state.stopped, !state.poisoned,
                  state.directOperations.isEmpty, state.walMaintenanceNotBefore.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate else { return false }
            state.walMaintenanceNotBefore = now.addingTimeInterval(Self.walMaintenanceInterval)
            return true
        }
        guard proceed, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        do {
            let startedAt = ProcessInfo.processInfo.systemUptime
            switch try catalog.truncateWriteAheadLogIfLarge(shouldYield: bulkWorkShouldYield) {
            case .belowThreshold, .frozen:
                break
            case .checkpointed(let before, let after, let checkpoint):
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
                environment.log(
                    "🗄️ disk reclaim step=catalog-wal wal=\(before)->\(after) blocked=\(checkpoint.blocked) "
                        + "logFrames=\(checkpoint.logFrames) checkpointedFrames=\(checkpoint.checkpointedFrames) ms=\(elapsed)"
                )
            }
        } catch {
            environment.log("🗄️ disk reclaim step=catalog-wal failed: \(error.localizedDescription)")
        }
    }

    /// 整库重建分组时排着写入,要不要停下来先写。读者读着冻结视图时日志收不回来,边重建边让给扫描入库的写入会一直涨
    /// (见过十几 GB;App 这时被结束,下次启动要在主线程上把它读一遍,太久就被系统结束):日志已经过大时不再让,
    /// 先把这一趟做完、解冻、收回日志,再写排着的。
    func queuedWritesInterruptGroupingRebuild() -> Bool {
        let (isQueued, pinned) = lock.withLock {
            (!state.directOperations.isEmpty, state.frozenView == nil ? nil : state.catalog)
        }
        guard isQueued else { return false }
        guard let pinned else { return true }
        return pinned.writeAheadLogBytes <= environment.frozenLogLimitBytes
    }

    /// 冻结视图放掉了:日志不再被它钉着,下一圈闲时整理马上试一次。
    func frozenViewReleasedForWriteAheadLogMaintenance() {
        lock.withLock { state.walMaintenanceNotBefore = .distantPast }
        scheduleAuthoritativeDrain(pendingWrites: nil)
    }
}
