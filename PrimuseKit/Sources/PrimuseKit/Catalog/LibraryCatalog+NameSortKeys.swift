import Foundation
import GRDB

/// 专辑墙、艺人墙的排序改成「存下来的二进制键 + 无排序规则的索引」(K4 第二步,算法见 `LibrarySortKey`)。
///
/// 为什么:`album_title` / `artist_name` 按系统的 `localizedCompare` 建,系统的比较对个别字符串自相矛盾,索引会内部不一致
/// (真机 37 万首、8.7 万张专辑的库里被隔离了),隔离之后墙的键列表是一次 8.7 万行的整表排序,约 2 秒,扫描期间每分钟
/// 约四次,每次占着连接池里两条读连接中的一条。键列(`album.titleSortKey`、`artist.nameSortKey`)是 BLOB,
/// 索引 `album_k_title` / `artist_k_name` 只比字节:没有系统的比较参与,不会不一致,也不用拆、验证、隔离、重验,墙的键列表又是一次索引走读。
///
/// 一张表(专辑、艺人)的一生,状态记在 `catalogMeta`(`nameSortKeys.<表>.…`):
/// - 加列:`ALTER TABLE … ADD COLUMN`(无默认值,旧行为 NULL),打开时做、几乎不花时间,放在迁移器之外,见 `ensureNameSortKeys`。
/// - 补键(后台,空闲维护里跟补建索引同一条路):按键从小到大每批 500 行一个写事务,游标记在 meta 里,被杀后从游标接着做。
///   补完一遍、确认没有 NULL 行,同一个事务里建 `*_k_*` 索引、记「keyed」、拆旧的本地化索引:要么整个发生要么没发生。
///   没切换之前,墙照旧按本地化比较排(旧索引在就走旧索引,不在就整表排)。
/// - 切换之后:墙的查询读一次 meta,走键的 `ORDER BY`。新写的行总是带着键(`LibraryCatalogAlbumArtistMaintenance`)。
/// - 降级后旧版写的行键为 NULL(旧版的 INSERT 不带这一列);旧版改名字时触发器把键清成 NULL(旧版不认识键列,却照样执行触发器)。
///   部分索引 `*_k_missing` 只收键为 NULL 的行,所以「有没有这样的行」是一次索引探测;有就按它补(几行几毫秒);
///   多到 `nameKeyStragglerLimit` 以上,退回旧路(清掉「keyed」),补完再切换:NULL 排在最前面,不退的话列表前面会混进一大批位置不对的行。
/// - 系统升级让转写数据变了(`LibrarySortKey.generation` 变了):键过时但仍然一致,墙还走键;后台按游标把所有行的键重算一遍。
extension LibraryCatalog {
    /// 墙上排序用的两张表。
    enum NameKeyTable: String, CaseIterable {
        case album, artist

        var keyColumn: String { self == .album ? "titleSortKey" : "nameSortKey" }
        var textColumn: String { self == .album ? "title" : "name" }
        /// 旧的本地化索引(切换时拆掉;降级后旧版可能又建回来,打开时、身份变了、写入失败自愈时碰到也拆)。
        var legacyIndex: String { self == .album ? "album_title" : "artist_name" }
        var keyedIndex: String { self == .album ? "album_k_title" : "artist_k_name" }
        var missingIndex: String { self == .album ? "album_k_missing" : "artist_k_missing" }
        /// 键相同按首次出现的先后:与内存里「键稳定排序」一致。
        var keyedOrder: String { self == .album ? "titleSortKey, firstRowid" : "nameSortKey, firstRowid, firstOrdinal" }
        var legacyOrder: String {
            let collation = LibraryCatalogSchema.localizedCollation
            return self == .album
                ? "title COLLATE \(collation), firstRowid"
                : "name COLLATE \(collation), firstRowid, firstOrdinal"
        }

