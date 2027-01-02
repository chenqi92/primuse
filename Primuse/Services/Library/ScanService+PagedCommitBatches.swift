import Foundation
import PrimuseKit
import os

// MARK: - 分页服务器目录的收尾提交按批落地

/// 收尾提交要用的这一轮的上下文(都是 `scanPagedServerCatalog` 里已经有的值)。
struct PagedBatchedCommit {
    let source: MusicSource
    let generation: Int
    let directories: [String]
    let library: MusicLibrary
    let stagingStore: PagedSongCatalogStagingStore
    let enrichment: ServerCatalogEnrichment?
    let sourceStore: SourcesStore
    let scraperService: MusicScraperService?
    let sourceManager: SourceManager
    let scopeFingerprint: String
    let identityScopeFingerprint: String
    let initialRevision: String?
    let stageSnapshot: PagedSongCatalogStageSnapshot
    let driftObserved: Bool
    let expectedCount: Int
    /// 漂移的走查收尾时,服务端前后报的歌数与暂存条目数都相同时的那个数(`ScanService.driftVerifiedItemCount`)。
    var driftVerifiedItemCount: Int? = nil
}

/// 分批提交的可恢复错误。暂存页与上次确认的比对位置留给下一轮。
enum PagedBatchedCommitFailure {
    /// 目录 60 秒内没有写入新分块，也没有确认新的批次。
    static let stalled = SourceError.connectionFailed(
        "Unable to persist the music library: catalogue writes made no progress for 60 s"
    )
    /// 目录停止跟写(写盘出错)或整份替换挡着,等不到确认。
    static let catalogFailed = SourceError.connectionFailed(
        "Unable to persist the music library: the catalogue stopped accepting writes"
    )
    /// 这一刻目录答不了、或者行落不了地(歌曲模型被装回内存、读失败)。
    static let cannotApply = SourceError.connectionFailed(
        "Unable to persist the music library: the catalogue cannot take the rows now"
    )
}

/// 等目录确认一批写入。合并后的大批次可以花几分钟才整体确认，期间以实际提交的分块判断是否仍在前进。
/// 与时钟、条数、等待都解耦,测试里用假时钟推进。
enum PagedCommitAcknowledgementWait {
    enum Outcome: Equatable {
        case acknowledged
        case noProgress
        case mirrorFailed
    }

    @MainActor
    static func run(
        patience: Duration = .seconds(60),
        pendingCount: () -> Int,
        committedChunks: () -> Int = { 0 },
        onProgress: () -> Void = {},
        mirrorHasFailed: () -> Bool,
        waitStep: () async -> Bool,
        now: () -> ContinuousClock.Instant
    ) async throws -> Outcome {
        var lowest = pendingCount()
        var committed = committedChunks()
        var lastProgress = now()
        while true {
            try Task.checkCancellation()
            // 目录停止跟写之后覆盖层被清空、`waitStep` 立刻返回 false:先看失败,不能把「清空了」当成「确认了」。
            if mirrorHasFailed() { return .mirrorFailed }
            if pendingCount() == 0 { return .acknowledged }
            if await waitStep() { return mirrorHasFailed() ? .mirrorFailed : .acknowledged }
            if mirrorHasFailed() { return .mirrorFailed }
            let current = pendingCount()
            let chunks = committedChunks()
            if current < lowest || chunks > committed {
                lowest = min(lowest, current)
                committed = chunks
                lastProgress = now()
                onProgress()
            } else if now() - lastProgress >= patience {
                return .noProgress
            }
        }
    }
}

/// 一批一批删行要用的这一轮的上下文：分页收尾，和一次要删得太多的整源提交共用。
struct BatchedRemovalContext {
    let library: MusicLibrary
    let sourceID: String
    let generation: Int
    /// 开始时目录出错的次数：多了就是写不下去了。
    let failureBaseline: Int
    /// 这一轮还作不作数（取消、换代、源的范围变了）。
    let fence: @MainActor () throws -> Void
}

extension ScanService {
    #if DEBUG
    /// 测试:收尾提交每批的行数(默认 `LibraryScale.importBatchSize`)。
    static var pagedCommitBatchSizeForTesting: Int?
    /// 测试:暂存歌数超过这个值就走分批提交(默认 `LibraryScale.maxMaterializedRows`)。
    static var pagedBatchedCommitThresholdForTesting: Int?
    /// 测试:按先后记下 "batch <行数>"、"removals <个数>"、"final"。
    static var pagedCommitEventsForTesting: ((String) -> Void)?
    /// 测试:落地这么多批之后抛一个可续的失败(模拟被打断)。
    static var pagedCommitFailAfterBatchesForTesting: Int?
    /// 测试:等确认的耐心(默认 60 秒)。
    static var pagedCommitAcknowledgementPatienceForTesting: Duration?
    /// 测试:收尾比对时一次从暂存读多少行(默认 500)。
    static var pagedCommitReadBatchSizeForTesting: Int?
    /// 测试:收尾比对每按 id 取一段库里的行之前,在后台线程上调一次。
    nonisolated(unsafe) static var pagedCommitCompareChunkForTesting: (@Sendable () -> Void)?
    #endif

