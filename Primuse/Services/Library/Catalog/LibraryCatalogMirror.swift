import Foundation
import PrimuseKit

/// 曲库目录(`library-catalog.sqlite`)在 App 里的持有者(唯一权威歌曲真相)。
final class LibraryCatalogMirror: @unchecked Sendable {
    struct State {
        var started = false
        var authoritative = false
        var upgradeRunning = false
        var upgradeCompletionTask: Task<Void, Never>?
        /// 持有方已经发布(或者一开始就不是提前启动的):列表读者可以读、整库的活可以做。
        var ownerReady = true
        var stopped = false
        var poisoned = false
        var catalog: LibraryCatalog?
        /// 整库重建分组期间给读者的冻结视图(开始那一刻的目录);nil 时读者读实时目录。
        var frozenView: LibraryCatalog?
        var readable = false
        var directOperations: [DirectOperation] = []
        var directDrainScheduled = false
        var inputs: LibraryCatalogMirrorInputs?
        var appliedInputs: LibraryCatalogMirrorInputs?
        var folderIndex: AlbumArtistFolderIndex?
        var fileNameIndexes: [String: SourceSyncIndex?] = [:]
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
        var idle = false
        var statistics = LibraryCatalogMirrorStatistics()
        var mirroredRevision: Int64?
        /// 专辑的发行类别在目录里算齐了没有;nil:还没看过。齐了不会再变回去(之后写的专辑都连同发行类别一起写)。
        var releaseCategoriesComplete: Bool?
    }

    /// 只在工作队列上读写(供首次升级追平 Case C2 使用)。
    struct Progress {
        var needsImport = false
        var needsCatchUp = false
        var needsResync = false
        var mirroredRevision: Int64?
        var baselineRevision: Int64?
    }

    static let workQueueKey = DispatchSpecificKey<Bool>()
    let environment: LibraryCatalogMirrorEnvironment
    let defaultPendingWrites: LibraryPendingSongWrites?
    let events: @Sendable (LibraryCatalogMirrorEvent) -> Void
    let lock = NSLock()
    var state = State()
    /// 目录的读写都在这条串行队列上同步执行(阻塞的 SQLite 工作不占 Swift 并发线程池)。
    let workQueue = DispatchQueue(label: "com.primuse.library-catalog.mirror", qos: .utility)
    let interaction = InteractionFlag()
    /// 增量写入要不要让路(只看滑动)。
    let applyInteraction = InteractionFlag()
    let isFlushingSync = InteractionFlag()
    var progress = Progress()
    /// `announceReadability()` 用:上一次发出去的可读状态,与发事件一起串行。
    private let readabilityAnnouncements = NSLock()
    private var announcedReadable = false

    init(
        environment: LibraryCatalogMirrorEnvironment,
        pendingWrites: LibraryPendingSongWrites? = nil,
        events: @escaping @Sendable (LibraryCatalogMirrorEvent) -> Void = { _ in }
    ) {
        self.environment = environment
        self.defaultPendingWrites = pendingWrites
        self.events = events
        workQueue.setSpecific(key: Self.workQueueKey, value: true)
    }

    // MARK: - Public surface (thread-safe)

    /// 启动权威目录排空(幂等)。
    func start() {
        let isAuth = lock.withLock { () -> Bool in
            if !state.stopped { state.started = true }
            return state.authoritative
        }
        if isAuth {
            scheduleAuthoritativeDrain(pendingWrites: nil)
        }
    }

    /// 持有方已发布正式输入,这之后列表读者能读、整库的活能做。
    func ownerBecameReady() {
        let (changed, isAuth) = lock.withLock { () -> (Bool, Bool) in
            guard !state.ownerReady else { return (false, state.authoritative) }
            state.ownerReady = true
            return (true, state.authoritative)
        }
        guard changed else { return }
        announceReadability()
        if isAuth { scheduleAuthoritativeDrain(pendingWrites: nil) }
    }

