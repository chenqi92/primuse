import Foundation
import GRDB

extension LibraryCatalog {
    /// 范围内按库内顺序第一首带封面的歌（`LIMIT 1`），没有封面时只走 SQL 过滤而不逐行解码整表 `Song`。
    public func firstSongWithCover(in scope: LibrarySongScope = .visibleMusic) throws -> Song? {
        try reader.read { db in
            let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
            let sql = """
                SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE (\(whereSQL))
                  AND ((s.flags & \(LibraryCatalogSongFlags.hasCover)) != 0
                       OR (s.coverArtFileName IS NOT NULL AND s.coverArtFileName <> ''))
                ORDER BY s.rowid
                LIMIT 1
                """
            guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else { return nil }
            return try LibraryCatalogSongCodec.decode(row)
        }
    }

    /// 某流派下的可见专辑（按年份降序、标题升序）与总数，物化数严格受 `limit` / `LibraryScale.maxMaterializedRows` 限制。
    public func genreAlbums(
        genreID: String,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> (albums: [Album], totalCount: Int) {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        let keys: [Int32] = try reader.read { db in
            let rows = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT a.key
                FROM songGenre g
                JOIN genreName n ON n.ref = g.genreRef
                JOIN song s ON s.rowid = g.songRowid
                JOIN album a ON a.key = s.effectiveAlbumRef
                WHERE n.genreID = ?
                  AND s.kind = 0
                  AND s.sourceKey IN (\(Self.enabledSourcesSQL))
                ORDER BY (a.year IS NULL) ASC, a.year DESC, a.key ASC
                """, arguments: [genreID])
            return try rows.map(Self.rowid32)
        }
        let totalCount = keys.count
        guard cap > 0, !keys.isEmpty else { return ([], totalCount) }
        let materialized = try albums(keys: Array(keys.prefix(cap)), visibleCounts: true)
        let sorted = materialized.sorted { lhs, rhs in
            let lhsYear = lhs.year ?? Int.min
            let rhsYear = rhs.year ?? Int.min
            if lhsYear != rhsYear { return lhsYear > rhsYear }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        return (sorted, totalCount)
    }

    /// 某流派用于背景取色的代表歌曲：优先命中 `preferredIDs` 中第一首可见歌曲，否则取流派内首首带封面/首首可见歌曲（`LIMIT 1`）。
    public func genreBackdropSong(genreID: String, preferredIDs: [String] = []) throws -> Song? {
        if !preferredIDs.isEmpty {
            let preferred = try songs(ids: Array(preferredIDs.prefix(16)), scope: .visibleMusic)
            if let first = preferred.first { return first }
        }
        return try reader.read { db in
            let sql = """
                SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                FROM songGenre g
                JOIN genreName n ON n.ref = g.genreRef
                JOIN song s ON s.rowid = g.songRowid
                JOIN source ON source.key = s.sourceKey
                WHERE n.genreID = ?
                  AND s.kind = 0
                  AND s.sourceKey IN (\(Self.enabledSourcesSQL))
                ORDER BY ((s.flags & \(LibraryCatalogSongFlags.hasCover)) != 0) DESC, s.rowid ASC
                LIMIT 1
                """
            guard let row = try Row.fetchOne(db, sql: sql, arguments: [genreID]) else { return nil }
            return try LibraryCatalogSongCodec.decode(row)
        }
    }
}
