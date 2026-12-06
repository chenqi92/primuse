import Foundation
import GRDB
import SQLite3
import Testing
@testable import PrimuseKit

/// 新歌追加到库尾时的 `orderKey`:库尾那一行(行号最大)的加一,与原来的 `max(orderKey) + 1` 相同,
/// 但只读一行。`orderKey` 没有索引,原来的写法每写一批新歌就把整张歌曲表读一遍。
@Suite("Library catalog order keys")
struct LibraryCatalogOrderKeyTests {
    private static func song(_ index: Int) -> Song {
        Song(id: "song-\(index)", title: "Title \(index)", artistName: "Ada", duration: 100,
             fileFormat: .flac, filePath: "a/\(index).flac", sourceID: "s")
    }

    private static func orderKeysInRowOrder(_ catalog: LibraryCatalog) throws -> [Int64] {
        try catalog.pool.read { db in try Int64.fetchAll(db, sql: "SELECT orderKey FROM song ORDER BY rowid") }
    }

    /// 下一行的键与整表取最大值加一的结果相同。
    private static func expectMatchesTheMaximum(_ catalog: LibraryCatalog) throws {
        let (next, maximum) = try catalog.pool.read { db in
            (try SongWriteContext.nextOrderKey(in: db),
             (try Int64.fetchOne(db, sql: "SELECT max(orderKey) FROM song") ?? -1) + 1)
        }
        #expect(next == maximum)
    }

    @Test("New rows continue after the tail across writes, a deleted tail row and bulk loads")
    func newRowsFollowTheTail() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try Self.expectMatchesTheMaximum(catalog)
        #expect(try catalog.pool.read { try SongWriteContext.nextOrderKey(in: $0) } == 0)

        try catalog.apply(upserts: (0..<3).map(Self.song))
        try catalog.apply(upserts: (3..<5).map(Self.song))
        #expect(try Self.orderKeysInRowOrder(catalog) == [0, 1, 2, 3, 4])
        try Self.expectMatchesTheMaximum(catalog)

        // 改写已有的行不动它的键;库尾那一行删掉后,新行接在剩下的库尾之后。
        var retitled = Self.song(1)
        retitled.title = "Retitled"
        try catalog.apply(upserts: [retitled], deletingIDs: ["song-4"])
        #expect(try Self.orderKeysInRowOrder(catalog) == [0, 1, 2, 3])
        try Self.expectMatchesTheMaximum(catalog)
        try catalog.apply(upserts: [Self.song(5), Self.song(6)])
        #expect(try Self.orderKeysInRowOrder(catalog) == [0, 1, 2, 3, 4, 5])

        try catalog.beginBulkLoad()
        try catalog.bulkInsert((7..<9).map(Self.song))
        try catalog.finishBulkLoad()
        #expect(try Self.orderKeysInRowOrder(catalog) == [0, 1, 2, 3, 4, 5, 6, 7])
        try Self.expectMatchesTheMaximum(catalog)

        try catalog.apply(upserts: [], deletingIDs: (0..<9).map { "song-\($0)" })
        #expect(try Self.orderKeysInRowOrder(catalog).isEmpty)
        #expect(try catalog.pool.read { try SongWriteContext.nextOrderKey(in: $0) } == 0)
    }

    @Test("Finding the next key reads the tail row, not every row of the song table")
    func nextKeyDoesNotWalkTheTable() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<2_000).map(Self.song))
        // 虚拟机执行的步数:按行号取库尾是常数,整表取最大值随行数线性增长(两千行时上万步)。
        func steps(_ sql: String) throws -> Int32 {
            try catalog.pool.read { db in
                let statement = try db.makeStatement(sql: sql)
                _ = try Int64.fetchOne(statement)
                return sqlite3_stmt_status(statement.sqliteStatement, SQLITE_STMTSTATUS_VM_STEP, 0)
            }
        }
        let tail = try steps(SongWriteContext.nextOrderKeySQL)
        let scan = try steps("SELECT max(orderKey) + 1 FROM song")
        #expect(tail < 100, "\(tail) steps")
        #expect(scan > 2_000, "the old statement visits every row (\(scan) steps)")
    }
}