    /// 停下(测试、库释放)。在途的一批写完就退出;等待中的调用方都会被唤醒。
    func stop() async {
        let (waiters, completion, wasFollowing, needsQueueDrain) = lock.withLock {
            () -> ([CheckedContinuation<Void, Never>], Task<Void, Never>?, Bool, Bool) in
            let wasFollowing = !state.stopped && !state.poisoned
            let needsDrain = state.authoritative || state.upgradeRunning
            state.stopped = true
            state.frozenView = nil
            state.directOperations.removeAll()
            let waiters = state.idleWaiters
            state.idleWaiters = []
            return (waiters, state.upgradeCompletionTask, wasFollowing, needsDrain)
        }
        if wasFollowing { events(.stoppedFollowing) }
        waiters.forEach { $0.resume() }
        if needsQueueDrain {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                workQueue.async { continuation.resume() }
            }
        }
        await completion?.value
    }

    /// 库释放时调用:不等工作线程退出。
    func requestStop() {
        Task { [self] in await self.stop() }
    }

    var isStopped: Bool { lock.withLock { state.stopped } }

    /// 目录可读且持有方已发布时给出句柄。
    var readableCatalog: LibraryCatalog? {
        lock.withLock {
            state.readable && state.ownerReady && !state.poisoned ? state.frozenView ?? state.catalog : nil
        }
    }

    /// 目录此刻就是歌曲真相时给出句柄(`LibraryCatalogHost.songLookup()`)。
    var caughtUpCatalog: LibraryCatalog? {
        lock.withLock { state.readable && !state.poisoned ? state.frozenView ?? state.catalog : nil }
    }

    /// 专辑的发行类别在目录里算齐了。
    var releaseCategoriesComplete: Bool {
        lock.withLock { state.releaseCategoriesComplete == true }
    }

    /// 进后台、收到内存警告:放掉目录各连接的页缓存与列表缓存。
    func releaseMemory() {
        DispatchQueue.global(qos: .utility).async { [self] in releaseMemoryNow() }
    }

    func releaseMemoryAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async { [self] in
                releaseMemoryNow()
                continuation.resume()
            }
        }
    }

    private func releaseMemoryNow() {
        let catalog = lock.withLock { () -> LibraryCatalog? in
            guard !state.stopped else { return nil }
            return state.catalog
        }
        guard let catalog else { return }
        catalog.releaseMemory()
        lock.withLock { state.statistics.memoryReleases += 1 }
    }

    var readsAreFrozen: Bool { lock.withLock { state.frozenView != nil } }

    var statistics: LibraryCatalogMirrorStatistics { lock.withLock { state.statistics } }
    var mirroredStoreRevision: Int64? { lock.withLock { state.mirroredRevision } }

    func updateInputs(_ inputs: LibraryCatalogMirrorInputs) {
        let isAuth = lock.withLock { () -> Bool in
            guard state.inputs != inputs else { return false }
            state.inputs = inputs
            return state.authoritative
        }
        if isAuth { scheduleAuthoritativeDrain(pendingWrites: nil) }
    }

    /// 按文件 id 寻址的网盘:扫描索引给的父文件夹。
    func updateFolderParents(_ index: AlbumArtistFolderIndex) {
        let isAuth = lock.withLock { () -> Bool in
            state.folderIndex = index
            return state.authoritative
        }
        if isAuth { scheduleAuthoritativeDrain(pendingWrites: nil) }
    }

    /// 文件名排序用的扫描索引。值为 nil 恢复按路径取名。
    func updateFileNameIndexes(_ indexes: [String: SourceSyncIndex?]) {
        guard !indexes.isEmpty else { return }
        let isAuth = lock.withLock { () -> Bool in
            for (sourceID, index) in indexes { state.fileNameIndexes[sourceID] = .some(index) }
            return state.authoritative
        }
        if isAuth { scheduleAuthoritativeDrain(pendingWrites: nil) }
    }

    /// 等到手上的工作都做完。没启动或已停止时立即返回。
    func waitUntilIdle() async {
        await waitUntilQueueIdleOnce()
        if let completion = lock.withLock({ state.upgradeCompletionTask }) {
            await completion.value
            await waitUntilQueueIdleOnce()
        }
    }

    private func waitUntilQueueIdleOnce() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if !state.started || state.stopped || state.poisoned { return true }
                if state.upgradeRunning || state.directDrainScheduled || !state.directOperations.isEmpty {
                    state.idleWaiters.append(continuation)
                    return false
                }
                if state.authoritative {
                    let hasIndexes = state.ownerReady && (state.folderIndex != nil || !state.fileNameIndexes.isEmpty)
                    let hasConfig = state.inputs != nil && state.inputs != state.appliedInputs
                    if !hasConfig, !hasIndexes { return true }
                    state.idleWaiters.append(continuation)
                    return false
                }
                return true
            }
            if ready { continuation.resume() }
        }
    }

    func poison() {
        let wasFollowing = lock.withLock { () -> Bool in
            let wasFollowing = !state.stopped && !state.poisoned
            state.poisoned = true
            state.frozenView = nil
            state.directOperations = []
            state.readable = false
            return wasFollowing
        }
        announceReadability()
        if wasFollowing { events(.stoppedFollowing) }
    }

    /// 整库重建分组之前调用:读者正在读目录时冻结一份此刻的目录接着给他们读;冻不了就先不让读。
    func freezeReadsOrMakeUnreadable(_ catalog: LibraryCatalog) throws {
        guard lock.withLock({ state.readable }) else { return }
        if try !freezeReadsIfConsistent(catalog) { setReadable(false) }
    }

    private func freezeReadsIfConsistent(_ catalog: LibraryCatalog) throws -> Bool {
        if lock.withLock({ state.frozenView != nil }) { return true }
        guard try !catalog.groupingRebuildInProgress else { return false }
        let view: LibraryCatalog
        do {
            view = try catalog.frozenView()
        } catch {
            environment.log("📚 catalog reads not frozen: \(error.localizedDescription)")
            return false
        }
        lock.withLock {
            state.frozenView = view
            state.statistics.frozenReads += 1
        }
        environment.log("📚 catalog reads frozen")
        return true
    }

    /// 放掉冻结视图,读者改读实时目录,整个目录按变了通知一次。
    func thawReads(reason: String) {
        releaseFrozenView(reason: reason)
        events(.invalidatedAll(reason: reason))
    }

    /// 只放掉冻结视图,不另发通知。
    func releaseFrozenView(reason: String) {
        let wasFrozen = lock.withLock { () -> Bool in
            let wasFrozen = state.frozenView != nil
            state.frozenView = nil
            return wasFrozen
        }
        if wasFrozen { environment.log("📚 catalog reads thawed (\(reason))") }
    }

    func setReadable(_ readable: Bool) {
        let changed = lock.withLock { () -> Bool in
            guard state.readable != readable else { return false }
            state.readable = readable
            if !readable { state.statistics.unreadableSpells += 1 }
            return true
        }
        if changed { announceReadability() }
    }

    func announceReadability() {
        readabilityAnnouncements.withLock {
            let readable = lock.withLock { state.readable && state.ownerReady && !state.poisoned }
            guard readable != announcedReadable else { return }
            announcedReadable = readable
            events(.readability(readable))
        }
    }

    /// 在工作队列上调用:用户在滑动、转场时原地等。停止时抛 `cancelled`。
    func pauseWhileInteracting() throws {
        while interaction.isSet, !isFlushingSync.isSet {
            if isStopped { throw LibraryCatalogError.cancelled }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if isStopped { throw LibraryCatalogError.cancelled }
    }

    /// 在工作队列上、可读期间的整库活两步之间调用:排着增量或已停止时返回 true。
    func bulkWorkShouldYield() -> Bool {
        while true {
            if isStopped || isFlushingSync.isSet { return true }
            if lock.withLock({ !state.directOperations.isEmpty }) { return true }
            if !interaction.isSet { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// 在工作队列上调用:增量写入前,用户正在滑就等一等,最多等 `incrementalApplyMaximumPause`。
    func pauseForIncrementalApply() throws {
        let deadline = ContinuousClock.now.advanced(by: environment.incrementalApplyMaximumPause)
        while applyInteraction.isSet, !isFlushingSync.isSet, ContinuousClock.now < deadline {
            if isStopped { throw LibraryCatalogError.cancelled }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if isStopped { throw LibraryCatalogError.cancelled }
    }

    // MARK: - Grouping, Sort Indexes & Release Category Maintenance

    func runGroupingRebuild(catalog: LibraryCatalog) throws {
        let startedAt = ProcessInfo.processInfo.systemUptime
        environment.log("📚 catalog grouping stage=begin")
        try catalog.rebuildGrouping(isCancelled: { [self] in
            (try? pauseWhileInteracting()) == nil
        })
        lock.withLock { state.statistics.groupingRebuilds += 1 }
        environment.log(String(
            format: "📚 catalog grouping stage=done ms=%.0f", (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        ))
        thawReads(reason: "grouping")
    }

    func runPendingSortIndexes(catalog: LibraryCatalog) throws -> Bool {
        let startedAt = ProcessInfo.processInfo.systemUptime
        environment.log("📚 catalog sortIndexes stage=begin")
        let done = try catalog.buildPendingSortIndexes(isCancelled: { [self] in
            bulkWorkShouldYield()
        })
        environment.log(String(
            format: "📚 catalog sortIndexes stage=%@ ms=%.0f", done ? "done" : "deferred",
            (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        ))
        return done
    }

    func runReleaseCategoryBackfill(catalog: LibraryCatalog) throws -> Bool {
        let startedAt = ProcessInfo.processInfo.systemUptime
        environment.log("📚 catalog releaseCategories stage=begin")
        let done = try catalog.backfillReleaseCategories(isCancelled: { [self] in bulkWorkShouldYield() })
        environment.log(String(
            format: "📚 catalog releaseCategories stage=%@ ms=%.0f", done ? "done" : "paused",
            (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        ))
        if done { noteReleaseCategoryState(catalog) }
        return done
    }

    func noteReleaseCategoryState(_ catalog: LibraryCatalog) {
        let complete = (try? catalog.releaseCategoriesAreComplete(checkingRows: lock.withLock { state.releaseCategoriesComplete == nil })) ?? false
        let became = lock.withLock { () -> Bool in
            let previous = state.releaseCategoriesComplete
            guard previous != true else { return false }
            state.releaseCategoriesComplete = complete
            return previous == false && complete
        }
        if became { events(.invalidatedAll(reason: "release categories")) }
    }

    private func appliedDisabledSources(in catalog: LibraryCatalog) throws -> Set<String> {
        Set(try catalog.mirrorMetadata(MetaKey.disabledSources)
            .flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [])
    }

    // MARK: - Upgrade Catch-up & Resync Helpers (Case C2)

    func runJournalCatchUp(catalog: LibraryCatalog, scanner: IncrementalSongStoreScanner) throws {
        guard let mirrored = progress.mirroredRevision else {
            progress.needsCatchUp = false
            progress.needsResync = true
            return
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        func fallBack(_ reason: String) {
            progress.needsCatchUp = false
            progress.needsResync = true
            lock.withLock { state.statistics.journalCatchUpFallbacks += 1 }
            environment.log("📚 catalog catch-up stage=unavailable → resync (\(reason))")
        }
        let outcome: IncrementalSongStoreChangeReplay
        do {
            outcome = try scanner.replayChanges(
                after: mirrored,
                maximumRows: environment.journalCatchUpMaximumRows,
                maximumRowsPerRevision: environment.journalCatchUpMaximumRowsPerRevision
            ) { batch in
                try pauseForIncrementalApply()
                let summary = try catalog.apply(
                    upserts: batch.upserts, deletingIDs: batch.deletingIDs, renaming: batch.renaming,
                    mirrorMetadata: [MetaKey.storeRevision: String(batch.storeRevision)]
                )
                progress.mirroredRevision = batch.storeRevision
                lock.withLock { state.mirroredRevision = batch.storeRevision }
                if !summary.isEmpty {
                    events(.applied(summary, touchedSourceIDs: Set(batch.upserts.map(\.sourceID))))
                }
            }
        } catch LibraryCatalogError.cancelled {
            throw LibraryCatalogError.cancelled
        } catch {
            return fallBack(error.localizedDescription)
        }
        guard case .replayed(let storeRevision, let revisions, let rows, let storeSongCount) = outcome else {
            if case .unavailable(let reason) = outcome { fallBack(reason) }
            return
        }
        let catalogSongCount = try catalog.songCount(.everything)
        guard catalogSongCount == storeSongCount else {
            return fallBack("\(catalogSongCount) catalog rows, \(storeSongCount) store rows after the replay")
        }
        progress.needsCatchUp = false
        progress.baselineRevision = storeRevision
        if progress.mirroredRevision != storeRevision { try recordMirroredRevision(storeRevision, catalog: catalog) }
        lock.withLock {
            state.statistics.journalCatchUps += 1
            state.statistics.journalCatchUpRows += rows
        }
        environment.log(String(
            format: "📚 catalog catch-up stage=done storeRevision=%lld revisions=%d rows=%d ms=%.0f",
            storeRevision, revisions, rows, (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        ))
    }

    func runResync(catalog: LibraryCatalog, scanner: IncrementalSongStoreScanner) throws {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let baseline = try scanner.contentRevision()
        lock.withLock { state.statistics.resyncs += 1 }
        environment.log("📚 catalog resync stage=begin storeRevision=\(baseline)")

        let order = try catalog.rowList(.everything)
        let maximumRowid = Int(order.rowids.max() ?? 0)
        var positionByRowid = ContiguousArray<Int32>(repeating: -1, count: maximumRowid + 1)
        for (position, rowid) in order.rowids.enumerated() { positionByRowid[Int(rowid)] = Int32(position) }

        var cursor: (orderKey: Int64, id: String)?
        var lastPosition: Int32 = -1
        var sawNewRow = false
        var changedRows = 0
        while true {
            try pauseWhileInteracting()
            let rows = try scanner.rows(after: cursor, limit: environment.applyChunkSize)
            guard let last = rows.last else { break }
            let rowids = try catalog.rowids(forIDs: rows.map(\.song.id))
            for rowid in rowids {
                if let rowid, Int(rowid) < positionByRowid.count, positionByRowid[Int(rowid)] >= 0 {
                    let position = positionByRowid[Int(rowid)]
                    if sawNewRow || position <= lastPosition {
                        environment.log("📚 catalog resync stage=reordered → full import")
                        lock.withLock { state.statistics.resyncFallbacksToImport += 1 }
                        try catalog.invalidateImport()
                        progress.needsResync = false
                        progress.needsImport = true
                        return
                    }
                    lastPosition = position
                } else {
                    sawNewRow = true
                }
            }
            let summary = try catalog.apply(upserts: rows.map(\.song))
            changedRows += summary.insertedRowids.count + summary.updatedRowids.count
            if !summary.isEmpty {
                events(.applied(summary, touchedSourceIDs: Set(rows.map(\.song.sourceID))))
            }
            cursor = (last.orderKey, last.song.id)
            if rows.count < environment.applyChunkSize { break }
        }

        var deletedRows = 0
        while true {
            try pauseWhileInteracting()
            var batch: [String] = []
            var stale: [String] = []
            var scanError: Error?
            try catalog.forEachSongIdentity(.everything) { _, id, _ in
                batch.append(id)
                if batch.count >= environment.applyChunkSize {
                    do {
                        let existing = try scanner.existingIDs(among: batch)
                        stale.append(contentsOf: batch.filter { !existing.contains($0) })
                    } catch {
                        scanError = error
                        return false
                    }
                    batch.removeAll(keepingCapacity: true)
                }
                return stale.count < environment.applyChunkSize
            }
            if let scanError { throw scanError }
            if !batch.isEmpty, stale.count < environment.applyChunkSize {
                let existing = try scanner.existingIDs(among: batch)
                stale.append(contentsOf: batch.filter { !existing.contains($0) })
            }
            guard !stale.isEmpty else { break }
            let summary = try catalog.apply(upserts: [], deletingIDs: stale)
            deletedRows += summary.deletedRowids.count
            if !summary.isEmpty { events(.applied(summary, touchedSourceIDs: [])) }
        }

        progress.needsResync = false
        progress.baselineRevision = baseline
        thawReads(reason: "resync")
        try recordMirroredRevision(baseline, catalog: catalog)
        environment.log(String(
            format: "📚 catalog resync stage=done changed=%d deleted=%d ms=%.0f",
            changedRows, deletedRows, (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
        ))
    }

    private func recordMirroredRevision(_ revision: Int64, catalog: LibraryCatalog) throws {
        try catalog.setMirrorMetadata([MetaKey.storeRevision: String(revision)])
        progress.mirroredRevision = revision
        lock.withLock { state.mirroredRevision = revision }
    }

    // MARK: - Configuration

    func applyConfiguration(
        _ inputs: LibraryCatalogMirrorInputs?,
        folderParents folderIndex: AlbumArtistFolderIndex?,
        fileNameIndexes: [String: SourceSyncIndex?],
        catalog: LibraryCatalog
    ) throws {
        var invalidated = false
        if let inputs {
            let applied = try appliedDisabledSources(in: catalog)
            for sourceID in inputs.disabledSourceIDs.subtracting(applied).sorted() {
                try catalog.setSourceEnabled(false, sourceID: sourceID)
                invalidated = true
            }
            for sourceID in applied.subtracting(inputs.disabledSourceIDs).sorted() {
                try catalog.setSourceEnabled(true, sourceID: sourceID)
                invalidated = true
            }
            if invalidated {
                let encoded = String(decoding: try JSONEncoder().encode(inputs.disabledSourceIDs.sorted()), as: UTF8.self)
                try catalog.setMirrorMetadata([MetaKey.disabledSources: encoded])
            }
            if let names = inputs.sourceNames {
                let fingerprint = Self.fingerprint(names.sorted { $0.key < $1.key }.map { "\($0.key)\u{1}\($0.value)" })
                if try catalog.mirrorMetadata(MetaKey.sourceNames) != fingerprint {
                    try catalog.setSourceNames(names.mapValues { Optional($0) })
                    try catalog.setMirrorMetadata([MetaKey.sourceNames: fingerprint])
                }
            }
            let before = try catalog.groupingNeedsRebuild
            let previousFingerprint = catalog.groupingConfiguration
            let rebuilds = before || previousFingerprint != inputs.grouping
            if rebuilds { try freezeReadsOrMakeUnreadable(catalog) }
            try catalog.setGroupingConfiguration(inputs.grouping, isCancelled: { [self] in
                (try? pauseWhileInteracting()) == nil
            })
            if rebuilds { releaseFrozenView(reason: "configuration") }
            if before || previousFingerprint != inputs.grouping { invalidated = true }
            lock.withLock { state.appliedInputs = inputs }
        }
        if let folderIndex {
            var applied = Set(try catalog.mirrorMetadata(MetaKey.folderParentSources)
                .flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? [])
            for sourceID in applied.union(folderIndex.parentsBySource.keys).sorted() {
                let parents = folderIndex.parentsBySource[sourceID]
                try pauseWhileInteracting()
                let fingerprint = parents.map { entries in Self.fingerprint(entries.map { entry in "\(entry.key)\u{1}\(entry.value)" }) } ?? "none"
                let key = MetaKey.folderParents(sourceID)
                let stored = try catalog.mirrorMetadata(key) ?? (applied.contains(sourceID) ? nil : "none")
                guard stored != fingerprint else { continue }
                try catalog.setFolderParents(sourceID: sourceID, parents: parents)
                try catalog.setMirrorMetadata([key: parents == nil ? nil : fingerprint])
                if parents == nil { applied.remove(sourceID) } else { applied.insert(sourceID) }
                invalidated = true
            }
            let encoded = String(decoding: try JSONEncoder().encode(applied.sorted()), as: UTF8.self)
            try catalog.setMirrorMetadata([MetaKey.folderParentSources: encoded])
        }
        for (sourceID, index) in fileNameIndexes.sorted(by: { $0.key < $1.key }) {
            try pauseWhileInteracting()
            let fingerprint = index.map(Self.fingerprint(fileNameIndex:)) ?? "none"
            let key = MetaKey.fileNameIndex(sourceID)
            guard try (catalog.mirrorMetadata(key) ?? "none") != fingerprint else { continue }
            try catalog.setFileNameIndex(sourceID: sourceID, index: index)
            try catalog.setMirrorMetadata([key: index == nil ? nil : fingerprint])
            invalidated = true
        }
        if invalidated { events(.invalidatedAll(reason: "configuration")) }
    }

    static func fingerprint(_ items: some Sequence<String>) -> String {
        var total: UInt64 = 0
        var count: UInt64 = 0
        for item in items {
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in item.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            total = total &+ hash
            count &+= 1
        }
        return String(total, radix: 16) + "-" + String(count)
    }

    static func fingerprint(fileNameIndex index: SourceSyncIndex) -> String {
        var entries: [String] = []
        for item in index.values where !item.isDirectory {
            guard let name = item.displayName, !name.isEmpty else { continue }
            entries.append("\(item.path)\u{1}\(name)\u{1}\(item.songIDs.sorted().joined(separator: ","))")
        }
        return fingerprint(entries)
    }

    enum MetaKey {
        static let storeRevision = "storeRevision"
        static let disabledSources = "disabledSources"
        static let sourceNames = "sourceNames"
        static let folderParentSources = "folderParentSources"
        static func folderParents(_ sourceID: String) -> String { "folderParents." + sourceID }
        static func fileNameIndex(_ sourceID: String) -> String { "fileNameIndex." + sourceID }
    }
}

extension LibraryCatalogMirror {
    /// 只换停用的源,其余输入照这里手上的那一份。还没收到过输入时不动。
    func updateDisabledSourceIDs(_ ids: Set<String>) {
        let isAuth = lock.withLock { () -> Bool in
            guard var inputs = state.inputs, inputs.disabledSourceIDs != ids else { return false }
            inputs.disabledSourceIDs = ids
            state.inputs = inputs
            return state.authoritative
        }
        if isAuth { scheduleAuthoritativeDrain(pendingWrites: nil) }
    }
}
