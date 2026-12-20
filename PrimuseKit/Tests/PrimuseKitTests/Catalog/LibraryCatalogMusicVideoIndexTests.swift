import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// MV 计数走带 MV 位的部分索引(`song_mv`):不然启动时那一句要沿 `song_sort_dateAdded` 把整张歌曲表读一遍(真机 37 万首 3.5 s)。
/// 这里测:计数语句的执行计划用 `song_mv`、答案与整表扫描一致(含停用源、别的类别、标志翻转)、旧目录由后台补建且打开时不建。
/// 抓语句用的慢语句日志是进程里共用的设置,所以串行跑、用完卸掉。
@Suite("Library catalog music-video partial index", .serialized)
struct LibraryCatalogMusicVideoIndexTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    static let index = "song_mv"

    static func indexNames(_ catalog: LibraryCatalog) throws -> Set<String> {
        try catalog.pool.read { db in
            try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        }
    }

    /// 一部分歌立 MV 位,一部分歌改成别的类别,一个源停用:三种「不该算进去」的情形都有 MV 位的行。
    static func makeFixture(seed: UInt64) throws -> LibraryCatalogSortParityTests.Fixture {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: seed, count: 150)
        try fixture.temporary.catalog.pool.write { db in
            try db.execute(sql: "UPDATE song SET flags = flags | \(LibraryCatalogSongFlags.hasMusicVideo) WHERE rowid % 4 = 0")
            try db.execute(sql: "UPDATE song SET kind = \(LibraryCatalogContentKind.podcast.rawValue) WHERE rowid % 11 = 0")
            try db.execute(sql: "UPDATE source SET enabled = 0 WHERE key IN (SELECT key FROM source ORDER BY key LIMIT 1)")
        }
        return fixture
    }

    /// 不用任何索引的整表扫描(一元加号让优化器不碰索引),与 `visibleMusic` 范围加 MV 位同义。
    static func scannedCount(_ catalog: LibraryCatalog) throws -> Int {
        try catalog.pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT count(*) FROM song s
                WHERE +s.kind = \(LibraryCatalogContentKind.music.rawValue)
                  AND +s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)
                  AND +(s.flags & \(LibraryCatalogSongFlags.hasMusicVideo)) != 0
                """) ?? -1
        }
    }

    /// 打开一份带慢语句日志的句柄,跑一次 MV 计数,返回那条计数语句的执行计划。
    static func countPlan(path: String) throws -> String {
        try plan(path: path) { _ = try $0.musicVideoSongCount() }
    }

    /// 同上,看 `run` 发出的那条带 MV 位的语句。
    static func plan(path: String, _ run: (LibraryCatalog) throws -> Void) throws -> String {
        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        let traced = try LibraryCatalog(path: path)
        defer { traced.close() }
        try run(traced)
        let counting = try #require(statements.all.first { $0.contains("FROM song s") && $0.contains("s.flags &") })
        let placeholders = counting.filter { $0 == "?" }.count
        let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
        return try traced.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(counting)", arguments: arguments)
                .map { row -> String in row["detail"] }.joined(separator: " | ")
        }
    }

    @Test("The count statement searches the partial index once it exists, and scans the table without it")
    func planUsesThePartialIndex() throws {
        let fixture = try Self.makeFixture(seed: 951)
        let catalog = fixture.temporary.catalog
        #expect(try Self.indexNames(catalog).contains(Self.index), "a new catalog builds it with the other deferred indexes")
        let expected = try Self.scannedCount(catalog)
        #expect(expected > 0, "the fixture has flagged, visible music")
        #expect(try catalog.musicVideoSongCount() == expected)

        let withIndex = try Self.countPlan(path: fixture.temporary.path)
        #expect(withIndex.contains("USING INDEX song_mv"), "plan: \(withIndex)")

        try catalog.pool.write { db in try db.execute(sql: "DROP INDEX song_mv") }
        #expect(try catalog.musicVideoSongCount() == expected, "without the index the answer is the same")
        let without = try Self.countPlan(path: fixture.temporary.path)
        #expect(!without.contains("song_mv"), "plan: \(without)")
    }

    @Test("Listing the videos searches the partial index as well, and keeps library order")
    func listsUseThePartialIndex() throws {
        let fixture = try Self.makeFixture(seed: 954)
        let catalog = fixture.temporary.catalog
        let rowids = Array(try catalog.musicVideoRowList().rowids)
        #expect(rowids.count == (try Self.scannedCount(catalog)))
        #expect(rowids == rowids.sorted())
        let ids = try catalog.songs(rowids: rowids).map(\.id)
        #expect(try catalog.musicVideoCandidates().map(\.id) == ids)
        #expect(ids.count > 3)
        #expect(try catalog.firstMusicVideoIDs(limit: 3) == Array(ids.prefix(3)))
        #expect(try catalog.firstMusicVideoIDs(limit: ids.count + 1) == ids)
        #expect(try catalog.firstMusicVideoIDs(limit: 0).isEmpty)
        #expect(try catalog.firstMusicVideoIDs(limit: -1).isEmpty)
        for plan in [
            try Self.plan(path: fixture.temporary.path, { _ = try $0.musicVideoRowList() }),
            try Self.plan(path: fixture.temporary.path, { _ = try $0.musicVideoCandidates() }),
            try Self.plan(path: fixture.temporary.path, { _ = try $0.firstMusicVideoIDs(limit: 3) }),
        ] {
            #expect(plan.contains("USING INDEX song_mv"), "plan: \(plan)")
        }
    }

    @Test("The count follows rows whose flag flips, kinds, and disabled sources, with the index in place")
    func countMatchesAFullScan() throws {
        let fixture = try Self.makeFixture(seed: 952)
        let catalog = fixture.temporary.catalog
        #expect(try catalog.musicVideoSongCount() == Self.scannedCount(catalog))
        for step in 1...3 {
            try catalog.pool.write { db in
                // 清掉一批、再立起另一批(索引要随行更新):步数不同,翻转的行也不同。
                try db.execute(sql: "UPDATE song SET flags = flags & ~\(LibraryCatalogSongFlags.hasMusicVideo) WHERE rowid % \(step + 3) = 0")
                try db.execute(sql: "UPDATE song SET flags = flags | \(LibraryCatalogSongFlags.hasMusicVideo) WHERE rowid % \(step + 6) = 1")
            }
            #expect(try catalog.musicVideoSongCount() == Self.scannedCount(catalog), "step \(step)")
        }
        // 把停用的源重新启用:计数随之变多,仍与整表扫描一致。
        try catalog.pool.write { db in try db.execute(sql: "UPDATE source SET enabled = 1") }
        #expect(try catalog.musicVideoSongCount() == Self.scannedCount(catalog))
        try catalog.pool.write { db in try db.execute(sql: "UPDATE song SET flags = flags & ~\(LibraryCatalogSongFlags.hasMusicVideo)") }
        #expect(try catalog.musicVideoSongCount() == 0)
    }

    @Test("An existing catalog without the index is not built at open; the background builder adds it")
    func backgroundBuilderAddsIt() throws {
        let fixture = try Self.makeFixture(seed: 953)
        let expected = try Self.scannedCount(fixture.temporary.catalog)
        try fixture.temporary.catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX song_mv")
            try LibraryCatalog.removeMeta(LibraryCatalog.MetaKey.sortIndexesPending, in: db)
        }
        fixture.temporary.catalog.close()

        let reopened = try LibraryCatalog(path: fixture.temporary.path)
        defer { reopened.close() }
        #expect(try !Self.indexNames(reopened).contains(Self.index), "opening does not build it")
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.musicVideoSongCount() == expected, "until it exists the count is answered by the table")

        var built: [String] = []
        #expect(try reopened.buildPendingSortIndexes(onIndexBuilt: { built.append($0.name) }))
        #expect(built == [Self.index])
        #expect(try Self.indexNames(reopened).contains(Self.index))
        #expect(try !reopened.hasPendingSortIndexes())
        #expect(try reopened.musicVideoSongCount() == expected)
    }

    @Test("A catalog opened with its deferred indexes dropped leaves song_mv to the background")
    func openAfterBulkLoadLeavesItPending() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.pool.write { db in
            try LibraryCatalogSchema.dropDeferredIndexes(db)
            try LibraryCatalog.setMeta(LibraryCatalog.MetaKey.sortIndexesDeferred, "1", in: db)
        }
        temporary.catalog.close()
        let reopened = try LibraryCatalog(path: temporary.path)
        defer { reopened.close() }
        #expect(try !Self.indexNames(reopened).contains(Self.index))
        #expect(try reopened.hasPendingSortIndexes())
        #expect(try reopened.buildPendingSortIndexes())
        #expect(try Self.indexNames(reopened).contains(Self.index))
        #expect(try !reopened.hasPendingSortIndexes())
    }

    @Test("The index is the same expression the count uses, and it is not a localized index")
    func definitionMatchesTheQuery() throws {
        let temporary = try TemporaryCatalog()
        let sql = try temporary.catalog.pool.read { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'song_mv'")
        }
        #expect(sql?.contains("WHERE (flags & 2) != 0") == true)
        #expect(!LibraryCatalogSchema.localizedIndexNames.contains(Self.index))
    }

    /// 启动时用的那一问(`musicVideoSongCountIfIndexed`):索引在时答案与整表扫描相同、两条池读连接都被占着也马上答完
    /// (按 id 读专用的连接);索引不在时为 nil(调用方不在主线程上整表数)。
    @Test("The indexed count answers on the by-id connection, equals the scan, and is nil without the index")
    func indexedCountIsNilWithoutTheIndex() throws {
        let fixture = try Self.makeFixture(seed: 115)
        let catalog = fixture.temporary.catalog
        let expected = try Self.scannedCount(catalog)
        #expect(expected > 0)
        #expect(try catalog.musicVideoSongCountIfIndexed() == expected)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<LibraryScale.maximumReaderCount {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<LibraryScale.maximumReaderCount { entered.wait() }
        // 看门狗:出了问题也在八秒后放开占着的连接。
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }
        }
        let started = ContinuousClock.now
        let held = try catalog.musicVideoSongCountIfIndexed()
        let elapsed = started.duration(to: .now)
        for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }
        #expect(elapsed < .seconds(4), "the indexed count waited for a pooled reader")
        #expect(held == expected)

        try catalog.pool.write { db in try db.execute(sql: "DROP INDEX \(Self.index)") }
        #expect(try catalog.musicVideoSongCountIfIndexed() == nil)
        #expect(try catalog.musicVideoSongCount() == expected, "the pooled count still answers, by scanning")
    }
}
