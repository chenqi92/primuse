import Foundation
import PrimuseKit

extension LibraryCatalogMirror {
    /// 两次尝试之间至少隔这么久(只 stat 一下日志文件,但没必要每圈都问)。
    static let walMaintenanceInterval: TimeInterval = 300

    /// 工作队列上的闲时整理:目录的日志文件超过上限就做一次截断式检查点。
    /// 冻结视图存在、升级导入在跑、用户在滑动、低电量模式时都不做;被读者挡住时只记一行,
    /// 不重试、不等 —— 冻结视图放掉时(`frozenViewReleasedForWriteAheadLogMaintenance`)会补上。
    func runWriteAheadLogMaintenance(catalog: LibraryCatalog, now: Date = Date()) {
        let proceed = lock.withLock { () -> Bool in
            guard state.ownerReady, state.frozenView == nil, !state.upgradeRunning, !state.stopped, !state.poisoned,
                  state.directOperations.isEmpty, state.walMaintenanceNotBefore.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate else { return false }
            state.walMaintenanceNotBefore = now.addingTimeInterval(Self.walMaintenanceInterval)
            return true
        }
        guard proceed, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        do {
            switch try catalog.truncateWriteAheadLogIfLarge() {
            case .belowThreshold, .frozen:
                break
            case .checkpointed(let before, let after, let checkpoint):
                environment.log(
                    "🗄️ disk reclaim step=catalog-wal wal=\(before)->\(after) blocked=\(checkpoint.blocked) "
                        + "logFrames=\(checkpoint.logFrames) checkpointedFrames=\(checkpoint.checkpointedFrames)"
                )
            }
        } catch {
            environment.log("🗄️ disk reclaim step=catalog-wal failed: \(error.localizedDescription)")
        }
    }

    /// 冻结视图放掉了:日志不再被它钉着,下一圈闲时整理马上试一次。
    func frozenViewReleasedForWriteAheadLogMaintenance() {
        lock.withLock { state.walMaintenanceNotBefore = .distantPast }
        scheduleAuthoritativeDrain(pendingWrites: nil)
    }
}