    /// 在后台读暂存与目录的那一段,把这一轮的取消转进去:`Task.detached` 不继承取消,以前取消扫描后这一段照样把暂存读完
    /// (变化很少时一次调用走完整个暂存区,真机 34 万行七十多秒),一直占着暂存库唯一的连接和目录的一条读连接,
    /// 下一轮扫描与界面都得等。
    nonisolated static func detachedForwardingCancellation<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: .utility) { try body() }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static var pagedCommitBatchSize: Int {
        #if DEBUG
        if let size = pagedCommitBatchSizeForTesting { return max(1, size) }
        #endif
        return LibraryScale.importBatchSize
    }

    /// 暂存的歌不多于一次能物化的上限时仍走原来的单次提交(一个字节都不变),多了才分批。
    static func pagedCommitRunsInBatches(stagedSongCount: Int) -> Bool {
        #if DEBUG
        if let threshold = pagedBatchedCommitThresholdForTesting { return stagedSongCount > threshold }
        #endif
        return stagedSongCount > LibraryScale.maxMaterializedRows
    }

    /// 收尾按不按批提交只看规模，不看目录这一刻收不收得下行：收不下就在分批那条路里等。单次提交要把整个源的变化和要删的行
    /// 一次读进内存，五十多万行旧章节走到那里，会在主线程上整份读出、落地，被系统结束（0x8BADF00D）。
    func commitsPagedStageInBatches(source: MusicSource, stagedSongCount: Int, library: MusicLibrary) -> Bool {
        if source.type == .audiobookshelf || Self.pagedCommitRunsInBatches(stagedSongCount: stagedSongCount) { return true }
        // 服务端只剩几首、库里还有几十万首时，要删的一样多。
        return Self.pagedCommitRunsInBatches(stagedSongCount: storedSongCount(ofSource: source.id, library: library))
    }

    private func storedSongCount(ofSource sourceID: String, library: MusicLibrary) -> Int {
        library.scanSongCount(forSourceID: sourceID) ?? library.songCountsBySourceID()[sourceID] ?? 0
    }

    private static var pagedCommitAcknowledgementPatience: Duration {
        #if DEBUG
        if let patience = pagedCommitAcknowledgementPatienceForTesting { return patience }
        #endif
        return .seconds(60)
    }

    /// 写入确认后还要等实时目录恢复。冻结视图可能看不见刚刚落地的行，不能拿它比对或剪枝。
    func waitForPagedBatchAcknowledged(
        library: MusicLibrary, failureBaseline: Int, sourceID: String, generation: Int
    ) async throws {
        guard let host = library.catalogHost else { throw PagedBatchedCommitFailure.cannotApply }
        let writes = host.pendingWrites
        let mirror = host.mirror
        if mirror.readsAreFrozen {
            plog("📚 Paged commit: waiting for grouping source=\(LogRedactionPolicy.digest(sourceID))")
        }
        let outcome = try await PagedCommitAcknowledgementWait.run(
            patience: Self.pagedCommitAcknowledgementPatience,
            pendingCount: { writes.pendingCount + (mirror.readsAreFrozen ? 1 : 0) },
            committedChunks: {
                let stats = mirror.statistics
                return stats.committedWriteChunks + stats.groupingBatchProgress
            },
            onProgress: { notePagedWorkProgress(sourceID: sourceID, generation: generation) },
            mirrorHasFailed: { mirror.isStopped || !writes.answersLikeMemory || mirror.statistics.failures > failureBaseline },
            waitStep: {
                guard self.isCurrentScan(sourceID, generation: generation) else { return true }
                if writes.pendingCount > 0 {
                    _ = await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5))
                } else {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                return writes.pendingCount == 0 && !mirror.readsAreFrozen
            },
            now: { ContinuousClock.now }
        )
        try Task.checkCancellation()
        guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
        notePagedCatalogFinalizingProgress(sourceID: sourceID, generation: generation)
        switch outcome {
        case .acknowledged: return
        case .noProgress: throw PagedBatchedCommitFailure.stalled
        case .mirrorFailed: throw PagedBatchedCommitFailure.catalogFailed
        }
    }

    /// 暂存歌数多的分页源的收尾:有变化的行按 `LibraryScale.importBatchSize` 一批一批读、一批一批经页内入库的同一个落地路径
    /// 写进目录,每批等目录确认再读下一批;全部落完、栅栏还成立,才按「库里有、暂存里没有」流式算出要删的 id 并删,
    /// 之后写同步状态、清断点、收尾维护。内存里同时只有一批歌、一份 128 位指纹的暂存索引和缺席的 id。
    ///
    /// 同一份暂存和曲库才可跳过已确认的前缀。删除和同步状态始终等全部比对完成后再处理。
    func commitPagedStageInBatches(_ commit: PagedBatchedCommit, onCommitted: () -> Void) async throws {
        let source = commit.source
        let sourceID = source.id
        let generation = commit.generation
        let library = commit.library
        let stagingStore = commit.stagingStore
        let enrichment = commit.enrichment
        let driftObserved = commit.driftObserved
        func stillCurrent() throws {
            try checkScanCommitFence(
                sourceID: sourceID, generation: generation, expectedScopeFingerprint: commit.scopeFingerprint,
                expectedScopeDirectories: commit.directories, sourceStore: commit.sourceStore
            )
        }
        if !library.isUsable { await library.whenUsable() }
        notePagedCatalogFinalizingProgress(sourceID: sourceID, generation: generation)
        try await waitUntilCatalogTakesRows(library: library, sourceID: sourceID, generation: generation)
        guard let host = library.catalogHost else { throw PagedBatchedCommitFailure.cannotApply }
        let mirror = host.mirror
        let failureBaseline = mirror.statistics.failures
        let removal = BatchedRemovalContext(
            library: library, sourceID: sourceID, generation: generation, failureBaseline: failureBaseline,
            fence: { try stillCurrent() }
        )
        func liveCatalog() async throws -> LibraryCatalog { try await liveCatalogForBatches(removal) }
        try await waitForPagedBatchAcknowledged(
            library: library, failureBaseline: failureBaseline, sourceID: sourceID, generation: generation
        )

        // MARK: 有变化的行一批一批落地
        #if DEBUG
        let differences: PagedSongCatalogFieldDifferences? = PagedSongCatalogFieldDifferences()
        #else
        let differences: PagedSongCatalogFieldDifferences? = nil
        #endif
        let batchSize = Self.pagedCommitBatchSize
        #if DEBUG
        let readBatchSize = Self.pagedCommitReadBatchSizeForTesting ?? 1_000
        #else
        let readBatchSize = 1_000
        #endif
        let albumDigest = try await Self.detachedForwardingCancellation {
            try PagedCatalogCommitProgress.digest(for: enrichment)
        }
        let resumed = try await resumedCommitProgress(commit, albumDigest: albumDigest)
        try stillCurrent()
        var cursor = (resumed?.comparedCount ?? 0) - 1
        var batchCount = 0
        var largestBatch = 0
        var landedRows = resumed?.changedCount ?? 0
        if let resumed {
            plog("↻ Paged commit resumed source=\(LogRedactionPolicy.digest(sourceID)) compared=\(resumed.comparedCount) staged=\(commit.stageSnapshot.stagedSongCount)")
        }
        publishPagedComparisonProgress(commit.stageSnapshot, comparedCount: cursor + 1)
        while true {
            let catalog = try await liveCatalog()
            let freezeCount = mirror.statistics.frozenReads
            let admits = Self.deviceExclusionFilter(
                exclusions: library.deviceLocalExcludedSongIdentities,
                prefix: library.sourceIdentityResolver?(sourceID)
            )
            let after = cursor
            let progressThrottle = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
            let batch = try await Self.detachedForwardingCancellation { [weak self] () throws -> PagedSongCatalogChangedBatch in
                try Task.checkCancellation()
                return try stagingStore.nextChangedBatch(
                    sourceID: sourceID, afterOrderKey: after, limit: batchSize,
                    enrichment: enrichment, readBatchSize: readBatchSize,
                    comparisonLimit: LibraryScale.maxMaterializedRows, differences: differences
                ) { ids in
                    #if DEBUG
                    ScanService.pagedCommitCompareChunkForTesting?()
                    #endif
                    let shouldPing = progressThrottle.withLock { last -> Bool in
                        let now = ContinuousClock.now
                        guard now - last >= .seconds(2) else { return false }
                        last = now
                        return true
                    }
                    if shouldPing {
                        Task { @MainActor [weak self] in
                            self?.notePagedWorkProgress(sourceID: sourceID, generation: generation)
                        }
                    }
                    let rows = try catalog.readingOneVersion { try $0.regroupRows(ids: ids) }.value
                    var byID: [String: Song] = [:]
                    byID.reserveCapacity(rows.count)
                    for (id, row) in rows where row.song.sourceID == sourceID && admits(row.song) {
                        byID[id] = row.song
                    }
                    return byID
                }
            }
            // 比对期间切过快照，只重读当前这一批暂存，已确认的前缀和服务端页都不用重走。
            if mirror.readsAreFrozen || mirror.statistics.frozenReads != freezeCount { continue }
            cursor = batch.lastOrderKey
            if !batch.upserts.isEmpty {
                try stillCurrent()
                releaseCollectionOnlyRows(in: batch.upserts, sourceID: sourceID, library: library)
                let incoming = MusicLibrary.IncomingSongBatch(
                    rows: batch.upserts, affectedSourceIDs: [sourceID], notifyRemovals: false,
                    pruneMissingSongs: false, authoritativeIncomingIDs: nil, mergeServerCatalogRows: true,
                    indexMaintenance: .deferredIncremental, derivedFieldsArePrepared: false
                )
                #if DEBUG
                Self.pagedCommitEventsForTesting?("batch \(batch.upserts.count)")
                #endif
                guard library.applyingIncomingSongsWithoutTheModel(incoming) else {
                    throw PagedBatchedCommitFailure.cannotApply
                }
                batchCount += 1
                landedRows += batch.upserts.count
                largestBatch = max(largestBatch, batch.upserts.count)
                try await waitForPagedBatchAcknowledged(
                    library: library, failureBaseline: failureBaseline, sourceID: sourceID, generation: generation
                )
            }
            if batch.scannedRowCount > 0 {
                let catalogCursor = try await Self.detachedForwardingCancellation { try? catalog.changeCursor() }
                try stillCurrent()
                if checkpoints[sourceID]?.subsonicCatalogState?.stageSessionID == commit.stageSnapshot.stageSessionID {
                    checkpoints[sourceID]?.subsonicCatalogState?.commitProgress = catalogCursor.map {
                        PagedCatalogCommitProgress(
                            comparedCount: cursor + 1, changedCount: landedRows, catalogCursor: $0, albumDigest: albumDigest
                        )
                    }
                    // 收尾又往前走了一批：连着停下的次数从头算。
                    checkpoints[sourceID] = checkpoints[sourceID]?.clearingAutomaticResumeFailure()
                    sceneHistory.noteProgress(of: sourceID)
                    persistCheckpoints()
                }
                publishPagedComparisonProgress(commit.stageSnapshot, comparedCount: cursor + 1)
            }
            #if DEBUG
            if let limit = Self.pagedCommitFailAfterBatchesForTesting, batchCount >= limit {
                throw PagedBatchedCommitFailure.stalled
            }
            #endif
            if batch.reachedEnd { break }
            await Task.yield()
        }
        #if DEBUG
        if let differences {
            plog("🔬 Paged commit why-changed source=\(LogRedactionPolicy.digest(sourceID)) \(differences.summary())")
        }
        #endif
        plog("Catalog commit in batches source=\(LogRedactionPolicy.digest(sourceID)) rows=\(landedRows) "
             + "batches=\(batchCount) largest=\(largestBatch) staged=\(commit.stageSnapshot.stagedSongCount)")

        // MARK: 栅栏还成立,才算缺席的行
        try stillCurrent()
        let previousState = syncStates[sourceID]
        let committedAt = Date()
        let retained = library.locallyRemovedSongIDs(forSourceID: sourceID)
        var deletionPlan = ServerCatalogDeletionConfirmationPolicy.Plan()
        var folded = FoldedChapters()
        if !driftObserved {
            let absence: (missing: Set<String>, folded: FoldedChapters, existingCount: Int)
            while true {
                let catalog = try await liveCatalog()
                let freezeCount = mirror.statistics.frozenReads
                let result = try await absentFromStage(
                    commit, catalog: catalog, retained: retained, admits: Self.deviceExclusionFilter(
                        exclusions: library.deviceLocalExcludedSongIdentities,
                        prefix: library.sourceIdentityResolver?(sourceID)
                    )
                )
                guard !mirror.readsAreFrozen, mirror.statistics.frozenReads == freezeCount else { continue }
                absence = result
                break
            }
            // 证词按这一次完整走查记,不按服务端修订记(同单次提交,见 #155)。
            let evidenceRevision = ServerCatalogDeletionConfirmationPolicy.walkObservationRevision(
                catalogRevision: commit.initialRevision, stageSessionID: commit.stageSnapshot.stageSessionID
            )
            deletionPlan = ServerCatalogDeletionConfirmationPolicy.plan(
                missing: absence.missing,
                existingCount: absence.existingCount,
                listedNothing: commit.stageSnapshot.stagedSongCount == 0,
                previousMissingCounts: previousState?.missingCatalogSongIDs ?? [:],
                previousEvidenceRevision: previousState?.deletionEvidenceRevision,
                currentRevision: evidenceRevision,
                authority: source.type.catalogDeletionAuthority,
                removalMode: serverCatalogRemovalModeHandler?(sourceID) ?? .confirmFirst
            )
            folded = absence.folded
        }
        if driftObserved {
            plog("↻ \(source.name): catalogue moved during the walk; committing \(commit.stageSnapshot.stagedItemCount) of \(commit.expectedCount) row(s) without removals")
        } else {
            if !folded.ids.isEmpty {
                plog("📚 Folding \(folded.ids.count) legacy chapters by book source=\(LogRedactionPolicy.digest(sourceID))")
            }
            if !deletionPlan.confirmedDeletionSongIDs.isEmpty {
                plog("🗑️ \(source.name): removing \(deletionPlan.confirmedDeletionSongIDs.count) song(s) confirmed gone from the server catalogue")
            }
            if deletionPlan.hasPendingConfirmations {
                plog("⏸ \(source.name): keeping \(deletionPlan.pendingSongIDs.count) song(s) missing from the catalogue until another complete walk confirms (mass=\(deletionPlan.isMassDisappearance))")
            }
        }

        // MARK: 只删确认过的 id,每批等目录确认
        let confirmed = deletionPlan.confirmedDeletionSongIDs
        if !driftObserved {
            // 单次提交对「一次删多少」有上限(超过就转到 `committedLargePruneInBatches`),因为它要把被删的行一次读进内存。这里删除本身
            // 按批读、按批删、每批等目录确认,用不着上限:设了反而会让「服务端确实删了五万首以上」的源每一轮都失败。
            let keptRetained = retained.subtracting(confirmed).subtracting(folded.ids)
            try await withBulkRemoval(of: folded.order.count + confirmed.count, library: library) {
                var position = 0
                while position < folded.order.count {
                    let catalog = try await liveCatalog()
                    let rowids = folded.order.batch(startingAt: position, limit: batchSize)
                    let ids = try await withContinuedProcessingHeartbeat(sourceID: sourceID) {
                        try await Self.detachedForwardingCancellation {
                            try catalog.songIDs(atRowids: rowids).compactMap { $0 }
                        }
                    }
                    // 行号只用于安排顺序。重读发现行被替换或移除时，下一轮从当前目录重新比对。
                    guard ids.count == rowids.count, ids.allSatisfy(folded.ids.contains) else {
                        throw PagedBatchedCommitFailure.cannotApply
                    }
                    try await removeBatch(ids, keptRetainedIDs: keptRetained, removal)
                    position += ids.count
                }
                let ordered = confirmed.subtracting(folded.ids).sorted()
                for start in stride(from: 0, to: ordered.count, by: batchSize) {
                    try await removeBatch(
                        Array(ordered[start..<min(ordered.count, start + batchSize)]), keptRetainedIDs: keptRetained, removal
                    )
                }
            }
            // 没有要删的也走这一步:本机保留的行按「不在留下的 id 里」丢掉、发「目录已剪枝」的通知、立即维护索引。
            try await removeBatch([], isFinal: true, keptRetainedIDs: keptRetained, removal)
        }

        // MARK: 同步状态、断点、收尾维护都在最后一批与删除之后
        try stillCurrent()
        notePagedCatalogFinalizingProgress(sourceID: sourceID, generation: generation)
        let publishedIndex = syncStates[sourceID]?.index ?? SourceSyncIndex()
        // 大曲库解压目录索引和写入同步状态都可能超过一次后台超时，期间不能提前清除断点。
        let index = try await withContinuedProcessingHeartbeat(sourceID: sourceID) {
            try await Self.detachedForwardingCancellation {
                try stagingStore.loadHierarchyIndex(sourceID: sourceID, reusing: publishedIndex)
            }
        }
        try stillCurrent()
        notePagedCatalogFinalizingProgress(sourceID: sourceID, generation: generation)
        let ledgerSurvivesDrift = await subsonicAlbumLedgerSurvivesDrift(
            source: source, driftObserved: driftObserved, stageSessionID: commit.stageSnapshot.stageSessionID,
            verifiedItemCount: commit.driftVerifiedItemCount
        )
        try stillCurrent()
        let candidateState = pagedCandidateSyncState(
            sourceID: sourceID, scopeFingerprint: commit.scopeFingerprint,
            identityScopeFingerprint: commit.identityScopeFingerprint, index: index,
            previousState: previousState, committedAt: committedAt, driftObserved: driftObserved,
            deletionPlan: deletionPlan, initialRevision: commit.initialRevision,
            stageSessionID: commit.stageSnapshot.stageSessionID, ledgerSurvivesDrift: ledgerSurvivesDrift,
            itemCount: driftObserved ? commit.stageSnapshot.stagedItemCount : max(commit.expectedCount, commit.stageSnapshot.stagedItemCount)
        )
        try await withContinuedProcessingHeartbeat(sourceID: sourceID) {
            try await completeScan(
                sourceID: sourceID,
                generation: generation,
                songs: [],
                authoritativeSongIDs: nil,
                pruneMissingSongs: !driftObserved,
                forcesCatalogCommit: landedRows > 0 || !confirmed.isEmpty || !folded.ids.isEmpty,
                pagedCatalogExistingIDs: [],
                pagedRemovalsAlreadyApplied: true,
                expectedScopeFingerprint: commit.scopeFingerprint,
                expectedScopeDirectories: commit.directories,
                library: library,
                sourceStore: commit.sourceStore,
                scraperService: commit.scraperService,
                sourceManager: commit.sourceManager,
                syncState: candidateState,
                source: source
            )
        }
        onCommitted()
        try stillCurrent()
        try await acknowledgeInspectedMetadata(commit)
    }

    private func resumedCommitProgress(
        _ commit: PagedBatchedCommit, albumDigest: SubsonicAlbumCatalogDigest?
    ) async throws -> PagedCatalogCommitProgress? {
        let stage = commit.stageSnapshot
        guard let saved = checkpoints[stage.sourceID]?.subsonicCatalogState,
              let progress = saved.commitProgress, saved.stageSessionID == stage.stageSessionID,
              saved.nextOffset == nil, saved.stagedSongCount == stage.stagedSongCount,
              saved.catalogRevision == commit.initialRevision,
              progress.matches(stagedCount: stage.stagedSongCount, albumDigest: albumDigest),
              let catalog = scanCatalogLookup(commit.library)?.catalog else { return nil }
        let store = commit.stagingStore
        return try await Self.detachedForwardingCancellation {
            guard let changes = try? catalog.changedSongIDs(since: progress.catalogCursor, limit: LibraryScale.maxMaterializedRows),
                  !changes.isTruncated, try store.nextComparisonContainsAllChanges(
                    sourceID: stage.sourceID, startingAt: progress.comparedCount, changedIDs: changes.songIDs
                  ) else { return nil }
            return progress
        }
    }

    func publishPagedComparisonProgress(_ stage: PagedSongCatalogStageSnapshot, comparedCount: Int) {
        let sourceID = stage.sourceID
        guard var state = scanStates[sourceID], state.isScanning else { return }
        state.scannedCount = stage.stagedSongCount
        state.totalCount = state.scannedCount
        state.pagedComparisonCount = comparedCount
        state.currentFile = Self.pagedPreparationStatus(state)
        scanStates[sourceID] = state
        publishContinuedScanProgress(sourceID: sourceID, state: state)
    }

    private static func pagedPreparationStatus(_ state: ScanState) -> String {
        let label = String(localized: "library_preparing")
        guard state.pagedComparisonCount != nil, state.totalCount > 0 else { return label }
        return label + " " + state.progress.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down))
    }

    /// 这一批里有仅歌单的行被走查列出来了:不再算仅歌单(同单次提交里 `completeScan` 开头的那一步,按落地的行算)。
    private func releaseCollectionOnlyRows(in rows: [Song], sourceID: String, library: MusicLibrary) {
        let tracked = CollectionOnlySongStore.shared.songIDs(forSourceID: sourceID)
        guard !tracked.isEmpty else { return }
        let ids = Set(rows.lazy.map(\.id))
        guard !tracked.isDisjoint(with: ids) else { return }
        CollectionOnlySongStore.shared.replace(tracked.subtracting(ids), forSourceID: sourceID)
        library.refreshContentClassification()
    }

    private struct FoldedChapters: Sendable {
        var ids = Set<String>()
        var order = AudiobookshelfCatalogPaging.LegacyRemovalOrder()
    }

    /// 库里这个源有、暂存里没有的 id(含本机移除记录里的),连同库里这个源现有多少行。
    /// 按库内顺序流式读,每 5,000 个 id 问一次暂存的指纹索引:撞指纹只会让一首歌被当成「还在」,不会被错删。
    /// 任何一边读不出来都抛错,不当成「没有缺席的」。
    private func absentFromStage(
        _ commit: PagedBatchedCommit, catalog: LibraryCatalog, retained: Set<String>, admits: @escaping @Sendable (Song) -> Bool
    ) async throws -> (missing: Set<String>, folded: FoldedChapters, existingCount: Int) {
        let library = commit.library
        let stagingStore = commit.stagingStore
        let sourceID = commit.source.id
        let isAudiobookshelf = commit.source.type == .audiobookshelf
        let onlyNeedsIdentity = isAudiobookshelf && library.deviceLocalExcludedSongIdentities.isEmpty
        let skippedBooks = isAudiobookshelf ? Set(AudiobookshelfUnreadBooks(sourceID: sourceID).books.map(\.id)) : []
        let generation = commit.generation
        let progressThrottle = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        return try await Self.detachedForwardingCancellation { [weak self] () throws -> (Set<String>, FoldedChapters, Int) in
            var missing = Set<String>()
            var folded = FoldedChapters()
            var libraryCount = 0
            var chunk: [(rowid: Int32, id: String, replacementBookSongID: String?)] = []
            var replacements: [AudiobookshelfAPIProtocol.CatalogEntryReference: String] = [:]
            chunk.reserveCapacity(5_000)
            func flush() throws {
                guard !chunk.isEmpty else { return }
                try Task.checkCancellation()
                let shouldPing = progressThrottle.withLock { last -> Bool in
                    let now = ContinuousClock.now
                    guard now - last >= .seconds(2) else { return false }
                    last = now
                    return true
                }
                if shouldPing {
                    Task { @MainActor [weak self] in
                        self?.notePagedWorkProgress(sourceID: sourceID, generation: generation)
                    }
                }
                let ids = chunk.map(\.id)
                let replacementIDs = Array(Set(chunk.compactMap(\.replacementBookSongID)))
                let present = try stagingStore.stagedSongIDs(sourceID: sourceID, among: ids + replacementIDs)
                for row in chunk where !present.contains(row.id) {
                    if let replacementID = row.replacementBookSongID, present.contains(replacementID) {
                        // 同一本书已由新的书籍级代表行接管，旧版展开单集行立即折叠清理，不计入缺席或批量消失。
                        folded.ids.insert(row.id)
                        folded.order.append(rowid: row.rowid, replacementID: replacementID)
                    } else {
                        missing.insert(row.id)
                    }
                }
                chunk.removeAll(keepingCapacity: true)
                replacements.removeAll(keepingCapacity: true)
            }
            func collect(_ rowid: Int32, _ id: String, _ path: String) throws -> Bool {
                if !skippedBooks.isEmpty, let item = AudiobookshelfAPIProtocol.itemID(fromTrackPath: path),
                   skippedBooks.contains(item) { return true }
                var replacementID: String?
                if isAudiobookshelf, let track = AudiobookshelfAPIProtocol.trackReference(from: path) {
                    let kind: AudiobookshelfAPIProtocol.CatalogEntryKind = switch track.kind {
                    case .file: .book
                    case .episode: .podcast
                    }
                    let key = AudiobookshelfAPIProtocol.CatalogEntryReference(itemID: track.itemID, kind: kind)
                    if replacements[key] == nil {
                        replacements[key] = AudiobookshelfAPIProtocol.catalogEntrySongID(
                            sourceID: sourceID, itemID: track.itemID, kind: kind)
                    }
                    replacementID = replacements[key]
                }
                chunk.append((rowid, id, replacementID))
                libraryCount += 1
                if chunk.count >= 5_000 { try flush() }
                return true
            }
            if onlyNeedsIdentity {
                try catalog.forEachSongIdentity(.source(sourceID), collect)
            } else {
                _ = try catalog.readingOneVersion { version in
                    try version.forEachScanStartEntry(sourceID: sourceID, excluding: [], admits: admits) { entry in
                        try collect(entry.rowid, entry.id, entry.filePath)
                    }
                }
            }
            try flush()
            try folded.order.sortByBook()
            let retainedList = Array(retained)
            let presentRetained = try stagingStore.stagedSongIDs(sourceID: sourceID, among: retainedList)
            for id in retainedList where !presentRetained.contains(id) { missing.insert(id) }
            let effectiveExistingCount = max(0, libraryCount - folded.ids.count) + retained.count
            return (missing, folded, effectiveExistingCount)
        }
    }

    /// 服务端检查过元数据的歌:提交落地之后一块一块交给元数据补全(补全那边对已记过的 id 是跳过的,分块交与一次交完等价)。
    private func acknowledgeInspectedMetadata(_ commit: PagedBatchedCommit) async throws {
        let stagingStore = commit.stagingStore
        let sourceID = commit.source.id
        var cursor = -1
        while true {
            let after = cursor
            let chunk = try await Self.detachedForwardingCancellation {
                try stagingStore.nextInspectedSongIDs(sourceID: sourceID, afterOrderKey: after, limit: 5_000)
            }
            guard !chunk.ids.isEmpty else { return }
            metadataInspectionHandler?(Set(chunk.ids))
            notePagedCatalogFinalizingProgress(sourceID: sourceID, generation: commit.generation)
            cursor = chunk.lastOrderKey
            try checkScanCommitFence(
                sourceID: sourceID, generation: commit.generation, expectedScopeFingerprint: commit.scopeFingerprint,
                expectedScopeDirectories: commit.directories, sourceStore: commit.sourceStore
            )
        }
    }

    // MARK: 一批一批删

    /// 目录这一刻收不了行（上次没做完的分组重建还在补、删源还没收尾、排着的改动还没重放）就等它安定下来。等不到抛可续的错误：
    /// 暂存与断点都在，下一轮从收尾这一步接着做。
    private func waitUntilCatalogTakesRows(library: MusicLibrary, sourceID: String, generation: Int) async throws {
        guard !library.appliesIncomingSongsWithoutTheModel else { return }
        plog("📚 Paged commit: the catalogue cannot take rows yet source=\(LogRedactionPolicy.digest(sourceID))")
        #if DEBUG
        Self.pagedCommitEventsForTesting?("waiting")
        #endif
        await withContinuedProcessingHeartbeat(sourceID: sourceID) {
            await library.waitForSourceRemoval()
            _ = await settledCatalogReadForPagedCommit(sourceID: sourceID, generation: generation, library: library)
            // 目录刚变得可读，曲库接上它还要在主线程上走一步。
            let deadline = ContinuousClock.now + .seconds(5)
            while !library.appliesIncomingSongsWithoutTheModel, ContinuousClock.now < deadline,
                  !Task.isCancelled, isCurrentScan(sourceID, generation: generation) {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        try Task.checkCancellation()
        guard isCurrentScan(sourceID, generation: generation) else { throw CancellationError() }
        guard library.appliesIncomingSongsWithoutTheModel else { throw PagedBatchedCommitFailure.cannotApply }
    }

    /// 可以拿来比对、剪枝的实时目录：路上的写都确认了，读的不是冻结视图。
    private func liveCatalogForBatches(_ context: BatchedRemovalContext) async throws -> LibraryCatalog {
        guard let host = context.library.catalogHost else { throw PagedBatchedCommitFailure.cannotApply }
        while true {
            try context.fence()
            if host.mirror.readsAreFrozen || host.pendingWrites.pendingCount > 0 {
                try await waitForPagedBatchAcknowledged(
                    library: context.library, failureBaseline: context.failureBaseline,
                    sourceID: context.sourceID, generation: context.generation
                )
                continue
            }
            guard let lookup = scanCatalogLookup(context.library), lookup.pendingWrites.answersLikeMemory,
                  host.mirror.statistics.failures == context.failureBaseline else { throw PagedBatchedCommitFailure.cannotApply }
            if !lookup.catalog.isFrozenView { return lookup.catalog }
        }
    }

    /// 要删的多过一批时，跟着曲库每次变化走的整库读压到删完再做（`MusicLibrary.beginBulkRemoval`）。
    /// 删完、出错、取消都放开；调用方的收尾那一步在放开之后做。
    private func withBulkRemoval(of count: Int, library: MusicLibrary, _ work: () async throws -> Void) async throws {
        guard count > Self.pagedCommitBatchSize else { return try await work() }
        library.beginBulkRemoval()
        defer { library.endBulkRemoval() }
        try await work()
    }

    /// 删一批确认过已经没了的行，等目录确认；`isFinal` 是收尾那一步（不带 id）。要删的行在主线程外读。
    private func removeBatch(
        _ ids: [String], isFinal: Bool = false, keptRetainedIDs: Set<String>, _ context: BatchedRemovalContext
    ) async throws {
        let library = context.library
        guard let mirror = library.catalogHost?.mirror else { throw PagedBatchedCommitFailure.cannotApply }
        try context.fence()
        #if DEBUG
        Self.pagedCommitEventsForTesting?(isFinal ? "final" : "removals \(ids.count)")
        #endif
        try await withContinuedProcessingHeartbeat(sourceID: context.sourceID) {
            var attempts = 0
            while true {
                _ = try await liveCatalogForBatches(context)
                attempts += 1
                let landed: Bool?
                if ids.isEmpty || attempts > 3 {
                    // 别处一直在写、连着三次读完都对不上时，在这一刻当场读（至多一批），照样往前走。
                    landed = library.removingConfirmedGoneRows(
                        ids, sourceID: context.sourceID, keptRetainedIDs: keptRetainedIDs, isFinal: isFinal
                    )
                } else {
                    landed = try await library.removingConfirmedGoneRowsReadOffMain(
                        ids, sourceID: context.sourceID, keptRetainedIDs: keptRetainedIDs, fence: context.fence
                    )
                }
                if landed == true { break }
                guard landed == nil || mirror.readsAreFrozen else { throw PagedBatchedCommitFailure.cannotApply }
            }
            try await waitForPagedBatchAcknowledged(
                library: library, failureBaseline: context.failureBaseline,
                sourceID: context.sourceID, generation: context.generation
            )
        }
        guard !ids.isEmpty else { return }
        // 又删掉一批，是实打实的进展：系统任务的进度跟着往前走。
        notePagedWorkProgress(sourceID: context.sourceID, generation: context.generation)
        // 读者占着时日志收不回来，一批批删下去会一直涨：过了上限就让目录马上收一次，不等几分钟一趟的闲时整理。
        if let catalog = mirror.liveCatalog, catalog.writeAheadLogBytes > mirror.environment.frozenLogLimitBytes {
            mirror.frozenViewReleasedForWriteAheadLogMaintenance()
        }
    }

    /// 整源提交（文件走查、别的服务器源）要删的行可能多过一次能落地的上限（`MusicLibrary.scanPruneRemovalLimit`）时，同样一批一批
    /// 提交：先落改过的行，再按库内顺序删这次没交来的。以前到这里退回 `addSongs`，那边不设上限，在主线程上把要删的全读出来。
    /// 返回 false：源里的行没有那么多，什么都没动，调用方照旧。目录收不了行、途中写不下去时抛可续的错误。
    func committedLargePruneInBatches(
        _ prepared: MusicLibrary.PreparedIncomingSongs, sourceID: String, generation: Int, keeping kept: Set<String>?,
        mergeServerCatalogRows: Bool, library: MusicLibrary, fence: @escaping @MainActor () throws -> Void
    ) async throws -> Bool {
        guard storedSongCount(ofSource: sourceID, library: library) > MusicLibrary.scanPruneRemovalLimit else { return false }
        try await waitUntilCatalogTakesRows(library: library, sourceID: sourceID, generation: generation)
        guard let mirror = library.catalogHost?.mirror else { throw PagedBatchedCommitFailure.cannotApply }
        let context = BatchedRemovalContext(
            library: library, sourceID: sourceID, generation: generation,
            failureBaseline: mirror.statistics.failures, fence: fence
        )
        func batch(_ rows: [Song], prepared derived: Bool, prunes: Bool) -> MusicLibrary.IncomingSongBatch {
            MusicLibrary.IncomingSongBatch(
                rows: rows, affectedSourceIDs: [sourceID], notifyRemovals: false, pruneMissingSongs: prunes,
                authoritativeIncomingIDs: prunes ? kept : nil, mergeServerCatalogRows: mergeServerCatalogRows,
                indexMaintenance: .deferredIncremental, derivedFieldsArePrepared: derived,
                precomputedDeviceLocalPresentSongIDs: prepared.precomputedDeviceLocalPresentSongIDs,
                precomputedTombstonesRevision: prepared.precomputedTombstonesRevision
            )
        }
        try fence()
        // 留下的 id 与单次提交同一个算法：给了权威集合就是它，没给就是交来的、没被墓碑和本机移除挡下的。
        let keptIDs = library.incomingAdmission(batch(prepared.original, prepared: false, prunes: true)).incomingIDs
        let batchSize = Self.pagedCommitBatchSize
        for start in stride(from: 0, to: prepared.original.count, by: batchSize) {
            _ = try await liveCatalogForBatches(context)
            // 等确认的这会儿名字规则、歌手图可能变了：没变才用后台算好的派生字段。
            let derived = !mergeServerCatalogRows && prepared.derived.count == prepared.original.count
                && prepared.artistNameConfiguration == library.artistNameConfiguration
                && prepared.automaticArtworkCatalogRevision == library.automaticArtistArtworkCatalogRevision
            let rows = derived ? prepared.derived : prepared.original
            let incoming = batch(Array(rows[start..<min(rows.count, start + batchSize)]), prepared: derived, prunes: false)
            guard library.applyingIncomingSongsWithoutTheModel(incoming) else { throw PagedBatchedCommitFailure.cannotApply }
            try await waitForPagedBatchAcknowledged(
                library: library, failureBaseline: context.failureBaseline, sourceID: sourceID, generation: generation
            )
        }

        // 只记行号和 id 的散列，不留几十万个 id；删之前按行号取回 id 再核对。
        let catalog = try await liveCatalogForBatches(context)
        let gone = try await withContinuedProcessingHeartbeat(sourceID: sourceID) {
            try await Self.detachedForwardingCancellation { () throws -> [(rowid: Int32, fingerprint: Int)] in
                var rows: [(rowid: Int32, fingerprint: Int)] = []
                try catalog.forEachSongIdentity(.source(sourceID)) { rowid, id, _ in
                    if rows.count.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    if !keptIDs.contains(id) { rows.append((rowid, id.hashValue)) }
                    return true
                }
                return rows
            }
        }
        plog("🗑️ source=\(LogRedactionPolicy.digest(sourceID)) scan commit in batches rows=\(prepared.original.count) removals=\(gone.count)")
        try await withBulkRemoval(of: gone.count, library: library) {
            for start in stride(from: 0, to: gone.count, by: batchSize) {
                let catalog = try await liveCatalogForBatches(context)
                let chunk = Array(gone[start..<min(gone.count, start + batchSize)])
                let ids = try await Self.detachedForwardingCancellation { () throws -> [String] in
                    // 途中别处已经删掉、换成了另一首的行不动。
                    zip(chunk, try catalog.songIDs(atRowids: chunk.map(\.rowid))).compactMap { row, id in
                        id.flatMap { $0.hashValue == row.fingerprint ? $0 : nil }
                    }
                }
                if !ids.isEmpty { try await removeBatch(ids, keptRetainedIDs: keptIDs, context) }
            }
        }
        try await removeBatch([], isFinal: true, keptRetainedIDs: keptIDs, context)
        return true
    }

    /// 分页目录收尾的候选同步状态(单次提交与分批提交共用;原来写在 `scanPagedServerCatalog` 里)。
    func pagedCandidateSyncState(
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        index: SourceSyncIndex,
        previousState: SourceSyncState?,
        committedAt: Date,
        driftObserved catalogDriftObserved: Bool,
        deletionPlan: ServerCatalogDeletionConfirmationPolicy.Plan,
        initialRevision: String?,
        stageSessionID: String? = nil,
        ledgerSurvivesDrift: Bool = false,
        itemCount: Int
    ) -> SourceSyncState {
        SourceSyncState(
            sourceID: sourceID,
            scopeFingerprint: scopeFingerprint,
            identityScopeFingerprint: identityScopeFingerprint,
            index: index,
            scanEpoch: (previousState?.scanEpoch ?? 0) + 1,
            // 少了一大批还在等确认时,下一轮必须是完整走查:增量对账在目录
            // 没动时不列 id,确认不了也会把证词清零。漂移的走查沿用上一份证词,
            // 这个要求也一起沿用。
            requiresDeepScan: catalogDriftObserved
                ? previousState?.requiresDeepScan ?? false
                : deletionPlan.holdsMassDisappearance,
            lastFullScanAt: committedAt,
            lastSuccessfulSyncAt: committedAt,
            identityAliases: previousState?.identityAliases ?? [:],
            rootIdentities: previousState?.rootIdentities ?? [],
            // 漂移的走查不动证词,卡片上的说明也照旧留着。
            reconciliation: catalogDriftObserved
                ? previousState?.reconciliation
                : deletionPlan.holdsMassDisappearance
                    ? SourceSyncReconciliation(
                        kind: .serverCatalogMassDisappearance,
                        unresolvedStableKeys: Array(deletionPlan.pendingSongIDs),
                        detectedAt: committedAt
                    )
                    : nil,
            missingCatalogSongIDs: catalogDriftObserved
                ? previousState?.missingCatalogSongIDs ?? [:]
                : deletionPlan.missingCounts,
            deletionEvidenceRevision: catalogDriftObserved
                ? previousState?.deletionEvidenceRevision
                : deletionPlan.evidenceRevision,
            // This walk verified the whole catalogue, so it is the
            // baseline the next pass may ask "what changed" against.
            catalogSyncMarker: ServerCatalogIncrementalSyncPolicy.seedMarker(
                catalogRevision: initialRevision,
                itemCount: itemCount,
                now: committedAt,
                // Subsonic 系:这次走查从头记全了专辑账本,下一次扫描就能按专辑增量。
                albumLedgerGeneration: subsonicAlbumLedgerWalkGeneration(
                    sourceID: sourceID, stageSessionID: stageSessionID, driftObserved: catalogDriftObserved && !ledgerSurvivesDrift
                )
            )
        )
    }

    /// 分页扫描收尾（专辑补全、暂存比对、目录索引解压与落盘）期间维持后台续跑看门狗心跳并展示整理状态。
    func notePagedCatalogFinalizingProgress(
        sourceID: String,
        generation: Int,
        auxiliaryCount: Int? = nil
    ) {
        guard isCurrentScan(sourceID, generation: generation) else { return }
        #if os(iOS)
        if let auxiliaryCount {
            continuedScanSessions[sourceID]?.updateAuxiliaryProgress(auxiliaryCount)
        } else {
            continuedScanSessions[sourceID]?.noteActivity()
        }
        #endif
        guard var state = scanStates[sourceID], state.isScanning else { return }
        let preparing = Self.pagedPreparationStatus(state)
        if state.currentFile != preparing {
            state.currentFile = preparing
            scanStates[sourceID] = state
        }
    }
}
