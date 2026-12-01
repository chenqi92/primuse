import Dispatch
import Foundation
import Testing
@testable import PrimuseKit

/// 主线程上按 id 问「在哪个源、行号是多少」走按 id 读专用的连接,不占连接池里的读连接(真机扫描入库时主线程的等待栈停在
/// 连接池的信号量上):结果与连接池里的同名查询逐项相同,连接池的两条读连接都被占着时照样答得出来,语句按 500 个 id 一句。
/// 慢语句日志与「主线程上的连接池读」记录都是进程里共用的设置,所以串行跑、用完卸掉。
@Suite("Library catalog by-id point reads", .serialized)
struct LibraryCatalogPointReadsTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(connection: String, sql: String)] = []

        func append(_ connection: String, _ sql: String) { lock.withLock { seen.append((connection, sql)) } }
        var all: [(connection: String, sql: String)] { lock.withLock { seen } }
    }

    /// 夹具里的 id、几个不存在的 id、一个重复的 id,再补到超过一句的容量。
    private func askedIDs(_ songs: [Song], missing: Int) -> [String] {
        var ids = songs.map(\.id)
        ids += (0..<missing).map { "no-such-song-\($0)" }
        ids.append(songs[0].id)
        return ids
    }

    @Test("The by-id twins answer exactly like the pooled queries: order, duplicates, missing ids, more than one statement")
    func twinsEqualThePooledQueries() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 93, count: 70)
        let catalog = fixture.temporary.catalog
        for missing in [0, 3, 1_300] {
            let ids = askedIDs(fixture.songs, missing: missing)
            #expect(try catalog.sourceIDsAtPoint(forIDs: ids) == catalog.sourceIDs(forIDs: ids), "sources, \(missing) missing")
            #expect(try catalog.rowidsAtPoint(forIDs: ids) == catalog.rowids(forIDs: ids), "rowids, \(missing) missing")
        }
        #expect(try catalog.sourceIDsAtPoint(forIDs: []).isEmpty)
        #expect(try catalog.rowidsAtPoint(forIDs: []).isEmpty)
        let known = try catalog.sourceIDsAtPoint(forIDs: fixture.songs.map(\.id))
        #expect(known.count == Set(fixture.songs.map(\.id)).count, "every fixture id is found")
    }

    @Test("Both pooled readers held: the twins still answer, the pooled queries would wait")
    func twinsDoNotWaitForThePooledReaders() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 94, count: 40)
        let catalog = fixture.temporary.catalog
        let ids = fixture.songs.map(\.id)
        let expectedSources = try catalog.sourceIDs(forIDs: ids)
        let expectedRowids = try catalog.rowids(forIDs: ids)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<LibraryScale.maximumReaderCount {
            DispatchQueue.global().async {
                _ = try? catalog.readingOneVersion { _ in
                    entered.signal()
                    release.wait()
                }
            }
        }
        defer { for _ in 0..<LibraryScale.maximumReaderCount { release.signal() } }
        for _ in 0..<LibraryScale.maximumReaderCount {
            #expect(entered.wait(timeout: .now() + 10) == .success, "both pooled readers are taken")
        }
        // 不靠计时:读连接被占着、没人放手的这段时间里答出来,就说明没排在连接池后面。
        // (如果走连接池,这里会一直等到测试结束,测试超时失败。)
        #expect(try catalog.sourceIDsAtPoint(forIDs: ids) == expectedSources)
        #expect(try catalog.rowidsAtPoint(forIDs: ids) == expectedRowids)
    }

    @Test("The twins run on the by-id connection in statements of at most 500 ids")
    func twinsUseTheByIDConnectionInSmallStatements() throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 95, count: 30)
        let statements = Statements()
        LibraryCatalog.setSlowStatementLog(LibraryCatalogSlowStatementLog(threshold: 0) { connection, _, sql in
            statements.append(connection, sql)
        })
        defer { LibraryCatalog.setSlowStatementLog(nil) }
        let traced = try LibraryCatalog(path: fixture.temporary.path)
        defer { traced.close() }

        let ids = askedIDs(fixture.songs, missing: 1_200)
        _ = try traced.sourceIDsAtPoint(forIDs: ids)
        _ = try traced.rowidsAtPoint(forIDs: ids)

        let byID = statements.all.filter { $0.sql.contains("WHERE s.id IN (") || $0.sql.contains("FROM song WHERE id IN (") }
        #expect(byID.count >= 6, "1,230 distinct ids make three statements per twin")
        #expect(byID.allSatisfy { $0.connection == "by-id" }, "never the pooled connections")
        #expect(byID.allSatisfy { $0.sql.filter { $0 == "?" }.count <= LibraryCatalog.pointReadStatementIDs })
    }

    #if DEBUG
    @Test("The main-thread trace sees a pooled read on the main thread, and sees none from the twins")
    func theTraceHookSeesPooledReadsOnTheMainThreadOnly() async throws {
        let fixture = try LibraryCatalogSortParityTests.makeFixture(seed: 96, count: 30)
        let catalog = fixture.temporary.catalog
        let ids = fixture.songs.map(\.id)
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        defer { LibraryCatalog.mainThreadPooledStatementsForTesting = nil }

        // 对照:连接池读放在主线程上,记录里必须有它(核对「连接池读在调用线程上跑、跟踪回调看得到」这个前提)。
        let control = try await MainActor.run { () throws -> [String] in
            _ = try catalog.songCount(.everything)
            return LibraryCatalog.mainThreadPooledStatementsForTesting ?? []
        }
        #expect(!control.isEmpty, "a pooled read on the main thread is recorded")

        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        let twins = try await MainActor.run { () throws -> [String] in
            _ = try catalog.sourceIDsAtPoint(forIDs: ids)
            _ = try catalog.rowidsAtPoint(forIDs: ids)
            return LibraryCatalog.mainThreadPooledStatementsForTesting ?? []
        }
        #expect(twins.isEmpty, "the by-id connection is not a pooled reader: \(twins)")

        // 主线程以外的池读不记。
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        _ = try catalog.songCount(.everything)
        #expect((LibraryCatalog.mainThreadPooledStatementsForTesting ?? []).isEmpty || Thread.isMainThread)
    }
    #endif
}
