import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 每个源的总数与可播放数走覆盖索引 `song_source_flags`(sourceKey, flags):语句只用这两列,不碰歌曲表
/// (真机启动时主线程上约 1 s)。这里测:计数语句的执行计划用它、答案与不用索引的整表统计一致(含停用源、不可播放的行、多个源)、
/// 旧目录由后台补建且打开时不建。抓语句用的慢语句日志是进程里共用的设置,所以串行跑、用完卸掉。
@Suite("Library catalog per-source count covering index", .serialized)
struct LibraryCatalogSourceCountIndexTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    static let index = "song_source_flags"

    static func indexNames(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }
    }

    /// 几个源、一部分行不可播放(清掉可播放位)、一个源停用。
    static func makeFixture(seed: UInt64) throws -> LibraryCatalogSortParityTests.Fixture {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: seed, count: 160)
        try fixture.temporary.catalog.pool.write { db in
            try db.execute(sql: "UPDATE song SET flags = flags & ~\(LibraryCatalogSongFlags.playable) WHERE rowid % 3 = 0")
            try db.execute(sql: "UPDATE source SET enabled = 0 WHERE key IN (SELECT key FROM source ORDER BY key LIMIT 1)")
        }
        return fixture
    }

    /// 与语句同义、不经过连接池读连接的整表统计(逐行在 Swift 里数)。
    static func expectedCounts(_ catalog: LibraryCatalog) throws -> [String: LibrarySourceSongCounts] {
        try catalog.pool.read { db in
            let disabled = try Set(String.fetchAll(db, sql: "SELECT id FROM source WHERE enabled = 0"))
            var result: [String: LibrarySourceSongCounts] = [:]
            let rows = try Row.fetchAll(db, sql: """
                SELECT source.id AS id, (+s.flags & \(LibraryCatalogSongFlags.playable)) != 0 AS playable
                FROM song s JOIN source ON source.key = +s.sourceKey
                """)
            for row in rows {
                let id: String = row["id"]
                let playable: Bool = row["playable"]
                var entry = result[id] ?? LibrarySourceSongCounts(total: 0, playable: 0)
                entry.total += 1
                if playable, !disabled.contains(id) { entry.playable += 1 }
                result[id] = entry
            }
            return result
        }
    }

    /// 打开一份带慢语句日志的句柄,跑一次统计,返回那条语句的执行计划。
    static func countPlan(path: String) throws -> String {
        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        let traced = try LibraryCatalog(path: path)
        defer { traced.close() }
        _ = try traced.songAndPlayableCountsBySource()
        let counting = try #require(statements.all.first { $0.contains("GROUP BY s.sourceKey") })
        let placeholders = counting.filter { $0 == "?" }.count
        let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
        return try traced.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(counting)", arguments: arguments)
                .map { row -> String in row["detail"] }.joined(separator: " | ")
        }
    }

    @Test("The per-source count reads the covering index once it exists, and gives the same answer without it")
    func planUsesTheCoveringIndex() throws {
        let fixture = try Self.makeFixture(seed: 961)
        let catalog = fixture.temporary.catalog
        #expect(try Self.indexNames(catalog).contains(Self.index), "a new catalog builds it with the other deferred indexes")
        let expected = try Self.expectedCounts(catalog)
        #expect(expected.count > 1, "several sources")
        #expect(expected.values.contains { $0.playable < $0.total }, "unplayable rows and a disabled source")
        #expect(try catalog.songAndPlayableCountsBySource() == expected)

        let withIndex = try Self.countPlan(path: fixture.temporary.path)
        #expect(withIndex.contains("USING COVERING INDEX song_source_flags"), "plan: \(withIndex)")

        try catalog.pool.write { db in try db.execute(sql: "DROP INDEX song_source_flags") }
        #expect(try catalog.songAndPlayableCountsBySource() == expected, "without the index the answer is the same")
        let without = try Self.countPlan(path: fixture.temporary.path)
        #expect(!without.contains("song_source_flags"), "plan: \(without)")
    }

    @Test("An existing catalog without the index is not built at open; the background builder adds it")
    func backgroundBuilderAddsIt() throws {
        let fixture = try Self.makeFixture(seed: 962)
        let expected = try Self.expectedCounts(fixture.temporary.catalog)
        try fixture.temporary.catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX song_source_flags")
            try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.sortIndexesPending, in: db)
        }
        fixture.temporary.catalog.close()

        let reopened = try LibraryCatalog(path: fixture.temporary.path)
        defer { reopened.close() }
        #expect(try !Self.indexNames(reopened).contains(Self.index), "opening does not build it")
        #expect(try Self.indexNames(reopened).contains("song_source"), "the plain source index stays")
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.songAndPlayableCountsBySource() == expected)

        var built: [String] = []
        #expect(try reopened.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == [Self.index])
        #expect(try Self.indexNames(reopened).contains(Self.index))
        #expect(try !reopened.hasPendingSortIndexes())
        #expect(try reopened.songAndPlayableCountsBySource() == expected)
    }

    @Test("Both plain background indexes are left to the background after a bulk-load reopen")
    func openAfterBulkLoadLeavesThemPending() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.pool.write { db in
            try LibraryCatalogSchema.dropDeferredIndexes(db)
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.sortIndexesDeferred, "1", in: db)
        }
        temporary.catalog.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        defer { reopened.close() }
        let names = try Self.indexNames(reopened)
        #expect(names.isDisjoint(with: ["song_source_flags", "song_mv"]))
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        #expect(try Self.indexNames(reopened).isSuperset(of: ["song_source_flags", "song_mv"]))
        #expect(try !reopened.hasPendingSortIndexes())
    }
}
