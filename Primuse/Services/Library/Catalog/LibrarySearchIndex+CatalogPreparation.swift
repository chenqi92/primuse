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
    ///   连同那个版本的行数;取不回的就是删了。补完之后索引的行数要等于目录的行数,多出来的(改名留下的旧 id)用逐页的
    ///   在库检查清掉;少了说明记下的位置靠不住,改走整库对账。
    /// - 整库对账:先删 —— 在目录的一个版本里把索引的每一行问一遍在不在(一批 512 个 id),读全了才删;再按目录的库内顺序
    ///   (= 装着时 `songs` 的顺序)一页 512 首取出来,逐页比元数据指纹、逐批 96 首比歌词签名,只写变了的,页与页之间照装着时
    ///   那样按 `SearchIndexWorkPacing` 让出、看取消。内存里同时只有一页歌;歌词正文按这一页的歌 id 从歌词库取。
    /// - 删行的依据只来自一个读全了的版本:读之前这一刻路上的写都确认了(已经进了索引的增量都早于它,它们的行都在这个版本里),
    ///   读完到删之前目录还是活的那一份、修订号没动。不满足就是「答不了」,一行都不删、不标成做完。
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

    private struct CatalogFeedRead: Sendable {
        let changed: [String]
        // crash-pattern: allow library-array-property 至多流水补的上限(`catalogRecoveryLimit`,2 万首),与装着时按流水补的那份同阶
        let rows: [Song]
        let catalogCount: Int
    }

    /// nil:流水用不上(结构升级要求重建、没记过位置、换过导入、超过上限、补完之后索引比目录少),改走整库对账。
    private func recoverFromCatalogFeed(
        _ source: LibrarySearchCatalogSource, pool: DatabasePool,
        sourceTypes: [String: MusicSourceType], defaults: UserDefaults
    ) async throws -> CatalogPreparationOutcome? {
        guard defaults.bool(forKey: Self.reportedPathsPreparedKey),
              let cursor = try Self.storedCatalogCursor(in: pool) else { return nil }
        let (catalog, spell) = try await Self.answeringCatalog(source, acknowledged: true)
        let limit = Self.catalogRecoveryLimit
        let read: CatalogFeedRead? = try await Self.readCatalog { _ in
            let value = try catalog.readingOneVersion { version -> (changed: [String], rows: [Song], count: Int)? in
                guard let batch = try catalog.changedSongIDs(since: cursor, limit: limit, in: version),
                      !batch.isTruncated else { return nil }
                // 按库内顺序(装着时 `songs` 的顺序)交给索引:新进索引的行按同一个先后拿到行号。
                var rows: [(rowid: Int32, song: Song)] = []
                var start = 0
                while start < batch.songIDs.count {
                    let end = min(batch.songIDs.count, start + LibraryScale.maxMaterializedRows)
                    rows.append(contentsOf: try version.songsInLibraryOrder(ids: Array(batch.songIDs[start..<end])))
                    start = end
                }
                rows.sort { $0.rowid < $1.rowid }
                return (batch.songIDs, rows.map(\.song), try version.songCount(.everything))
            }.value
            return value.map { CatalogFeedRead(changed: $0.changed, rows: $0.rows, catalogCount: $0.count) }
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
        var removed = deleting.count
        var count = try await Self.metadataStateCount(in: pool)
        if count != read.catalogCount {
            // 少了:记下的位置靠不住。多了:改名留下的旧 id,按目录逐页清掉,清完要正好对上。
            guard count > read.catalogCount else { return nil }
            let pruned = try await pruneAgainstCatalog(source, pool: pool)
            removed += pruned.removed
            count = try await Self.metadataStateCount(in: pool)
            guard count == pruned.catalogCount else { return nil }
        }
        plog("🔎 Search index recovered \(read.changed.count) changed songs from the catalog change feed without the song model")
        return .recovered(changed: read.changed.count, removed: removed)
    }

    // MARK: 整库对账

    private struct ReconcileCheckpoint: Sendable {
        let epoch: String
        let seq: Int64
        let lastRowid: Int64
        let removed: Int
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

    private nonisolated static func clearReconcileCheckpoint(in pool: DatabasePool) async {
        try? await pool.write { db in
            guard try db.tableExists("catalogReconcileCheckpoint") else { return }
            try db.execute(sql: "DELETE FROM catalogReconcileCheckpoint")
        }
    }

    private func reconcileWithCatalog(
        _ source: LibrarySearchCatalogSource, pool: DatabasePool, sourceTypes: [String: MusicSourceType]
    ) async throws -> CatalogPreparationOutcome {
        let (initialCatalog, _) = try await Self.answeringCatalog(source, acknowledged: true)
        let saved = await Self.loadReconcileCheckpoint(in: pool)

        var resumeCursor: LibraryCatalogChangeCursor?
        var resumeAfterRowid: Int32?
        var removedTotal = 0

        if let saved, saved.lastRowid > 0 {
            let candidate = LibraryCatalogChangeCursor(epoch: saved.epoch, seq: saved.seq)
            let canResume = (try? await Self.readCatalog { _ in
                try initialCatalog.readingOneVersion { version in
                    guard let batch = try initialCatalog.changedSongIDs(
                        since: candidate, limit: Self.catalogRecoveryLimit, in: version
                    ) else { return false }
                    return !batch.isTruncated
                }.value
            }) ?? false
            if canResume {
                resumeCursor = candidate
                resumeAfterRowid = Int32(clamping: saved.lastRowid)
                removedTotal = saved.removed
            } else {
                await Self.clearReconcileCheckpoint(in: pool)
            }
        }

        if resumeCursor == nil {
            let pruned = try await pruneAgainstCatalog(source, pool: pool)
            removedTotal = pruned.removed
            if let startCursor = try? await Self.readCatalog({ _ in try initialCatalog.changeCursor() }) {
                resumeCursor = startCursor
                await Self.saveReconcileCheckpoint(
                    ReconcileCheckpoint(epoch: startCursor.epoch, seq: startCursor.seq, lastRowid: 0, removed: removedTotal),
                    in: pool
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

        if resumeAfterRowid != nil, let resumeCursor {
            let (finalCatalog, spell) = try await Self.answeringCatalog(source, acknowledged: true)
            let delta: CatalogFeedRead? = try await Self.readCatalog { _ in
                let value = try finalCatalog.readingOneVersion { version -> (changed: [String], rows: [Song], count: Int)? in
                    guard let batch = try finalCatalog.changedSongIDs(
                        since: resumeCursor, limit: Self.catalogRecoveryLimit, in: version
                    ), !batch.isTruncated else { return nil }
                    guard !batch.songIDs.isEmpty else {
                        return ([], [], try version.songCount(.everything))
                    }
                    var rows: [(rowid: Int32, song: Song)] = []
                    var idx = 0
                    while idx < batch.songIDs.count {
                        let next = min(batch.songIDs.count, idx + LibraryScale.maxMaterializedRows)
                        rows.append(contentsOf: try version.songsInLibraryOrder(ids: Array(batch.songIDs[idx..<next])))
                        idx = next
                    }
                    rows.sort { $0.rowid < $1.rowid }
                    return (batch.songIDs, rows.map(\.song), try version.songCount(.everything))
                }.value
                return value.map { CatalogFeedRead(changed: $0.changed, rows: $0.rows, catalogCount: $0.count) }
            }
            guard let delta else {
                await Self.clearReconcileCheckpoint(in: pool)
                return try await reconcileWithCatalog(source, pool: pool, sourceTypes: sourceTypes)
            }
            if !delta.changed.isEmpty {
                if let isExcluded = source.isExcluded, delta.rows.contains(where: isExcluded) {
                    throw CatalogCannotAnswer(reason: "a song removed from this device is in the catalog")
                }
                try Self.confirmUnchanged(finalCatalog, spell: spell, source)
                let present = Set(delta.rows.lazy.map(\.id))
                let deleting = Set(delta.changed).subtracting(present)
                guard await synchronizeMetadataChanges(upserts: delta.rows, deletingIDs: deleting, sourceTypes: sourceTypes),
                      !Task.isCancelled,
                      await synchronizeLyricsChanges(upserts: delta.rows, deletingIDs: deleting),
                      !Task.isCancelled else {
                    try Task.checkCancellation()
                    throw IndexWriteFailed(reason: "writing the resumed delta songs failed")
                }
                removedTotal += deleting.count
            }
            let currentCount = try await Self.metadataStateCount(in: pool)
            if currentCount > delta.catalogCount {
                let tailPrune = try await pruneAgainstCatalog(source, pool: pool)
                removedTotal += tailPrune.removed
            } else if currentCount < delta.catalogCount {
                await Self.clearReconcileCheckpoint(in: pool)
                return try await reconcileWithCatalog(source, pool: pool, sourceTypes: sourceTypes)
            }
            seen = delta.catalogCount
        }
        await Self.clearReconcileCheckpoint(in: pool)
        return .reconciled(songs: seen, removed: removedTotal)
    }

    // MARK: 删行

    /// 索引里有、目录里没有的行(元数据与歌词两张表),删掉。在目录的一个版本里把索引的每一行都问一遍(按索引的行号一批 512 个
    /// 读出歌曲 id,问目录这一批在不在);读全了、确认读的那一段目录一直是活的那一份才删。读的途中出错、被取消:一行都不删。
    /// 返回删掉的元数据行数与那个版本的目录行数。
    private func pruneAgainstCatalog(
        _ source: LibrarySearchCatalogSource, pool: DatabasePool
    ) async throws -> (removed: Int, catalogCount: Int) {
        let (catalog, spell) = try await Self.answeringCatalog(source, acknowledged: true)
        let stale: (metadata: [Int64], lyrics: [Int64], catalogCount: Int) = try await Self.readCatalog { isCancelled in
            try catalog.readingOneVersion { version -> (metadata: [Int64], lyrics: [Int64], catalogCount: Int) in
                (
                    metadata: try Self.rowsMissing(from: "metadataSearchState", in: version, pool: pool, isCancelled: isCancelled),
                    lyrics: try Self.rowsMissing(from: "lyricsSearchDocuments", in: version, pool: pool, isCancelled: isCancelled),
                    catalogCount: try version.songCount(.everything)
                )
            }.value
        }
        try Self.confirmUnchanged(catalog, spell: spell, source)
        do {
            try await writeMetadataBatches(songs: [], removed: stale.metadata, existing: [:], pool: pool, sourceTypes: [:])
            var start = 0
            while start < stale.lyrics.count {
                try Task.checkCancellation()
                let end = min(stale.lyrics.count, start + Self.lyricsBatchSize)
                try Self.removeLyricsDocuments(ids: Array(stale.lyrics[start..<end]), in: pool)
                start = end
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw IndexWriteFailed(reason: "removing rows failed: \(error.localizedDescription)")
        }
        return (stale.metadata.count, stale.catalogCount)
    }

    /// `table`(`metadataSearchState` 或 `lyricsSearchDocuments`,都有 `id`、`songID`)里歌曲不在这个版本的目录里的那些行。
    /// 按 `id` 一批 512 行往后读,内存里只有一批与要删的那些行号。
    private nonisolated static func rowsMissing(
        from table: String, in version: LibraryCatalogVersionRead, pool: DatabasePool,
        isCancelled: @Sendable () -> Bool
    ) throws -> [Int64] {
        var missing: [Int64] = []
        var after: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let rows = try pool.read { db in
                try Row.fetchAll(db, sql: "SELECT id, songID FROM \(table) WHERE id > ? ORDER BY id LIMIT 512", arguments: [after])
                    .map { (id: $0["id"] as Int64, songID: $0["songID"] as String) }
            }
            guard let last = rows.last else { return missing }
            let present = try version.presentIDs(among: rows.lazy.map(\.songID))
            for row in rows where !present.contains(row.songID) { missing.append(row.id) }
            after = last.id
        }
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
