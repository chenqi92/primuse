import Foundation
import GRDB

/// 设备互传在歌曲模型不在内存里时要问曲库目录的几样(U12):发送一侧按源列歌、按组排、勾选按 id 认组;
/// 接收一侧收完歌词文件后按文件名主干找歌。只读要用的那几列,整首歌由调用方按批物化。
extension LibraryCatalog {
    /// 这个源里路径满足 `matches` 的歌的 id,库内顺序。源停用了也算(同内存里在 `songs` 整库上筛)。
    /// 一遍流式读 (行号, id, 路径),内存只占命中的 id。列里的路径把 NUL 换成了 U+FFFD(带 NUL 的路径按换过的字比)。
    public func songIDs(sourceID: String, wherePath matches: (String) -> Bool) throws -> [String] {
        var ids: [String] = []
        try forEachSongIdentity(.source(sourceID)) { _, id, filePath in
            if matches(filePath) { ids.append(id) }
            return true
        }
        return ids
    }

    /// 这些行号的 (id, 标题),与输入同序;已删除的行跳过。一组歌按标题排时用,只读这两列。
    /// 列里的标题把 NUL 换成了 U+FFFD。
    public func songTitles(rowids: some Collection<Int32>) throws -> [(rowid: Int32, id: String, title: String)] {
        let requested = Array(rowids)
        guard !requested.isEmpty else { return [] }
        return try reader.read { db in
            var byRowid: [Int32: (String, String)] = [:]
            byRowid.reserveCapacity(min(requested.count, LibraryScale.maxMaterializedRows))
            var result: [(rowid: Int32, id: String, title: String)] = []
            result.reserveCapacity(requested.count)
            for chunk in Self.chunks(of: requested) {
                byRowid.removeAll(keepingCapacity: true)
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT rowid, id, title FROM song WHERE rowid IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk.map(Int64.init))
                )
                while let row = try rows.next() { byRowid[try Self.rowid32(row[0])] = (row[1], row[2]) }
                for rowid in chunk {
                    if let (id, title) = byRowid[rowid] { result.append((rowid, id, title)) }
                }
            }
            return result
        }
    }

    /// 这些歌所在的源(范围内的;不在范围里、目录里没有的不算)。结果与源的个数同阶。
    public func sourceIDs(ofSongIDs ids: some Collection<String>, inScope scope: LibrarySongScope) throws -> Set<String> {
        let requested = Array(Set(ids))
        guard !requested.isEmpty else { return [] }
        return try reader.read { db in
            let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
            var result = Set<String>()
            for chunk in Self.chunks(of: requested) {
                var arguments = StatementArguments(chunk)
                arguments += scopeArguments
                let rows = try String.fetchCursor(
                    db,
                    sql: """
                        SELECT DISTINCT source.id FROM song s JOIN source ON source.key = s.sourceKey
                        WHERE s.id IN (\(Self.placeholders(chunk.count))) AND \(scopeSQL)
                        """,
                    arguments: arguments
                )
                while let id = try rows.next() { result.insert(id) }
            }
            return result
        }
    }
}
