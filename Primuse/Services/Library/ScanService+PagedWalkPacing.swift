import Foundation
import PrimuseKit

// MARK: - 分页服务器走查的节奏:预览攒着交、等服务器时给系统任务记进度

/// 分页走查问服务器的那几样。网络一时不通隔一会儿再问、次数有限,一页没回来不会让整轮停下;
/// 等的时候照常给系统任务记「还在干活」。
@MainActor
struct PagedCatalogRequests {
    let service: ScanService
    let sourceID: String
    let connector: any ResumablePagedSongCatalogConnector

    private func ask<Value: Sendable>(
        _ request: ScanRequestKind, _ operation: () async throws -> Value
    ) async throws -> Value {
        try await service.askingSource(request, of: sourceID) {
            try await service.withContinuedProcessingHeartbeat(sourceID: sourceID, operation)
        }
    }

    func revision() async throws -> String? {
        try await ask(.catalogRevision) { try await connector.stableSongCatalogRevision() }
    }

    func preferredPageSize() async throws -> Int {
        try await ask(.catalogRevision) { try await connector.preferredSongCatalogPageSize() }
    }

    func expectedCount() async throws -> Int? {
        try await ask(.catalogCount) { try await connector.expectedSongCatalogCount() }
    }

    func page(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await ask(.catalogPage) { try await connector.songCatalogPage(from: path, offset: offset, pageSize: pageSize) }
    }

    /// 走完之后按服务器的顺序再读一遍第一页的条目，核对途中有没有变过。
    func firstPageIDs(from path: String, pageSize: Int) async throws -> [String] {
        try await ask(.catalogCheck) { try await connector.verificationItemIDs(from: path, pageSize: pageSize) }
    }
}

/// 一轮分页走查攒着没交给曲库的预览行(只在主线程上动)。走查换代、源的范围变了就整个丢掉:行都已经暂存,
/// 收尾提交会带上它们。
@MainActor
final class PagedPreviewBuffer {
    let generation: Int
    let scopeFingerprint: String
    let directories: [String]
    /// 决定攒多久的有效曲库规模(随暂存与入库增长更新,见 `PagedCatalogPreviewPublishPolicy`)。
    var librarySongCount: Int
    weak var library: MusicLibrary?
    weak var sourceStore: SourcesStore?
    // crash-pattern: allow library-array-property 至多两批(到 PagedCatalogPreviewPublishPolicy.maximumPendingRows 就交付,加上刚到的一页),交付即清空
    private(set) var rows: [Song] = []
    private var positions: [String: Int] = [:]
    var hasPublished = false
    var lastPublishedAt = Date()
    /// 到点了但用户正在滑列表,从这一刻起先压着。
    var scrollHoldStartedAt: Date?

    init(
        generation: Int, scopeFingerprint: String, directories: [String], librarySongCount: Int,
        library: MusicLibrary, sourceStore: SourcesStore
    ) {
        self.generation = generation
        self.scopeFingerprint = scopeFingerprint
        self.directories = directories
        self.librarySongCount = librarySongCount
        self.library = library
        self.sourceStore = sourceStore
    }

    /// 同一首在后面的页里又出现时用后来的那一份,位置不变。
    func append(_ songs: [Song]) {
        for song in songs {
            if let index = positions[song.id] {
                rows[index] = song
            } else {
                positions[song.id] = rows.count
                rows.append(song)
            }
        }
    }

    func take() -> [Song] {
        defer {
            rows = []
            positions = [:]
        }
        return rows
    }
}

extension ScanService {
    /// 服务器的预报数可能落后于实收数量。未知总数仍等到末页再定。
    nonisolated static func pagedWalkTotal(expected: Int, staged: Int, atEnd: Bool) -> Int {
        if atEnd { return staged }
        return expected > 0 ? max(expected, staged) : 0
    }

    func notePagedWorkProgress(sourceID: String, generation: Int) {
        #if os(iOS)
        guard isCurrentScan(sourceID, generation: generation) else { return }
        continuedScanSessions[sourceID]?.noteInFlightWork()
        #endif
    }

    /// 首批歌之前可能要分页读取几万张专辑。尽早交出已知总数，系统才能收到这段时间的进度。
    func publishPagedWalkStart(sourceID: String, expectedCount: Int) {
        guard var state = scanStates[sourceID], state.isScanning else { return }
        state.scannedCount = 0
        state.addedCount = 0
        state.totalCount = max(0, expectedCount)
        state.pagedComparisonCount = 0
        state.currentFile = String(localized: "source_diag_preparing_scan")
        scanStates[sourceID] = state
        publishContinuedScanProgress(sourceID: sourceID, state: state)
    }

