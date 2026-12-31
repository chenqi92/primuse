import Foundation
import Observation
import PrimuseKit

// MARK: - Upgrade migration state & launch session

enum CatalogUpgradeMigrationPhase: String, Equatable, Sendable {
    case importingSongs
    case rebuildingGroups
}

enum CatalogUpgradeMigrationState: Equatable, Sendable {
    case idle
    case migrating(imported: Int, total: Int, phase: CatalogUpgradeMigrationPhase)
    case ready
    case failed(String)

    var isMigrating: Bool {
        if case .migrating = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    /// 曲库页面让位给升级卡片:大曲库正在导入时显示进度,升级没做成时显示说明(曲库这时读不了,不能留一页空白)。
    var showsProgressUI: Bool {
        switch self {
        case .migrating(_, let total, _): return total >= 20_000
        case .failed: return true
        case .idle, .ready: return false
        }
    }
}

enum CatalogSnapshotReplaceState: Equatable, Sendable {
    case idle
    case replacing(imported: Int, total: Int, phase: CatalogUpgradeMigrationPhase)

    static let progressThreshold = 5_000

    var showsProgressUI: Bool {
        if case .replacing(_, let total, _) = self { return total >= Self.progressThreshold }
        return false
    }
}

enum CatalogUpgradeLaunchSession {
    private static let processSessionID = UUID().uuidString
    #if DEBUG
    nonisolated(unsafe) static var overrideIDForTesting: String?
    #endif

    static var currentID: String {
        #if DEBUG
        if let override = overrideIDForTesting { return override }
        #endif
        return processSessionID
    }
}

@MainActor
@Observable
final class CatalogUpgradeMigrationTracker {
    private(set) var state: CatalogUpgradeMigrationState
    private(set) var snapshotReplaceState: CatalogSnapshotReplaceState = .idle

    init(initialState: CatalogUpgradeMigrationState = .idle) {
        self.state = initialState
    }
}

extension CatalogUpgradeMigrationTracker {
    func update(_ next: CatalogUpgradeMigrationState) {
        guard state != next else { return }
        state = next
    }

    func updateSnapshotReplace(_ next: CatalogSnapshotReplaceState) {
        guard snapshotReplaceState != next else { return }
        snapshotReplaceState = next
    }
}

// MARK: - Shared mirror types

/// 目录跟着持有方要的输入:分组配置、停用的源、源的显示名。
struct LibraryCatalogMirrorInputs: Equatable, Sendable {
    var grouping: LibraryGroupingConfiguration
    var disabledSourceIDs: Set<String>
    /// nil:调用方还没给(不改目录里已有的名字)。
    var sourceNames: [String: String]?
}

/// 目录的变化,发给读接口(行缓存失效)与主线程上的修订号。
enum LibraryCatalogMirrorEvent: Sendable {
    /// 一次增量写入。`touchedSourceIDs` 只含这次写入的歌所在的源(删除的行不知道源,算全局;空的也算全局)。
    case applied(LibraryCatalogChangeSummary, touchedSourceIDs: Set<String>)
    /// 导入、整库分组重建、对账、换配置:整个目录都可能变了。`revision` 是目录此刻的修订号(0:没去读)。
    case invalidatedAll(reason: String, revision: Int64 = 0)
    /// 打开后头一次查明发行类别本来就是齐的:目录一行都没变,只有问「齐了没有」的地方要再问一次。
    case releaseCategoriesConfirmed
    /// 目录能不能读(导入、分组都做完、没有待对账)。
    case readability(Bool)
    /// 不再跟写(停下、出错):目录不会再跟上持有方。
    case stoppedFollowing
}

struct LibraryCatalogMirrorStatistics: Sendable, Equatable {
    var importRuns = 0
    var importsCompleted = 0
    var lastImportStartedAt: Int?
    var resyncs = 0
    var journalCatchUps = 0
    var journalCatchUpRows = 0
    var journalCatchUpFallbacks = 0
    var resyncFallbacksToImport = 0
    var groupingRebuilds = 0
    /// 重建批次间的进度。整次重建可能比扫描的无进展超时长得多。
    var groupingBatchProgress = 0
    /// 只换了文件夹标签、只重判那些文件夹里的歌的次数。
    var folderTagPasses = 0
    var frozenReads = 0
    var unreadableSpells = 0
    var appliedOperations = 0
    /// 写入合并后，每个成功提交的分块都计数。整批确认仍然只在最后一个分块之后发出。
    var committedWriteChunks = 0
    var skippedOperations = 0
    var overflows = 0
    var failures = 0
    var memoryReleases = 0
    var backgroundRests = 0

