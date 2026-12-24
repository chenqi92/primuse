import Foundation
import GRDB

extension LibraryCatalog {
    /// 一页歌:库内顺序,行号大于 `after`,至多 `limit` 首(上限 `LibraryScale.maxMaterializedRows`)。
    /// 与 `forEachSong` 同一句查询,但一页一调:页与页之间调用方可以做异步的事(按批探测本机缓存等),
    /// 内存只占一页。翻下一页时把这一页最后一行的行号传进 `after`。
    public func songPage(
        _ scope: LibrarySongScope,
        after rowid: Int32 = 0,
        limit: Int = LibraryScale.importBatchSize
    ) throws -> [(rowid: Int32, song: Song)] {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        guard cap > 0 else { return [] }
        return try songBatch(scope, after: rowid, limit: cap)
    }

    /// 范围里带封面的歌的行号,库内顺序。只走行号,不取出歌:从整库里挑几首带封面的(电视沉浸页的封面画廊)时先在这里定下
    /// 是哪几行,再只取那几行。
    public func rowidsWithCover(_ scope: LibrarySongScope) throws -> ContiguousArray<Int32> {
        try reader.read { db in
            let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
            var rowids = ContiguousArray<Int32>()
            let cursor = try Int64.fetchCursor(db, sql: """
                SELECT s.rowid FROM song s
                WHERE \(whereSQL) AND (s.flags & \(LibraryCatalogSongFlags.hasCover)) != 0 ORDER BY s.rowid
                """, arguments: arguments)
            while let rowid = try cursor.next() { rowids.append(try Self.rowid32(rowid)) }
            return rowids
        }
    }
}
