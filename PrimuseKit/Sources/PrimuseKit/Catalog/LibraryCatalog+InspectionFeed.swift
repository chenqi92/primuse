import Foundation
import GRDB

// 「哪几首又要看一遍」:歌改没改过有变更流水(`catalogChange`),逐首的账(`songMaintenance`)以前改了没有痕迹,
// 补读只好每次启动把整库连账走一遍才知道还剩几首。这里给账也记一条流水,只记会让一首没事的歌重新有事的改动:
// 平常读标签只会让事情了结,一条都不多写。流水由触发器写,旧版 App 打开这个文件时照样记。

extension LibraryCatalogMaintenanceFlags {
    /// 去掉它,没事的一首可能又要读:`MetadataBackfillEligibilityPolicy.reasons` 靠它们认「读过了」。
    /// 那边多读一位,这里要跟着加(补读的测试把每一位都翻一遍核对)。
    public static let reopensWhenCleared: Self = [
        .titleChecked, .albumArtistChecked, .artistChecked, .artworkGivenUp, .incomplete,
    ]
    /// 置上它,没事的一首就算有事:又要读了,或者要在标签检查里列出来。
    public static let reopensWhenSet: Self = [.failed, .sourceIssue, .incomplete, .albumArtistUnconfirmed]
}

/// 两条流水上的一个位置。`epoch` 变了(重新导入、换过目录文件、触发器换过),旧位置作废。
public struct LibraryCatalogInspectionCursor: Codable, Sendable, Equatable {
    public let epoch: String
    /// `catalogChange` 发到了几号。
    public let songs: Int64
    /// `maintenanceChange` 发到了几号。
    public let reopened: Int64

    public init(epoch: String, songs: Int64, reopened: Int64) {
        self.epoch = epoch
        self.songs = songs
        self.reopened = reopened
    }

    /// 同一条流水上,比 `other` 靠后。
    public func isAhead(of other: Self) -> Bool {
        epoch == other.epoch && songs >= other.songs && reopened >= other.reopened && self != other
    }
}

/// 从一份账接着看要读哪些行:要看的源记在账上的、之后改过的(不分源)、调用方点名的,都在 `coveredThrough` 之前;再往后的整段读。
public struct LibraryInspectionPlan: Sendable, Equatable {
    /// 从小到大,不重复。
    public let rowids: [Int32]
    public let coveredThrough: Int32
    /// 这些行是照到哪个位置为止列的。行随后才读,所以读完可以拿它当新账的位置。
    public let cursor: LibraryCatalogInspectionCursor
}

extension LibraryCatalog {
    static let inspectionFeedMetaKey = "inspection.feed"
    static let inspectionLedgerMetaKey = "inspection.ledger"
    /// 流水最多留这么多条;落后得更多就从头看一遍。
    static let inspectionFeedLimit: Int64 = 50_000

    /// 三个触发器。名字带着掩码:掩码改了名字就不同,旧的拆掉重建。
    static var inspectionTriggers: [(name: String, sql: String)] {
        let set = LibraryCatalogMaintenanceFlags.reopensWhenSet.rawValue
        let cleared = LibraryCatalogMaintenanceFlags.reopensWhenCleared.rawValue
        func trigger(_ kind: String, on event: String, when condition: String, _ row: String) -> (name: String, sql: String) {
            let name = "maintenanceChange_\(kind)_1_\(set)_\(cleared)"
            return (name, """
                CREATE TRIGGER \(name) AFTER \(event) ON songMaintenance WHEN \(condition)
                BEGIN INSERT INTO maintenanceChange (songID) VALUES (\(row).songID); END
                """)
        }
        return [
            trigger("insert", on: "INSERT", when: "(NEW.flags & \(set)) != 0", "NEW"),
            trigger("update", on: "UPDATE OF flags", when: """
                (NEW.flags & ~OLD.flags & \(set)) != 0 OR (OLD.flags & ~NEW.flags & \(cleared)) != 0
                """, "NEW"),
            trigger("delete", on: "DELETE", when: "(OLD.flags & \(cleared)) != 0", "OLD"),
        ]
    }