    /// 歌的类别与分组可能成片换过几次:读之前、读完各取一次对得上,才算读的是同一个版本。
    var regroupings: Int { groupingRebuilds + folderTagPasses }
}

struct LibraryCatalogMirrorEnvironment: Sendable {
    var catalogURL: URL
    var storeURL: URL
    var startDelay: Duration = .seconds(3)
    var resumeDelay: Duration = .seconds(1)
    var importBatchSize = LibraryScale.importBatchSize
    var applyChunkSize = LibraryScale.importBatchSize
    var maximumQueuedSongs = 50_000
    var verificationTimeout: Duration = .seconds(120)
    var journalCatchUpMaximumRows = 20_000
    var journalCatchUpMaximumRowsPerRevision = 4_096
    var interactionGate: @Sendable () async -> Bool = { true }
    var incrementalApplyGate: @Sendable () async -> Bool = { true }
    /// 设备热了或者开着低电量模式(`LibraryCatalogMirror.currentDeviceIsConstrained`):最费处理器的闲时活等一等。
    var deviceIsConstrained: @Sendable () -> Bool = { false }
    var incrementalApplyMaximumPause: Duration = .seconds(1)
    var synchronousGroupingRebuildMaximumSongs = LibraryScale.maxMaterializedRows
    var log: @Sendable (String) -> Void = { _ in }
    /// 冻结视图钉着预写日志期间,日志大过这么多就不再让整库重建给排着的写入让路(`queuedWritesInterruptGroupingRebuild`)。
    var frozenLogLimitBytes: Int64 = 512 << 20
    /// App 此刻在不在后台(工作队列上来问),以及在后台时按已经用掉的处理器时间要歇多少秒。见 `restWhileInBackground`。
    var isAppInBackground: @Sendable () -> Bool = { false }
    var backgroundRest: @Sendable (BackgroundCPUPacer) -> TimeInterval = { $0.restNeeded() }
    var importBatchHook: (@Sendable (LibraryCatalogImportProgress) -> Bool)?
    /// 一时的写入错误重试前的等待,每个元素一次重试;用完还失败才停下。
    var writeRetryBackoff: [Duration] = [.milliseconds(200), .seconds(1), .seconds(5)]
    /// 测试用:在把排队的直接写入落进目录之前调用,抛错就当这一批写入失败。
    var authoritativeWriteHook: (@Sendable () throws -> Void)?
}

/// 线程安全的布尔开关。
final class InteractionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set(_ newValue: Bool = true) {
        lock.withLock { value = newValue }
    }

    /// 还没举着就举起来,返回 true;已经举着返回 false。
    func claim() -> Bool {
        lock.withLock {
            guard !value else { return false }
            value = true
            return true
        }
    }
}

// MARK: - Direct authoritative operations & upgrade worker on LibraryCatalogMirror

extension LibraryCatalogMirror {
    /// 「用户在互动」的两个标记只在曲库就绪那一刻问过一次:那时碰巧在滑,它就一直举着,之后每笔写入都白等一秒,整库重新
    /// 分组每走一小步都等,要停上几分钟甚至更久。让路的时候重新问(每四分之一秒至多一次),停下来了就接着写。
    func refreshInteractionFlags() {
        guard isAskingInteraction.claim() else { return }
        Task.detached(priority: .utility) { [weak self, environment] in
            let workAllowed = await environment.interactionGate()
            let applyAllowed = await environment.incrementalApplyGate()
            self?.primeInteractionFlags(workAllowed: workAllowed, applyAllowed: applyAllowed)
            try? await Task.sleep(for: .milliseconds(250))
            self?.isAskingInteraction.set(false)
        }
    }

    struct DirectOperation: Sendable {
        // crash-pattern: allow library-array-property 单次直接写目录的增量行(有界,落地即丢)
        var upserts: [Song]
        var deletingIDs: Set<String>
        var renaming: [String: String]
        var throughSequence: UInt64?
    }

    var isAuthoritativeReady: Bool {
        lock.withLock { state.authoritative && state.readable && !state.poisoned && !state.stopped }
    }

    func configureAuthoritativeReady(
        catalog: LibraryCatalog,
        ownerReady: Bool,
        pendingWrites: LibraryPendingSongWrites
    ) {
        let revision = (try? catalog.songsContentRevision()) ?? 0
        let songCount = (try? catalog.songCount(.everything)) ?? 0
        let rebuildIncomplete = (try? catalog.groupingRebuildInProgress) == true
        lock.withLock {
            state.catalog = catalog
            state.authoritative = true
            state.started = true
            state.ownerReady = ownerReady
            state.readable = !rebuildIncomplete
            state.idle = true
            state.upgradeRunning = false
            state.mirroredRevision = revision
            state.songCount = songCount
            state.releaseCategoriesComplete = songCount == 0 ? true : nil
        }
        if ownerReady, !rebuildIncomplete, songCount > 0, songCount <= LibraryScale.maxMaterializedRows {
            noteReleaseCategoryState(catalog)
        }
        pendingWrites.resumeFollowing()
        announceReadability()
        scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
    }

    /// 把「从空重建」的记号从目录里去掉(歌已经重新扫描补齐)。
    func clearRebuiltAfterCorruptionMarker() {
        workQueue.async { [self] in
            guard let catalog = lock.withLock({ state.catalog }) else { return }
            try? catalog.clearRebuiltAfterCorruption()
        }
    }

    /// 记下一个源完整扫描并提交过了;要求的源都补齐时去掉记号,回主线程告诉调用方。
    func noteSourceRefilled(
        _ sourceID: String, required: Set<String>, onCleared: @escaping @MainActor @Sendable () -> Void
    ) {
        workQueue.async { [self] in
            guard let catalog = lock.withLock({ state.catalog }),
                  (try? catalog.noteSourceRefilled(sourceID, required: required)) == true else { return }
            environment.log("📚 every scanned source was rescanned after the catalog started empty; the mark is cleared")
            Task { @MainActor in onCleared() }
        }
    }

