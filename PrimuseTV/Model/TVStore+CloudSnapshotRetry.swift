import Foundation
import PrimuseKit

/// 启动引导,以及云端快照没拉成之后的重试。
///
/// 平时只在启动和设置页手动同步时拉快照(回到前台不拉,免得把电视上的本地改动盖回去)。
/// 但那次拉取失败了 —— 云端还没有快照(手机 / Mac 还没上传),或者暂时连不上 —— 以前就再也不拉,
/// 直到下次冷启动,曲库一直是空的。现在失败之后按 `TVCloudSnapshotRetryPolicy` 再拉:
/// 在前台时按退避定时;收到别的设备的 iCloud 变更、回到前台时合成一次;次数有上限。
/// 一次重试只读几条 CloudKit 记录头,云端没变就不下载、不解码;装快照走与启动相同的事务。
extension TVStore {
    static let cloudSnapshotRetryPolicy = TVCloudSnapshotRetryPolicy()

    struct CloudSnapshotFetchResult {
        var installed = false
        /// 下载到了但没装上(本机这一侧的问题)。
        var hadPayload = false
        var failure: TVCloudSnapshotFetchFailure?
    }

    func performBootstrap() async -> TVSyncOutcome {
        await library.whenReady()
        // 这里必须在引擎起来之前就返回。本机快照事务没收尾时,`library-cache.json`
        // 与 `tv-pending-library-import.json` 谁是真相还没定:此刻让 CKSyncEngine
        // 跑起来,它拉回来的歌单会写进 library-cache.json,而下次启动
        // `recoverTVSnapshot()` 会拿 pending 整份盖回去,刚同步下来的改动就没了;
        // 它同样会把这台机器半残的 sources 推上云端。歌单/设置的同步要等导入收尾,
        // 由下一次 bootstrap(或 reload() 里那次重试成功后的下一次)把引擎带起来。
        guard await retryPendingSnapshotImport() else { return .localStorageUnavailable }
        #if DEBUG
        injectDebugCredential()   // 先注入,避免与自动播放钩子竞态(CloudKit await 期间)
        #endif
        await prepareLocalLibrary()
        // 总开关关掉后就不该再向 iCloud 要东西 —— 整库快照不属于任何一个
        // channel,`downloadTVPayload()` 自己不看这个开关,只能在这里挡。
        // 局域网扫码直传走 `applyLANPayload`,不经过这里,不受影响。
        guard CloudSyncChannel.isMasterEnabled(defaults: defaults) else {
            await clearExpiredRecentlyDeletedSources()
            refreshVisibility()
            finishPendingRadioDeepLink()
            return .syncDisabled
        }
        resumePendingSourceUpload()
        let result = await downloadAndInstallCloudSnapshot()
        // `start()` 只有第一次会真的跑 fetch + send,之后凭 `engine != nil` 直接早退。
        // 设置页的手动同步要想把 CKSyncEngine 那半边也拉一遍,只能在引擎已经起来的
        // 情况下自己补一次 `syncNow()`;首次引导交给 `start()`,别重复拉两遍。
        let engineWasRunning = cloudSync.isStarted
        await cloudSync.start()
        if engineWasRunning { await cloudSync.syncNow() }
        // 别的设备删掉满 30 天的音乐源自动清掉(只动这台电视):放在快照与同步收尾之后串行执行,
        // 避免与 `installSnapshot()` 并发竞态(TV-32)。
        await clearExpiredRecentlyDeletedSources()
        refreshVisibility()
        // `start()` 等 fetch 跑完才返回(账号不可用时直接返回、不会再有电台拉下来),
        // 此刻电台列表已经到齐。
        finishPendingRadioDeepLink()
        return syncOutcome(for: result)
    }

