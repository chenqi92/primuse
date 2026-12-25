import Foundation
import GRDB
import PrimuseKit

// MARK: - 搜索索引从曲库目录准备(C3)

/// 搜索索引欠着的准备(`LibrarySearchIndex.hasPendingPreparation`)在歌曲模型不在内存里时从曲库目录做的读法。
///
/// 准备自己决定什么时候问、问几次 —— 删索引行之前在两头各问一次。
struct LibrarySearchCatalogSource: Sendable {
    /// 目录此刻是活的那一份、跟上了旧库(可读、没有冻着读者去做整库重建或对账、没有等着跟上的整份替换)时给出它,连同一个
    /// 「连续段」记号:目录冻结、变得不可读、重新对账或导入、出错一次,记号就变。删行的依据只认同一段里读的。否则 nil。
    let catalog: @Sendable () -> (catalog: LibraryCatalog, spell: Int)?
    /// 等目录确认到此刻为止登记过的每一批写(最多 5 秒):已经进了索引的增量都早于这一刻,确认之后目录里有它们的行。
    let acknowledgeWrites: @Sendable () async -> Bool
    /// 本机移除的歌:目录里本不该有(移除时就从旧库删了),有就说明此刻目录与内存模型对不上,这次答不了。nil:本机没有移除的歌。
    let isExcluded: (@Sendable (Song) -> Bool)?
}

extension LibrarySearchIndex {
    /// 命中里去掉「不放进资料库」的(`hidden`)再截到 `limit`。它们照旧在索引里,改回来不用重建;直接截的话,一大堆看不见的
    /// 会把看得见的挤掉。先按要的条数取,不够再放宽,最多看 `LibraryScale.maxMaterializedRows` 条。`fetch` 按名次取前几条。
    static func shownHits(
        limit: Int, hiding hidden: (@Sendable ([String]) -> Set<String>)?, _ fetch: (Int) throws -> [String]
    ) rethrows -> [String] {
        guard let hidden else { return try fetch(limit) }
        var window = limit
        while true {
            let ids = try fetch(window)
            let dropped = hidden(ids)
            let shown = dropped.isEmpty ? ids : ids.filter { !dropped.contains($0) }
            if shown.count >= limit || ids.count < window || window >= LibraryScale.maxMaterializedRows {
                return Array(shown.prefix(limit))
            }
            window = min(window * 8, LibraryScale.maxMaterializedRows)
        }
    }

    /// 从曲库目录准备的结果。
    enum CatalogPreparationOutcome: Equatable, Sendable {
        /// 不欠准备(或者等的途中别处已经做完了)。
        case notOwed
        /// 按目录变更流水补完:改过的歌 `changed` 首,删掉的索引行 `removed` 行。
        case recovered(changed: Int, removed: Int)
        /// 整库对账做完:目录里 `songs` 首逐页比过,删掉的索引行 `removed` 行。
        case reconciled(songs: Int, removed: Int)
        /// 目录此刻答不了(原因):准备照旧欠着,没删一行。调用方可以照旧装模型来做。
        case cannotAnswer(String)
        /// 写搜索库出错(原因):照旧欠着;装模型也写不进,调用方不必为它装模型。
        case failed(String)
        /// 被取消(场景回来、后台到期):照旧欠着。
        case cancelled
    }

    /// 目录这一侧答不了:一行都不删、不标成做完,原因带出去记日志。
    private struct CatalogCannotAnswer: Error {
        let reason: String
    }

    /// 写搜索库出错(与目录无关)。
    private struct IndexWriteFailed: Error {
        let reason: String
    }