    func prepareForUpgradeMigration(catalog: LibraryCatalog, ownerReady: Bool, pendingWrites: LibraryPendingSongWrites) {
        pendingWrites.suspend()
        lock.withLock {
            state.catalog = catalog
            state.authoritative = false
            state.started = true
            state.ownerReady = ownerReady
            state.readable = false
            state.idle = false
            state.upgradeRunning = true
        }
    }

    func enqueueAuthoritativeApply(
        upserts: [Song],
        deletingIDs: Set<String>,
        renaming: [String: String],
        throughSequence: UInt64?,
        pendingWrites: LibraryPendingSongWrites
    ) {
        guard !upserts.isEmpty || !deletingIDs.isEmpty || !renaming.isEmpty else {
            if let throughSequence { pendingWrites.acknowledge(throughSequence: throughSequence) }
            return
        }
        let op = DirectOperation(
            upserts: upserts, deletingIDs: deletingIDs, renaming: renaming, throughSequence: throughSequence
        )
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !state.stopped, !state.poisoned, state.authoritative else { return false }
            state.directOperations.append(op)
            state.idle = false
            guard !state.directDrainScheduled else { return false }
            state.directDrainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        workQueue.async { [self] in
            self.drainAuthoritativeWorkOnWorkQueue(
                pendingWrites: pendingWrites, skipIdleMaintenance: false, fromScheduledAsyncDrain: true
            )
        }
    }