    /// 拉一次云端快照,有变化就装上,并把结果记进重试账本。
    private func downloadAndInstallCloudSnapshot() async -> CloudSnapshotFetchResult {
        cloudSnapshotRetry.recordAttempt(at: Date())
        let hasLocalCatalog = hasLocalCatalogForSnapshotGate
        let baselineTag = hasLocalCatalog ? defaults.string(forKey: Self.installedCloudSnapshotTagKey) : nil
        let lastLANInstallAt = hasLocalCatalog ? (defaults.object(forKey: Self.lastLANInstallKey) as? Date) : nil
        let downloadOutcome = await LibrarySnapshotSync.shared.downloadTVPayloadIfNeeded(
            installedChangeTag: baselineTag,
            lastLANInstallAt: lastLANInstallAt
        )
        var result = CloudSnapshotFetchResult()
        switch downloadOutcome {
        case .payload(let payload):
            result.hadPayload = true
            switch cloudSnapshotInstallDisposition(
                cloudChangeTag: payload.cloudChangeTag,
                cloudModifiedAt: payload.cloudModifiedAt
            ) {
            case .install:
                result.installed = await installSnapshot(payload, fromCloud: true)
                if result.installed, let tag = payload.cloudChangeTag {
                    defaults.set(tag, forKey: Self.installedCloudSnapshotTagKey)
                }
            case .alreadyInstalled, .olderThanLANTransfer:
                result.installed = true
                _ = await refreshCloudCredentialsIfNeeded()
            }
        case .skipped:
            result.installed = true
            _ = await refreshCloudCredentialsIfNeeded()
        case .unavailable(let failure):
            result.failure = failure
            if failure == .snapshotMissing {
                _ = await refreshCloudCredentialsIfNeeded()
            }
        }
        // 下载到了却装不上是本机这一侧的问题,由待完成导入的恢复去管,不在这里反复下载。
        if let failure = result.failure {
            cloudSnapshotRetry.recordFailure(failure, libraryIsEmpty: !hasLocalCatalogForSnapshotGate)
        } else {
            cloudSnapshotRetry.recordSuccess()
        }
        cloudSnapshotNeedsUpload = cloudSnapshotRetry.needsUploadFromAnotherDevice
        scheduleCloudSnapshotRetry()
        return result
    }

    /// Authoritative check for whether this TV currently holds visible catalog
    /// tracks on disk. Unlike UI-throttled `hasRealLibrary` (which can lag up to
    /// 1s behind `LibraryCountsModel`), this queries the caught-up catalog
    /// directly via O(1) `EXISTS` so neither a `Library/Caches` purge nor a
    /// freshly completed LAN transfer sees a stale answer (TV-15).
    var hasLocalCatalogForSnapshotGate: Bool {
        if let catalog = library.catalogHost?.mirror.caughtUpCatalog,
           let present = try? catalog.containsSongs(.visible) {
            return present
        }
        return hasRealLibrary
    }

    /// Re-evaluates local catalog presence before applying
    /// `TVCloudSnapshotInstallPolicy.disposition`: when tvOS evicted
    /// `Library/Caches`, stale `UserDefaults` snapshot tags or LAN install dates
    /// must not discard the freshly downloaded recovery snapshot (TV-15).
    func cloudSnapshotInstallDisposition(
        cloudChangeTag: String?,
        cloudModifiedAt: Date?
    ) -> TVCloudSnapshotInstallPolicy.Disposition {
        let hasLocalCatalog = hasLocalCatalogForSnapshotGate
        let effectiveInstalledTag = hasLocalCatalog ? defaults.string(forKey: Self.installedCloudSnapshotTagKey) : nil
        let effectiveLastLAN = hasLocalCatalog ? (defaults.object(forKey: Self.lastLANInstallKey) as? Date) : nil
        return TVCloudSnapshotInstallPolicy.disposition(
            cloudChangeTag: cloudChangeTag,
            installedChangeTag: effectiveInstalledTag,
            cloudModifiedAt: cloudModifiedAt,
            lastLANInstallAt: effectiveLastLAN
        )
    }

    private func syncOutcome(for result: CloudSnapshotFetchResult) -> TVSyncOutcome {
        if result.installed {
            return hasRealLibrary ? .installed : .installedWithoutTransferableSongs
        }
        // 下载到了却装不上,是本机这一侧的问题(sources.json 残缺 / 事务没收尾),
        // 与「云端没给出快照」是两回事。
        if result.hadPayload { return .localStorageUnavailable }
        return unreachableSnapshotOutcome(result.failure)
    }

