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

    /// 被手动歌单引用的要删的歌的「另一份」候选(这个版本,库内顺序):先按 `coarseTitleKey` 粗筛标题一列(含 NUL 替换字符保护),
    /// 再按 512 行分块解出整首歌,只留不在 `excludingIDs` 里、且与 `referenced` 某一条够得上 `ExternalTrackMatchPolicy`
    /// `confident` 的行。粗标题相同的歌可以有几万首(带括号副标题的同名曲目),真正够得上自动替代的只有几首;不命中的行不会被
    /// `PlaylistEntryMatcher` 放进 `confident`,去掉它们结果与整库筛完全一样。命中超过 `limit` 时为 nil。
    public func siblingCandidates(
        for referenced: [ExternalTrackMatchPolicy.Subject],
        coarseTitleKey: (String) -> String,
        excludingIDs: Set<String> = [],
        in scope: LibrarySongScope = .everything,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [(rowid: Int32, song: Song)]? {
        func mayHoldReplacedNUL(_ text: String) -> Bool {
            text.utf8.contains(0xEF) && text.unicodeScalars.contains("\u{FFFD}")
        }
        let coarseKeys = Set(referenced.map { coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        let keysByCore = Dictionary(grouping: referenced.map { ExternalTrackMatchPolicy.Key($0) }.filter(\.isMatchable), by: \.coreTitle)
        guard !coarseKeys.isEmpty, !keysByCore.isEmpty else { return [] }
        let (whereSQL, arguments) = try scope.whereClause(in: db)
        var titleRowids: [Int32] = []
        let titles = try Row.fetchCursor(
            db, sql: "SELECT s.rowid, s.title FROM song s WHERE \(whereSQL) ORDER BY s.rowid", arguments: arguments
        )
        while let row = try titles.next() {
            let title: String = row[1]
            guard mayHoldReplacedNUL(title) || coarseKeys.contains(coarseTitleKey(title)) else { continue }
            titleRowids.append(try LibraryCatalog.rowid32(row[0]))
        }
        var candidates: [(rowid: Int32, song: Song)] = []
        for chunk in LibraryCatalog.chunks(of: titleRowids, size: 512) {
            let byRowid = try LibraryCatalog.songsByRowid(Array(chunk), in: db)
            for rowid in chunk {
                guard let song = byRowid[rowid], !excludingIDs.contains(song.id),
                      coarseKeys.contains(coarseTitleKey(song.title)) else { continue }
                let key = ExternalTrackMatchPolicy.Key(.init(
                    title: song.title, artists: ExternalTrackMatchPolicy.artists(of: song), duration: song.duration
                ))
                guard key.isMatchable, let asked = keysByCore[key.coreTitle],
                      asked.contains(where: { ExternalTrackMatchPolicy.verdict($0, key) == .confident }) else { continue }
                guard candidates.count < limit else { return nil }
                candidates.append((rowid, song))
            }
        }
        return candidates
    }
}