    func scheduleAuthoritativeDrain(pendingWrites: LibraryPendingSongWrites?) {
        var idleWaitersToResume: [CheckedContinuation<Void, Never>] = []
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !state.stopped, !state.poisoned, state.authoritative, !state.directDrainScheduled else { return false }
            let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
            let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
            let hasOps = !state.directOperations.isEmpty
            guard hasConfig || hasIndexes || hasOps || state.ownerReady else {
                if !state.upgradeRunning, !state.applyingDirectOperations {
                    state.idle = true
                    idleWaitersToResume = state.idleWaiters
                    state.idleWaiters = []
                }
                return false
            }
            state.directDrainScheduled = true
            state.idle = false
            return true
        }
        idleWaitersToResume.forEach { $0.resume() }
        guard shouldSchedule else { return }
        workQueue.async { [self] in
            self.drainAuthoritativeWorkOnWorkQueue(
                pendingWrites: pendingWrites, skipIdleMaintenance: false,
                isSyncFlush: false, fromScheduledAsyncDrain: true
            )
        }
    }

    func flushAuthoritativeWritesSync(pendingWrites: LibraryPendingSongWrites) {
        guard hasPendingSyncWork(pendingWrites: pendingWrites) else {
            scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
            return
        }
        let wasFlushing = isFlushingSync.isSet
        do {
            isFlushingSync.set(true)
            defer { isFlushingSync.set(wasFlushing) }
            if DispatchQueue.getSpecific(key: Self.workQueueKey) == true {
                drainAuthoritativeWorkOnWorkQueue(
                    pendingWrites: pendingWrites, skipIdleMaintenance: true,
                    isSyncFlush: true, fromScheduledAsyncDrain: false
                )
            } else {
                LibraryPasses.whileWaitedOn {
                    workQueue.sync {
                        self.drainAuthoritativeWorkOnWorkQueue(
                            pendingWrites: pendingWrites, skipIdleMaintenance: true,
                            isSyncFlush: true, fromScheduledAsyncDrain: false
                        )
                    }
                }
            }
        }
        if !wasFlushing {
            scheduleAuthoritativeDrain(pendingWrites: pendingWrites)
        }
    }

    func waitUntilAuthoritativeWritesCommitted(
        throughSequence: UInt64?,
        pendingWrites: LibraryPendingSongWrites
    ) async -> Bool {
        if let throughSequence {
            let target = max(throughSequence, pendingWrites.lastSequence)
            return await pendingWrites.waitUntilAcknowledged(through: target, timeout: .seconds(120))
        }
        await waitUntilIdle()
        return lock.withLock { !state.poisoned }
    }

    func performReplaceAllAuthoritativeSongsOnWorkQueue(
        _ songs: [Song],
        snapshotImportID: String? = nil,
        pendingWrites: LibraryPendingSongWrites,
        replacedThrough: UInt64,
        writer: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil,
        onProgress: (@Sendable (Int, Int, CatalogUpgradeMigrationPhase) -> Void)? = nil
    ) throws {
        let catalog: LibraryCatalog
        if let existing = lock.withLock({ state.catalog }) {
            catalog = existing
        } else {
            let opened = try LibraryCatalog(path: environment.catalogURL.path)
            lock.withLock { state.catalog = opened }
            catalog = opened
        }
        if let writer {
            try writer(catalog, songs, snapshotImportID)
        } else {
            try Self.defaultReplaceAll(
                in: catalog, songs: songs, snapshotImportID: snapshotImportID,
                chunkSize: environment.applyChunkSize, onProgress: onProgress
            )
        }
        let rev = (try? catalog.songsContentRevision()) ?? 0
        lock.withLock {
            state.frozenView = nil
            state.mirroredRevision = rev
            state.songCount = songs.count
            state.authoritative = true
            state.readable = true
        }
        announceReadability()
        events(.invalidatedAll(reason: "replaceAll"))
        pendingWrites.acknowledge(throughSequence: replacedThrough)
    }

    static func defaultReplaceAll(
        in catalog: LibraryCatalog,
        songs: [Song],
        snapshotImportID: String?,
        chunkSize: Int,
        onProgress: (@Sendable (Int, Int, CatalogUpgradeMigrationPhase) -> Void)? = nil
    ) throws {
        let existingIDs = try catalog.readingOneVersion { try $0.songIDSet(.everything) }.value
        let stale = existingIDs.subtracting(songs.map(\.id))
        if !stale.isEmpty { _ = try catalog.apply(upserts: [], deletingIDs: stale) }
        var inserted = 0, updated = 0, unchanged = 0
        let step = max(1, chunkSize)
        let total = songs.count
        for start in stride(from: 0, to: total, by: step) {
            let end = min(total, start + step)
            try autoreleasepool {
                let summary = try catalog.apply(upserts: Array(songs[start..<end]))
                inserted += summary.insertedRowids.count
                updated += summary.updatedRowids.count
                unchanged += summary.unchangedCount
            }
            onProgress?(end, total, .importingSongs)
        }
        // 没变的行不写盘。装一次快照写多少,看前三个数。
        plog("📚 catalog replaced: inserted=\(inserted) updated=\(updated) deleted=\(stale.count) unchanged=\(unchanged)")
        if try catalog.groupingNeedsRebuild {
            onProgress?(total, total, .rebuildingGroups)
            try catalog.rebuildGrouping()
        }
        try catalog.markAuthoritative(minimumSongsContentRevision: songs.isEmpty ? 0 : 1)
        if let snapshotImportID { try catalog.setMirrorMetadata(["snapshot.lastImportID": snapshotImportID]) }
    }

    func drainAuthoritativeWorkOnWorkQueue(
        pendingWrites: LibraryPendingSongWrites?,
        skipIdleMaintenance: Bool,
        isSyncFlush: Bool = false,
        fromScheduledAsyncDrain: Bool = false
    ) {
        let pendingWrites = pendingWrites ?? defaultPendingWrites
        let syncFlushInvocation = isSyncFlush
        // 这一圈写入失败后已经自愈重试过几次(成功落下一笔写入之后清零)。至多两次:有一条「已建、未验证」的索引时
        // 第一次只拆它(嫌疑),元凶若是另一条,第二次才拆掉其余的;第三次还失败就按持久错误处理。
        var corruptionHeals = 0
        let maximumCorruptionHeals = 2
        while true {
            guard let catalog = lock.withLock({
                state.authoritative && !state.stopped && !state.poisoned ? state.catalog : nil
            }) else {
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    if fromScheduledAsyncDrain { state.directDrainScheduled = false }
                    state.idle = true
                    let w = state.idleWaiters
                    state.idleWaiters = []
                    return w
                }
                waiters.forEach { $0.resume() }
                return
            }
            if !syncFlushInvocation, isFlushingSync.isSet {
                if fromScheduledAsyncDrain { lock.withLock { state.directDrainScheduled = false } }
                return
            }

            let songCount = (try? catalog.songCount(.everything)) ?? 0
            lock.withLock { state.songCount = songCount }
            let allowHeavyRebuild = !syncFlushInvocation || songCount <= environment.synchronousGroupingRebuildMaximumSongs

            // 取出来的直接写入:一时的写入错误要原样放回队首重试,不能随这一圈丢掉。
            var takenOperations: [DirectOperation] = []
            do {
                if let configStep = nextAuthoritativeConfigurationStep(allowHeavyRebuild: allowHeavyRebuild) {
                    do {
                        try applyConfiguration(
                            configStep.inputs,
                            folderParents: configStep.parents,
                            fileNameIndexes: configStep.fileNames,
                            allowHeavyRebuild: allowHeavyRebuild,
                            startedDuringSyncFlush: syncFlushInvocation,
                            catalog: catalog
                        )
                    } catch LibraryCatalogError.cancelled {
                        // 整库重建让给了排着队的写入(`shouldCancelGroupingRebuild`)。这一圈接着往下把写入落进目录,
                        // 下一圈再重建。直接跳到下一圈的话写入一直排着、重建一直让路:同步冲洗在调用方(主线程)上
                        // 原地打转,后台这条路则占着工作队列空转,目录再也写不进去。
                        guard lock.withLock({ !state.directOperations.isEmpty }) else { throw LibraryCatalogError.cancelled }
                    }
                }

                let ops = lock.withLock { () -> [DirectOperation] in
                    let taken = state.directOperations
                    state.directOperations = []
                    if !taken.isEmpty { state.applyingDirectOperations = true }
                    return taken
                }
                takenOperations = ops
                if !ops.isEmpty {
                    defer { lock.withLock { state.applyingDirectOperations = false } }
                    try environment.authoritativeWriteHook?()
                    try applyDirectOperations(ops, catalog: catalog, pendingWrites: pendingWrites)
                    takenOperations = []
                    let updatedCount = (try? catalog.songCount(.everything)) ?? songCount
                    lock.withLock { state.songCount = updatedCount }
                }
                lock.withLock { state.transientWriteFailures = 0 }
                corruptionHeals = 0

                var needsDeferredMaintenanceRetry = false
                if !skipIdleMaintenance, !isFlushingSync.isSet,
                   lock.withLock({ state.ownerReady && state.directOperations.isEmpty }) {
                    if lock.withLock({ state.releaseCategoriesComplete == nil }) {
                        noteReleaseCategoryState(catalog)
                    }
                    // 补建本地化索引,和补建/现有目录的一次性验证(`verifyLocalizedIndexesIfNeeded`)。
                    let hasPendingSorts = (try? catalog.hasPendingIndexMaintenance()) == true
                    if hasPendingSorts {
                        if interaction.isSet {
                            needsDeferredMaintenanceRetry = true
                        } else if (try? runPendingSortIndexes(catalog: catalog)) != true {
                            needsDeferredMaintenanceRetry = (try? catalog.hasPendingIndexMaintenance()) == true
                        }
                    }
                    if lock.withLock({ state.directOperations.isEmpty }),
                       (try? catalog.hasPendingReleaseCategoryBackfill()) == true {
                        if interaction.isSet {
                            needsDeferredMaintenanceRetry = true
                        } else if (try? runReleaseCategoryBackfill(catalog: catalog)) != true {
                            needsDeferredMaintenanceRetry = (try? catalog.hasPendingReleaseCategoryBackfill()) == true
                        }
                    }
                }
                if !skipIdleMaintenance, !isFlushingSync.isSet, !interaction.isSet {
                    runWriteAheadLogMaintenance(catalog: catalog)
                }
                if needsDeferredMaintenanceRetry {
                    scheduleDeferredMaintenanceRetry()
                }
            } catch LibraryCatalogError.cancelled {
                // 让路、被新配置取代或同步冲洗让出队列时留在下次循环。
            } catch {
                // 一时的错误(忙等超时、磁盘一时写满、读写一时出错):目录文件没坏,排队的写入放回队首,退避后重试;
                // 同步冲洗(调用方可能是主线程)不在这里睡,留着队列直接返回。试到次数用完才和持久的错误一样停下。
                if LibraryCatalogWriteFailure.isTransient(error),
                   deferTransientWriteFailure(error, restoring: takenOperations, pendingWrites: pendingWrites) {
                    return
                }
                // 索引损坏(`SQLITE_CORRUPT`):多半是按系统本地化比较建的索引内部不一致,不是文件坏了。拆掉并隔离那些索引,
                // 把取出的写入放回队首,同一笔写入最多自愈重试 `maximumCorruptionHeals` 次;自愈没动任何索引、或次数用完
                // 还失败,才按下面的持久错误处理。
                if corruptionHeals < maximumCorruptionHeals,
                   healLocalizedIndexesForRetry(error, catalog: catalog, restoring: takenOperations) {
                    corruptionHeals += 1
                    continue
                }
                environment.log("⛔ catalog authoritative write failed: \(error.localizedDescription)")
                lock.withLock { state.statistics.failures += 1 }
                poison()
            }

            if !syncFlushInvocation, isFlushingSync.isSet {
                if fromScheduledAsyncDrain { lock.withLock { state.directDrainScheduled = false } }
                return
            }
            if syncFlushInvocation {
                let moreSyncWork = lock.withLock { () -> Bool in
                    guard !state.stopped, !state.poisoned else { return false }
                    if !state.directOperations.isEmpty { return true }
                    if let inputs = state.inputs {
                        let fast = FastInputs(disabledSourceIDs: inputs.disabledSourceIDs, sourceNames: inputs.sourceNames)
                        if state.appliedFastInputs != fast { return true }
                        if allowHeavyRebuild, state.appliedInputs != inputs { return true }
                    }
                    if allowHeavyRebuild, state.ownerReady,
                       state.folderIndex != nil || !state.fileNameIndexes.isEmpty {
                        return true
                    }
                    return false
                }
                if !moreSyncWork {
                    let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>]? in
                        let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
                        let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
                        guard !hasConfig, !hasIndexes, state.directOperations.isEmpty else { return nil }
                        state.idle = true
                        let w = state.idleWaiters
                        state.idleWaiters = []
                        return w
                    }
                    waiters?.forEach { $0.resume() }
                    return
                }
                continue
            }

            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>]? in
                let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
                let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
                let needsInitialReleaseCheck = !skipIdleMaintenance && !isFlushingSync.isSet
                    && state.ownerReady && state.releaseCategoriesComplete == nil
                let hasMore = !state.stopped && !state.poisoned
                    && (hasConfig || hasIndexes || !state.directOperations.isEmpty || needsInitialReleaseCheck)
                if hasMore { return nil }
                if fromScheduledAsyncDrain { state.directDrainScheduled = false }
                state.idle = true
                let w = state.idleWaiters
                state.idleWaiters = []
                return w
            }
            if let waiters {
                waiters.forEach { $0.resume() }
                return
            }
        }
    }

    /// 目录写入因 `SQLITE_CORRUPT` 失败:拆掉并隔离本地化索引(`LibraryCatalog.healLocalizedIndexesAfterCorruptWrite`),
    /// 取出的写入按原顺序放回队首,返回 true 让调用方再试一次。不是这类错误、或自愈本身失败,返回 false(照原来的失败处理)。
    func healLocalizedIndexesForRetry(_ error: Error, catalog: LibraryCatalog, restoring taken: [DirectOperation]) -> Bool {
        guard (try? catalog.healLocalizedIndexesAfterCorruptWrite(error, onQuarantined: logQuarantine)) == true else { return false }
        lock.withLock {
            state.directOperations = taken + state.directOperations
            state.idle = false
        }
        environment.log("📚 catalog write retried after quarantining the localized indexes")
        return true
    }

    func logQuarantine(_ quarantine: LibraryCatalog.LocalizedIndexQuarantine) {
        environment.log("📚 catalog localized index quarantined name=\(quarantine.name) reason=\(quarantine.reason.rawValue) detail=\(quarantine.detail)")
    }

    /// 一时的写入错误:把取出的写入按原顺序放回队首并安排一次退避后的重试。返回 false 表示试到次数用完,调用方照持久错误处理。
    /// 重试期间 `directDrainScheduled` 一直占着,别的路不会再起一圈空转;读继续可用,覆盖层也继续回答排队中的行。
    func deferTransientWriteFailure(
        _ error: Error, restoring taken: [DirectOperation], pendingWrites: LibraryPendingSongWrites?
    ) -> Bool {
        let backoff = environment.writeRetryBackoff
        enum Outcome { case exhausted(Int), retry(Duration?), stopped }
        let outcome = lock.withLock { () -> Outcome in
            guard !state.stopped, !state.poisoned else { return .stopped }
            // 已有一次重试在等的时候,同步冲洗又失败一次不另算:它只是提前试了一回,等着的那次还会再试。
            if state.writeRetryPending {
                state.directOperations = taken + state.directOperations
                state.idle = false
                return .retry(nil)
            }
            state.transientWriteFailures += 1
            let attempt = state.transientWriteFailures
            guard attempt <= backoff.count else { return .exhausted(attempt) }
            state.directOperations = taken + state.directOperations
            state.idle = false
            state.writeRetryPending = true
            state.directDrainScheduled = true
            return .retry(backoff[attempt - 1])
        }
        switch outcome {
        case .stopped:
            return false
        case .exhausted(let attempts):
            environment.log("⛔ catalog write still failing after \(attempts - 1) retries: \(error.localizedDescription)")
            return false
        case .retry(let delay):
            environment.log("📚 catalog write failed transiently, will retry: \(error.localizedDescription)")
            guard let delay else { return true }
            let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
            workQueue.asyncAfter(deadline: .now() + seconds) { [self] in
                lock.withLock { state.writeRetryPending = false }
                drainAuthoritativeWorkOnWorkQueue(
                    pendingWrites: pendingWrites, skipIdleMaintenance: false, fromScheduledAsyncDrain: true
                )
            }
            return true
        }
    }

    // MARK: - Upgrade migration worker (Case C2 & Case D)

    func startUpgradeMigration(
        catalog: LibraryCatalog,
        legacy: CatalogUpgradeLegacySource,
        isCatchUpOnly: Bool,
        initialInputs: LibraryCatalogMirrorInputs,
        excludingSong: (@Sendable (Song) -> Bool)?,
        pendingWrites: LibraryPendingSongWrites,
        tracker: CatalogUpgradeMigrationTracker,
        onCompleted: @escaping @MainActor @Sendable (_ needsSonglessRewrite: Bool, _ mayBeMissingSongsSince: Date?) -> Void
    ) {
        lock.withLock { state.inputs = initialInputs }
        let sessionID = CatalogUpgradeLaunchSession.currentID
        workQueue.async { [self] in
            var succeeded = false
            defer {
                if !succeeded {
                    let waiters = self.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                        self.state.upgradeRunning = false
                        self.state.idle = true
                        let w = self.state.idleWaiters
                        self.state.idleWaiters = []
                        return w
                    }
                    waiters.forEach { $0.resume() }
                }
            }
            guard !self.isStopped else { return }
            do {
                let inputs = self.lock.withLock { self.state.inputs ?? initialInputs }
                try self.applyConfiguration(inputs, folderParents: nil, fileNameIndexes: [], catalog: catalog)
                let artistNames = inputs.grouping.artistNames

                var minimumContentRevision: Int64 = 0
                var finalTotal = (try? catalog.songCount(.everything)) ?? 0
                // 导完与旧库对不上的地方:照样把目录标成真相(App 要能用),但记下来,旧文件不再自动清。
                var discrepancy: String?
                var importedFromFallbackFile = false

                if isCatchUpOnly {
                    if case .incrementalStore(let storeURL, let storeCount, let storeRev, _) = legacy {
                        minimumContentRevision = max(storeRev, storeCount > 0 ? 1 : 0)
                        let scanner = try IncrementalSongStoreScanner(path: storeURL.path)
                        self.progress = Progress()
                        self.progress.mirroredRevision = try catalog.mirrorMetadata(MetaKey.storeRevision).flatMap(Int64.init)
                        if self.progress.mirroredRevision != storeRev {
                            if self.progress.mirroredRevision != nil {
                                self.progress.needsCatchUp = true
                                try self.runJournalCatchUp(catalog: catalog, scanner: scanner)
                            } else {
                                self.progress.needsResync = true
                            }
                            if self.progress.needsResync {
                                try self.runResync(catalog: catalog, scanner: scanner)
                            }
                            if self.progress.needsImport {
                                finalTotal = try self.runUpgradeFullStoreImport(
                                    storeURL: storeURL, completedMigration: 10, artistNames: artistNames,
                                    catalog: catalog, tracker: tracker
                                )
                            }
                        } else if (try? catalog.songCount(.everything)) != storeCount {
                            try self.runResync(catalog: catalog, scanner: scanner)
                            if self.progress.needsImport {
                                finalTotal = try self.runUpgradeFullStoreImport(
                                    storeURL: storeURL, completedMigration: 10, artistNames: artistNames,
                                    catalog: catalog, tracker: tracker
                                )
                            }
                        }
                        finalTotal = (try? catalog.songCount(.everything)) ?? storeCount
                        discrepancy = Self.storeImportDiscrepancy(storeURL: storeURL, catalog: catalog)
                    }
                } else {
                    switch legacy {
                    case .incrementalStore(let storeURL, _, let storeRev, let completedMigration):
                        finalTotal = try self.runUpgradeFullStoreImport(
                            storeURL: storeURL, completedMigration: completedMigration, artistNames: artistNames,
                            catalog: catalog, tracker: tracker
                        )
                        discrepancy = Self.storeImportDiscrepancy(storeURL: storeURL, catalog: catalog)
                        if let excludingSong {
                            try self.deleteExcludedAfterStoreImport(catalog: catalog, excludingSong: excludingSong)
                            finalTotal = (try? catalog.songCount(.everything)) ?? finalTotal
                        }
                        minimumContentRevision = max(storeRev, finalTotal > 0 ? 1 : 0)
                    case .inlineJSONSnapshot(let jsonURL, _, let isFallbackFile):
                        finalTotal = try self.runUpgradeInlineJSONImport(
                            jsonURL: jsonURL, artistNames: artistNames, excludingSong: excludingSong,
                            catalog: catalog, tracker: tracker
                        )
                        minimumContentRevision = finalTotal > 0 ? 1 : 0
                        importedFromFallbackFile = isFallbackFile
                    case .none, .unreadable:
                        minimumContentRevision = finalTotal > 0 ? 1 : 0
                    }
                }

                guard !self.isStopped else { return }
                if try catalog.groupingNeedsRebuild {
                    let reportedTotal = finalTotal
                    Task { @MainActor in
                        tracker.update(.migrating(imported: reportedTotal, total: reportedTotal, phase: .rebuildingGroups))
                    }
                    try catalog.rebuildGrouping(isCancelled: { [self] in self.isStopped }, restBetweenBatches: { [self] in
                        self.restWhileInBackground { self.isStopped }
                    })
                    self.lock.withLock { self.state.statistics.groupingRebuilds += 1 }
                }

                guard !self.isStopped else { return }
                self.noteReleaseCategoryState(catalog)
                if let discrepancy {
                    self.environment.log("⚠️ catalog upgrade does not match the legacy store (\(discrepancy)); legacy files are kept")
                }
                if importedFromFallbackFile {
                    // 兜底文件按天刷新,最近一天加的歌可能不在里面,又没有旧库可对:与对不上一样等扫描补齐。
                    // 先记号再标真相,中途被杀也不会留下没有记号的真相目录。
                    self.environment.log("⚠️ catalog upgrade imported the fallback song file; playlist cleanup waits for a rescan")
                    try catalog.markRebuiltAfterCorruption()
                }
                try catalog.markAuthoritative(
                    migratedInSession: sessionID,
                    minimumSongsContentRevision: minimumContentRevision,
                    upgradeDiscrepancy: discrepancy
                )
                // 目录可能缺歌的记号(对不上、从兜底文件导入时上面记下的)交给主线程:目录这边初始化时读过一次,
                // 在迁移之前;同一次启动里升级做完那一遍歌单清理要照新的跳过。读不出来时按记过算。
                let mayBeMissingSongsSince: Date?
                if let recorded = try? catalog.rebuiltAfterCorruptionAt() {
                    mayBeMissingSongsSince = recorded
                } else {
                    mayBeMissingSongsSince = (discrepancy != nil || importedFromFallbackFile) ? Date() : nil
                }
                let rev = (try? catalog.songsContentRevision()) ?? minimumContentRevision
                try? catalog.setMirrorMetadata([MetaKey.storeRevision: String(rev)])

                pendingWrites.resumeFollowing()
                self.lock.withLock {
                    self.state.frozenView = nil
                    self.state.authoritative = true
                    self.state.readable = true
                    self.state.upgradeRunning = false
                    self.state.mirroredRevision = rev
                    self.state.songCount = finalTotal
                }
                self.events(.invalidatedAll(reason: "upgrade"))
                self.announceReadability()
                succeeded = true

                let needsRewrite = legacy.isInlineSnapshot
                let completion = Task { @MainActor in
                    tracker.update(.ready)
                    onCompleted(needsRewrite, mayBeMissingSongsSince)
                }
                self.lock.withLock { self.state.upgradeCompletionTask = completion }
                self.drainAuthoritativeWorkOnWorkQueue(pendingWrites: pendingWrites, skipIdleMaintenance: false)
            } catch LibraryCatalogError.cancelled {
                self.environment.log("📚 catalog upgrade paused/cancelled; cursor preserved for next launch")
            } catch {
                self.environment.log("⛔ catalog upgrade migration failed: \(error.localizedDescription)")
                self.lock.withLock { self.state.statistics.failures += 1 }
                self.poison()
                let message = error.localizedDescription
                Task { @MainActor in tracker.update(.failed(message)) }
            }
        }
    }

    /// 从旧库导完(或追平)之后,拿目录里的行数与旧库此刻的行数对一遍。nil:对得上;对不上或者数不出来时给出说明。
    /// 在按本机排除规则删行之前调。
    static func storeImportDiscrepancy(storeURL: URL, catalog: LibraryCatalog) -> String? {
        guard let scanner = try? IncrementalSongStoreScanner(path: storeURL.path),
              let storeCount = try? scanner.songCount() else {
            return "legacy store could not be counted after the import"
        }
        guard let catalogCount = try? catalog.songCount(.everything) else {
            return "catalog could not be counted after the import"
        }
        return catalogCount >= storeCount ? nil : "store=\(storeCount) catalog=\(catalogCount)"
    }

    private func runUpgradeFullStoreImport(
        storeURL: URL, completedMigration: Int, artistNames: ArtistNameConfiguration,
        catalog: LibraryCatalog, tracker: CatalogUpgradeMigrationTracker
    ) throws -> Int {
        let hook = environment.importBatchHook
        let killed = InteractionFlag()
        let initialCount = (try? catalog.songCount(.everything)) ?? 0
        lock.withLock {
            state.statistics.importRuns += 1
            state.statistics.lastImportStartedAt = initialCount
        }
        let repairClosure: (@Sendable (inout Song) -> Void)? = completedMigration < 10
            ? { @Sendable (song: inout Song) in MusicLibrary.repairLegacySongForUpgrade(&song, configuration: artistNames) } : nil
        let result = try LibraryCatalogImporter.importIncrementalSongStore(
            at: storeURL.path, into: catalog, batchSize: environment.importBatchSize, repairSong: repairClosure,
            progress: { report in
                Task { @MainActor in
                    tracker.update(.migrating(imported: report.imported, total: report.total, phase: .importingSongs))
                }
                if let hook, !hook(report) { killed.set(true) }
            },
            isCancelled: { [self] in
                self.restWhileInBackground { self.isStopped }
                return killed.isSet || self.isStopped
            }
        )
        guard !killed.isSet, result.isComplete else { throw LibraryCatalogError.cancelled }
        lock.withLock { state.statistics.importsCompleted += 1 }
        return result.total
    }

    private func runUpgradeInlineJSONImport(
        jsonURL: URL, artistNames: ArtistNameConfiguration, excludingSong: (@Sendable (Song) -> Bool)?,
        catalog: LibraryCatalog, tracker: CatalogUpgradeMigrationTracker
    ) throws -> Int {
        let hook = environment.importBatchHook
        let killed = InteractionFlag()
        lock.withLock { state.statistics.importRuns += 1 }
        let result = try LibraryCatalogImporter.importInlineJSONSongs(
            from: jsonURL, into: catalog, batchSize: environment.importBatchSize, excludingSong: excludingSong,
            repairSong: { song in MusicLibrary.repairLegacySongForUpgrade(&song, configuration: artistNames) },
            progress: { report in
                Task { @MainActor in
                    tracker.update(.migrating(imported: report.imported, total: report.total, phase: .importingSongs))
                }
                if let hook, !hook(report) { killed.set(true) }
            },
            isCancelled: { [self] in
                self.restWhileInBackground { self.isStopped }
                return killed.isSet || self.isStopped
            }
        )
        guard !killed.isSet, result.isComplete else { throw LibraryCatalogError.cancelled }
        lock.withLock { state.statistics.importsCompleted += 1 }
        return result.imported
    }

    private func deleteExcludedAfterStoreImport(
        catalog: LibraryCatalog, excludingSong: @Sendable (Song) -> Bool
    ) throws {
        var toDelete: [String] = []
        try catalog.forEachSong(.everything) { _, song in
            if excludingSong(song) { toDelete.append(song.id) }
            return true
        }
        var start = 0
        while start < toDelete.count {
            let end = min(toDelete.count, start + environment.applyChunkSize)
            _ = try catalog.apply(upserts: [], deletingIDs: toDelete[start..<end])
            start = end
        }
    }
}

