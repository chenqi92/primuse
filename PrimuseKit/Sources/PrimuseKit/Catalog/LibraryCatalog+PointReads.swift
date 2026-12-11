import Foundation
import GRDB

/// 主线程上按 id 问「在不在、在哪个源、行号是多少」的读,走按 id 读专用的连接(`pointRead`),不占连接池里的读连接。
///
/// 连接池一共只有 `LibraryScale.maximumReaderCount`(2)条读连接;整库扫描、计数把它们占着的时候,主线程上的
/// 按 id 读排在后面一等就是几秒(真机扫描入库时主线程的等待栈停在连接池的信号量上)。这两条只碰 `song` 与 `source`
/// 两张表、每句只查几百个 id,符合 `pointRead` 的约定;整表聚合不能走这里(会把唯一一条按 id 的连接占住)。
extension LibraryCatalog {
    /// 一句语句里最多放这么多 id:按 id 的连接是一条串行队列,主线程上的读最多等别人一句。
    static let pointReadStatementIDs = 500

    /// 同 `sourceIDs(forIDs:)`(id → 所在的音乐源,不在目录里的 id 不在结果里),走按 id 的连接。
    /// 失败照样抛出,调用方「答不了」不能当成「没有」。
    public func sourceIDsAtPoint(forIDs ids: [String]) throws -> [String: String] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count)
        let requested = Array(Set(ids.prefix(admitted)))
        guard !requested.isEmpty else { return [:] }
        var result: [String: String] = [:]
        try pointRead { db in
            for chunk in Self.chunks(of: requested, size: Self.pointReadStatementIDs) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.id, source.id FROM song s JOIN source ON source.key = s.sourceKey
                        WHERE s.id IN (\(Self.placeholders(chunk.count)))
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    let id: String = row[0]
                    let source: String = row[1]
                    result[id] = source
                }
            }
        }
        return result
    }

    /// 同 `rowids(forIDs:)`(id → 行号,保持顺序,不存在的是 nil),走按 id 的连接。
    public func rowidsAtPoint(forIDs ids: [String]) throws -> [Int32?] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count)
        let requested = Array(ids.prefix(admitted))
        guard !requested.isEmpty else { return [] }
        var byID: [String: Int32] = [:]
        try pointRead { db in
            for chunk in Self.chunks(of: Array(Set(requested)), size: Self.pointReadStatementIDs) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT id, rowid FROM song WHERE id IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    byID[row[0]] = try Self.rowid32(row[1])
                }
            }
        }
        return requested.map { byID[$0] }
    }
}

extension LibraryCatalog {
    /// 同 `bookPlacement(songID:)`(一首歌的书或播客节目 id、类别和书里显示的标题),一次问一批,走按 id 读的连接。
    /// 不在目录里、没有归书的 id 不在结果里;失败照样抛出。
    ///
    /// 播放页、迷你条、Siri 在主线程上问正在放的那本书:扫描入库时池里的两条读连接被整库遍历占着,问一首要排几十秒
    /// (真机的看门狗栈停在 `bookPlacement` 等池里的信号量)。归书表是分组派生的,冻结视图存在期间仍从冻结那一刻读
    /// (`pointReadOfGrouping`)。每句只按主键查至多 `pointReadStatementIDs` 个 id。
    public func bookPlacementsAtPoint(
        songIDs ids: [String]
    ) throws -> [String: (bookID: String, kind: LibraryCatalogContentKind, displayTitle: String?)] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count)
        let requested = Array(Set(ids.prefix(admitted)))
        guard !requested.isEmpty else { return [:] }
        var result: [String: (bookID: String, kind: LibraryCatalogContentKind, displayTitle: String?)] = [:]
        try pointReadOfGrouping { db in
            for chunk in Self.chunks(of: requested, size: Self.pointReadStatementIDs) {
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.id, b.bookID, b.kind, b.displayTitle FROM song s JOIN songBook b ON b.songRowid = s.rowid
                        WHERE s.id IN (\(Self.placeholders(chunk.count))) AND b.bookID IS NOT NULL
                        """,
                    arguments: StatementArguments(chunk)
                )
                while let row = try rows.next() {
                    let id: String = row[0]
                    let kind: Int = row[2]
                    result[id] = (row[1], LibraryCatalogContentKind(rawValue: kind) ?? .spokenWord, row[3])
                }
            }
        }
        return result
    }

    /// 一首歌的 `bookPlacementsAtPoint(songIDs:)`。
    public func bookPlacementAtPoint(
        songID: String
    ) throws -> (bookID: String, kind: LibraryCatalogContentKind, displayTitle: String?)? {
        try bookPlacementsAtPoint(songIDs: [songID])[songID]
    }

    /// 歌曲行内容修订号(`catalogMeta["songs.contentRevision"]`),走按 id 读专用的连接(`pointRead`),
    /// 避免主线程保存快照时排在整库查询占着的读连接池后面。
    public func songsContentRevisionAtPoint() throws -> Int64 {
        try pointRead { db in try Self.songsContentRevision(in: db) }
    }

    /// 按书 id 取该书下的全部歌曲(按库内行号顺序),走 `pointReadOfGrouping` 与 `songBook_book` 索引,
    /// 不占连接池里的读连接。章数超过 `limit`(至多 `LibraryScale.maxMaterializedRows`)时立即返回 `nil`,
    /// 不物化整本书以免大书占住按 id 读的串行连接。
    public func bookSongsAtPoint(
        bookID: String,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> [Song]? {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        return try pointReadOfGrouping { db in
            var rowids: [Int32] = []
            let cursor = try Int64.fetchCursor(
                db,
                sql: "SELECT songRowid FROM songBook WHERE bookID = ? ORDER BY songRowid LIMIT ?",
                arguments: [bookID, cap + 1]
            )
            while let raw = try cursor.next() {
                if rowids.count >= cap { return nil }
                rowids.append(try Self.rowid32(raw))
            }
            guard !rowids.isEmpty else { return [] }
            let byRowid = try Self.songsByRowid(rowids, in: db)
            return rowids.compactMap { byRowid[$0] }
        }
    }
}
