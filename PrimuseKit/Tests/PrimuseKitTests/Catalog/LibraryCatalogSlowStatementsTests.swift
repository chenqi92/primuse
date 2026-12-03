import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 慢语句日志:装上之后,耗时达到阈值的语句连同它所在的连接交给调用方;记的是带占位符的语句文本,绑定的值不进日志。
/// 设置是进程里共用的,所以这一组串行跑,用完就卸掉(别的测试同时开的目录也可能记进来,只看自己要的那几行)。
@Suite("Library catalog slow statement log", .serialized)
struct LibraryCatalogSlowStatementsTests {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(connection: String, sql: String)] = []

        func append(connection: String, sql: String) {
            lock.withLock { entries.append((connection, sql)) }
        }

        var all: [(connection: String, sql: String)] { lock.withLock { entries } }
    }

    @Test("Statements at or above the threshold are reported with placeholders, never with bound values")
    func slowStatementsAreReportedWithoutBoundValues() throws {
        let lines = Lines()
        // 阈值 0:每条语句都算「慢」,不用真的等一秒。
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { connection, _, sql in
            lines.append(connection: connection, sql: sql)
        })
        defer { SlowStatementLogTesting.uninstall() }

        let privateTitle = "zz-synthetic-private-title-\(UUID().uuidString)"
        let temporary = try TemporaryCatalog()
        let song = Song(
            id: "slow-1", title: privateTitle, albumTitle: "zz-synthetic-album", artistName: "zz-synthetic-artist",
            duration: 200, fileFormat: .flac, filePath: "/zz-synthetic/\(privateTitle).flac", sourceID: "s"
        )
        try temporary.catalog.apply(upserts: [song])
        #expect(try temporary.catalog.song(id: "slow-1")?.title == privateTitle)
        #expect(try temporary.catalog.integrityCheckMessages(table: "song") == ["ok"])

        let reported = lines.all
        #expect(reported.contains { $0.connection == "pool" && $0.sql.contains("INSERT INTO song") })
        #expect(reported.contains { $0.connection == "index-check" && $0.sql.contains("integrity_check") })
        #expect(!reported.contains { $0.sql.contains(privateTitle) }, "bound values never reach the log")
    }

    @Test("Without a log installed nothing is reported")
    func nothingIsReportedWhenNotInstalled() throws {
        SlowStatementLogTesting.hold()
        defer { SlowStatementLogTesting.release() }
        let lines = Lines()
        LibraryCatalog.setSlowStatementLog(LibraryCatalogSlowStatementLog(threshold: 0) { connection, _, sql in
            lines.append(connection: connection, sql: sql)
        })
        LibraryCatalog.setSlowStatementLog(nil)
        let marker = "zz-synthetic-marker-\(UUID().uuidString)"
        let temporary = try TemporaryCatalog()
        try temporary.catalog.pool.read { db in
            _ = try String.fetchOne(db, sql: "SELECT '\(marker)'")
        }
        #expect(!lines.all.contains { $0.sql.contains(marker) })
    }
}