        var keyedIndexSQL: String {
            switch self {
            case .album: "CREATE INDEX IF NOT EXISTS album_k_title ON album(titleSortKey, firstRowid)"
            case .artist: "CREATE INDEX IF NOT EXISTS artist_k_name ON artist(nameSortKey, firstRowid, firstOrdinal)"
            }
        }

        /// 只收键为 NULL 的行的部分索引:探测「有没有没补的行」、按它取没补的行都不用扫表。
        var missingIndexSQL: String {
            "CREATE INDEX IF NOT EXISTS \(missingIndex) ON \(rawValue)(\(keyColumn)) WHERE \(keyColumn) IS NULL"
        }

        /// 名字被改而键没跟着变(只有旧版会这样写)就把键清成 NULL,留给后台补。纯 SQL,旧版打开这个文件时同样执行。
        var staleTriggerSQL: String {
            """
            CREATE TRIGGER IF NOT EXISTS \(rawValue)_k_stale AFTER UPDATE OF \(textColumn) ON \(rawValue)
            WHEN NEW.\(textColumn) IS NOT OLD.\(textColumn) AND NEW.\(keyColumn) IS OLD.\(keyColumn)
            BEGIN UPDATE \(rawValue) SET \(keyColumn) = NULL WHERE key = NEW.key; END
            """
        }

        var stateKey: String { "nameSortKeys.\(rawValue).state" }
        var generationKey: String { "nameSortKeys.\(rawValue).generation" }
        var cursorKey: String { "nameSortKeys.\(rawValue).cursor" }
    }

    /// 一轮补键里一次切换的记录,给日志。
    public struct NameSortKeySwitch: Sendable, Equatable {
        public let table: String
        public let milliseconds: Double
    }

    /// 键为 NULL 的行多到这个数就退回旧路,补完再切换。
    static let nameKeyStragglerLimit = 2_000

    private enum NameKeyWork {
        /// 按键从 `after` 往后把所有行的键算一遍(补键、或过时重算)。
        case pass(after: Int64)
        /// 只补键为 NULL 的行(切换之后旧版写进来的)。
        case repairNulls
        /// NULL 的行太多:退回旧路再整遍补。
        case demote
    }

    private enum NameKeyStep {
        case idle, progress, notNow
        case switched(Double)
    }

    // MARK: - 打开时

