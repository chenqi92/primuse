import XCTest
@testable import Primuse

/// 慢语句日志的一行:短语句原样,长语句留开头和结尾(结尾的 WHERE / ORDER BY 才分得出是哪条查询)。
final class LibraryCatalogSlowStatementReporterTests: XCTestCase {
    func testAShortStatementIsLoggedWholeOnOneLine() {
        let line = LibraryCatalogSlowStatementReporter.line(
            connection: "pool", milliseconds: 1_234.4, sql: "SELECT count(*)\n    FROM song s\n    WHERE s.kind = ?"
        )
        XCTAssertEqual(line, "🐢 catalog slow statement connection=pool ms=1234 sql=SELECT count(*) FROM song s WHERE s.kind = ?")
    }

    func testALongStatementKeepsItsHeadAndItsTail() {
        let columns = (0..<80).map { "s.column\($0)" }.joined(separator: ", ")
        let sql = "SELECT \(columns) FROM song s WHERE s.rowid > ? ORDER BY s.rowid LIMIT ?"
        let line = LibraryCatalogSlowStatementReporter.line(connection: "by-id", milliseconds: 2_000, sql: sql)
        XCTAssertTrue(line.hasPrefix("🐢 catalog slow statement connection=by-id ms=2000 sql=SELECT s.column0, "))
        XCTAssertTrue(line.hasSuffix("FROM song s WHERE s.rowid > ? ORDER BY s.rowid LIMIT ?"), "the tail tells the queries apart")
        XCTAssertTrue(line.contains(" … "))
        let budget = LibraryCatalogSlowStatementReporter.headLength + LibraryCatalogSlowStatementReporter.tailLength
        XCTAssertLessThanOrEqual(line.count, budget + 80)
    }
}
