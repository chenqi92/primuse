import Foundation
import PrimuseKit

// MARK: - 例行维护经曲库目录执行(DL5)

extension MusicLibrary {
    /// 例行维护站点标识,日志里按它点名。
    enum LaunchMaintenanceSite: String, Sendable {
        case searchIndex = "search-index"
        case pendingIdentities = "pending-identities"
        case tagEdits = "tag-edits"
    }

    #if DEBUG
    /// 测试:设成空数组之后按先后记下例行维护的每一步;nil 时不记。
    nonisolated(unsafe) static var launchMaintenanceEventsForTesting: [(site: LaunchMaintenanceSite, event: String)]?
    /// 测试:模拟曲库目录暂不可答云端身份候选。
    nonisolated(unsafe) static var catalogIdentityResolutionUnavailableForTesting = false
    #endif

    /// 一行 `🧠 launch maintenance <做了什么> site=<哪一处> <细节>`(测试里同时记一笔)。
    nonisolated static func noteLaunchMaintenance(
        _ site: LaunchMaintenanceSite, _ event: String, detail: String, recorded: String? = nil
    ) {
        plog("🧠 launch maintenance \(event) site=\(site.rawValue) \(detail)")
        #if DEBUG
        launchMaintenanceEventsForTesting?.append((site, recorded ?? event))
        #endif
    }

    /// 进后台时排上的一次维护计时:记下排上的时刻与要等多久,到点时判断中间进程有没有被挂起过。
    struct BackgroundMaintenanceTimer: Sendable {
        let armedAt: ContinuousClock.Instant
        let delay: Duration

        init(delay: Duration, armedAt: ContinuousClock.Instant = .now) {
            self.armedAt = armedAt
            #if DEBUG
            self.delay = Self.delayForTesting ?? delay
            #else
            self.delay = delay
            #endif
        }

        var firedAfterSuspension: Bool {
            #if DEBUG
            if let forced = Self.firedAfterSuspensionForTesting { return forced }
            #endif
            return LibraryIndexMaintenancePolicy.timerFiredAfterSuspension(armedAt: armedAt, delay: delay, now: .now)
        }

        #if DEBUG
        nonisolated(unsafe) static var delayForTesting: Duration?
        nonisolated(unsafe) static var firedAfterSuspensionForTesting: Bool?
        #endif
    }

    // MARK: 目录答不了时再来

    #if DEBUG
    /// 测试:目录答不了之后每次等多久(nil 时按退避)。
    nonisolated(unsafe) static var catalogRetryDelayForTesting: Duration?
    #endif