    /// 快照没拉下来时,用 CloudKit 引擎刚刷新过的账号状态把「没登录」「连不上」和
    /// 「云端确实还没有快照」区分开 —— 这三种给用户的建议完全不同。状态要在
    /// `cloudSync.start()` 之后再读:首次引导时下载跑在 `start()` 之前,那会儿
    /// `status` 还停在 `.disabled`。下载自己报的原因(找不到记录 / 网络)比引擎状态更直接。
    private func unreachableSnapshotOutcome(_ failure: TVCloudSnapshotFetchFailure?) -> TVSyncOutcome {
        switch cloudSync.status {
        case .accountUnavailable, .unavailableInBuild:
            return .accountUnavailable
        case .networkUnavailable, .quotaExceeded, .error:
            return .cloudUnreachable
        case .disabled, .idle, .syncing, .upToDate:
            switch failure {
            case .transient?: return .cloudUnreachable
            case .accountUnavailable?: return .accountUnavailable
            case .snapshotMissing?, .unusable?, .disabled?, nil: return .noSnapshot
            }
        }
    }

    // MARK: 重试

    /// 回到前台 / 退到后台。只在前台定时重试:后台的那点执行时间不够下载、安装整库。
    func noteCloudSnapshotSceneActive(_ active: Bool) {
        cloudSnapshotRetrySceneActive = active
        if active {
            noteCloudSnapshotRetryEvent()
        } else {
            cloudSnapshotRetryTask?.cancel()
            cloudSnapshotRetryTask = nil
        }
    }

    /// 收到别的设备的 iCloud 变更或回到前台。上一次拉取没失败时什么也不做;在后台收到的
    /// 只记下来,回到前台时一起算。一串变更只排一次。
    func noteCloudSnapshotRetryEvent() {
        guard cloudSnapshotRetry.failure != nil else { return }
        cloudSnapshotRetry.noteEvent()
        cloudSnapshotRetry.noteLibraryPresence(isEmpty: !hasRealLibrary)
        cloudSnapshotNeedsUpload = cloudSnapshotRetry.needsUploadFromAnotherDevice
        scheduleCloudSnapshotRetry()
    }

    /// 按账本排下一次(替换已排着的那次)。不该重试、或不在前台时不排。
    private func scheduleCloudSnapshotRetry() {
        cloudSnapshotRetryTask?.cancel()
        cloudSnapshotRetryTask = nil
        guard cloudSnapshotRetrySceneActive,
              let due = Self.cloudSnapshotRetryPolicy.nextAttemptDate(for: cloudSnapshotRetry) else { return }
        let delay = max(0, due.timeIntervalSinceNow)
        cloudSnapshotRetryTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            // 从这里起这次拉取不再跟着「排着的那次」被取消:退到后台时正在下载、安装的照常做完。
            self.cloudSnapshotRetryTask = nil
            await self.retryCloudSnapshotIfDue()
        }
    }

    private func retryCloudSnapshotIfDue() async {
        guard cloudSnapshotRetrySceneActive,
              CloudSyncChannel.isMasterEnabled(defaults: defaults),
              Self.cloudSnapshotRetryPolicy.shouldAttempt(cloudSnapshotRetry, now: Date()) else { return }
        // 启动引导或手动同步正在拉:它自己会记结果、排下一次。
        if let syncTask {
            _ = await syncTask.value
            return
        }
        let task = Task { await self.performCloudSnapshotRetry() }
        syncTask = task
        _ = await task.value
        syncTask = nil
    }

    private func performCloudSnapshotRetry() async -> TVSyncOutcome {
        guard await retryPendingSnapshotImport() else { return .localStorageUnavailable }
        plog("TV snapshot retry attempt=\(cloudSnapshotRetry.retryAttempts + 1) "
             + "after=\(cloudSnapshotRetry.failure.map { "\($0)" } ?? "none") "
             + "failures=\(cloudSnapshotRetry.consecutiveFailures)")
        let result = await downloadAndInstallCloudSnapshot()
        refreshVisibility()
        return syncOutcome(for: result)
    }
}