    func publishContinuedScanProgress(sourceID: String, state: ScanState) {
        #if os(iOS)
        continuedScanSessions[sourceID]?.update(
            scannedCount: state.scannedCount, totalCount: state.totalCount, pagedComparisonCount: state.pagedComparisonCount
        )
        #endif
    }

    /// 没有 lastScan 的 Subsonic 仍有稳定的行 ID。只续同一来源、同一次暂存，
    /// 这一轮按发生过漂移处理，缺席的行一律保留。
    nonisolated static func resumablePagedStage(
        _ snapshot: PagedSongCatalogStageSnapshot?, checkpoint: ScanCheckpoint?,
        source: MusicSource, scope: String, pageSize: Int, revision: String?
    ) -> PagedSongCatalogStageSnapshot? {
        guard let snapshot, let saved = checkpoint?.subsonicCatalogState,
              checkpoint?.directoryState?.isUsable == true,
              saved.schemaVersion == SubsonicCatalogResumeState.currentSchemaVersion,
              saved.pageSize == pageSize, saved.completedPageCount > 0,
              saved.stageSessionID == snapshot.stageSessionID, !snapshot.stageSessionID.isEmpty,
              snapshot.sourceID == source.id, snapshot.scopeFingerprint == scope,
              saved.catalogRevision == snapshot.catalogRevision,
              revision?.isEmpty == false || source.type.isSubsonicFamily,
              source.type.toleratesPagedCatalogDrift || snapshot.catalogRevision == revision,
              snapshot.completedPageCount >= saved.completedPageCount,
              snapshot.stagedSongCount >= saved.stagedSongCount,
              snapshot.stagedItemCount >= (saved.stagedItemCount ?? 0),
              snapshot.firstPageItemIDs == saved.firstPageItemIDs else { return nil }
        return snapshot
    }

    func deliverPagedPreviewPage(
        pageSongs: [ConnectorScannedSong],
        pageExistingByID: [String: Song],
        enrichmentProvider: (any ServerCatalogEnrichingConnector)?,
        enrichmentScanID: UUID,
        source: MusicSource,
        generation: Int,
        scopeFingerprint: String,
        directories: [String],
        expectedCatalogCount: Int,
        stagedSongCount: Int,
        library: MusicLibrary,
        sourceStore: SourcesStore
    ) async throws {
        let previewEnrichment = await (enrichmentProvider as? any PreviewCatalogEnrichmentProviding)?
            .readyCatalogEnrichment(scanID: enrichmentScanID)
        let previewPageSongs = pageSongs.map { scannedSong -> Song in
            var incoming = previewEnrichment?.applying(to: scannedSong.song) ?? scannedSong.song
            if let existing = pageExistingByID[incoming.id] {
                incoming = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
            }
            return incoming
        }
        let changedPageSongs = await filterChangedPagedPreviewSongs(
            previewPageSongs,
            library: library,
            carriesAlbumEnrichment: previewEnrichment == nil && source.type.isSubsonicFamily
        )
        await waitForCatalogBacklog(sourceID: source.id, library: library)
        try checkScanCommitFence(
            sourceID: source.id,
            generation: generation,
            expectedScopeFingerprint: scopeFingerprint,
            expectedScopeDirectories: directories,
            sourceStore: sourceStore
        )
        publishPagedPreview(
            changedPageSongs,
            sourceID: source.id,
            generation: generation,
            scopeFingerprint: scopeFingerprint,
            directories: directories,
            sourceName: source.name,
            expectedCatalogCount: expectedCatalogCount,
            stagedSongCount: stagedSongCount,
            library: library,
            sourceStore: sourceStore
        )
    }

