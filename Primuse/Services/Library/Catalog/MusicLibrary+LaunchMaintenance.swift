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

    /// 旧版本存下的快照里,有歌手图候选的源带着「每首歌 → 所在目录」的整张表,装载后一直常驻、每次整份保存都重编一遍。
    /// 装载时只留够得着歌手图的那些,歌手图不变。返回删掉东西没有:删过就不设保存基线,
    /// 整份重写一次(`saveTrimmedArtistArtwork`),文件跟着变小。
    nonisolated static func dropUnresolvableArtistArtworkRows(in snapshot: inout Snapshot) -> Bool {
        #if os(tvOS)
        // 电视之后会把只扫一个目录的结果并进来(`merging`),那时要用整张表。
        return false
        #else
        guard let catalogs = snapshot.automaticArtistArtworkCatalogs else { return false }
        let compact = catalogs.map { $0.keepingOnlyResolvable() }
        let before = catalogs.reduce(0) { $0 + $1.residentRowCount }
        let after = compact.reduce(0) { $0 + $1.residentRowCount }
        guard after < before else { return false }
        snapshot.automaticArtistArtworkCatalogs = compact
        plog("🧠 artist artwork folders trimmed on load rows=\(before)->\(after)")
        return true
        #endif
    }

    /// 装载时删过的那份存回去一次,不然每次打开都要重新读整张大表再删。等启动忙完再写;还在准备时到点的,发布之后补写。
    func saveTrimmedArtistArtwork() {
        guard !persistenceBlockedByCorruption else { return }
        portableSnapshotNeedsInitialWrite = true
        persistSnapshot(after: 30, marksMutation: false)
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
        let attempts: Int
        let retryAt: ContinuousClock.Instant

        /// 批量入库会推进写序号。换库、重建、切换匹配方式或更改本机排除时，之前的结果不再适用。
        func stillApplies(to token: ServerSyncReadToken, exact: Bool, asked: Set<SongIdentity>) -> Bool {
            exactIDOnly == exact && identities == asked && catalog.pendingWrites == token.pendingWrites
                && catalog.catalog == token.catalog && catalog.spell == token.spell
                && catalog.exclusions == token.exclusions && catalog.sequence <= token.sequence
        }
    }

    /// 等认领的云端身份重试一次(`schedulePendingIdentityFlush` 到点),经曲库目录读取候选并匹配。
    func flushPendingIdentitiesOutsideTheModel(
        exactIDOnly: Bool, timer: BackgroundMaintenanceTimer, identities: () -> [SongIdentity],
        flush: (_ exactIDOnly: Bool) -> Void, reschedule: (Duration) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        let site = LaunchMaintenanceSite.pendingIdentities
        var reason = "the catalog cannot answer the identities now"
        let started = ContinuousClock.now
        let asked = identities()
        let keys = Set(asked)
        var attempts = 1
        if let miss = pendingIdentityCatalogMiss, appliesSmallStateWithoutTheModel, let catalog = serverSyncReadToken(),
           miss.stillApplies(to: catalog, exact: exactIDOnly, asked: keys) {
            if catalog == miss.catalog {
                Self.noteLaunchMaintenance(site, "skipped", detail: "reason=unchanged identities=\(asked.count)")
                return
            }
            attempts = min(3, miss.attempts + 1)
            // 只改了写序号时，先用行号查少量确切 ID。新到的原曲立即认领；路径与标签在固定期限后重查。
            if started < miss.retryAt, keys.count <= 100, let reader = readableCatalogReader,
               let present = try? await reader.existingSongIDs(keys.map(\.songID)), present.isEmpty,
               pendingIdentityCatalogMiss == miss, catalog == serverSyncReadToken(), Set(identities()) == keys {
                guard !Task.isCancelled else { return }
                let remaining = miss.retryAt - ContinuousClock.now
                if remaining > .zero {
                    // 前台的 reschedule 只处理允许后台匹配的情况。即使这是最后一批，也要再唤醒一次。
                    schedulePendingIdentityFlush(after: remaining)
                    Self.noteLaunchMaintenance(site, "waiting", detail: "reason=no new matching ID identities=\(asked.count)")
                    return
                }
            }
        }
        guard !Task.isCancelled else { return }
        pendingIdentityCatalogMiss = nil
        #if DEBUG
        let unavailable = Self.catalogIdentityResolutionUnavailableForTesting
        #else
        let unavailable = false
        #endif
        if !unavailable, let resolution = await prepareCatalogIdentityResolution(for: asked) {
            guard !Task.isCancelled else { return }
            let current = identities()
            if Set(current).isSubset(of: keys), readyToResolveRemoteIdentities(resolution) {
                resolvingRemoteIdentities(resolution) { flush(exactIDOnly) }
                let stillWaiting = Set(identities())
                if !stillWaiting.isEmpty, stillWaiting == keys, let catalog = serverSyncReadToken() {
                    let wait = Duration.seconds(20 << (attempts - 1))
                    pendingIdentityCatalogMiss = .init(identities: stillWaiting, exactIDOnly: exactIDOnly,
                        catalog: catalog, attempts: attempts, retryAt: .now + wait)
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
