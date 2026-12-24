import Foundation
import PrimuseKit

// MARK: - 补读的工作线程在歌曲模型不在内存里时照常跑(S7f)

/// 补读的工作线程原来只在歌曲模型在内存里时起(`start()` 等 `isReady`,工作线程占着 `.backfill`),选批、对账都走整库数组。
/// 歌曲模型不在内存里(真放掉之后、这次启动没装)而曲库目录答得了时(账在目录里、目录可读、按 id 的写不靠模型落得了),
/// 现在照常起、不占模型:
/// - 选批从目录按库内顺序流式读(连同记账行,`forEachSongMaintenance`),同样三遍(音乐 / 有声 / 只补技术信息)、同样的
///   准入与优先级,接着上一批的位置往下选(游标是行号;这台设备移除了的行跳过,同整库数组)—— 选出来的行、先后与模型在
///   内存里时相同;
/// - 剩余计数本来就能从目录流式数(`computeRemainingCounts` 的目录那一支),输入里不再带整库数组;算没算过按「按 id 写到
///   第几笔」认(模型在内存里时照旧按歌曲代数);
/// - 一批的结果照旧交 `replaceSongsPreparedOffMain`,放掉时它按 id 落地(S7b);发布间隔按目录里的歌数算;
/// - 整源熔断要暂停的那几首从目录按源流式算。
/// 目录答不了时照原来那样等模型(`library.onReady`),选批读失败就这一轮收工、不当成「没有要读的」(剩余计数不动)。
/// 模型在内存里时以上每一处都走原来的代码。
extension MetadataBackfillService {
    /// 曲库目录与按 id 写这一条路此刻通不通:曲库可用,目录可读且在途写入可一致叠算。
    var catalogCanAnswerForBackfill: Bool {
        library.isUsable
            && library.catalogHost?.revisions.isReadable == true
            && library.catalogHost?.mirror.readableCatalog != nil
            && library.catalogHost?.pendingWrites.answersLikeMemory == true
    }

    /// 目录这条路此刻能不能回答补读选批与对账。
    var answersFromTheCatalog: Bool { catalogCanAnswerForBackfill }

    /// 补读此刻答得了「库里有哪些歌」。
    var libraryAnswersForBackfill: Bool { catalogCanAnswerForBackfill }

    /// 剩余计数缓存认的「歌改过没有」:结合歌曲突变代数与待写登记序号。
    var libraryRowsGeneration: UInt64 {
        let generation = library.songMutationGenerationForMaintenance
        guard let writes = library.catalogHost?.pendingWrites else { return generation }
        return (1 << 63) | (generation << 32) | (writes.lastSequence & 0xFFFF_FFFF)
    }

    // MARK: Batch selection

    /// 从目录选批要的那几样(在主线程上取,带到主线程外用)。
    struct CatalogBatchSelection: Sendable {
        let catalog: LibraryCatalog
        /// 还在路上、目录镜像还没落下的按 id 改动:刚发布完上一批就紧接着选下一批时,时长等字段按最新一版算。
        let pending: [String: LibrarySongOverlay.Lookup]
        /// 这台设备移除了的行目录里可能还在(别的设备的快照带来的),选批时跳过。
        let admits: @Sendable (Song) -> Bool
    }

