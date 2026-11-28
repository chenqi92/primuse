import Foundation
import GRDB

/// 挑内容用的整份清单(U11):手机上 CarPlay 编辑器「添加内容」的歌与专辑候选、编辑器预览里的几样,
/// 收藏编辑页的专辑与艺人候选。只出行号或键(4 字节一项),内容由调用方按页物化;先后与内存里那几份数组排出来的相同。
/// 查找按标题分批筛,只读标题一列、不解码整首歌。
extension LibraryCatalog {
    /// 可见歌曲按标题(Foundation 的 `localizedStandardCompare`,GRDB 的同名排序规则)排,同名按库内顺序 ——
    /// 同在 `visibleSongs`(库内顺序)上用这个比较稳定地排一遍。没有索引,排序时逐对比较(主线程外,整库一次)。
    public func songKeysByStandardTitle(limit: Int? = nil) throws -> LibraryCatalogKeyList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let (scope, arguments) = try LibrarySongScope.visible.whereClause(in: db)
            var keys = ContiguousArray<Int32>()
            let cursor = try Int64.fetchCursor(db, sql: """
                SELECT s.rowid FROM song s WHERE \(scope)
                ORDER BY s.title COLLATE \(LibraryCatalogSchema.localizedStandardCollation), s.rowid
                \(limit.map { "LIMIT \(max(0, $0))" } ?? "")
                """, arguments: arguments)
            while let rowid = try cursor.next() { keys.append(try Self.rowid32(rowid)) }
            return LibraryCatalogKeyList(keys: keys, revision: revision)
        }
    }

    /// 可见专辑按标题(`localizedStandardCompare`)排,同名保持专辑墙的先后(`albumKeys(visibleOnly: true)`:
    /// 标题本地化排序、首次出现)—— 同在 `visibleAlbums` 上稳定地排一遍。
    public func albumKeysByStandardTitle(limit: Int? = nil) throws -> LibraryCatalogKeyList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let filter = try Self.visibleSplitsLibrary(in: db)
                ? """
                  WHERE album.key IN (SELECT albumKey FROM albumSourceStat
                      WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
                  """
                : ""
            var keys = ContiguousArray<Int32>()
            let cursor = try Int64.fetchCursor(db, sql: """
                SELECT key FROM album \(filter)
                ORDER BY title COLLATE \(LibraryCatalogSchema.localizedStandardCollation),
                         title COLLATE \(LibraryCatalogSchema.localizedCollation), firstRowid
                \(limit.map { "LIMIT \(max(0, $0))" } ?? "")
                """)
            while let key = try cursor.next() { keys.append(try Self.rowid32(key)) }
            return LibraryCatalogKeyList(keys: keys, revision: revision)
        }
    }

    /// 可见艺人按名字(`localizedStandardCompare`)排,同名保持艺人列表的先后(`artistKeys(visibleOnly: true)`)。
    public func artistKeysByStandardName(limit: Int? = nil) throws -> LibraryCatalogKeyList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let filter = try Self.visibleSplitsLibrary(in: db)
                ? """
                  WHERE artist.key IN (SELECT artistRef FROM artistSourceStat
                      WHERE kind = 0 AND sourceKey IN (\(Self.enabledSourcesSQL)))
                  """
                : ""
            var keys = ContiguousArray<Int32>()
            let cursor = try Int64.fetchCursor(db, sql: """
                SELECT key FROM artist \(filter)
                ORDER BY name COLLATE \(LibraryCatalogSchema.localizedStandardCollation),
                         name COLLATE \(LibraryCatalogSchema.localizedCollation), firstRowid, firstOrdinal
                \(limit.map { "LIMIT \(max(0, $0))" } ?? "")
                """)
            while let key = try cursor.next() { keys.append(try Self.rowid32(key)) }
            return LibraryCatalogKeyList(keys: keys, revision: revision)
        }
    }

    /// `rowids` 里标题满足 `matches` 的歌,先后不变;已删除的行不要。按行号分批只读标题列。
    /// 列里的标题把 NUL 换成了 U+FFFD(带 NUL 的标题按换过的字比)。
    public func songRowids(
        _ rowids: some Collection<Int32>, whereTitle matches: (String) -> Bool
    ) throws -> ContiguousArray<Int32> {
        try keys(Array(rowids), table: "song", key: "rowid", column: "title", matches: matches)
    }

    /// `keys` 里标题满足 `matches` 的专辑,先后不变。
    public func albumKeys(
        _ keys: some Collection<Int32>, whereTitle matches: (String) -> Bool
    ) throws -> ContiguousArray<Int32> {
        try self.keys(Array(keys), table: "album", key: "key", column: "title", matches: matches)
    }

    /// 这些 id 的专辑键(没有的不给)。收藏编辑页去掉已收藏的那几张用,与收藏的个数同阶。
    public func albumKeys(forIDs ids: some Collection<String>) throws -> Set<Int32> {
        try keys(forIDs: Array(ids), sql: { "SELECT key FROM album WHERE id IN (\($0))" })
    }

    /// 这些 id 的艺人键(艺人键就是 `artistRef` 的引用号;没有的不给)。
    public func artistKeys(forIDs ids: some Collection<String>) throws -> Set<Int32> {
        try keys(forIDs: Array(ids), sql: { "SELECT ref FROM artistRef WHERE id IN (\($0))" })
    }

    /// 可见歌曲里 `artistID` 列是这位艺人的(只看第一署名,同内存里按 `song.artistID` 分组),库内顺序,至多 `limit` 首。
    public func visibleSongRowids(artistID: String, limit: Int) throws -> ContiguousArray<Int32> {
        try reader.read { db in
            let (scope, arguments) = try LibrarySongScope.visible.whereClause(in: db)
            var rowids = ContiguousArray<Int32>()
            let cursor = try Int64.fetchCursor(db, sql: """
                SELECT s.rowid FROM song s WHERE \(scope) AND s.artistID = ? ORDER BY s.rowid LIMIT \(max(0, limit))
                """, arguments: arguments + [artistID])
            while let rowid = try cursor.next() { rowids.append(try Self.rowid32(rowid)) }
            return rowids
        }
    }

    private func keys(
        _ keys: [Int32], table: String, key: String, column: String, matches: (String) -> Bool
    ) throws -> ContiguousArray<Int32> {
        guard !keys.isEmpty else { return [] }
        return try reader.read { db in
            var kept = ContiguousArray<Int32>()
            for chunk in Self.chunks(of: keys) {
                var titles: [Int32: String] = [:]
                titles.reserveCapacity(chunk.count)
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT \(key), \(column) FROM \(table) WHERE \(key) IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() {
                    titles[try Self.rowid32(row[0])] = row[1] ?? ""
                }
                for value in chunk {
                    if let title = titles[value], matches(title) { kept.append(value) }
                }
            }
            return kept
        }
    }

    private func keys(forIDs ids: [String], sql: (String) -> String) throws -> Set<Int32> {
        guard !ids.isEmpty else { return [] }
        return try reader.read { db in
            var found = Set<Int32>()
            for chunk in Self.chunks(of: ids) {
                let cursor = try Int64.fetchCursor(
                    db, sql: sql(Self.placeholders(chunk.count)), arguments: StatementArguments(Array(chunk))
                )
                while let key = try cursor.next() { found.insert(try Self.rowid32(key)) }
            }
            return found
        }
    }
}