    /// 打开时在写事务里做的事(与目录大小无关):补上键列与触发器;表里一行都没有的(新建的目录)当场切换,没有要补的;
    /// 已经切换的目录里碰到旧的本地化索引(降级到旧版又升回来)就拆。已有数据的目录只是记成待补,补键在后台。
    static func ensureNameSortKeys(in db: Database) throws {
        for table in NameKeyTable.allCases {
            if try !db.columns(in: table.rawValue).contains(where: { $0.name == table.keyColumn }) {
                try db.execute(sql: "ALTER TABLE \(table.rawValue) ADD COLUMN \(table.keyColumn) BLOB")
            }
            try db.execute(sql: table.staleTriggerSQL)
            if try metaValue(table.stateKey, in: db) == "keyed" {
                try db.execute(sql: "DROP INDEX IF EXISTS \(table.legacyIndex)")
            } else {
                let hasRows = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table.rawValue))") ?? true
                if !hasRows { try switchToKeyed(table, in: db) }
            }
        }
    }

    /// 切换:建键的索引与「缺键」的部分索引、拆旧索引、记「keyed」与这一代,同一个事务(调用方的写事务)。
    static func switchToKeyed(_ table: NameKeyTable, in db: Database) throws {
        try db.execute(sql: table.keyedIndexSQL)
        try db.execute(sql: table.missingIndexSQL)
        try db.execute(sql: "DROP INDEX IF EXISTS \(table.legacyIndex)")
        try setMeta(table.stateKey, "keyed", in: db)
        try setMeta(table.generationKey, LibrarySortKey.generation, in: db)
        try removeMeta(table.cursorKey, in: db)
    }

    /// 旧的本地化名字索引(`album_title`、`artist_name`)已经不在登记表里,但旧版建的目录里有、降级后旧版也会建回来:
    /// 它们同样是按系统比较建的,碰到就拆(身份变了、写入失败自愈时)。返回拆了几条。
    @discardableResult
    static func dropLegacyNameIndexes(in db: Database) throws -> Int {
        var dropped = 0
        for table in NameKeyTable.allCases {
            guard try indexExists(table.legacyIndex, in: db) else { continue }
            try db.execute(sql: "DROP INDEX IF EXISTS \(table.legacyIndex)")
            dropped += 1
        }
        return dropped
    }

    // MARK: - 查询用

    /// 这张表的墙现在走键吗。读 meta 失败当作没切换(旧路照样给出对的先后)。
    static func nameKeyRouteIsKeyed(_ table: NameKeyTable, in db: Database) -> Bool {
        (try? metaValue(table.stateKey, in: db)) == "keyed"
    }

    /// 专辑墙的 `ORDER BY`(每次读取在读事务里调一次)。
    static func albumWallOrder(_ db: Database) -> String {
        let table = NameKeyTable.album
        return nameKeyRouteIsKeyed(table, in: db) ? table.keyedOrder : table.legacyOrder
    }

    /// 艺人列表的 `ORDER BY`。
    static func artistWallOrder(_ db: Database) -> String {
        let table = NameKeyTable.artist
        return nameKeyRouteIsKeyed(table, in: db) ? table.keyedOrder : table.legacyOrder
    }

    // MARK: - 后台

    /// 还有没做完的补键、重算或补漏(空闲维护按它决定要不要再来一轮;并入 `hasPendingSortIndexes`)。
    func hasPendingNameSortKeyWork() throws -> Bool {
        try pool.read { db in
            try NameKeyTable.allCases.contains { try Self.nameKeyWork(for: $0, in: db) != nil }
        }
    }

    static func nameKeyMayRun(in db: Database) throws -> Bool {
        try metaValue(MetaKey.importState, in: db) != "running"
            && metaValue(MetaKey.groupingRebuildPhase, in: db) == nil
    }

    private static func nameKeyCursor(_ table: NameKeyTable, in db: Database) throws -> Int64 {
        guard let raw = try metaValue(table.cursorKey, in: db) else { return 0 }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        // 游标是按哪一代记的;这一代变了(系统升级)就从头来。
        guard parts.count == 2, parts[0] == LibrarySortKey.generation, let after = Int64(parts[1]) else { return 0 }
        return after
    }

    private static func nameKeyWork(for table: NameKeyTable, in db: Database) throws -> NameKeyWork? {
        guard try nameKeyMayRun(in: db) else { return nil }
        if try metaValue(table.stateKey, in: db) != "keyed" {
            return .pass(after: try nameKeyCursor(table, in: db))
        }
        if try metaValue(table.generationKey, in: db) != LibrarySortKey.generation {
            return .pass(after: try nameKeyCursor(table, in: db))
        }
        if try metaValue(table.cursorKey, in: db) != nil { return .pass(after: try nameKeyCursor(table, in: db)) }
        // 部分索引 `*_k_missing` 只收键为 NULL 的行:数到上限加一就停,不扫表。
        let missing = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM (
                SELECT 1 FROM \(table.rawValue) WHERE \(table.keyColumn) IS NULL LIMIT \(nameKeyStragglerLimit + 1))
            """) ?? 0
        if missing == 0 { return nil }
        return missing > nameKeyStragglerLimit ? .demote : .repairNulls
    }

    /// 补键、重算、补漏,每批 `batchSize` 行一个写事务,批与批之间问 `isCancelled`(让路了就返回 false,下一轮接着做)。
    /// 全做完返回 true(导入或整库重建还在跑时没有事可做,也返回 true:它们收尾后空闲维护会再来问)。`onSwitched` 在一张表切换(已提交)后调用,给日志。
    @discardableResult
    func runNameSortKeyWork(
        batchSize: Int = 500,
        isCancelled: () -> Bool = { false },
        onSwitched: (NameSortKeySwitch) throws -> Void = { _ in }
    ) throws -> Bool {
        for table in NameKeyTable.allCases {
            // 先在读连接上看有没有事:没有就不开写事务(空闲维护每一轮都会来问)。
            while try pool.read({ db in try Self.nameKeyWork(for: table, in: db) != nil }) {
                if isCancelled() { return false }
                let step = try pool.write { db in try Self.nameKeyStep(table, batchSize: batchSize, in: db) }
                switch step {
                case .notNow: return false
                case .switched(let milliseconds):
                    try onSwitched(NameSortKeySwitch(table: table.rawValue, milliseconds: milliseconds))
                case .idle, .progress: break
                }
            }
        }
        return true
    }

    private static func nameKeyStep(_ table: NameKeyTable, batchSize: Int, in db: Database) throws -> NameKeyStep {
        guard try nameKeyMayRun(in: db) else { return .notNow }
        guard let work = try nameKeyWork(for: table, in: db) else { return .idle }
        switch work {
        case .demote:
            // 退回旧路:墙又按本地化比较排,补完一遍再切换。
            try removeMeta(table.stateKey, in: db)
            try removeMeta(table.cursorKey, in: db)
            return .progress
        case .repairNulls:
            let rows = try Row.fetchAll(db, sql: """
                SELECT key, \(table.textColumn) FROM \(table.rawValue) WHERE \(table.keyColumn) IS NULL ORDER BY key LIMIT ?
                """, arguments: [batchSize])
            try writeKeys(rows, table, in: db)
            return .progress
        case .pass(let after):
            let rows = try Row.fetchAll(db, sql: """
                SELECT key, \(table.textColumn), \(table.keyColumn) FROM \(table.rawValue) WHERE key > ? ORDER BY key LIMIT ?
                """, arguments: [after, batchSize])
            guard let last = rows.last else { return try finishPass(table, in: db) }
            try writeKeys(rows, table, in: db)
            let cursor = "\(LibrarySortKey.generation)|\(last["key"] as Int64)"
            try setMeta(table.cursorKey, cursor, in: db)
            return .progress
        }
    }

    /// 一批行算键、键变了(或原来是 NULL)才写。
    private static func writeKeys(_ rows: [Row], _ table: NameKeyTable, in db: Database) throws {
        let update = try db.cachedStatement(sql: "UPDATE \(table.rawValue) SET \(table.keyColumn) = ? WHERE key = ?")
        for row in rows {
            let text: String = row[1]
            let key = LibrarySortKey.nameKey(for: text)
            if row.count > 2, let stored = row[2] as Data?, stored == key { continue }
            try update.execute(arguments: [key, row["key"] as Int64])
        }
    }

    /// 一遍走完:没切换的先确认没有 NULL 行(有:游标清掉从头再来),确认了就切换;已切换的记下这一代。
    private static func finishPass(_ table: NameKeyTable, in db: Database) throws -> NameKeyStep {
        if try metaValue(table.stateKey, in: db) == "keyed" {
            try setMeta(table.generationKey, LibrarySortKey.generation, in: db)
            try removeMeta(table.cursorKey, in: db)
            _ = try bumpRevision(in: db, discoveryRelevant: false, albumCreditRelevant: false)
            return .progress
        }
        let hasNull = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(table.rawValue) WHERE \(table.keyColumn) IS NULL)
            """) ?? true
        if hasNull {
            try removeMeta(table.cursorKey, in: db)
            return .progress
        }
        let startedAt = ProcessInfo.processInfo.systemUptime
        try switchToKeyed(table, in: db)
        // 墙的先后变了(本地化比较换成键):按修订号缓存的键列表作废。
        _ = try bumpRevision(in: db, discoveryRelevant: false, albumCreditRelevant: false)
        return .switched((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
    }
}