    /// 目录答不了(升级迁移、分组重建、对账还在做)时排下一次。曲库还不可用时照旧等 `onUsable`;已经可用时不能交给
    /// `onUsable`:它当场就跑,再读还是答不了,就成了主线程上的空转(PM-NTWKF2:标签记录的启动检查一毫秒好几次,
    /// 日志写爆、CPU 超限,迁移做多久就转多久)。这时隔一段看一眼目录(不读),看上去答得了再来,间隔翻倍到一分钟。
    func retryWhenTheCatalogMayAnswer(_ retry: @escaping @MainActor () -> Void) {
        guard isUsable else {
            onUsable(retry)
            return
        }
        Task { @MainActor [weak self] in
            var waits = 0
            repeat {
                waits += 1
                var delay = LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: waits)
                #if DEBUG
                delay = Self.catalogRetryDelayForTesting ?? delay
                #endif
                try? await Task.sleep(for: delay)
            } while self?.isUsable == true && self?.catalogLooksAnswerable == false
            retry()
        }
    }

    /// 读之前的便宜检查:目录可读、句柄也给得出(迁移中 `isReadable` 已是真而句柄还给不出,读就抛 unavailable)。
    /// 没开目录时不等。
    private var catalogLooksAnswerable: Bool {
        guard let host = catalogHost else { return true }
        return host.revisions.isReadable && host.mirror.readableCatalog != nil
    }

    // MARK: 搜索索引欠着的准备

    func searchIndexTimerMayProceed(_ timer: BackgroundMaintenanceTimer?, defaults: UserDefaults) async -> Bool {
        guard let timer, timer.firedAfterSuspension else { return true }
        let grace = LibraryIndexMaintenancePolicy.suspendedTimerResumeGrace
        Self.noteLaunchMaintenance(.searchIndex, "waits", detail: "reason=the timer fired after a suspension "
            + "graceMs=\(Int(grace / .milliseconds(1)))")
        try? await Task.sleep(for: grace)
        guard !Task.isCancelled else {
            Self.noteLaunchMaintenance(.searchIndex, "dropped", detail: "reason=the scene is coming back; "
                + "the preparation stays owed for the next background")
            return false
        }
        return LibrarySearchIndex.hasPendingPreparation(defaults: defaults)
    }

    // MARK: 等认领的云端身份

    /// 一次读遍目录、一个身份也没认领到时记下的样子。同一批身份、同样的目录(`ServerSyncReadToken`:
    /// 同一份目录、写序号与排除修订都没变)再读一遍结果必然一样,不必再整库走一遍。
    struct PendingIdentityCatalogMiss: Equatable {
        let identities: Set<SongIdentity>
        let exactIDOnly: Bool
        let catalog: ServerSyncReadToken
    }

    /// 等认领的云端身份重试一次(`schedulePendingIdentityFlush` 到点),经曲库目录读取候选并匹配。
    func flushPendingIdentitiesOutsideTheModel(
        exactIDOnly: Bool, timer: BackgroundMaintenanceTimer, identities: () -> [SongIdentity],
        flush: (_ exactIDOnly: Bool) -> Void, reschedule: (Duration) -> Void
    ) async {
        let site = LaunchMaintenanceSite.pendingIdentities
        var reason = "the catalog cannot answer the identities now"
        let started = ContinuousClock.now
        let asked = identities()
        // 后台每次唤醒都会来一趟(SYQ 上约 8 分钟一次),认不出的那几个每次都要整库读 2 秒多。
        if let miss = pendingIdentityCatalogMiss, appliesSmallStateWithoutTheModel, miss.identities == Set(asked),
           miss.exactIDOnly == exactIDOnly, let catalog = serverSyncReadToken(), catalog == miss.catalog {
            Self.noteLaunchMaintenance(site, "skipped", detail: "reason=neither the identities nor the catalog "
                + "changed since the last read found none identities=\(asked.count)")
            return
        }
        pendingIdentityCatalogMiss = nil
        #if DEBUG
        let unavailable = Self.catalogIdentityResolutionUnavailableForTesting
        #else
        let unavailable = false
        #endif
        if !unavailable, let resolution = await prepareCatalogIdentityResolution(for: asked) {
            let current = identities()
            if Set(current).isSubset(of: Set(asked)), readyToResolveRemoteIdentities(resolution) {
                resolvingRemoteIdentities(resolution) { flush(exactIDOnly) }
                let stillWaiting = Set(identities())
                if stillWaiting == Set(asked), let catalog = serverSyncReadToken() {
                    pendingIdentityCatalogMiss = .init(identities: stillWaiting, exactIDOnly: exactIDOnly, catalog: catalog)
                }
                let milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
                Self.noteLaunchMaintenance(site, "without the song model", detail: "identities=\(current.count) "
                    + "stillWaiting=\(identities().count) candidates=\(resolution.candidateCount) exactIDOnly=\(exactIDOnly) ms=\(milliseconds)")
                return
            }
            reason = "the library or the identities changed during the catalog read"
        }
        guard !Task.isCancelled else { return }
        if timer.firedAfterSuspension {
            Self.noteLaunchMaintenance(site, "deferred", detail: "reason=the timer fired after a suspension; \(reason)")
            reschedule(LibraryIndexMaintenancePolicy.suspendedTimerResumeGrace)
        } else {
            Self.noteLaunchMaintenance(site, "deferred", detail: "reason=\(reason)")
            reschedule(.seconds(8))
        }
    }
}