    /// 一页暂存好之后交来这一页有变化的行。小曲库与每轮走查的第一批照旧当场交给曲库;大曲库上攒着,
    /// 到 `PagedCatalogPreviewPublishPolicy` 说的时候(攒满一批、或隔够了这个规模的间隔)再一次交付,
    /// 用户正在滑列表时先压一会儿。
    func publishPagedPreview(
        _ songs: [Song], sourceID: String, generation: Int, scopeFingerprint: String, directories: [String],
        sourceName: String, expectedCatalogCount: Int = 0, stagedSongCount: Int = 0,
        library: MusicLibrary, sourceStore: SourcesStore
    ) {
        let effectiveSongCount = PagedCatalogPreviewPublishPolicy.effectiveLibrarySongCount(
            currentLibrarySongs: Self.pagedPreviewLibrarySongCount(library),
            expectedCatalogSongs: expectedCatalogCount,
            stagedSongs: stagedSongCount
        )
        let buffer: PagedPreviewBuffer
        if let current = pagedPreviewBuffers[sourceID], current.generation == generation {
            current.librarySongCount = max(current.librarySongCount, effectiveSongCount)
            buffer = current
        } else {
            guard !songs.isEmpty else { return }
            buffer = PagedPreviewBuffer(
                generation: generation, scopeFingerprint: scopeFingerprint, directories: directories,
                librarySongCount: effectiveSongCount, library: library, sourceStore: sourceStore
            )
            pagedPreviewBuffers[sourceID] = buffer
        }
        buffer.append(songs)
        guard PagedCatalogPreviewPublishPolicy.isPublishDue(
            pendingRows: buffer.rows.count, hasPublished: buffer.hasPublished,
            sinceLastPublish: Date().timeIntervalSince(buffer.lastPublishedAt), librarySongCount: buffer.librarySongCount
        ) else { return }
        if buffer.hasPublished, holdsIntermediateCommitForScroll(
            holdingSince: &buffer.scrollHoldStartedAt, pendingCount: buffer.rows.count,
            batchSize: PagedCatalogPreviewPublishPolicy.maximumPendingRows / LibraryPublishTimingPolicy.maximumScrollHoldBatches,
            sourceName: sourceName
        ) { return }
        flushPagedPreview(sourceID: sourceID)
    }

    /// 攒着的预览现在就交付:走查走完、出错停下、被暂停(切到后台、系统收回后台时间、用户停止)时。
    /// 扫描已经换代,或者源停用、删掉、换了范围,就丢掉不交 —— 行都在暂存里,收尾提交时照样落地。
    /// - Parameter keepsBuffer: 走查还要接着跑(到点交付、走完翻页)时留着这一轮的缓冲;停下时传 false。
    func flushPagedPreview(sourceID: String, keepsBuffer: Bool = true) {
        guard let buffer = pagedPreviewBuffers.removeValue(forKey: sourceID) else { return }
        let rows = buffer.take()
        guard !rows.isEmpty, let library = buffer.library, let sourceStore = buffer.sourceStore,
              (try? checkScanCommitFence(
                sourceID: sourceID, generation: buffer.generation, expectedScopeFingerprint: buffer.scopeFingerprint,
                expectedScopeDirectories: buffer.directories, sourceStore: sourceStore
              )) != nil else { return }
        #if DEBUG
        Self.pagedPreviewPublishesForTesting?(rows.map(\.id))
        #endif
        library.addSongs(
            rows, affectedSourceIDs: Set([sourceID]), notifyRemovals: false, pruneMissingSongs: false,
            // 分页提交同样是中间结果, 终态快照才做对账。
            mergeServerCatalogRows: true, indexMaintenance: .deferredIncremental
        )
        let acceptedCount = library.scanSongCount(forSourceID: sourceID) ?? library.songCountsBySourceID()[sourceID] ?? 0
        rememberCoalescingSourceStore(sourceStore)
        sourceStore.updateLocalCoalesced(sourceID) { $0.songCount = acceptedCount }
        buffer.hasPublished = true
        buffer.lastPublishedAt = Date()
        buffer.scrollHoldStartedAt = nil
        // 走查还在接着跑:同一轮的缓冲留着,下一批照这一刻重新计时。
        if keepsBuffer, isCurrentScan(sourceID, generation: buffer.generation) { pagedPreviewBuffers[sourceID] = buffer }
    }

    /// 走查途中又要交一批之前:先交的行里还没写进目录的超过这么多,就等目录写下去再交。
    /// 不设上限时,首次扫描几十万首会把交出去的整行都留在内存里;这期间改标签、移除歌曲要在主线程上等积压全部写完,
    /// 可以一直卡到被系统结束(0x8BADF00D)。
    private static var intermediateCommitBacklogLimit: Int {
        #if DEBUG
        if let limit = intermediateCommitBacklogLimitForTesting { return limit }
        #endif
        return 2 * LibraryScale.importBatchSize
    }

