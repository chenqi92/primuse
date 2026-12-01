import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// `songIDsAtPoint(_:kinds:)`:首页「最近播放」在主线程上问「这些 id 里哪些是这几类的行」。
/// 结果与连接池里按同一范围物化整行再挑 id 的做法相同,语句由 id 的唯一索引定位,
/// 并且走按 id 读专用的连接 —— 池里的两条读连接都被占着时照样答得出来。
@Suite("Library catalog kind point read", .serialized)
struct LibraryCatalogKindPointReadTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(connection: String, sql: String)] = []

        func append(_ connection: String, _ sql: String) { lock.withLock { seen.append((connection, sql)) } }
        var all: [(connection: String, sql: String)] { lock.withLock { seen } }
    }

    private final class Answer: @unchecked Sendable {
        var ids: Set<String>?
    }

    @Test("The ids of the given kinds equal the pooled songs(ids:scope:) filter: mixed kinds, missing ids, several chunks")
    func matchesThePooledFilter() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 93, count: 1_300)
        let catalog = fixture.temporary.catalog
        // 停用的源里的行不算(与 `LibrarySongScope(kinds:)` 同一口径)。
        try catalog.setSourceEnabled(false, sourceID: fixture.songs[0].sourceID)
        let asked = fixture.songs.map(\.id) + ["no-such-song-1", "no-such-song-2"] + fixture.songs.prefix(40).map(\.id)
        #expect(asked.count > 2 * LibraryCatalog.kindPointReadChunk, "the ask spans several chunks")

        let kindSets: [Set<LibraryCatalogContentKind>] = [
            [.music, .collectionOnly], [.music], [.spokenWord, .podcast], [.ambient], [],
        ]
        var answers: [Set<String>] = []
        for kinds in kindSets {
            let expected = Set(try catalog.songs(ids: asked, scope: LibrarySongScope(kinds: kinds)).map { $0.id })
            let actual = try catalog.songIDsAtPoint(asked, kinds: kinds)
            #expect(actual == expected, "kinds \(kinds.map { $0.rawValue }.sorted())")
            answers.append(actual)
        }
        #expect(!answers[0].isEmpty, "the fixture has music")
        #expect(!answers[2].isEmpty, "the fixture has spoken-word or podcast rows")
        #expect(answers[0] != answers[2])
        #expect(answers[4].isEmpty)
        #expect(try catalog.songIDsAtPoint([String](), kinds: [.music]).isEmpty)
        #expect(try catalog.songIDsAtPoint(["no-such-song-1"], kinds: [.music]).isEmpty)
    }

    @Test("The statement searches the id index on the by-id connection, never a kind-led index")
    func theStatementSearchesTheIDIndex() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 95, count: 60)
        let ids = Array(fixture.songs.prefix(12).map { $0.id })

        let statements = Statements()
        LibraryCatalog.setSlowStatementLog(LibraryCatalogSlowStatementLog(threshold: 0) { connection, _, sql in
            statements.append(connection, sql)
        })
        defer { LibraryCatalog.setSlowStatementLog(nil) }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: fixture.temporary.path)
        defer { traced.close() }

        _ = try traced.songIDsAtPoint(ids, kinds: [.music, .collectionOnly])

        let mine = Set(
            statements.all
                .filter { $0.connection == "by-id" && $0.sql.hasPrefix("SELECT s.id FROM song s WHERE s.id IN (") }
                .map { $0.sql }
        )
        #expect(!mine.isEmpty, "the query ran on the by-id connection")
        for sql in mine {
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { row -> String in
                    row["detail"]
                }
            }
            let description = plan.joined(separator: " | ")
            #expect(!plan.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") }, "scans the song table: \(description)")
            #expect(
                !plan.contains { $0.hasPrefix("SEARCH s ") && $0.contains("(kind=?") },
                "a kind-led index drives the lookup: \(description)"
            )
            #expect(
                plan.contains { $0.contains("song_id") || $0.contains("sqlite_autoindex_song") },
                "the id index drives the lookup: \(description)"
            )
        }
    }

    @Test("It answers while both pooled readers are held by long statements")
    func answersWhileThePooledReadersAreHeld() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 96, count: 80)
        let catalog = fixture.temporary.catalog
        let ids = fixture.songs.map { $0.id }
        let expected = Set(try catalog.songs(ids: ids, scope: LibrarySongScope(kinds: [.music])).map { $0.id })

        // 把连接池里的读连接全占住:整库排序、遍历占着它们时就是这个样子。
        let readers = LibraryScale.maximumReaderCount
        let occupied = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holders = DispatchGroup()
        for _ in 0..<readers {
            holders.enter()
            DispatchQueue.global().async {
                try? catalog.pool.read { _ in
                    occupied.signal()
                    release.wait()
                }
                holders.leave()
            }
        }
        for _ in 0..<readers { #expect(occupied.wait(timeout: .now() + 10) == .success) }

        let answer = Answer()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            answer.ids = try? catalog.songIDsAtPoint(ids, kinds: [.music])
            finished.signal()
        }
        let outcome = finished.wait(timeout: .now() + 20)
        for _ in 0..<readers { release.signal() }
        holders.wait()
        #expect(outcome == .success, "the query waited for a pooled reader")
        #expect(answer.ids == expected)
    }
}