    /// 目录答得了时给目录选批输入。
    func catalogBatchSelection() -> CatalogBatchSelection? {
        guard answersFromTheCatalog, maintenance.isReady,
              let catalog = library.catalogHost?.mirror.readableCatalog else { return nil }
        let pending = library.catalogHost?.pendingWrites.pendingLookups() ?? [:]
        let exclusions = library.deviceLocalExcludedSongIdentities
        let prefixes: [String: String] = exclusions.isEmpty ? [:] : Dictionary(
            backfillableSourceIDs().map { ($0, library.sourceIdentityResolver?($0)) }.compactMap { id, prefix in prefix.map { (id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return CatalogBatchSelection(catalog: catalog, pending: pending) { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    /// 选批:`catalog` 为 nil 时就是原来的 `selectBatch(_:cursor:)`;给了时从目录选(读失败时这一批是空的,记一行日志)。
    nonisolated static func selectBatch(
        _ input: BatchSelectionInput, cursor: inout BatchSelectionCursor, catalog: CatalogBatchSelection?
    ) -> [Song] {
        guard let catalog else { return selectBatch(input, cursor: &cursor) }
        do {
            return try selectBatchFromCatalog(input, from: catalog, cursor: &cursor)
        } catch {
            plog("⚠️ Backfill: selecting a batch from the catalog failed; this round stops: \(error)")
            cursor = BatchSelectionCursor()
            return []
        }
    }

    /// 同 `selectBatch(_:cursor:)`,歌从目录按库内顺序流式来:三遍按优先级,每一遍从游标(行号)往下;前面几遍里一首都没见过的
    /// 优先级不再走(大曲库空走一遍是几十秒),见过的从第一首见到的地方走起;源集合、停用源、
    /// 查询范围内的歌数变了,从数组切到目录,或者游标停的那一行不在了、换了歌,都从头选。
    nonisolated static func selectBatchFromCatalog(
        _ input: BatchSelectionInput, from selection: CatalogBatchSelection, cursor: inout BatchSelectionCursor
    ) throws -> [Song] {
        guard let store = input.maintenance else { throw LibraryCatalogReaderError.unavailable }
        let catalog = selection.catalog
        // 单源补读直接按源索引遍历。尚未落库的更新可能把歌曲移入或移出该源，须按原行序叠加后再筛选。
        let scope: LibrarySongScope
        if let sourceID = input.scopedSourceID, selection.pending.isEmpty {
            scope = .source(sourceID)
        } else {
            scope = .everything
        }
        let total = try catalog.songCount(scope)
        let pendingBaseOffset = 1_000_000_000
        let renamedTargets = CatalogSongStreamSnapshot.renamedTargets(from: selection.pending)
        var restarts = !cursor.usesCatalog
            || cursor.scopedSourceID != input.scopedSourceID || cursor.allowedSourceIDs != input.allowedSourceIDs
            || cursor.sourceIDs != input.sourceIDs || cursor.disabledSourceIDs != input.disabledSourceIDs
            || cursor.songCount != total
        if !restarts, cursor.offset > 0, cursor.offset < pendingBaseOffset {
            let row = try catalog.songs(rowids: [Int32(clamping: cursor.offset)]).first
            restarts = row?.id != cursor.previousSongID
        } else if !restarts, cursor.offset >= pendingBaseOffset, selection.pending.isEmpty {
            restarts = true
        }
        if restarts { cursor = BatchSelectionCursor() }
        cursor.usesCatalog = true
        cursor.scopedSourceID = input.scopedSourceID
        cursor.allowedSourceIDs = input.allowedSourceIDs
        cursor.sourceIDs = input.sourceIDs
        cursor.disabledSourceIDs = input.disabledSourceIDs
        cursor.songCount = total
        var picked: [Song] = []
        let limit = max(1, input.limit)
        var visited = 0
        let walk = store.beginWalk() // 叠账按遍历登记(见 `MetadataBackfillMaintenanceStore.Walk`)
        defer { store.endWalk(walk) }
        while cursor.priority < 3 {
            var reachedLimit = false
            var cancelled = false
            let resumed = cursor.offset > 0
            var seenPending = Set<String>()
            if cursor.offset < pendingBaseOffset {
                try catalog.forEachSongMaintenance(scope, afterRowid: Int32(clamping: cursor.offset)) { rowid, song, stored in
                    visited += 1
                    if visited % 512 == 0, Task.isCancelled {
                        cancelled = true
                        return false
                    }
                    cursor.offset = Int(rowid)
                    cursor.previousSongID = song.id
                    let currentSong: Song
                    switch selection.pending[song.id] {
                    case .deleted?:
                        seenPending.insert(song.id)
                        guard let newID = renamedTargets[song.id] else { return true }
                        seenPending.insert(newID)
                        var moved = song
                        moved.id = newID
                        currentSong = moved
                    case .present(let updated)?:
                        seenPending.insert(song.id)
                        currentSong = updated
                    case .renamed?:
                        seenPending.insert(song.id)
                        currentSong = song
                    case .unknown?, nil:
                        currentSong = song
                    }
                    guard input.admits(currentSong), selection.admits(currentSong),
                          let priority = selectionPriority(
                              currentSong, input: input, row: store.overlaid(stored, for: currentSong.id, in: walk)
                          ) else { return true }
                    guard priority == cursor.priority else {
                        cursor.noteLater(priority, startingAfter: Int(rowid) - 1)
                        return true
                    }
                    picked.append(currentSong)
                    if picked.count == limit {
                        reachedLimit = true
                        return false
                    }
                    return true
                }
            }
            if cancelled || reachedLimit { return picked }
            if !selection.pending.isEmpty {
                let sortedPendingIDs = selection.pending.keys.sorted()
                let startIndex = max(0, cursor.offset >= pendingBaseOffset ? (cursor.offset - pendingBaseOffset) : 0)
                for start in stride(from: startIndex, to: sortedPendingIDs.count, by: LibraryScale.importBatchSize) {
                    if Task.isCancelled { return picked }
                    let end = min(start + LibraryScale.importBatchSize, sortedPendingIDs.count)
                    // 续选时本轮只看到了游标之后的行。按页核对行号，避免把前一批已经读过的更新又当作新歌。
                    if resumed {
                        let ids = sortedPendingIDs[start..<end]
                        let rows = try catalog.rowids(forIDs: Array(ids))
                        for (id, row) in zip(ids, rows) where row != nil { seenPending.insert(id) }
                    }
                    for idx in start..<end {
                        let id = sortedPendingIDs[idx]
                        cursor.offset = pendingBaseOffset + idx + 1
                        cursor.previousSongID = id
                        guard !seenPending.contains(id),
                              case .present(let added)? = selection.pending[id],
                              input.admits(added), selection.admits(added),
                              let priority = selectionPriority(added, input: input, row: store.row(id))
                        else { continue }
                        guard priority == cursor.priority else {
                            cursor.noteLater(priority, startingAfter: 0)
                            continue
                        }
                        picked.append(added)
                        if picked.count == limit { return picked }
                    }
                }
            }
            cursor.advanceToTheNextPresentPriority()
        }
        return picked
    }

    /// Selection and its cursor are prepared away from the UI actor. Each read rechecks the live row.
    func pickNextBatchOffMain(
        limit: Int, allowedSourceIDs: Set<String>?
    ) async -> [Song] {
        let startsFresh = batchSelectionCursor.priority == 0 && batchSelectionCursor.offset == 0
        let generation = libraryRowsGeneration
        guard let first = await selectBatchOffMain(limit: limit, allowedSourceIDs: allowedSourceIDs) else { return [] }
        if !first.isEmpty { return first }
        // 这一次就是从头走的,走完一首都没有,曲库也没变:再走一遍还是没有。
        if startsFresh, batchSelectionCursor.usesCatalog, batchSelectionCursor.priority == 3,
           generation == libraryRowsGeneration { return [] }
        // One fresh pass catches rows changed behind the cursor and retryable reads.
        // It also keeps the existing repeated-snapshot stall guard effective.
        batchSelectionCursor = BatchSelectionCursor()
        return await selectBatchOffMain(limit: limit, allowedSourceIDs: allowedSourceIDs) ?? []
    }

    /// 从此刻的游标往下选一批。nil:调用方取消了(正在走的那一遍也跟着停)。
    private func selectBatchOffMain(limit: Int, allowedSourceIDs: Set<String>?) async -> [Song]? {
        let input = makeBatchSelectionInput(limit: limit, allowedSourceIDs: allowedSourceIDs)
        let (cursor, catalog) = (batchSelectionCursor, catalogBatchSelection())
        let walk = Task.detached(priority: .utility) {
            var next = cursor
            let selection = Self.selectBatch(input, cursor: &next, catalog: catalog)
            return (selection, next)
        }
        let result = await withTaskCancellationHandler { await walk.value } onCancel: { walk.cancel() }
        guard !Task.isCancelled else { return nil }
        batchSelectionCursor = result.1
        return result.0
    }

    // MARK: Remaining counts

    /// 剩余计数从目录流式数时带的那一份:叠上还在路上的按 id 改动(收尾发布后紧接着对账时,时长等字段按刚落地的新值算)。
    struct CatalogRemainingCountsSource: Sendable {
        let catalog: LibraryCatalog
        let pending: [String: LibrarySongOverlay.Lookup]
        let admits: @Sendable (Song) -> Bool
    }

    func catalogRemainingCountsSource() -> CatalogRemainingCountsSource? {
        guard library.isUsable, maintenance.isReady,
              let host = library.catalogHost, host.revisions.isReadable,
              host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.readableCatalog else { return nil }
        let pending = host.pendingWrites.pendingLookups()
        let exclusions = library.deviceLocalExcludedSongIdentities
        let prefixes: [String: String] = exclusions.isEmpty ? [:] : Dictionary(
            backfillableSourceIDs().map { ($0, library.sourceIdentityResolver?($0)) }.compactMap { id, prefix in prefix.map { (id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return CatalogRemainingCountsSource(catalog: catalog, pending: pending) { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    nonisolated static func streamRemainingCounts(
        from source: CatalogRemainingCountsSource,
        sourceIDs: Set<String>,
        maintenance: MetadataBackfillMaintenanceStore,
        visit: (Song, LibraryCatalogMaintenanceRow) -> Bool
    ) throws {
        // 没有跨源在途改动且只问一个源(状态页)时按源查;否则整库按库内顺序。
        let scope: LibrarySongScope = sourceIDs.count == 1 && source.pending.isEmpty
            ? .source(sourceIDs.first!)
            : .everything
        let renamedTargets = CatalogSongStreamSnapshot.renamedTargets(from: source.pending)
        var seenPending = Set<String>()
        var stopped = false
        let walk = maintenance.beginWalk() // 叠账按遍历登记(见 `MetadataBackfillMaintenanceStore.Walk`)
        defer { maintenance.endWalk(walk) }
        try source.catalog.forEachSongMaintenance(scope) { _, song, row in
            let current: Song
            switch source.pending[song.id] {
            case .deleted?:
                seenPending.insert(song.id)
                guard let newID = renamedTargets[song.id] else { return true }
                seenPending.insert(newID)
                var moved = song
                moved.id = newID
                current = moved
            case .present(let updated)?:
                seenPending.insert(song.id)
                current = updated
            case .renamed?:
                seenPending.insert(song.id)
                current = song
            case .unknown?, nil:
                current = song
            }
            guard sourceIDs.contains(current.sourceID), source.admits(current) else { return true }
            let keepGoing = visit(current, maintenance.overlaid(row, for: current.id, in: walk))
            if !keepGoing { stopped = true }
            return keepGoing
        }
        guard !stopped, !source.pending.isEmpty else { return }
        for id in source.pending.keys.sorted() where !seenPending.contains(id) {
            guard case .present(let added)? = source.pending[id],
                  sourceIDs.contains(added.sourceID), source.admits(added) else { continue }
            if !visit(added, maintenance.row(id)) { return }
        }
    }

    // MARK: Album artist verdict

    /// 记在目录里的键:现在这批「专辑艺术家定不了案」的标记是按哪一份曲库判的(`LibraryCatalog.albumCreditVerdictStamp`)。
    nonisolated static let albumArtistVerdictStampKey = "albumArtistVerdict"

    private enum AlbumArtistVerdict: Sendable {
        /// 依据没变,目录里的标记就是答案。
        case current
        /// 要重走,但此刻轮不到(机器热着、别的整库任务在跑)。
        case waiting
        case computed(Set<String>, changed: Bool, stamp: String?)
    }

    /// 判过的是哪一份、最早什么时候再判。
    struct AlbumArtistVerdictSchedule {
        var songGeneration: UInt64?
        var notBefore = Date.distantPast
        /// 正在判的那一趟,同时来问的等它。
        var task: Task<Void, Never>?
        /// 要重判、但机器热着或别的整库任务在跑:排着队的那一次。
        var turn: Task<Void, Never>?
    }

    /// 按 (源, 专辑名) 分组从目录流式判定未确认的专辑艺术家。这是一次性的历史修复,却要把整库走两遍,八十多万首时
    /// 近一分钟:依据没变就不走(重新启动也认),同时来问的等同一趟,曲库一直在变时按规模拉开间隔。要走时先过整库任务的门,
    /// 轮不到就排队、不让调用方等:在那之前照目录里的标记。
    func refreshAlbumArtistVerdictOffMain(ticket: LibraryPassGate.Ticket? = nil) async {
        if let running = albumArtistSchedule.task { return await running.value }
        guard maintenance.isReady, ticket != nil || albumArtistSchedule.turn == nil,
              executionMode != .background, executionMode != .backgroundDuringPlayback,
              albumArtistSchedule.songGeneration != libraryRowsGeneration,
              Date().timeIntervalSince(albumArtistSchedule.notBefore) >= 0 else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.judgeAlbumArtists(ticket: ticket)
        }
        albumArtistSchedule.task = task
        await task.value
        albumArtistSchedule.task = nil
    }

    /// 轮到了再判一次;判完按新的标记对一次剩余数。
    private func waitForAlbumArtistVerdictTurn() {
        guard albumArtistSchedule.turn == nil else { return }
        albumArtistSchedule.turn = Task { @MainActor [weak self, passGate = self.passGate] in
            let ticket = await passGate.admit(.passive)
            guard let self else { return }
            if let ticket {
                await self.refreshAlbumArtistVerdictOffMain(ticket: ticket)
                ticket.finish()
            }
            self.albumArtistSchedule.turn = nil
            if ticket != nil { await self.refreshRemainingCountsOffMain() }
        }
    }

    private func judgeAlbumArtists(ticket admitted: LibraryPassGate.Ticket?) async {
        // 路上的写先落进目录:记下的依据只认目录里的。
        _ = await library.catalogHost?.catchUpWithQueuedWrites()
        guard let stream = makeCatalogSongStream() else { return }
        let generation = libraryRowsGeneration
        let interval = ListeningIntentEngine.refreshInterval(songCount: publishSpacingSongCount())
        let startedAt = Date()
        let (folders, store, unconfirmedSet) = (library.albumArtistFolders, maintenance, albumArtistUnconfirmedIDs)
        let exclusions = library.deviceLocalExcludedSongIdentities
        var identities: [String: String] = [:]
        if !exclusions.isEmpty {
            for sourceID in backfillableSourceIDs().union(manuallyReadableSourceIDs()) { identities[sourceID] = library.sourceIdentityResolver?(sourceID) }
        }
        let (sourceIdentities, passGate) = (identities, self.passGate)
        let outcome = await Task.detached(priority: .utility) { () -> AlbumArtistVerdict? in
            // 依据在走之前取:走的途中又变了,记下的就对不上,下次重判。
            var stamp: String?
            if store.usesCatalog, stream.pending.isEmpty, await store.flushNow() {
                stamp = try? stream.catalog.albumCreditVerdictStamp(context: AlbumArtistInferencePolicy.verdictContext(
                    folders: folders, exclusions: exclusions, sourceIdentities: sourceIdentities
                ))
                if let stamp, (try? stream.catalog.maintenanceValue(Self.albumArtistVerdictStampKey)) == stamp { return .current }
            }
            guard let ticket = admitted ?? passGate.beginIfFree() else { return .waiting }
            defer { ticket.finish() }
            guard let verdict = Self.albumArtistVerdict(in: stream, folders: folders, store: store, ticket: ticket) else { return nil }
            let changed = unconfirmedSet.members() != verdict
            if changed, stamp != nil { try? stream.catalog.setMaintenanceValues([Self.albumArtistVerdictStampKey: nil]) }
            return .computed(verdict, changed: changed, stamp: stamp)
        }.value
        if case .waiting? = outcome { return waitForAlbumArtistVerdictTurn() }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard let outcome, libraryRowsGeneration == generation else {
            // 走的途中曲库又动了:这一趟作废。补读、扫描一直在写时不能接着就再走,歇到花掉的二十倍。
            albumArtistSchedule.notBefore = Date().addingTimeInterval(min(interval, elapsed * 20))
            return
        }
        albumArtistSchedule.songGeneration = generation
        albumArtistSchedule.notBefore = startedAt.addingTimeInterval(interval)
        guard case .computed(let verdict, let changed, let stamp) = outcome else { return }
        plog("📥 Backfill: album artist verdict unconfirmed=\(verdict.count) changed=\(changed) ms=\(Int(elapsed * 1_000))")
        if changed { albumArtistUnconfirmedIDs.replace(with: verdict) }
        // 标记先落库,再记按哪一份判的:中途被杀只会多判一次,不会把半截标记当成整份。
        guard let stamp, await store.flushNow() else { return }
        await Task.detached(priority: .utility) {
            try? stream.catalog.setMaintenanceValues([Self.albumArtistVerdictStampKey: stamp])
        }.value
    }

    /// 整库走两遍判出来的、还没重读过的那些。nil:走的时候目录答不了,或者 App 退到了后台。
    private nonisolated static func albumArtistVerdict(
        in stream: CatalogSongStreamSnapshot, folders: AlbumArtistFolderIndex, store: MetadataBackfillMaintenanceStore,
        ticket: LibraryPassGate.Ticket
    ) -> Set<String>? {
        let job = HeavyJobLedger.begin("backfill.albumArtists")
        defer { HeavyJobLedger.end(job) }
        var visited = 0
        guard let unconfirmed = AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs(
            streaming: { (body: (Song) -> Void) in
                var isStopped = false
                do {
                    try stream.forEachSong { song in
                        body(song)
                        visited += 1
                        if visited % 1_024 == 0, !ticket.mayContinue { isStopped = true }
                        return !isStopped
                    }
                } catch {
                    return false
                }
                return !isStopped
            },
            credit: { (song: Song) in
                AlbumArtistInferencePolicy.AlbumCredit(
                    sourceID: song.sourceID, albumTitle: song.albumTitle,
                    albumArtistName: song.albumArtistName, trackArtistName: song.artistName
                )
            },
            track: { MusicLibrary.albumArtistInferenceTrack($0, folders: folders) }
        ) else { return nil }
        let ordered = Array(unconfirmed)
        var result = Set<String>()
        for start in stride(from: 0, to: ordered.count, by: maintenanceChunkSize) {
            guard ticket.mayContinue else { return nil }
            let chunk = Array(ordered[start..<min(ordered.count, start + maintenanceChunkSize)])
            for (id, row) in zip(chunk, store.rows(chunk)) where !row.flags.contains(.albumArtistRechecked) {
                result.insert(id)
            }
        }
        return result
    }

    // MARK: Publishing

    /// 发布间隔按曲库的规模拉开(`LibraryPublishTimingPolicy`):按目录里每个源的数(路上的写算在内),半分钟问一次目录。
    func publishSpacingSongCount() -> Int {
        let key = ObjectIdentifier(self)
        let now = Date()
        if let cached = PublishSpacingCounts.shared.values[key], now.timeIntervalSince(cached.at) < 30 { return cached.count }
        let lookup = library.authoritativeCatalogLookup ?? library.lookupOutsideTheModel
        let count = (try? lookup?.songCountsBySource())?.values.reduce(0, +) ?? library.catalogTotalSongCount()
        PublishSpacingCounts.shared.values[key] = (count, now)
        return count
    }

    @MainActor private final class PublishSpacingCounts {
        static let shared = PublishSpacingCounts()
        var values: [ObjectIdentifier: (count: Int, at: Date)] = [:]
    }

    // MARK: Source breaker

    /// 整源熔断要暂停的那几首:从目录按源流式来(连同记账行,叠上在途改动与未落库的记账改动)。
    func unresolvedSongIDsFromCatalog(inSource sourceID: String) async -> (ids: Set<String>, allParked: Bool)? {
        guard let stream = makeCatalogSongStream(extraSourceIDs: [sourceID]) else { return nil }
        let reasons = makeRowWorkReasons()
        let store = maintenance
        return await Task.detached(priority: .utility) { () -> (ids: Set<String>, allParked: Bool)? in
            var ids = Set<String>()
            var allParked = true
            do {
                try stream.forEachSongWithMaintenance(scope: .source(sourceID), store: store) { current, row in
                    guard !row.flags.contains(.failed), !row.flags.contains(.sourceIssue),
                          !reasons(current, row).isEmpty else { return true }
                    ids.insert(current.id)
                    if !row.flags.contains(.sessionNetworkParked) { allParked = false }
                    return true
                }
            } catch {
                return nil
            }
            return (ids, allParked)
        }.value
    }
}
