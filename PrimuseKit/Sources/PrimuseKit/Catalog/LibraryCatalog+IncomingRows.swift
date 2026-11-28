import Foundation
import GRDB

// MARK: - 交来的歌在歌曲模型不在内存里时落地要读的(S7a)

/// 歌曲模型不在内存里时,一整源交来的歌(Apple Music 资料库每次整份交来)要剪掉这次没交来的那几首:剪枝是删除,
/// 「这个源在曲库里有哪些 id」与要删的行、被歌单引用的要删的歌的另一份候选都在 `readingOneVersion` 的同一个读事务里读,
/// 别处中途提交的写看不见,不会拿前后两个版本拼出一份残缺的 id 表去删行(同搜索索引从目录准备时删索引行的规矩)。
extension LibraryCatalogVersionRead {
    /// 范围里的歌曲 id(这个版本),只读一列、不解码整首歌。结果与范围同阶:给剪枝读一个源的 id 用。
    public func songIDSet(_ scope: LibrarySongScope) throws -> Set<String> {
        let (whereSQL, arguments) = try scope.whereClause(in: db)
        var ids = Set<String>()
        let cursor = try String.fetchCursor(db, sql: "SELECT s.id FROM song s WHERE \(whereSQL)", arguments: arguments)
        while let id = try cursor.next() { ids.insert(id) }
        return ids
    }

    /// 标题满足 `matches` 的歌(范围里,这个版本),连同行号,按库内顺序。只读行号与标题两列来筛,命中的才物化。
    /// 命中超过 `limit` 时为 nil:候选不全,不能拿来做匹配(找「同一首歌的另一份」要全部候选)。
    public func songs(
        titleMatching matches: (String) -> Bool,
        in scope: LibrarySongScope = .everything,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [(rowid: Int32, song: Song)]? {
        let (whereSQL, arguments) = try scope.whereClause(in: db)
        var rowids: [Int32] = []
        let titles = try Row.fetchCursor(
            db, sql: "SELECT s.rowid, s.title FROM song s WHERE \(whereSQL) ORDER BY s.rowid", arguments: arguments
        )
        while let row = try titles.next() {
            let title: String = row[1]
            guard matches(title) else { continue }
            guard rowids.count < limit else { return nil }
            rowids.append(try LibraryCatalog.rowid32(row[0]))
        }
        let byRowid = try LibraryCatalog.songsByRowid(rowids, in: db)
        return rowids.compactMap { rowid in byRowid[rowid].map { (rowid, $0) } }
    }
}
