import Foundation
import GRDB
import os

public struct LibraryCatalogSourceRemovalResult: Sendable {
    // crash-pattern: allow song-id-collection-property 删源操作收集被移除源的歌曲 ID,仅通知与清理一次用完即弃
    public let removedSongIDs: Set<String>
    // crash-pattern: allow library-array-property 仅含被手动歌单或评价引用的已移除歌曲(有界)
    public let referencedSongs: [Song]
    public let summary: LibraryCatalogChangeSummary

    public init(removedSongIDs: Set<String>, referencedSongs: [Song], summary: LibraryCatalogChangeSummary) {
        self.removedSongIDs = removedSongIDs
        self.referencedSongs = referencedSongs
        self.summary = summary
    }
}

extension LibraryCatalog {
    /// 单调递增的歌曲行内容修订号(`catalogMeta["songs.contentRevision"]`),替代旧库 `songs-content-revision`。
    /// 仅在歌曲行实际插入、修改、删除、改名、批量导入或清空时递增;空操作写入、启停源、播放次数与离线状态不递增。
    public func songsContentRevision() throws -> Int64 {
        try reader.read { db in try Self.songsContentRevision(in: db) }
    }

    /// 快照同步的轻量只读读取:仅当磁盘文件存在、`catalog.authoritative == "1"` 且满足修订号条件时返回修订号;
    /// 先检查文件存在以免空目录建库,不加 `SQLITE_OPEN_READONLY`(WAL 文件在无 `-shm` 时用只读模式打开会报 `SQLITE_IOERR`)。
    public static func authoritativeSongsContentRevision(
        atCatalogPath path: String,
        includeZeroRevision: Bool = false
    ) -> Int64? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        var configuration = Configuration()
        configuration.label = "Primuse catalog authoritative revision"
        configuration.busyMode = .timeout(5)
        for attempt in 0..<3 {
            if let queue = try? DatabaseQueue(path: path, configuration: configuration),
               let result = try? queue.read({ db -> Int64? in
                   let rows = try Row.fetchAll(
                       db,
                       sql: "SELECT key, value FROM catalogMeta WHERE key IN (?, ?)",
                       arguments: [MetaKey.authoritative, MetaKey.songsContentRevision]
                   )
                   var authoritative = false
                   var revision: Int64 = 0
                   for row in rows {
                       let key: String = row[0]
                       let value: String = row[1]
                       if key == MetaKey.authoritative {
                           authoritative = (value == "1")
                       } else if key == MetaKey.songsContentRevision {
                           revision = Int64(value) ?? 0
                       }
                   }
                   guard authoritative, includeZeroRevision || revision > 0 else { return nil }
                   return revision
               }) {
                return result
            }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.015) }
        }
        return nil
    }

    /// 供过渡期或测试按顺序一次性读出权威目录里的全部歌曲,使用轻量 `DatabaseQueue` 读取,避免与并发 `DatabasePool` 争用迁移写锁。
    public static func readAllSongsIfAuthoritative(atCatalogPath path: String) -> [Song]? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        var configuration = Configuration()
        configuration.label = "Primuse catalog startup song read"
        configuration.busyMode = .timeout(5)
        for attempt in 0..<3 {
            if let queue = try? DatabaseQueue(path: path, configuration: configuration),
               let loaded = try? queue.read({ db -> [Song]? in
                   guard try Self.metaValue(MetaKey.authoritative, in: db) == "1" else { return nil }
                   let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM song") ?? 0
                   var songs: [Song] = []
                   songs.reserveCapacity(count)
                   let rows = try Row.fetchCursor(
                       db,
                       sql: """
                           SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                           FROM song s JOIN source ON source.key = s.sourceKey
                           ORDER BY s.rowid
                           """
                   )
                   while let row = try rows.next() {
                       songs.append(try LibraryCatalogSongCodec.decode(row))
                   }
                   return songs
               }) {
                return loaded
            }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.015) }
        }
        return nil
    }

    /// 在写事务内保证 `songs.contentRevision >= minimum`。
    public func seedSongsContentRevision(_ minimum: Int64) throws {
        try pool.write { db in
            _ = try Self.seedSongsContentRevision(minimum, in: db)
        }
    }

    /// `catalogMeta["catalog.authoritative"] == "1"` 时为 true。
    public func isAuthoritative() throws -> Bool {
        try pool.read { db in
            try Self.metaValue(MetaKey.authoritative, in: db) == "1"
        }
    }

    /// 升级迁移完成之后旧歌曲文件再留多久才清:这段时间里目录出了问题还能从旧库重来,装回旧版本也还读得到歌。
    public static let retiredLegacyFilesRetention: TimeInterval = 7 * 24 * 60 * 60

    /// 将目录标为歌曲真相来源(`catalog.authoritative = "1"`),可选记录完成升级迁移的会话 ID 与时刻,
    /// 并将 `songs.contentRevision` 保底推进到 `minimumSongsContentRevision`。
    /// `upgradeDiscrepancy`:迁移完与旧库对不上的地方(行数不等、有读不出来的行);记下之后旧文件不再自动清,
    /// 同一个事务里还记下目录可能缺歌(`rebuiltAfterCorruptionAt`,已经有的不改),等扫过的源都重新完整扫描补齐。
    public func markAuthoritative(
        migratedInSession sessionID: String? = nil,
        minimumSongsContentRevision: Int64 = 0,
        migratedAt: Date = Date(),
        upgradeDiscrepancy: String? = nil
    ) throws {
        try pool.write { db in
            try Self.setMeta(MetaKey.authoritative, "1", in: db)
            if try Self.metaValue(MetaKey.importState, in: db) != "complete" {
                try Self.setMeta(MetaKey.importState, "complete", in: db)
            }
            if let sessionID {
                try Self.setMeta(MetaKey.migratedInSession, sessionID, in: db)
                try Self.setMeta(MetaKey.migratedAt, String(Int64(migratedAt.timeIntervalSince1970)), in: db)
            }
            if let upgradeDiscrepancy, !upgradeDiscrepancy.isEmpty {
                try Self.setMeta(MetaKey.upgradeDiscrepancy, upgradeDiscrepancy, in: db)
                // 目录可能比旧库少歌:少掉的那些在补齐之前不能当成不在了(歌单成员、最近播放不照它清,
                // 也不自动上传去替换云端那一份)。与标成真相同一个事务,不会有真相目录却没有记号的时候。
                try Self.markMayBeMissingSongs(at: migratedAt, in: db)
            }
            _ = try Self.seedSongsContentRevision(minimumSongsContentRevision, in: db)
        }
    }

    /// 升级迁移完成时记下的与旧库对不上的地方;nil:没有。
    public func upgradeDiscrepancy() throws -> String? {
        try pool.read { db in
            try Self.metaValue(MetaKey.upgradeDiscrepancy, in: db).flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// 上一个版本迁移完的设备没有记迁移时刻:第一次问到时从这一刻起算保留期。返回这次是否补记了。
    @discardableResult
    public func stampMigrationTimeIfMissing(_ now: Date = Date()) throws -> Bool {
        try pool.write { db in
            guard try Self.metaValue(MetaKey.authoritative, in: db) == "1",
                  let session = try Self.metaValue(MetaKey.migratedInSession, in: db), !session.isEmpty,
                  try Self.metaValue(MetaKey.migratedAt, in: db) == nil else { return false }
            try Self.setMeta(MetaKey.migratedAt, String(Int64(now.timeIntervalSince1970)), in: db)
            return true
        }
    }

    /// 退休的旧歌曲文件现在能不能清。全部满足才为 true:目录已权威、旧文件尚未清理、升级迁移发生在先前会话
    /// (`migratedInSession != currentSessionID`)、迁移时没有记下与旧库对不上的地方、目录没有记着可能缺歌、
    /// 迁移完成已满 `retention`(没有记迁移时刻的一律不清,先用 `stampMigrationTimeIfMissing` 补记)。
    public func shouldCleanRetiredLegacyFiles(
        currentSessionID: String,
        now: Date = Date(),
        retention: TimeInterval = LibraryCatalog.retiredLegacyFilesRetention
    ) throws -> Bool {
        try pool.read { db in
            guard try Self.metaValue(MetaKey.authoritative, in: db) == "1" else { return false }
            guard try Self.metaValue(MetaKey.legacyFilesCleaned, in: db) != "1" else { return false }
            guard let migratedSession = try Self.metaValue(MetaKey.migratedInSession, in: db),
                  !migratedSession.isEmpty, migratedSession != currentSessionID else { return false }
            if let discrepancy = try Self.metaValue(MetaKey.upgradeDiscrepancy, in: db), !discrepancy.isEmpty {
                return false
            }
            guard try Self.metaValue(MetaKey.rebuiltAfterCorruptionAt, in: db) == nil else { return false }
            guard let migratedAt = try Self.metaValue(MetaKey.migratedAt, in: db).flatMap(Int64.init) else {
                return false
            }
            return now.timeIntervalSince1970 - TimeInterval(migratedAt) >= retention
        }
    }

    /// 记录退休旧存储文件已清理(`catalog.legacyFilesCleaned = "1"`)。
    public func markRetiredLegacyFilesCleaned() throws {
        try pool.write { db in
            try Self.setMeta(MetaKey.legacyFilesCleaned, "1", in: db)
        }
    }

    /// 目录可能缺歌、还没重新扫描补齐时给出记下的那一刻:损坏后从空重新开始(当时没有旧库可导),或者升级迁移
    /// 与旧库对不上、从兜底文件导入;nil:不是,或者已经确认补齐。
    public func rebuiltAfterCorruptionAt() throws -> Date? {
        try pool.read { db in
            try Self.metaValue(MetaKey.rebuiltAfterCorruptionAt, in: db)
                .flatMap(Int64.init)
                .map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }
    }

    /// 记下目录是损坏后从空重新开始的(或者别的原因可能缺歌)。已经记过的不改(留最早那一刻)。
    public func markRebuiltAfterCorruption(at date: Date = Date()) throws {
        try pool.write { db in
            try Self.markMayBeMissingSongs(at: date, in: db)
        }
    }

    /// 在写事务里记下目录可能缺歌、要等重新扫描补齐(`catalog.rebuiltAfterCorruptionAt`)。已经记过的不改。
    private static func markMayBeMissingSongs(at date: Date, in db: Database) throws {
        guard try metaValue(MetaKey.rebuiltAfterCorruptionAt, in: db) == nil else { return }
        try setMeta(MetaKey.rebuiltAfterCorruptionAt, String(Int64(date.timeIntervalSince1970)), in: db)
    }

    /// 快照同步的轻量只读读取:目录可能缺歌(从空重新开始、升级迁移可能少了歌)、还没重新扫描补齐
    /// (`catalog.rebuiltAfterCorruptionAt` 有值)时为 true。
    /// 这时的曲库不完整,不能自动或显式当成整份曲库上传去替换云端那一份。
    /// 文件不在时为 false;文件存在但打不开或读失败时按不安全(true)处理,不把「查不到」当成「完整」。
    public static func startedEmptyAndNotYetRefilled(atCatalogPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        var configuration = Configuration()
        configuration.label = "Primuse catalog rebuilt-mark read"
        configuration.busyMode = .timeout(5)
        for attempt in 0..<3 {
            if let queue = try? DatabaseQueue(path: path, configuration: configuration),
               let result = try? queue.read({ db in try Self.metaValue(MetaKey.rebuiltAfterCorruptionAt, in: db) != nil }) {
                return result
            }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.015) }
        }
        return true
    }

    /// 歌已经重新扫描补齐:此后「目录里没有」重新算数。
    public func clearRebuiltAfterCorruption() throws {
        try pool.write { db in
            try Self.removeMeta(MetaKey.rebuiltAfterCorruptionAt, in: db)
            try Self.removeMeta(MetaKey.refilledSourceIDs, in: db)
        }
    }

    /// 目录从空重新开始之后,`sourceID` 这个源完整扫描并提交了一遍(含剪枝,源里现有的歌都回到目录了)。
    /// `required`(此刻要求补齐的源)都这样提交过之后去掉记号并返回 true;没有记号、或者还有源没补齐时返回 false。
    public func noteSourceRefilled(_ sourceID: String, required: Set<String>) throws -> Bool {
        try pool.write { db in
            guard try Self.metaValue(MetaKey.rebuiltAfterCorruptionAt, in: db) != nil else { return false }
            let stored = try Self.metaValue(MetaKey.refilledSourceIDs, in: db)
                .flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
            var refilled = Set(stored)
            refilled.insert(sourceID)
            if required.isSubset(of: refilled) {
                try Self.removeMeta(MetaKey.rebuiltAfterCorruptionAt, in: db)
                try Self.removeMeta(MetaKey.refilledSourceIDs, in: db)
                return true
            }
            let encoded = String(decoding: try JSONEncoder().encode(refilled.sorted()), as: UTF8.self)
            try Self.setMeta(MetaKey.refilledSourceIDs, encoded, in: db)
            return false
        }
    }

    /// 在单个写事务里删除 `sourceIDs` 下的全部歌曲,不整源物化 `Song`:
    /// 只解码同时命中 `referencingIDs` 的被删歌曲(按 500 条分片),其余按行号维护分组派生、变更流水与修订号,
    /// 结果与对同一批 ID 调 `apply(deletingIDs:)` 一致。
    public func removeSongs(
        inSourceIDs sourceIDs: Set<String>,
        referencingIDs referencedIDs: Set<String> = []
    ) throws -> LibraryCatalogSourceRemovalResult {
        let configuration = groupingConfiguration
        let measures = measuresWriteWork
        let (result, work) = try pool.write { db -> (LibraryCatalogSourceRemovalResult, LibraryCatalogWriteWork) in
            let meter = measures ? CatalogWorkMeter(db) : nil
            if sourceIDs.isEmpty {
                let emptySummary = LibraryCatalogChangeSummary(
                    revision: try Self.revision(in: db),
                    insertedRowids: [],
                    updatedRowids: [],
                    deletedRowids: [],
                    unchangedCount: 0
                )
                var work = LibraryCatalogWriteWork()
                work.kiloInstructions = meter?.stop() ?? 0
                return (LibraryCatalogSourceRemovalResult(removedSongIDs: [], referencedSongs: [], summary: emptySummary), work)
            }

            var sourceKeys: [Int64] = []
            for chunk in Self.chunks(of: sourceIDs.sorted(), size: 500) {
                let keys = try Int64.fetchAll(
                    db,
                    sql: "SELECT key FROM source WHERE id IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(Array(chunk))
                )
                sourceKeys.append(contentsOf: keys)
            }
            guard !sourceKeys.isEmpty else {
                let emptySummary = LibraryCatalogChangeSummary(
                    revision: try Self.revision(in: db),
                    insertedRowids: [],
                    updatedRowids: [],
                    deletedRowids: [],
                    unchangedCount: 0
                )
                var work = LibraryCatalogWriteWork()
                work.kiloInstructions = meter?.stop() ?? 0
                return (LibraryCatalogSourceRemovalResult(removedSongIDs: [], referencedSongs: [], summary: emptySummary), work)
            }

            var referencedByRowid: [(rowid: Int64, song: Song)] = []
            if !referencedIDs.isEmpty {
                let sortedReferencedIDs = referencedIDs.sorted()
                for keyChunk in Self.chunks(of: sourceKeys, size: 400) {
                    let keyPlaceholders = Self.placeholders(keyChunk.count)
                    let keyArguments = StatementArguments(Array(keyChunk))
                    for idChunk in Self.chunks(of: sortedReferencedIDs, size: 500) {
                        var arguments = keyArguments
                        arguments += StatementArguments(Array(idChunk))
                        let rows = try Row.fetchCursor(
                            db,
                            sql: """
                                SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom)
                                WHERE song.sourceKey IN (\(keyPlaceholders))
                                  AND song.id IN (\(Self.placeholders(idChunk.count)))
                                """,
                            arguments: arguments
                        )
                        while let row = try rows.next() {
                            let rowid: Int64 = row[LibraryCatalogSongCodec.Column.rowid]
                            referencedByRowid.append((rowid, try LibraryCatalogSongCodec.decode(row)))
                        }
                    }
                }
                referencedByRowid.sort { $0.rowid < $1.rowid }
            }
            let referencedSongs = referencedByRowid.map(\.song)

            var targets: [(rowid: Int64, id: String)] = []
            for keyChunk in Self.chunks(of: sourceKeys, size: 500) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT rowid, id FROM song WHERE sourceKey IN (\(Self.placeholders(keyChunk.count))) ORDER BY rowid",
                    arguments: StatementArguments(Array(keyChunk))
                )
                while let row = try rows.next() {
                    targets.append((row[0], row[1]))
                }
            }
            if sourceKeys.count > 500 {
                targets.sort { $0.rowid < $1.rowid }
            }

            var context = try SongWriteContext(db: db)
            var grouping = GroupingMaintenance(db: db, configuration: configuration)
            var deleted = ContiguousArray<Int32>()
            deleted.reserveCapacity(targets.count)
            var removedSongIDs = Set<String>()
            removedSongIDs.reserveCapacity(targets.count)

            for target in targets {
                removedSongIDs.insert(target.id)
                try grouping.noteExisting(rowid: target.rowid)
                try grouping.removeDerivedRows(rowid: target.rowid)
                try context.deleteSong(rowid: target.rowid, id: target.id)
                grouping.work.rowsWritten += 1
                deleted.append(try Self.rowid32(target.rowid))
            }

            if try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) != nil {
                if !deleted.isEmpty {
                    try Self.restartRebuildAfterWrite(in: db)
                }
            } else if !deleted.isEmpty {
                try grouping.flush()
            }

            let revision: Int64
            if deleted.isEmpty {
                revision = try Self.revision(in: db)
            } else {
                revision = try Self.bumpRevision(in: db, discoveryRelevant: true)
                try Self.bumpSongsContentRevision(in: db)
                try Self.trimChangeFeed(in: db)
            }

            var work = grouping.work
            work.kiloInstructions = meter?.stop() ?? 0
            let summary = LibraryCatalogChangeSummary(
                revision: revision,
                insertedRowids: [],
                updatedRowids: [],
                deletedRowids: deleted,
                unchangedCount: 0
            )
            return (
                LibraryCatalogSourceRemovalResult(
                    removedSongIDs: removedSongIDs,
                    referencedSongs: referencedSongs,
                    summary: summary
                ),
                work
            )
        }
        recordWriteWork(work)
        return result
    }

    /// 按库内顺序(`ORDER BY rowid`)分批遍历 `sourceID` 下的整首 `Song`,每批上限为
    /// `min(max(1, batchSize), LibraryScale.maxMaterializedRows)`;`body` 返回 false 时提前停下。
    public func forEachSongBatchInSource(
        _ sourceID: String,
        batchSize: Int = 1_000,
        _ body: ([Song]) throws -> Bool
    ) throws {
        var next: Int64? = 0
        while let rowid = next {
            let page = try songBatch(inSource: sourceID, after: rowid, limit: batchSize)
            guard !page.songs.isEmpty, try autoreleasepool(invoking: { try body(page.songs) }) else { return }
            next = page.next
            if next != nil { LibraryCatalogWalks.pauseBetweenBatches() }
        }
    }

    /// 同样的顺序,一次只给一批:`sourceID` 下行号大于 `rowid` 的歌,至多 `limit` 首;`next` 是下一批从哪儿接,nil 是没有了。
    /// 两批之间要等别的事(写入落库、在后台歇一会儿)的那种用。
    public func songBatch(
        inSource sourceID: String, after rowid: Int64, limit: Int
    ) throws -> (songs: [Song], next: Int64?) {
        let limit = min(max(1, limit), LibraryScale.maxMaterializedRows)
        var batch: [Song] = []
        var last = rowid
        try autoreleasepool { try reader.read { db in
            guard let sourceKey = try Int64.fetchOne(
                db,
                sql: "SELECT key FROM source WHERE id = ?",
                arguments: [sourceID]
            ) else { return }
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(LibraryCatalogSongCodec.selectColumns) \(LibraryCatalogSongCodec.selectFrom)
                    WHERE song.sourceKey = ? AND song.rowid > ? ORDER BY song.rowid LIMIT ?
                    """,
                arguments: [sourceKey, rowid, limit]
            )
            while let row = try rows.next() {
                last = row[LibraryCatalogSongCodec.Column.rowid]
                batch.append(try LibraryCatalogSongCodec.decode(row))
            }
        } }
        return (batch, batch.count < limit ? nil : last)
    }
}

public struct LibraryCatalogNonMusicClassificationSnapshot: Sendable {
    // crash-pattern: allow song-id-collection-property 后台目录分类刷新临时集合(非音乐可见条目)
    public let spokenOnlyIDs: Set<String>
    // crash-pattern: allow song-id-collection-property 后台目录播客分类刷新临时集合
    public let podcastOnlyIDs: Set<String>
    // crash-pattern: allow song-id-collection-property 后台目录环境音刷新临时集合
    public let ambientIDs: Set<String>
    // crash-pattern: allow song-id-collection-property 后台刷新临时集合(标成「其他」的文件夹里的歌)
    public let folderOnlyIDs: Set<String>
    public let musicVideoCount: Int
    public let spokenWordBookCount: Int
    public let spokenWordChapterCount: Int
    public let podcastShowCount: Int
}

public struct LibraryCatalogCountsOverview: Sendable, Equatable {
    public var musicCount = 0
    public var visibleSongCount = 0
    public var albumCount = 0
    public var artistCount = 0
    public var genreCount = 0
    public var ambientCount = 0
    public var podcastEpisodeCount = 0
    public var podcastShowCount = 0
    public var spokenWordBookCount = 0
    public var spokenWordChapterCount = 0
    public var musicVideoCount = 0
    public var visibleCountBySource: [String: Int] = [:]
    /// 每个启用的音乐源里的有声书本数与章数。停用的源不归书（见 `rebuildBooks`），没有这一项。
    public var spokenWordCountsBySource: [String: LibraryCatalogSpokenWordSourceCounts] = [:]
    public var hasPlayableVisibleSong = false

    public init() {}
}

/// 一个音乐源里的有声书本数与章数，口径同 `spokenWordBookCount` / `spokenWordChapterCount`：
/// 带内嵌章节的文件按章节数算。
public struct LibraryCatalogSpokenWordSourceCounts: Sendable, Equatable {
    public var books: Int
    public var chapters: Int

    public init(books: Int = 0, chapters: Int = 0) {
        self.books = books
        self.chapters = chapters
    }
}

extension LibraryCatalog {
    /// 可见(或全部)专辑数量,与 `albumKeys(visibleOnly:).count` 口径一致,不排序、不物化键数组。
    public func albumCount(visibleOnly: Bool = true) throws -> Int {
        try reader.read { db in try Self.albumCount(visibleOnly: visibleOnly, in: db) }
    }

    static func albumCount(visibleOnly: Bool = true, in db: Database) throws -> Int {
        let splits = visibleOnly ? try visibleSplitsLibrary(in: db) : false
        let filter = splits
            ? """
              WHERE +album.key IN (SELECT albumKey FROM albumSourceStat
                  WHERE kind = 0 AND sourceKey IN (\(enabledSourcesSQL)))
              """
            : ""
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM album \(filter)") ?? 0
    }

    /// 可见(或全部)曲目艺人数量,与 `artistKeys(visibleOnly:).count` 口径一致,不排序、不物化键数组。
    public func artistCount(visibleOnly: Bool = true) throws -> Int {
        try reader.read { db in try Self.artistCount(visibleOnly: visibleOnly, in: db) }
    }

    static func artistCount(visibleOnly: Bool = true, in db: Database) throws -> Int {
        let splits = visibleOnly ? try visibleSplitsLibrary(in: db) : false
        let filter = splits
            ? """
              WHERE +artist.key IN (SELECT artistRef FROM artistSourceStat
                  WHERE kind = 0 AND sourceKey IN (\(enabledSourcesSQL)))
              """
            : ""
        return try Int.fetchOne(db, sql: "SELECT count(*) FROM artist \(filter)") ?? 0
    }

    /// 可见音乐流派数量,与 `genres().count` 口径一致,不跑代表歌曲子查询、不物化数组。
    public func genreCount() throws -> Int {
        try reader.read { db in try Self.genreCount(in: db) }
    }

    static func genreCount(in db: Database) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT count(DISTINCT n.genreID)
            FROM songGenre g JOIN genreName n ON n.ref = g.genreRef JOIN song s ON s.rowid = g.songRowid
            WHERE s.kind = 0 AND s.sourceKey IN (\(enabledSourcesSQL))
            """) ?? 0
    }

    static func spokenWordTotals(
        in db: Database,
        memoLock: OSAllocatedUnfairLock<SpokenWordTotalsMemo?>
    ) throws -> (books: Int, chapters: Int) {
        let canMemoize = try metaValue(MetaKey.groupingRebuildPhase, in: db) == nil
        let rev = try revision(in: db)
        let groupGen = try metaValue(MetaKey.groupingGeneration, in: db).flatMap(Int64.init) ?? 0
        let enabledKeys = try Int64.fetchAll(db, sql: "SELECT key FROM source WHERE enabled = 1 ORDER BY key")
        if canMemoize, let cached = memoLock.withLock({ $0 }),
           cached.revision == rev, cached.groupingGeneration == groupGen, cached.enabledSources == enabledKeys {
            return (cached.books, cached.chapters)
        }
        let (sql, arguments) = try LibrarySongScope(kinds: [.spokenWord]).whereClause(in: db)
        let books = try Int.fetchOne(
            db,
            sql: """
                SELECT count(DISTINCT b.bookID) FROM song s JOIN songBook b ON b.songRowid = s.rowid
                WHERE \(sql) AND b.kind = \(LibraryCatalogContentKind.spokenWord.rawValue) AND b.bookID IS NOT NULL
                """,
            arguments: arguments
        ) ?? 0
        var chapters = try Int.fetchOne(db, sql: "SELECT count(*) FROM song s WHERE \(sql)", arguments: arguments) ?? 0
        let rows = try Row.fetchCursor(
            db, sql: "SELECT s.extra FROM song s WHERE \(sql) AND s.extra IS NOT NULL", arguments: arguments
        )
        while let row = try rows.next() {
            let embedded = try row.withUnsafeData(atIndex: 0) { buffer -> Int? in
                guard let buffer, !buffer.isEmpty else { return nil }
                var extra = ExtraReader(Data(buffer))
                return try LibraryCatalogSongCodec.decodeEmbeddedChapterCount(&extra)
            }
            chapters += SpokenWordChapterTally.chapters(embeddedChapterCount: embedded) - 1
        }
        if canMemoize {
            let memo = SpokenWordTotalsMemo(
                revision: rev, groupingGeneration: groupGen, enabledSources: enabledKeys,
                books: books, chapters: chapters
            )
            memoLock.withLock { $0 = memo }
        }
        return (books, chapters)
    }

    /// 按音乐源分的有声书本数与章数，口径同 `spokenWordTotals`，只数启用的源。
    static func spokenWordCountsBySource(in db: Database) throws -> [String: LibraryCatalogSpokenWordSourceCounts] {
        let (sql, arguments) = try LibrarySongScope(kinds: [.spokenWord]).whereClause(in: db)
        var result: [String: LibraryCatalogSpokenWordSourceCounts] = [:]
        let books = try Row.fetchCursor(
            db,
            sql: """
                SELECT src.id, count(DISTINCT b.bookID) FROM song s
                JOIN source src ON src.key = s.sourceKey
                JOIN songBook b ON b.songRowid = s.rowid
                WHERE \(sql) AND b.kind = \(LibraryCatalogContentKind.spokenWord.rawValue) AND b.bookID IS NOT NULL
                GROUP BY s.sourceKey
                """,
            arguments: arguments
        )
        while let row = try books.next() {
            result[row[0], default: LibraryCatalogSpokenWordSourceCounts()].books = row[1]
        }
        let chapters = try Row.fetchCursor(
            db,
            sql: "SELECT src.id, count(*) FROM song s JOIN source src ON src.key = s.sourceKey WHERE \(sql) GROUP BY s.sourceKey",
            arguments: arguments
        )
        while let row = try chapters.next() {
            result[row[0], default: LibraryCatalogSpokenWordSourceCounts()].chapters = row[1]
        }
        let embedded = try Row.fetchCursor(
            db,
            sql: "SELECT src.id, s.extra FROM song s JOIN source src ON src.key = s.sourceKey WHERE \(sql) AND s.extra IS NOT NULL",
            arguments: arguments
        )
        while let row = try embedded.next() {
            let sourceID: String = row[0]
            let count = try row.withUnsafeData(atIndex: 1) { buffer -> Int? in
                guard let buffer, !buffer.isEmpty else { return nil }
                var extra = ExtraReader(Data(buffer))
                return try LibraryCatalogSongCodec.decodeEmbeddedChapterCount(&extra)
            }
            result[sourceID, default: LibraryCatalogSpokenWordSourceCounts()].chapters +=
                SpokenWordChapterTally.chapters(embeddedChapterCount: count) - 1
        }
        return result
    }

    /// 单条读连接内一次性读取资料库入口所需的全部计数,避免多次借还读连接与整库键数组物化。
    public func countsOverview() throws -> LibraryCatalogCountsOverview {
        try reader.read { db in
            func countSongs(_ scope: LibrarySongScope) throws -> Int {
                let (sql, args) = try scope.whereClause(in: db)
                return try Int.fetchOne(db, sql: "SELECT count(*) FROM song s WHERE \(sql)", arguments: args) ?? 0
            }
            var overview = LibraryCatalogCountsOverview()
            overview.musicCount = try countSongs(.visibleMusic)
            overview.visibleSongCount = try countSongs(.visible)
            overview.albumCount = try Self.albumCount(visibleOnly: true, in: db)
            overview.artistCount = try Self.artistCount(visibleOnly: true, in: db)
            overview.genreCount = try Self.genreCount(in: db)
            overview.ambientCount = try countSongs(LibrarySongScope(kinds: [.ambient]))
            overview.podcastEpisodeCount = try countSongs(LibrarySongScope(kinds: [.podcast]))
            overview.podcastShowCount = try Self.podcastShowCount(in: db)
            (overview.spokenWordBookCount, overview.spokenWordChapterCount) = try Self.spokenWordTotals(
                in: db, memoLock: spokenWordTotalsMemo
            )
            overview.spokenWordCountsBySource = try Self.spokenWordCountsBySource(in: db)
            overview.musicVideoCount = try Self.musicVideoSongCount(in: db)
            let (visSQL, visArgs) = try LibrarySongScope(includesExcluded: true).whereClause(in: db)
            let sourceCursor = try Row.fetchCursor(
                db,
                sql: "SELECT source.id, count(*) FROM song s JOIN source ON source.key = s.sourceKey WHERE \(visSQL) GROUP BY s.sourceKey",
                arguments: visArgs
            )
            while let row = try sourceCursor.next() {
                overview.visibleCountBySource[row[0]] = row[1]
            }
            for hidden in try Self.excludedSongCounts(matching: visSQL, arguments: visArgs, in: db) where hidden.matching > 0 {
                let shown = (overview.visibleCountBySource[hidden.sourceID] ?? 0) - hidden.matching
                overview.visibleCountBySource[hidden.sourceID] = shown > 0 ? shown : nil
            }
            let (playSQL, playArgs) = try LibrarySongScope(playableOnly: true).whereClause(in: db)
            overview.hasPlayableVisibleSong = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM song s WHERE \(playSQL))", arguments: playArgs
            ) ?? false
            return overview
        }
    }

    /// 单条读连接内单趟扫描非音乐可见条目与分类统计,供 `MusicLibrary.refreshClassificationAndCountsFromTheCatalog` 使用。
    public func nonMusicClassificationSnapshot() throws -> LibraryCatalogNonMusicClassificationSnapshot {
        try reader.read { db in
            let (sql, args) = try LibrarySongScope(kinds: [.spokenWord, .podcast, .ambient, .folderOnly]).whereClause(in: db)
            var spokenOnly = Set<String>()
            var podcastOnly = Set<String>()
            var ambient = Set<String>()
            var folderOnly = Set<String>()
            let cursor = try Row.fetchCursor(db, sql: "SELECT s.kind, s.id FROM song s WHERE \(sql)", arguments: args)
            while let row = try cursor.next() {
                let kindRaw: Int = row[0]
                let id: String = row[1]
                switch LibraryCatalogContentKind(rawValue: kindRaw) {
                case .spokenWord: spokenOnly.insert(id)
                case .podcast: podcastOnly.insert(id)
                case .ambient: ambient.insert(id)
                case .folderOnly: folderOnly.insert(id)
                default: break
                }
            }
            let totals = try Self.spokenWordTotals(in: db, memoLock: spokenWordTotalsMemo)
            return LibraryCatalogNonMusicClassificationSnapshot(
                spokenOnlyIDs: spokenOnly,
                podcastOnlyIDs: podcastOnly,
                ambientIDs: ambient,
                folderOnlyIDs: folderOnly,
                musicVideoCount: try Self.musicVideoSongCount(in: db),
                spokenWordBookCount: totals.books,
                spokenWordChapterCount: totals.chapters,
                podcastShowCount: try Self.podcastShowCount(in: db)
            )
        }
    }
}
