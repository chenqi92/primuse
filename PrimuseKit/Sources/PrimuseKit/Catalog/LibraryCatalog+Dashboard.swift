import Foundation
import GRDB

/// 一个范围里歌曲的几项统计(Mac 首页的资料库健康度与主卡):首数、可播放的、总时长、带封面引用的、
/// 带歌词文件引用的、没有歌词文件也不算缺的。口径与逐首数内存里的歌相同:时长按 `max(0, duration)` 加(`durationKey`),
/// 可播放、有封面、有歌词文件读写入时算好的标志位(`LibraryCatalogSongFlags`)。
public struct LibraryCatalogSongStatistics: Sendable, Equatable {
    public var count: Int
    public var playableCount: Int
    public var totalDuration: Double
    public var withCoverCount: Int
    public var withLyricsFileCount: Int
    /// 没有歌词文件引用,按流派或歌名本来就不该有歌词的(`LyricsExpectationPolicy`)。
    public var lyricsNotExpectedCount: Int

    public init(count: Int = 0, playableCount: Int = 0, totalDuration: Double = 0,
                withCoverCount: Int = 0, withLyricsFileCount: Int = 0, lyricsNotExpectedCount: Int = 0) {
        self.count = count
        self.playableCount = playableCount
        self.totalDuration = totalDuration
        self.withCoverCount = withCoverCount
        self.withLyricsFileCount = withLyricsFileCount
        self.lyricsNotExpectedCount = lyricsNotExpectedCount
    }
}

extension LibraryCatalog {
    /// 范围里歌曲的统计,一句聚合,不物化歌曲。
    public func songStatistics(_ scope: LibrarySongScope) throws -> LibraryCatalogSongStatistics {
        try reader.read { db in
            let (sql, arguments) = try scope.whereClause(in: db, indexingKind: scope.indexesKindInAggregates)
            let lyricsNotExpected = try Self.lyricsNotExpectedTerm(in: db)
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT count(*),
                           total((s.flags & \(LibraryCatalogSongFlags.playable)) != 0),
                           total(s.durationKey),
                           total((s.flags & \(LibraryCatalogSongFlags.hasCover)) != 0),
                           total((s.flags & \(LibraryCatalogSongFlags.hasLyricsFile)) != 0),
                           count(CASE WHEN (s.flags & \(LibraryCatalogSongFlags.hasLyricsFile)) = 0 AND \(lyricsNotExpected) THEN 1 END)
                    FROM song s WHERE \(sql)
                    """,
                arguments: arguments
            ) else { return LibraryCatalogSongStatistics() }
            let playable: Double = row[1]
            let cover: Double = row[3]
            let lyrics: Double = row[4]
            return LibraryCatalogSongStatistics(
                count: row[0], playableCount: Int(playable), totalDuration: row[2],
                withCoverCount: Int(cover), withLyricsFileCount: Int(lyrics),
                lyricsNotExpectedCount: row[5]
            )
        }
    }

    /// 「本来就不该有歌词」写成条件(歌曲表别名 `s`),判断在 `LyricsExpectationPolicy`:流派名字先在这里认好,语句里
    /// 只剩几个引用,从流派表取出那些歌的行号一次,逐行比对;流派没说的再看歌名。写在 `CASE WHEN` 里用:命中一条就不再往下比,
    /// 有歌词的歌一条也不比。没有大小写的字样用 `instr`,比 `LIKE` 快得多,命中的相同。
    static func lyricsNotExpectedTerm(in db: Database) throws -> String {
        var refs: [LyricsExpectationPolicy.GenreHint: [Int64]] = [:]
        let names = try Row.fetchCursor(db, sql: "SELECT ref, name FROM genreName")
        while let row = try names.next() {
            let hint = LyricsExpectationPolicy.hint(ofGenre: row[1])
            if hint != .open { refs[hint, default: []].append(row[0]) }
        }
        func list(_ hints: LyricsExpectationPolicy.GenreHint...) -> String {
            hints.flatMap { refs[$0] ?? [] }.map { String($0) }.joined(separator: ",")
        }
        var terms = LyricsExpectationPolicy.titleMarks.map { mark -> String in
            mark.utf8.allSatisfy({ $0 < 0x80 }) ? "s.title LIKE '%\(mark)%'" : "instr(s.title, '\(mark)') > 0"
        }
        let (backing, leads) = (LyricsExpectationPolicy.backingTrackMark, LyricsExpectationPolicy.backingTrackLeads)
        terms.append("(instr(s.title, '\(backing)') > 0 AND s.title GLOB '*[\(leads)]\(backing)*')")
        if refs[.instrumental] != nil || refs[.classical] != nil {
            terms.insert("""
                s.rowid IN (
                    SELECT songRowid FROM songGenre WHERE genreRef IN (\(list(.instrumental)))
                    UNION
                    SELECT g.songRowid FROM songGenre g WHERE g.genreRef IN (\(list(.classical))) AND NOT EXISTS (
                        SELECT 1 FROM songGenre o WHERE o.songRowid = g.songRowid
                            AND o.genreRef NOT IN (\(list(.instrumental, .classical, .qualifier)))
                    )
                )
                """, at: 0)
        }
        return "(\(terms.joined(separator: " OR ")))"
    }

    /// 范围里最新加入的 `limit` 首的行号:按 `dateAdded` 从新到旧,加入时间相同的保持库内顺序
    /// (与对库内顺序的歌做稳定排序 `sorted { $0.dateAdded > $1.dateAdded }` 的前 `limit` 首相同;
    /// 歌曲列表的「加入时间」降序把同一时间的行倒过来排,不是这个顺序)。
    public func newestSongRowList(_ scope: LibrarySongScope, limit: Int) throws -> LibraryRowList {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        return try rowList(orderBy: "s.dateAdded DESC, s.rowid ASC", limit: cap) { db in try scope.whereClause(in: db) }
    }
}