    /// 打开目录时补上流水表与触发器。放在迁移器之外(同专辑版本列):旧版打开这个文件时没有它不认识的迁移记录。
    static func ensureInspectionFeed(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS maintenanceChange (seq INTEGER PRIMARY KEY AUTOINCREMENT, songID TEXT NOT NULL)
            """)
        let triggers = inspectionTriggers
        let wanted = Set(triggers.map(\.name))
        let existing = try Set(String.fetchAll(
            db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name GLOB 'maintenanceChange_*'"
        ))
        guard existing != wanted else { return }
        for name in existing { try db.execute(sql: "DROP TRIGGER \(name)") }
        for trigger in triggers { try db.execute(sql: trigger.sql) }
        // 换上之前那一段没有记,或者照别的掩码记的:以前记下的位置一律作废。
        try setMeta(inspectionFeedMetaKey, UUID().uuidString, in: db)
    }

    /// 改过账之后剪掉最旧的那部分(按主键范围删,没有要剪的时候几乎不花时间)。
    static func trimInspectionFeed(in db: Database) throws {
        try db.execute(
            sql: "DELETE FROM maintenanceChange WHERE seq <= (SELECT max(seq) FROM maintenanceChange) - ?",
            arguments: [inspectionFeedLimit]
        )
    }

    // MARK: - Reads

    /// 现在的位置。导入还没做完时为 nil。先取位置再读行:取完之后改的,要么读行时就看到了,要么下一次由流水点名。
    public func inspectionCursor() throws -> LibraryCatalogInspectionCursor? {
        let fileStamp = fileStamp()
        return try pool.read { db in try Self.inspectionCursor(fileStamp: fileStamp, in: db) }
    }

    /// 从 `ledger` 接着看要读哪些行。账上的行只列 `sourceIDs` 那几个源的;`ids`:调用方点名也要看的(改了还没写进目录的)。
    /// 接不上时为 nil,从头看一遍:换过目录文件、重新导入过、流水剪过头,或者要读的超过 `limit` 行。
    public func inspectionPlan(
        from ledger: LibraryInspectionLedger, ofSources sourceIDs: Set<String>, including ids: [String] = [],
        limit: Int = LibraryInspectionLedger.maximumRows
    ) throws -> LibraryInspectionPlan? {
        let fileStamp = fileStamp()
        let covered = Int64(ledger.coveredThrough)
        // 位置、流水的头尾、改过的行都在同一个读事务里看,中间不会又提交一笔。
        return try pool.read { db in
            guard let cursor = try Self.inspectionCursor(fileStamp: fileStamp, in: db), cursor.epoch == ledger.cursor.epoch,
                  try Self.feed("catalogChange", isWholeAfter: ledger.cursor.songs, through: cursor.songs, in: db),
                  try Self.feed("maintenanceChange", isWholeAfter: ledger.cursor.reopened, through: cursor.reopened, in: db)
            else { return nil }
            // 多取一行:刚好取满分不出后面还有没有,截掉的那些以后就再也没有人点名了。
            let changed = try Int64.fetchAll(
                db,
                sql: """
                    SELECT songRowid FROM catalogChange WHERE seq > ? AND songRowid <= ?
                    UNION
                    SELECT s.rowid FROM maintenanceChange c CROSS JOIN song s ON s.id = c.songID
                    WHERE c.seq > ? AND s.rowid <= ?
                    LIMIT ?
                    """,
                arguments: [ledger.cursor.songs, covered, ledger.cursor.reopened, covered, limit + 1]
            )
            guard changed.count <= limit else { return nil }
            var rowids: [Int32] = []
            for (sourceID, source) in ledger.sources where sourceIDs.contains(sourceID) { rowids += source.rowids }
            for rowid in changed { rowids.append(try Self.rowid32(rowid)) }
            for chunk in Self.chunks(of: ids) {
                let named = try Int64.fetchAll(
                    db, sql: "SELECT rowid FROM song WHERE id IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                for rowid in named where rowid <= covered { rowids.append(try Self.rowid32(rowid)) }
            }
            rowids.sort()
            // 同一行可能既在账上又改过又被点名:只读一次。
            var unique: [Int32] = []
            unique.reserveCapacity(rowids.count)
            for rowid in rowids where unique.last != rowid { unique.append(rowid) }
            guard unique.count <= limit else { return nil }
            return LibraryInspectionPlan(rowids: unique, coveredThrough: ledger.coveredThrough, cursor: cursor)
        }
    }

    private static func inspectionCursor(fileStamp: String, in db: Database) throws -> LibraryCatalogInspectionCursor? {
        guard let epoch = try changeEpoch(fileStamp: fileStamp, in: db),
              let feed = try metaValue(inspectionFeedMetaKey, in: db) else { return nil }
        return LibraryCatalogInspectionCursor(
            epoch: "\(epoch)|\(feed)",
            songs: try lastIssuedSequence(of: "catalogChange", in: db),
            reopened: try lastIssuedSequence(of: "maintenanceChange", in: db)
        )
    }

    /// 自增号发到了几。不看表里最大的那一条:导入会把流水清空,号却接着往下发,照表里算第一笔改动就接不上了。
    private static func lastIssuedSequence(of table: String, in db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name = ?", arguments: [table]) ?? 0
    }

    /// `seen` 之后到 `last` 的流水是不是一条不少地还在。
    private static func feed(_ table: String, isWholeAfter seen: Int64, through last: Int64, in db: Database) throws -> Bool {
        guard seen < last else { return seen == last }
        guard let first = try Int64.fetchOne(db, sql: "SELECT min(seq) FROM \(table)") else { return false }
        return first <= seen + 1
    }

    // MARK: - Ledger

    /// 存着的那份账;没存过、认不出来时为 nil。
    public func inspectionLedger() throws -> LibraryInspectionLedger? {
        guard let text = try pool.read({ db in try Self.metaValue(Self.inspectionLedgerMetaKey, in: db) }) else { return nil }
        return try? JSONDecoder().decode(LibraryInspectionLedger.self, from: Data(text.utf8))
    }

    /// 与它说的那些行存在同一个文件里:断电回滚时不会比数据新。
    public func saveInspectionLedger(_ ledger: LibraryInspectionLedger) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(ledger), as: UTF8.self)
        try pool.write { db in try Self.setMeta(Self.inspectionLedgerMetaKey, text, in: db) }
    }
}
