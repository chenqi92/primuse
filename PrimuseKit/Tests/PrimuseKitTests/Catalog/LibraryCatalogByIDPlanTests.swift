import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 按一批 id 取歌的查询必须走 id 的唯一索引。
///
/// 目录没有统计信息,优化器把范围里的 `s.kind = 0` 当成「大约筛出十行」的等值条件:id 有三个以上时它就改走以 kind
/// 开头的排序索引,把几乎整张表逐行看一遍(真机 37 万首:取十首歌 1.5 s,还占着连接池里的读连接)。范围在这些查询里
/// 只当过滤用(`whereClause(filterOnly:)`)。这里把每条带 `s.id IN (…)` 的语句抓下来看它的执行计划。
/// 抓语句用的慢语句日志是进程里共用的设置,所以串行跑、用完卸掉;别的测试同时开的目录记进来的语句不影响判断
/// (同样必须满足这条规矩)。
@Suite("Library catalog by-id query plans", .serialized)
struct LibraryCatalogByIDPlanTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    @Test("Every statement that looks songs up by a list of ids searches the id index, never a kind-led index")
    func idDrivenStatementsUseTheIDIndex() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 91, count: 60)
        let ids = Array(fixture.songs.prefix(12).map(\.id))

        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: fixture.temporary.path)
        defer { traced.close() }

        // 按 id 取歌的入口各跑一遍(结果不在这里看,看的是它们发出去的语句)。
        _ = try traced.songIDs(ids, inScope: .visible)
        _ = try traced.rowids(forIDs: ids, inScope: .visibleMusic)
        _ = try traced.sourceIDs(ofSongIDs: ids, inScope: .visible)
        _ = try traced.songs(ids: ids, scope: .visible)
        _ = try traced.visibleAlbumIDs(forSongIDs: ids)
        _ = try traced.readingOneVersion { version in
            _ = try version.queueRequestAnswers(ids, playableOnly: false, weighting: nil)
            _ = try version.shuffleArtistMetadata(forIDs: ids)
            _ = try version.visiblePodcastShowPlacements(songIDs: ids)
        }

        let byID = Set(statements.all.filter { $0.contains("s.id IN (") })
        #expect(byID.count >= 7, "each entry point ran its own statement")
        var searchingTheIDIndex = 0
        for sql in byID {
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { row -> String in
                    row["detail"]
                }
            }
            let description = plan.joined(separator: " | ")
            // 不许的两种:把歌曲表整张扫一遍;用「类别等于某个值」去走以 kind 开头的索引(同样是几乎整张表)。
            // 「SCAN s」后面是空格或到头才是歌曲表(别名 s);「SCAN source」是那个只有几行的源表,不算。
            #expect(!plan.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") }, "scans the song table: \(description)")
            #expect(
                !plan.contains { $0.hasPrefix("SEARCH s ") && $0.contains("(kind=?") },
                "a kind-led index drives the lookup: \(description)"
            )
            if plan.contains(where: { $0.contains("song_id") || $0.contains("sqlite_autoindex_song") }) {
                searchingTheIDIndex += 1
            }
        }
        #expect(searchingTheIDIndex >= 6, "the song-only lookups search the id index")
    }

    @Test("The scope as a pure filter keeps the same rows: kinds, a source, disabled sources")
    func theFilterOnlyScopeSelectsTheSameRows() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 92, count: 80)
        let catalog = fixture.temporary.catalog
        let scopes: [LibrarySongScope] = [
            .everything, .visible, .visibleMusic, .source(fixture.songs[0].sourceID),
            .source(fixture.songs[0].sourceID, includesDisabled: false),
        ]
        try catalog.pool.read { db in
            for scope in scopes {
                let indexed = try scope.whereClause(in: db)
                let filter = try scope.whereClause(in: db, filterOnly: true)
                let expected = try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM song s WHERE \(indexed.sql)", arguments: indexed.arguments
                )
                let actual = try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM song s WHERE \(filter.sql)", arguments: filter.arguments
                )
                #expect(expected == actual, "scope \(indexed.sql)")
            }
        }
    }
}
