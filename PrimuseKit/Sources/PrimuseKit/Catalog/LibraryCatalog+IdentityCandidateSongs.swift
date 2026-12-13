import Foundation
import GRDB

/// 按路径、标题认歌要的候选歌(`LibraryCatalog.identityCandidateSongs`):AI 歌单里按 id 对不上的歌(重扫后 id 变了)用它重新认。
public struct LibraryIdentityCandidateSongs: Sendable, Equatable {
    /// 范围里路径在被问的路径里、或标题在被问的标题里的歌(按 Swift 的字符串相等,即规范等价),库内顺序。
    // crash-pattern: allow library-array-property 不超过 `limit`(物化上限),认完即丢
    public let songs: [Song]
    /// false:过了粗筛的行比 `limit` 多,`songs` 只是其中一部分(路径对上的先留,剩下的名额按库内顺序给标题对上的)。
    public let isComplete: Bool
    /// true:存下来的标题主体键还不可信,把范围里的标题一列读了一遍;false:没有读(按 `song_match` 找的,或没有要找的标题)。
    public let readEveryTitle: Bool
}

extension LibraryCatalog {
    /// 范围里路径在 `paths` 里、或标题在 `titles` 里的歌,库内顺序:与 `forEachSong(scope)` 逐首解码、再按
    /// `paths.contains(song.filePath) || titles.contains(song.title)` 筛出来的相同,只是不把整个范围解码一遍
    /// (电视 2.4 万首:整库解码一遍在主线程上 0.4–0.5 秒)。
    ///
    /// 范围只做过滤(`LibrarySongScope.whereClause(filterOnly:)`,与 `forEachSong` 同一套停用源、类别的条件;
    /// 解码时与它一样连 `source` 表),行由索引挑 —— 目录没有统计信息,不这样写优化器可能改走别的索引把整表看一遍:
    /// - 路径:`song.pathHash` 的索引(`song_path`)。每个被问的路径按原样、NFC、NFD 三种写法各算一个哈希(`pathSpellings`;
    ///   混着组合与预组合两种写法的路径除外),哈希只有 47 位,查到后按列里的路径再比。
    /// - 标题:存下来的标题主体键可信时(`matchKeysAreCurrent`,同一个读事务里判)走 `song.matchKey` 的索引(`song_match`):
    ///   原标题与被问的标题规范等价 ⇒ 键相同,所以不漏;多找到的(主体相同、标题不同)按列里的标题筛掉。不可信时把范围里的
    ///   标题一列读一遍(只有行号与标题两列,不解码整首歌)。
    /// 列里 NUL 换成了 U+FFFD:粗筛拿被问的值经同样替换之后比,物化之后再按原文比一次。都在一个读事务里(一个版本)。
    ///
    /// 至多物化 `limit` 首(不超过 `LibraryScale.maxMaterializedRows`)。过了粗筛的行更多时 `isComplete` 为 false:
    /// 路径对上的先留(库内顺序),剩下的名额按库内顺序给标题对上的,其余的不物化。
    public func identityCandidateSongs(
        _ scope: LibrarySongScope,
        paths: Set<String>,
        titles: Set<String>,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> LibraryIdentityCandidateSongs {
        guard !paths.isEmpty || !titles.isEmpty else {
            return LibraryIdentityCandidateSongs(songs: [], isComplete: true, readEveryTitle: false)
        }
        return try reader.read { db in
            try Self.identityCandidateSongs(scope, paths: paths, titles: titles, limit: limit, in: db)
        }
    }

    static func identityCandidateSongs(
        _ scope: LibrarySongScope, paths: Set<String>, titles: Set<String>, limit: Int, in db: Database
    ) throws -> LibraryIdentityCandidateSongs {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        let filter = try scope.whereClause(in: db, filterOnly: true)

        let columnPaths = Set(paths.map(LibraryCatalogDerivedFields.columnText))
        var pathRowids = Set<Int32>()
        let hashes = Set(paths.flatMap(pathSpellings).map(LibraryCatalogDerivedFields.pathHash)).sorted()
        try eachIndexedCandidate(
            column: "pathHash", reading: "filePath", values: hashes.map(\.databaseValue), filter: filter, in: db
        ) { rowid, path in
            if columnPaths.contains(path) { pathRowids.insert(rowid) }
        }

        let columnTitles = Set(titles.map(LibraryCatalogDerivedFields.columnText))
        var titleRowids = Set<Int32>()
        var readEveryTitle = false
        if !titles.isEmpty {
            if try matchKeysAreCurrent(in: db) {
                let keys = Set(titles.map(LibraryCatalogDerivedFields.matchKey(forTitle:))).sorted()
                try eachIndexedCandidate(
                    column: "matchKey", reading: "title", values: keys.map(\.databaseValue), filter: filter, in: db
                ) { rowid, title in
                    if columnTitles.contains(title) { titleRowids.insert(rowid) }
                }
            } else {
                readEveryTitle = true
                // 不按行号排:只读两列时优化器可以整条扫一个带标题的覆盖索引,比按表逐行读的页少得多;行号最后统一排。
                let (sql, arguments) = try scope.whereClause(in: db)
                let cursor = try Row.fetchCursor(
                    db, sql: "SELECT s.rowid, s.title FROM song s WHERE \(sql)", arguments: arguments
                )
                while let row = try cursor.next() {
                    let title: String = row[1]
                    if columnTitles.contains(title) { titleRowids.insert(try rowid32(row[0])) }
                }
            }
        }

        // 路径对上的在前、只有标题对上的在后,各按库内顺序;一批一批解码,按原文比过的才算数,凑够 `cap` 首为止
        // (粗筛只会多放进列里 NUL 与字面 U+FFFD 撞上的行,几乎总是一批就够)。每批不超过还差的名额,物化不超过 `cap`。
        let queue = pathRowids.sorted() + titleRowids.subtracting(pathRowids).sorted()
        var accepted: [(rowid: Int32, song: Song)] = []
        var next = 0
        while next < queue.count, accepted.count < cap {
            let batch = Array(queue[next..<min(queue.count, next + cap - accepted.count)])
            next += batch.count
            LibraryScaleGuard.admitMaterialization(count: accepted.count + batch.count, limit: cap)
            let decoded = try songsByRowid(batch, in: db)
            for rowid in batch {
                guard let song = decoded[rowid], paths.contains(song.filePath) || titles.contains(song.title) else { continue }
                accepted.append((rowid, song))
            }
        }
        accepted.sort { $0.rowid < $1.rowid }
        return LibraryIdentityCandidateSongs(
            songs: accepted.map { $0.song }, isComplete: next >= queue.count, readEveryTitle: readEveryTitle
        )
    }

    /// 按一列的索引找行(`s.<column> IN (…)` 挑行,`filter` 只过滤),每行的行号与 `reading` 列交给 `body`。
    private static func eachIndexedCandidate(
        column: String,
        reading: String,
        values: [DatabaseValue],
        filter: (sql: String, arguments: StatementArguments),
        in db: Database,
        _ body: (_ rowid: Int32, _ text: String) throws -> Void
    ) throws {
        for chunk in chunks(of: values) {
            var arguments = StatementArguments(Array(chunk))
            arguments += filter.arguments
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.rowid, s.\(reading) FROM song s
                    WHERE s.\(column) IN (\(placeholders(chunk.count))) AND \(filter.sql)
                    """,
                arguments: arguments
            )
            while let row = try cursor.next() {
                try body(try rowid32(row[0]), row[1])
            }
        }
    }
}