    /// 欠着的准备从曲库目录做,不要 `[Song]`。结果(索引里的每一行、每个查询的答案)与装着模型时
    /// `prepare(songs:generation:sourceTypes:)` 拿整库数组做出来的相同:
    ///
    /// - 先按变更流水补(与 `recoverFromCatalogChanges` 同一个判法):上次跟上之后改过的歌,在目录的一个版本里按 id 取回来,
    ///   连同那个版本的行数;取不回的就是删了。补完之后索引的行数要等于目录的行数,多出来的(改名留下的旧 id)用逐段的
    ///   在库检查清掉;少了说明记下的位置靠不住,改走整库对账。
    /// - 整库对账:先删 —— 把索引的每一行问一遍在不在目录里(一段 `catalogStepRows` 行,一批 512 个 id);再按目录的库内顺序
    ///   (= 装着时 `songs` 的顺序)一页 512 首取出来,逐页比元数据指纹、逐批 96 首比歌词签名,只写变了的,页与页之间照装着时
    ///   那样按 `SearchIndexWorkPacing` 让出、看取消。内存里同时只有一页歌;歌词正文按这一页的歌 id 从歌词库取。
    /// - 删行的依据,每一段只来自目录的一个版本:开始之前路上的写都确认了(已经进了索引的增量都早于它,它们的行都在这个版本里),
    ///   读完到删之前目录还是活的那一份。不满足就是「答不了」,这一段一行都不删、不标成做完。
    /// - 流水、在库检查、翻页都一段一段地做,做完一段就把位置落盘(同在搜索库里):场景回来、后台到期、进程被杀都只丢手上这一段,
    ///   下次从那儿接着。整段做完才落盘的话,八十几万首的库在后台给的那几十秒里永远做不完,每次进后台都从头再读一遍。
    ///
    /// 与别的准备、增量是同一个串行段(`isPreparing`):正在写就等它写完;这期间到的增量照常排着,做完之后接着写。
    /// 代次在拿到串行段之后、读目录之前记下:代次不超过它的改动,写旧库时已经登记进待写(`persistSongChanges` 在同一刻推进
    /// 代次、登记待写),删行之前等目录确认到此刻,它们的行都在读的那个版本里;之后的改动推进代次,标记照旧欠着,由增量补完。
    /// 准备的标记与装着模型时的 `prepare(songs:…)` 一样记在 `maintenanceDefaults` 里。
    func prepare(
        fromCatalog source: LibrarySearchCatalogSource, sourceTypes: [String: MusicSourceType]
    ) async -> CatalogPreparationOutcome {
        guard let pool = dbPool else { return .failed("the search index is unavailable") }
        while isPreparing {
            guard !Task.isCancelled else { return .cancelled }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled else { return .cancelled }
        let defaults = Self.maintenanceDefaults
        guard Self.isPreparationPending(defaults: defaults) else { return .notOwed }
        isPreparing = true
        let generation = Self.pendingPreparationGeneration(defaults: defaults)
        let outcome: CatalogPreparationOutcome
        do {
            if let recovered = try await recoverFromCatalogFeed(source, pool: pool, sourceTypes: sourceTypes, defaults: defaults) {
                outcome = recovered
            } else {
                try Task.checkCancellation()
                outcome = try await reconcileWithCatalog(source, pool: pool, sourceTypes: sourceTypes)
            }
        } catch let unavailable as CatalogCannotAnswer {
            outcome = .cannotAnswer(unavailable.reason)
        } catch let failure as IndexWriteFailed {
            outcome = .failed(failure.reason)
        } catch is CancellationError {
            outcome = .cancelled
        } catch {
            outcome = Task.isCancelled ? .cancelled : .cannotAnswer("the catalog read failed: \(error)")
        }
        switch outcome {
        case .recovered, .reconciled:
            await Self.clearReconcileCheckpoint(in: pool)
            Self.markPreparationCompleted(generation: generation, defaults: defaults)
            if case .reconciled = outcome { defaults.set(true, forKey: Self.reportedPathsPreparedKey) }
            await recordCatalogCursor(source, pool: pool, defaults: defaults)
        default:
            break
        }
        isPreparing = false
        // 准备期间到的增量、排进来的整库准备照常接着做(取消了也不能把它们晾着)。
        Task.detached(priority: .utility) { await self.drainPendingWork() }
        switch outcome {
        case .recovered, .reconciled:
            await MainActor.run {
                NotificationCenter.default.post(name: .primuseLibrarySearchIndexDidChange, object: nil)
            }
        default:
            break
        }
        return outcome
    }

    // MARK: 变更流水

    /// 流水、在库检查都一段一段地做,一段至多这么多行:做完一段就把位置落盘。场景回来、后台到期、进程被杀之后从那儿接着,
    /// 最多重做一段。整段做完才落盘的话,几十万首的库在后台给的那几十秒里做不完,每次都从头再来。
    private nonisolated static var catalogStepRows: Int {
        #if DEBUG
        if let rows = catalogStepRowsForTesting { return rows }
        #endif
        return LibraryScale.maxMaterializedRows
    }

    private struct CatalogFeedRead: Sendable {
        let changed: [String]
        // crash-pattern: allow library-array-property 一段流水(`catalogStepRows`,至多 5,000 首)
        let rows: [Song]
        let catalogCount: Int
        let cursor: LibraryCatalogChangeCursor
        let hasMore: Bool
    }

    /// 补完的一段流水。
    private struct CatalogFeedStep: Sendable {
        let changed: Int
        let removed: Int
        /// 读这一段的那个版本里目录有几首;后面还有时不数,是 0。
        let catalogCount: Int
        /// 索引跟到了流水的哪儿。
        let cursor: LibraryCatalogChangeCursor
        let hasMore: Bool
    }

    /// 补一段流水:`cursor` 之后改过的歌(至多 `catalogStepRows` 首)在目录的一个版本里按 id 取回来写进索引,取不回的就是删了。
    /// nil:流水接不上(换过导入,或者那一段已经剪掉)。
    private func applyCatalogFeedStep(
        since cursor: LibraryCatalogChangeCursor, acknowledged: Bool,
        _ source: LibrarySearchCatalogSource, sourceTypes: [String: MusicSourceType]
    ) async throws -> CatalogFeedStep? {
        let (catalog, spell) = try await Self.answeringCatalog(source, acknowledged: acknowledged)
        let limit = Self.catalogStepRows
        let read: CatalogFeedRead? = try await Self.readCatalog { isCancelled in
            try catalog.readingOneVersion { version -> CatalogFeedRead? in
                guard let batch = try catalog.changedSongIDs(since: cursor, limit: limit, in: version) else { return nil }
                if isCancelled() { throw CancellationError() }
                // 按库内顺序(装着时 `songs` 的顺序)交给索引:新进索引的行按同一个先后拿到行号。
                let rows = try version.songsInLibraryOrder(ids: batch.songIDs)
                let catalogCount = try batch.isTruncated ? 0 : version.songCount(.everything)
                return CatalogFeedRead(
                    changed: batch.songIDs, rows: rows.map(\.song), catalogCount: catalogCount,
                    cursor: batch.cursor, hasMore: batch.isTruncated
                )
            }.value
        }
        guard let read else { return nil }
        if let isExcluded = source.isExcluded, read.rows.contains(where: isExcluded) {
            throw CatalogCannotAnswer(reason: "a song removed from this device is in the catalog")
        }
        // 取不回的 id 要从索引里删:删之前确认读的那一段目录一直是活的那一份。
        try Self.confirmUnchanged(catalog, spell: spell, source)
        let present = Set(read.rows.lazy.map(\.id))
        let deleting = Set(read.changed).subtracting(present)
        guard await synchronizeMetadataChanges(upserts: read.rows, deletingIDs: deleting, sourceTypes: sourceTypes),
              !Task.isCancelled,
              await synchronizeLyricsChanges(upserts: read.rows, deletingIDs: deleting),
              !Task.isCancelled else {
            try Task.checkCancellation()
            throw IndexWriteFailed(reason: "writing the changed songs failed")
        }
        return CatalogFeedStep(
            changed: read.changed.count, removed: deleting.count, catalogCount: read.catalogCount,
            cursor: read.cursor, hasMore: read.hasMore
        )
    }

    /// nil:流水用不上(结构升级要求重建、没记过位置、换过导入、那一段已经剪掉、补完之后索引比目录少),改走整库对账。
    ///
    /// 一段一段地补:这一段的改动都进了索引,位置就跟着往前记,被打断之后从那儿接着。流水够得着就不整库对账
    /// (流水至多留 `LibraryCatalog.changeFeedLimit` 条,逐首补比把几十万首全读一遍少得多)。
    private func recoverFromCatalogFeed(
        _ source: LibrarySearchCatalogSource, pool: DatabasePool,
        sourceTypes: [String: MusicSourceType], defaults: UserDefaults
    ) async throws -> CatalogPreparationOutcome? {
        guard defaults.bool(forKey: Self.reportedPathsPreparedKey),
              var cursor = try Self.storedCatalogCursor(in: pool) else { return nil }
        var changed = 0
        var removed = 0
        var isFirstStep = true
        var hasPruned = false
        while true {
            guard let step = try await applyCatalogFeedStep(
                since: cursor, acknowledged: isFirstStep, source, sourceTypes: sourceTypes
            ) else { return nil }
            isFirstStep = false
            changed += step.changed
            removed += step.removed
            cursor = step.cursor
            if step.changed > 0 { await Self.saveCatalogCursor(cursor, in: pool) }
            if step.hasMore { continue }
            // 流水补到头了,索引应当正好是这个版本的目录里的这些歌。少了:记下的位置靠不住,改走整库对账。多了:改名留下的旧 id,
            // 按目录逐段清掉,清的途中目录又改过的再按流水补上,补完要正好对上。
            let count = try await Self.metadataStateCount(in: pool)
            if count == step.catalogCount { break }
            guard count > step.catalogCount, !hasPruned else { return nil }
            hasPruned = true
            removed += try await pruneAgainstCatalog(source, pool: pool).removed
        }
        plog("🔎 Search index recovered \(changed) changed songs from the catalog change feed without the song model")
        return .recovered(changed: changed, removed: removed)
    }

    private nonisolated static func saveCatalogCursor(_ cursor: LibraryCatalogChangeCursor, in pool: DatabasePool) async {
        try? await pool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO catalogChangeCursor (id, epoch, seq) VALUES (1, ?, ?)",
                arguments: [cursor.epoch, cursor.seq]
            )
        }
    }

    // MARK: 整库对账

    /// 整库对账翻到了哪一页。`lastRowid` 是 0:删行那一步做完了,一页还没翻。
    private struct ReconcileCheckpoint: Sendable {
        let epoch: String
        let seq: Int64
        let lastRowid: Int64
        let removed: Int
    }

    /// 删行那一步看到了索引的哪一行。`seq` 是开始看的那一刻的流水位置:之后删掉的歌由流水补。
    private struct PruneCheckpoint: Sendable {
        var epoch: String
        var seq: Int64
        /// `prunedTables` 里的第几张表。
        var stage: Int
        var lastID: Int64
        var removed: Int

        var cursor: LibraryCatalogChangeCursor { LibraryCatalogChangeCursor(epoch: epoch, seq: seq) }
    }

    private nonisolated static func ensureReconcileCheckpointTable(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS catalogReconcileCheckpoint (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                epoch TEXT NOT NULL,
                seq INTEGER NOT NULL,
                lastRowid INTEGER NOT NULL,
                removed INTEGER NOT NULL
            )
            """)
    }

    private nonisolated static func loadReconcileCheckpoint(in pool: DatabasePool) async -> ReconcileCheckpoint? {
        try? await pool.read { db in
            guard try db.tableExists("catalogReconcileCheckpoint"),
                  let row = try Row.fetchOne(
                    db,
                    sql: "SELECT epoch, seq, lastRowid, removed FROM catalogReconcileCheckpoint WHERE id = 1"
                  ) else { return nil }
            return ReconcileCheckpoint(epoch: row[0], seq: row[1], lastRowid: row[2], removed: row[3])
        }
    }

    private nonisolated static func saveReconcileCheckpoint(_ checkpoint: ReconcileCheckpoint, in pool: DatabasePool) async {
        try? await pool.write { db in
            try ensureReconcileCheckpointTable(in: db)
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO catalogReconcileCheckpoint (id, epoch, seq, lastRowid, removed)
                    VALUES (1, ?, ?, ?, ?)
                    """,
                arguments: [checkpoint.epoch, checkpoint.seq, checkpoint.lastRowid, checkpoint.removed]
            )
        }
    }

    private nonisolated static func loadPruneCheckpoint(in pool: DatabasePool) async -> PruneCheckpoint? {
        try? await pool.read { db in
            guard try db.tableExists("catalogPruneCheckpoint"),
                  let row = try Row.fetchOne(
                    db, sql: "SELECT epoch, seq, stage, lastID, removed FROM catalogPruneCheckpoint WHERE id = 1"
                  ) else { return nil }
            return PruneCheckpoint(epoch: row[0], seq: row[1], stage: row[2], lastID: row[3], removed: row[4])
        }
    }

    private nonisolated static func savePruneCheckpoint(_ checkpoint: PruneCheckpoint, in pool: DatabasePool) async {
        try? await pool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS catalogPruneCheckpoint (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    epoch TEXT NOT NULL,
                    seq INTEGER NOT NULL,
                    stage INTEGER NOT NULL,
                    lastID INTEGER NOT NULL,
                    removed INTEGER NOT NULL
                )
                """)
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO catalogPruneCheckpoint (id, epoch, seq, stage, lastID, removed)
                    VALUES (1, ?, ?, ?, ?, ?)
                    """,
                arguments: [checkpoint.epoch, checkpoint.seq, checkpoint.stage, checkpoint.lastID, checkpoint.removed]
            )
        }
    }

    private nonisolated static func clearPruneCheckpoint(in pool: DatabasePool) async {
        try? await pool.write { db in
            guard try db.tableExists("catalogPruneCheckpoint") else { return }
            try db.execute(sql: "DELETE FROM catalogPruneCheckpoint")
        }
    }

    private nonisolated static func clearReconcileCheckpoint(in pool: DatabasePool) async {
        try? await pool.write { db in
            guard try db.tableExists("catalogReconcileCheckpoint") else { return }
            try db.execute(sql: "DELETE FROM catalogReconcileCheckpoint")
        }
        await clearPruneCheckpoint(in: pool)
    }

    /// 记下的位置之后的每一条改动流水里都还有:只取一首来问,不看改了多少(补的时候一段一段取)。
    private static func feedReaches(_ cursor: LibraryCatalogChangeCursor, _ catalog: LibraryCatalog) async -> Bool {
        (try? await readCatalog { _ in try catalog.changedSongIDs(since: cursor, limit: 1) != nil }) ?? false
    }

    private func reconcileWithCatalog(
        _ source: LibrarySearchCatalogSource, pool: DatabasePool, sourceTypes: [String: MusicSourceType]
    ) async throws -> CatalogPreparationOutcome {
        let (initialCatalog, _) = try await Self.answeringCatalog(source, acknowledged: true)
        let saved = await Self.loadReconcileCheckpoint(in: pool)

        var resumeCursor: LibraryCatalogChangeCursor?
        /// 接着上次的做(翻到半路,或者删行做到半路):上次看过的行之后又改过的,翻完页再按流水补。nil:这一次从头做的。
        var resumeAfterRowid: Int32?
        var removedTotal = 0

        if let saved {
            let candidate = LibraryCatalogChangeCursor(epoch: saved.epoch, seq: saved.seq)
            if await Self.feedReaches(candidate, initialCatalog) {
                resumeCursor = candidate
                resumeAfterRowid = Int32(clamping: saved.lastRowid)
                removedTotal = saved.removed
            } else {
                try Task.checkCancellation()
                await Self.clearReconcileCheckpoint(in: pool)
            }
        }

        if resumeCursor == nil {
            let pruned = try await pruneAgainstCatalog(source, pool: pool)
            removedTotal = pruned.removed
            if pruned.isResumed { resumeAfterRowid = 0 }
            if let since = pruned.since {
                resumeCursor = since
                await Self.saveReconcileCheckpoint(
                    ReconcileCheckpoint(epoch: since.epoch, seq: since.seq, lastRowid: 0, removed: removedTotal), in: pool
                )
            }
        }

        let (catalog, _) = try await Self.answeringCatalog(source, acknowledged: false)
        // 库内顺序就是行号顺序(装着时 `songs` 的顺序):新进索引的行按同一个先后拿到同样的行号。
        let rowids = try await Self.readCatalog { _ in try catalog.readingOneVersion { try $0.rowids(.everything) }.value }
        let store = assetStore
        let localFiles = rowids.count >= Self.lyricsInventoryMinimumCount ? store.lyricsSearchFileNames() : nil
        var seen = 0
        var start = 0
        if let resumeAfterRowid {
            var low = 0
            var high = rowids.count
            while low < high {
                let mid = low + (high - low) / 2
                if rowids[mid] <= resumeAfterRowid {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            start = low
            seen = low
            if low > 0 {
                plog("🔎 Search index resuming catalog reconciliation after rowid=\(resumeAfterRowid) (\(low)/\(rowids.count) songs already committed)")
            }
        }
        while start < rowids.count {
            try Task.checkCancellation()
            let startedAt = ProcessInfo.processInfo.systemUptime
            let end = min(rowids.count, start + Self.metadataBatchSize)
            let page = rowids[start..<end]
            let (pageCatalog, _) = try await Self.answeringCatalog(source, acknowledged: false)
            // 这一页里读的途中删掉的行跳过:它们的增量排在准备之后,到时从索引删。
            let songs = try await Self.readCatalog { _ in try pageCatalog.songs(rowids: page) }
            if let isExcluded = source.isExcluded, songs.contains(where: isExcluded) {
                throw CatalogCannotAnswer(reason: "a song removed from this device is in the catalog")
            }
            if resumeAfterRowid == nil {
                seen += songs.count
            }
            do {
                try await writeMetadataBatches(songs: songs, removed: [], existing: nil, pool: pool, sourceTypes: sourceTypes)
                var lyricsStart = 0
                while lyricsStart < songs.count {
                    try Task.checkCancellation()
                    let lyricsEnd = min(songs.count, lyricsStart + Self.lyricsBatchSize)
                    try await synchronizeLyricsBatch(songs[lyricsStart..<lyricsEnd], store: store, localFiles: localFiles, pool: pool)
                    lyricsStart = lyricsEnd
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw IndexWriteFailed(reason: "writing a page failed: \(error.localizedDescription)")
            }
            if let lastRowid = page.last, let resumeCursor {
                await Self.saveReconcileCheckpoint(
                    ReconcileCheckpoint(
                        epoch: resumeCursor.epoch,
                        seq: resumeCursor.seq,
                        lastRowid: Int64(lastRowid),
                        removed: removedTotal
                    ),
                    in: pool
                )
            }
            lastMetadataRevisionKey = nil
            start = end
            if start < rowids.count { try await Self.yieldAfterIndexBatch(startedAt: startedAt) }
        }

        if resumeAfterRowid != nil, var cursor = resumeCursor {
            var isFirstStep = true
            while true {
                guard let step = try await applyCatalogFeedStep(
                    since: cursor, acknowledged: isFirstStep, source, sourceTypes: sourceTypes
                ) else {
                    await Self.clearReconcileCheckpoint(in: pool)
                    return try await reconcileWithCatalog(source, pool: pool, sourceTypes: sourceTypes)
                }
                isFirstStep = false
                removedTotal += step.removed
                cursor = step.cursor
                if step.changed > 0 {
                    await Self.saveReconcileCheckpoint(
                        ReconcileCheckpoint(
                            epoch: cursor.epoch, seq: cursor.seq, lastRowid: Int64(rowids.last ?? 0), removed: removedTotal
                        ),
                        in: pool
                    )
                }
                if step.hasMore { continue }
                let currentCount = try await Self.metadataStateCount(in: pool)
                if currentCount > step.catalogCount {
                    removedTotal += try await pruneAgainstCatalog(source, pool: pool).removed
                } else if currentCount < step.catalogCount {
                    await Self.clearReconcileCheckpoint(in: pool)
                    return try await reconcileWithCatalog(source, pool: pool, sourceTypes: sourceTypes)
                }
                seen = step.catalogCount
                break
            }
        }
        await Self.clearReconcileCheckpoint(in: pool)
        return .reconciled(songs: seen, removed: removedTotal)
    }

    // MARK: 删行

    /// 要清掉旧行的两张表。元数据那张排在后面:它的行数与目录对不对得上是「还要不要清」的依据,清到半路停下时
    /// 歌词那张已经清完,不会因为行数先对上了就把剩下的旧歌词留在库里。
    private nonisolated static let prunedTables = ["lyricsSearchDocuments", "metadataSearchState"]

    /// 索引里有、目录里没有的行(元数据与歌词两张表),删掉。索引的行按行号一段一段地看:在目录的一个版本里问这一段的歌在不在,
    /// 确认读的那一段目录一直是活的那一份,删掉不在的,记下看到哪儿。读的途中出错、被取消:这一段一行都不删,下次从这一段接着看。
    /// 接着上次看(`isResumed`)时,上次看过的行之后又被删掉的歌在流水里,由调用方从 `since`(开始看的那一刻)按流水补。
    /// 目录给不出流水位置时不落盘,`since` 是 nil。
    private func pruneAgainstCatalog(
        _ source: LibrarySearchCatalogSource, pool: DatabasePool
    ) async throws -> (removed: Int, since: LibraryCatalogChangeCursor?, isResumed: Bool) {
        let (startCatalog, _) = try await Self.answeringCatalog(source, acknowledged: true)
        let now = try await Self.readCatalog { _ in try startCatalog.changeCursor() }
        var progress = PruneCheckpoint(epoch: now?.epoch ?? "", seq: now?.seq ?? 0, stage: 0, lastID: 0, removed: 0)
        var isResumed = false
        if now != nil, let saved = await Self.loadPruneCheckpoint(in: pool),
           await Self.feedReaches(saved.cursor, startCatalog) {
            progress = saved
            isResumed = true
            plog("🔎 Search index resuming the removal check of \(Self.prunedTables[min(saved.stage, 1)]) after row \(saved.lastID)")
        }
        let limit = Self.catalogStepRows
        while progress.stage < Self.prunedTables.count {
            try Task.checkCancellation()
            let startedAt = ProcessInfo.processInfo.systemUptime
            let table = Self.prunedTables[progress.stage]
            let after = progress.lastID
            let (catalog, spell) = try await Self.answeringCatalog(source, acknowledged: false)
            let checked: CheckedRows = try await Self.readCatalog { isCancelled in
                try catalog.readingOneVersion { version in
                    try Self.rowsMissing(
                        from: table, after: after, limit: limit, in: version, pool: pool, isCancelled: isCancelled
                    )
                }.value
            }
            try Self.confirmUnchanged(catalog, spell: spell, source)
            let checkSeconds = ProcessInfo.processInfo.systemUptime - startedAt
            try await removeRows(checked.missing, from: table, pool: pool)
            if table == "metadataSearchState" { progress.removed += checked.missing.count }
            progress.lastID = checked.lastID
            if checked.isFinished {
                progress.stage += 1
                progress.lastID = 0
            }
            if now != nil { await Self.savePruneCheckpoint(progress, in: pool) }
            // 删的那几批各自歇过了,这里只补「看」的那一段。把歇着的时间也算成干活,每一段要再多歇四倍:
            // 旧行一多,后台那几十秒里清不了几段,索引要进出后台好多次才算完,这期间搜歌词每次都得逐首读歌词。
            try await Self.yieldAfterIndexBatch(startedAt: ProcessInfo.processInfo.systemUptime - checkSeconds)
        }
        await Self.clearPruneCheckpoint(in: pool)
        return (progress.removed, now == nil ? nil : progress.cursor, isResumed)
    }

    /// 干完一批歇一会儿,歇多久按这一批干活的时间算。`startedAt` 只能算到干活开始,不能把前面歇着的也算进来。
    static func yieldAfterIndexBatch(startedAt: TimeInterval) async throws {
        let delay = SearchIndexWorkPacing.delay(
            workSeconds: ProcessInfo.processInfo.systemUptime - startedAt,
            thermalLevel: ProcessInfo.processInfo.thermalState.rawValue, isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
        #if DEBUG
        restObserverForTesting?(delay)
        #endif
        try await Task.sleep(for: .seconds(delay))
    }

    /// 一批一批地删,每删完一批按这一批干活的时间歇。
    private func removeRows(_ ids: [Int64], from table: String, pool: DatabasePool) async throws {
        let isMetadata = table == "metadataSearchState"
        let batchSize = isMetadata ? Self.metadataBatchSize : Self.lyricsBatchSize
        do {
            for start in stride(from: 0, to: ids.count, by: batchSize) {
                try Task.checkCancellation()
                let startedAt = ProcessInfo.processInfo.systemUptime
                let batch = Array(ids[start..<min(ids.count, start + batchSize)])
                if isMetadata {
                    try await writeMetadataBatches(songs: [], removed: batch, existing: [:], pool: pool, sourceTypes: [:])
                } else {
                    try Self.removeLyricsDocuments(ids: batch, in: pool)
                }
                try await Self.yieldAfterIndexBatch(startedAt: startedAt)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw IndexWriteFailed(reason: "removing rows failed: \(error.localizedDescription)")
        }
    }

    private struct CheckedRows: Sendable {
        var missing: [Int64] = []
        /// 看到了哪一行。
        var lastID: Int64
        /// 这张表看完了。
        var isFinished = false
    }

    /// `table`(`metadataSearchState` 或 `lyricsSearchDocuments`,都有 `id`、`songID`)里 `start` 之后的一段(至多 `limit` 行)、
    /// 歌曲不在这个版本的目录里的那些行。一批 512 行往后读,内存里只有一批与要删的那些行号。
    private nonisolated static func rowsMissing(
        from table: String, after start: Int64, limit: Int, in version: LibraryCatalogVersionRead, pool: DatabasePool,
        isCancelled: @Sendable () -> Bool
    ) throws -> CheckedRows {
        var checked = CheckedRows(lastID: start)
        var remaining = limit
        while remaining > 0 {
            if isCancelled() { throw CancellationError() }
            let after = checked.lastID
            let count = min(512, remaining)
            let rows = try pool.read { db in
                try Row.fetchAll(
                    db, sql: "SELECT id, songID FROM \(table) WHERE id > ? ORDER BY id LIMIT ?", arguments: [after, count]
                ).map { (id: $0["id"] as Int64, songID: $0["songID"] as String) }
            }
            guard let last = rows.last else {
                checked.isFinished = true
                return checked
            }
            #if DEBUG
            catalogCheckedRowsForTesting += rows.count
            #endif
            let present = try version.presentIDs(among: rows.lazy.map(\.songID))
            for row in rows where !present.contains(row.songID) { checked.missing.append(row.id) }
            checked.lastID = last.id
            remaining -= rows.count
        }
        return checked
    }

    // MARK: 读法

    /// 歌词一批:按这一批歌的 id 取已存签名,算每首的签名(歌词文件 → 内嵌歌词),变了的才重写,没有歌词的删掉旧文档。
    /// 装着模型时的整库对账(`synchronizeLyrics`)与曲库目录那条逐页调的都是这一段。
    func synchronizeLyricsBatch(
        _ batch: ArraySlice<Song>, store: MetadataAssetStore, localFiles: Set<String>?, pool: DatabasePool
    ) async throws {
        var existing = try await Self.lyricsStates(songIDs: Set(batch.lazy.map(\.id)), in: pool)
        var documents: [LyricsDocument] = []
        var removals: [Int64] = []

        for song in batch {
            let fileSignature = store.cachedLyricsSearchSignature(
                songID: song.id,
                lyricsFileName: song.lyricsFileName,
                availableFileNames: localFiles
            )
            let inlineText = song.lyricsText?.trimmingCharacters(in: .whitespacesAndNewlines)
            let signature: String?
            if let fileSignature {
                signature = "file:\(fileSignature)"
            } else if let inlineText, !inlineText.isEmpty {
                signature = "inline:\(Self.digest(inlineText))"
            } else {
                signature = nil
            }

            guard let signature else {
                if let old = existing.removeValue(forKey: song.id) { removals.append(old.id) }
                continue
            }
            if existing[song.id]?.signature == signature { continue }

            let lines = fileSignature == nil ? Self.lines(fromPlainText: inlineText)
                : store.cachedLyricsForSearch(songID: song.id, lyricsFileName: song.lyricsFileName)
                    ?? Self.lines(fromPlainText: inlineText)
            guard let lines, !lines.isEmpty else { continue }
            documents.append(Self.makeLyricsDocument(
                songID: song.id,
                signature: signature,
                lines: lines
            ))
            existing[song.id] = StoredLyricsState(id: existing[song.id]?.id ?? -1, signature: signature)
        }

        if !removals.isEmpty {
            try Self.removeLyricsDocuments(ids: removals, in: pool)
        }
        if !documents.isEmpty {
            try Self.upsertLyricsDocuments(documents, in: pool)
        }
    }

    /// 等目录答得了(最多 10 秒,每半秒看一次,可取消)。`acknowledged`:先等它确认到此刻为止的写(最多 5 秒)。
    /// 扫描写完一批之后的分组重建会短暂冻结读者:等一等就过去,不为它装模型。
    private static func answeringCatalog(
        _ source: LibrarySearchCatalogSource, acknowledged: Bool
    ) async throws -> (catalog: LibraryCatalog, spell: Int) {
        if acknowledged, !(await source.acknowledgeWrites()) {
            try Task.checkCancellation()
            throw CatalogCannotAnswer(reason: "the catalog did not confirm the song store's writes within 5 s")
        }
        for _ in 0..<20 {
            if let answering = source.catalog() { return answering }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw CatalogCannotAnswer(reason: "the catalog is not readable")
    }

    /// 删行之前:读的那一段里目录一直是活的那一份 —— 同一个目录、连续段记号没变(没有冻结去做整库重建或对账、没有变得不可读、
    /// 没有重新导入)。这期间别处提交的增量不碍事:读的是一个读事务里的版本,之后的增量排在准备后面写进索引。
    private static func confirmUnchanged(_ catalog: LibraryCatalog, spell: Int, _ source: LibrarySearchCatalogSource) throws {
        guard let now = source.catalog(), now.catalog === catalog, now.spell == spell else {
            throw CatalogCannotAnswer(reason: "the catalog changed state during the read")
        }
    }

    private static func metadataStateCount(in pool: DatabasePool) async throws -> Int {
        try await pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM metadataSearchState") ?? 0 }
    }

    /// 目录的同步读放到主线程外的工作队列上做(准备是不等人的后台活,给低一档),所在任务被取消时 `isCancelled` 变真。
    private static func readCatalog<T: Sendable>(
        _ body: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        let flag = LibraryCatalogCancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try body { flag.isCancelled } })
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    /// 做完之后此刻什么都不欠时,记下这份目录的流水末尾(同 `recordCatalogCursorIfCaughtUp`,只是用准备读的那份目录)。
    private func recordCatalogCursor(_ source: LibrarySearchCatalogSource, pool: DatabasePool, defaults: UserDefaults) async {
        guard !Self.isPreparationPending(defaults: defaults), let catalog = source.catalog()?.catalog,
              let cursor = try? await Self.readCatalog({ _ in try catalog.changeCursor() }),
              !Self.isPreparationPending(defaults: defaults) else { return }
        do {
            try await pool.write { db in
                try db.execute(
                    sql: "INSERT OR REPLACE INTO catalogChangeCursor (id, epoch, seq) VALUES (1, ?, ?)",
                    arguments: [cursor.epoch, cursor.seq]
                )
            }
        } catch {
            plog("🔎 Search index catalog cursor write failed: \(error.localizedDescription)")
        }
    }

    #if DEBUG
    /// 测试:把一段(`catalogStepRows`)改小,几百首的样例库也要走好几段。
    nonisolated(unsafe) static var catalogStepRowsForTesting: Int?
    /// 测试:删行那一步一共看过索引的多少行。
    nonisolated(unsafe) static var catalogCheckedRowsForTesting = 0
    /// 测试:这个任务里每次歇之前报一声要歇几秒。按任务分开:同一进程里别的索引也在歇。
    @TaskLocal static var restObserverForTesting: (@Sendable (TimeInterval) -> Void)?

    /// 测试:索引里的全部内容,一行一个字符串,按表、按行号排好。两条路做出来的索引拿它逐行比。
    func contentsForTesting() throws -> [String] {
        guard let pool = dbPool else { return [] }
        return try pool.read { db in
            var lines: [String] = []
            func dump(_ table: String, _ columns: [String], order: String) throws {
                let rows = try Row.fetchAll(db, sql: "SELECT \(columns.joined(separator: ", ")) FROM \(table) ORDER BY \(order)")
                for row in rows {
                    let values = (0..<columns.count).map { index -> String in
                        let value: DatabaseValue = row[index]
                        switch value.storage {
                        case .null: return "NULL"
                        case .int64(let number): return "i\(number)"
                        case .double(let number): return "d\(number.bitPattern)"
                        case .string(let text): return "s\(text)"
                        case .blob(let data): return "b" + data.base64EncodedString()
                        }
                    }
                    lines.append("\(table)|" + values.joined(separator: "|"))
                }
            }
            try dump("metadataSearchState", ["id", "songID", "fingerprint"], order: "id")
            try dump("metadataLexicalFts", ["rowid", "title", "artist", "album", "genre"], order: "rowid")
            try dump("metadataPinyinFts", ["rowid", "title", "artist", "album", "initials", "compact"], order: "rowid")
            try dump("metadataPinyinSubstringFts", ["rowid", "compact", "initials"], order: "rowid")
            try dump("metadataPathFts", ["rowid", "path"], order: "rowid")
            try dump("lyricsSearchDocuments", ["id", "songID", "signature", "originalText", "pinyinText",
                                               "compactPinyin", "initials", "timestamps"], order: "id")
            return lines
        }
    }

    /// 测试:索引记下的目录流水位置(没记过为 nil)。
    func storedCatalogCursorForTesting() throws -> LibraryCatalogChangeCursor? {
        guard let pool = dbPool else { return nil }
        return try Self.storedCatalogCursor(in: pool)
    }
    #endif
}