    /// 等目录把积压写到上限以内。至多等 30 秒(目录正在整理分组、补建索引时写入排在后面),到时照交,走查不会停在这里。
    /// 等过之后扫描可能已经换代、源的范围可能变了:调用方交之前照旧过一遍栅栏。
    func waitForCatalogBacklog(sourceID: String, library: MusicLibrary) async {
        let limit = Self.intermediateCommitBacklogLimit
        guard let writes = library.catalogHost?.pendingWrites, writes.pendingCount > limit else { return }
        let started = ContinuousClock.now
        let queued = writes.pendingCount
        await withContinuedProcessingHeartbeat(sourceID: sourceID) {
            while writes.pendingCount > limit, writes.answersLikeMemory, !Task.isCancelled,
                  ContinuousClock.now - started < .seconds(30) {
                _ = await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(1))
            }
        }
        let waited = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("scan waited for the catalog ms=\(waited) queued=\(queued) left=\(writes.pendingCount)")
    }

    /// 文件走查途中的一批交给曲库之前:等积压写到上限以内,再在主线程外算好逐首的派生字段。
    /// nil:没有要交的行,或者这个源要和服务端已有的行合并,原样提交。调用方交之前照旧过一遍栅栏。
    func prepareIntermediateRows(
        _ rows: [Song], of source: MusicSource, library: MusicLibrary
    ) async -> MusicLibrary.PreparedIncomingSongs? {
        guard !rows.isEmpty else { return nil }
        await waitForCatalogBacklog(sourceID: source.id, library: library)
        guard !source.type.isSubsonicFamily else { return nil }
        return await library.prepareIncomingSongsOffMain(rows)
    }

    /// 进后台时各源攒着的预览都交掉(走查照常接着攒)。
    func flushPagedPreviewsBeforeSuspension() {
        for sourceID in Array(pagedPreviewBuffers.keys) { flushPagedPreview(sourceID: sourceID) }
    }

    private static var continuedProcessingHeartbeatInterval: Duration {
        #if DEBUG
        if let testing = continuedProcessingHeartbeatIntervalForTesting { return testing }
        #endif
        return .seconds(ScanContinuedProcessingPolicy.inFlightHeartbeatInterval)
    }

    private static func pagedPreviewLibrarySongCount(_ library: MusicLibrary) -> Int {
        #if DEBUG
        if let count = pagedPreviewLibrarySongCountForTesting { return count }
        #endif
        return library.totalSongCount
    }

    #if DEBUG
    /// 测试:按这个曲库规模决定预览攒多久(不用真造几万首)。
    static var pagedPreviewLibrarySongCountForTesting: Int?
    /// 测试:没写进目录的行超过这么多就先等。
    static var intermediateCommitBacklogLimitForTesting: Int?
    /// 测试:系统任务「还在干活」的间隔。
    static var continuedProcessingHeartbeatIntervalForTesting: Duration?
    /// 测试:每次把攒着的预览交给曲库时,按先后记下这一批的歌曲 id。
    static var pagedPreviewPublishesForTesting: (([String]) -> Void)?
    #endif

    /// 要等服务器的这一步(取一页目录、列整库专辑)或读整个源起步索引的这一步还在跑时,每隔
    /// `ScanContinuedProcessingPolicy.inFlightHeartbeatInterval` 给这个源的系统后台任务记一格「还在干活」,
    /// 至多记 `maximumInFlightHeartbeat` 秒。几十万首的服务器翻到后面一页要等几十秒,以前等这一页就被判成停滞,
    /// 切到后台扫描随之停下;服务器一直不答时这一步自己超时报错,任务照常停下。
    func withContinuedProcessingHeartbeat<T>(
        sourceID: String, _ operation: () async throws -> T
    ) async rethrows -> T {
        #if os(iOS)
        let interval = Self.continuedProcessingHeartbeatInterval
        let heartbeat = Task { @MainActor [weak self] in
            let started = ContinuousClock.now
            while true {
                guard (try? await Task.sleep(for: interval)) != nil, !Task.isCancelled else { return }
                let elapsed = ContinuousClock.now - started
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                guard ScanContinuedProcessingPolicy.continuesInFlightHeartbeat(elapsed: seconds) else { return }
                self?.continuedScanSessions[sourceID]?.noteInFlightWork()
            }
        }
        defer { heartbeat.cancel() }
        #endif
        return try await operation()
    }
}