// MARK: - MusicLibrary upgrade helpers

extension MusicLibrary {
    var upgradeMigrationState: CatalogUpgradeMigrationState {
        catalogHost?.upgradeMigrationState ?? .ready
    }

    var snapshotReplaceState: CatalogSnapshotReplaceState {
        catalogHost?.migrationTracker.snapshotReplaceState ?? .idle
    }

    var showsCatalogProgressUI: Bool {
        upgradeMigrationState.showsProgressUI || snapshotReplaceState.showsProgressUI
    }

    nonisolated static func repairLegacySongForUpgrade(_ song: inout Song, configuration: ArtistNameConfiguration) {
        _ = repairLegacyChineseMetadataText(in: &song)
        if song.fileFormat == .dts {
            let ext = (song.filePath as NSString).pathExtension
            if (!song.duration.isFinite || song.duration <= 0), song.isCueTrack, let start = song.cueStartTime {
                if let end = song.cueEndTime, end.isFinite, end > start {
                    song.duration = end - start
                } else if let container = AudioDurationPolicy.provisionalStandaloneDTSDuration(
                    fileSize: song.fileSize, bitRateKbps: song.bitRate, fileExtension: ext
                ), container > start {
                    song.duration = container - start
                    song.cueEndTime = container
                }
            } else if let repaired = AudioDurationPolicy.repairedStoredDTSDuration(
                stored: song.duration, fileSize: song.fileSize, bitRateKbps: song.bitRate,
                fileExtension: ext, format: song.fileFormat
            ) {
                song.duration = repaired
            }
        }
        var probe = song
        fillDerivedIDs(&probe, configuration: configuration)
        if song.artistID == nil { song.artistID = probe.artistID }
        if song.albumID == nil { song.albumID = probe.albumID }
    }
}
