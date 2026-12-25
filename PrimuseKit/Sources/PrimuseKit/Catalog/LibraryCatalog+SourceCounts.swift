import Foundation
import GRDB

/// 一个音乐源的歌数:`total` 与 `songCountsBySource(.everything)` 同(含停用源、含不可播放的行、含标成「不放进资料库」的),
/// `playable` 与 `songCountsBySource(LibrarySongScope(includesDisabledSources: false, playableOnly: true))` 同
/// (停用源里的、标成「不放进资料库」的不算,只算可播放的行)。
public struct LibrarySourceSongCounts: Sendable, Equatable {
    public var total: Int
    public var playable: Int
    /// `total` 里标成「不放进资料库」的那些(停用的源也照数):资料库里看得见几首要减掉它,扫描核对「源里有几首」照旧看 `total`。
    public var excluded: Int

    public init(total: Int, playable: Int, excluded: Int = 0) {
        self.total = total
        self.playable = playable
        self.excluded = excluded
    }
}

extension Dictionary where Key == String, Value == LibrarySourceSongCounts {
    /// 每个源的总数,同 `songCountsBySource(.everything)`。
    public var totals: [String: Int] { mapValues(\.total) }

    /// 有可播放歌的源与它们的可播放数,同 `songCountsBySource` 在可播放范围里的结果(没有可播放歌的源不在里面)。
    public var playableCounts: [String: Int] { compactMapValues { $0.playable > 0 ? $0.playable : nil } }

    /// 有标成「不放进资料库」的歌的源与它们的首数。
    public var excludedCounts: [String: Int] { compactMapValues { $0.excluded > 0 ? $0.excluded : nil } }
}

extension LibraryCatalog {
    /// 「可播放」的范围:启用的源里、带可播放标记的行。融合查询里的可播放数只从它的 `whereClause` 来,
    /// 不另写一份「什么算可播放」。
    static let playableSourceCountScope = LibrarySongScope(includesDisabledSources: false, playableOnly: true)

    /// 每个源的总数与可播放数,一次 `GROUP BY` 读完(聚合,不物化行)。两个数与分别问
    /// `songCountsBySource(.everything)`、`songCountsBySource(可播放范围)` 的结果相同。结果大小与音乐源个数同阶。
    public func songAndPlayableCountsBySource() throws -> [String: LibrarySourceSongCounts] {
        try reader.read { db in try Self.fetchSongAndPlayableCounts(in: db) }
    }

    static func fetchSongAndPlayableCounts(in db: Database) throws -> [String: LibrarySourceSongCounts] {
        // 标成「不放进资料库」的另外数、再减掉:条件里带上类别的话,覆盖索引(源 + 标志位)就不够用,要逐行回表。
        var scope = playableSourceCountScope
        scope.includesExcluded = true
        let (playableSQL, arguments) = try scope.whereClause(in: db)
        var result: [String: LibrarySourceSongCounts] = [:]
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT source.id, count(*), sum(CASE WHEN \(playableSQL) THEN 1 ELSE 0 END)
                FROM song s JOIN source ON source.key = s.sourceKey GROUP BY s.sourceKey
                """,
            arguments: arguments
        )
        while let row = try rows.next() {
            let total: Int = row[1]
            let playable: Int = row[2]
            result[row[0]] = LibrarySourceSongCounts(total: total, playable: playable)
        }
        for hidden in try excludedSongCounts(matching: playableSQL, arguments: arguments, in: db) {
            result[hidden.sourceID]?.excluded = hidden.total
            result[hidden.sourceID]?.playable -= hidden.matching
        }
        return result
    }
}

extension LibraryCatalogVersionRead {
    /// 同一个读版本里:每个源的总数与可播放数(一次 `GROUP BY`),并查指定 id 此刻落在哪个源上。
    /// 同 `songCountsAndSources(.everything, forIDs:)`,多带一份可播放数,不多扫一遍表。
    public func songAndPlayableCountsAndSources(
        forIDs ids: some Collection<String>
    ) throws -> (counts: [String: LibrarySourceSongCounts], sourcesByID: [String: String]) {
        (try LibraryCatalog.fetchSongAndPlayableCounts(in: db), try sourcesByID(forIDs: ids))
    }
}
