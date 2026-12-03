import Foundation
import GRDB

extension LibraryCatalog {
    /// 批量按候选艺人名在单次只读事务中查找曲库内的可见艺人（走 `artistRef.id` 唯一索引，零整库扫描），
    /// 保持候选先后顺序、排除指定艺人及占位署名，并限制最多处理 50 个候选。
    public func matchingVisibleArtists(
        candidateNames: [String],
        excludingArtistID: String? = nil,
        excludingArtistName: String? = nil,
        limit: Int = SimilarArtistsPolicy.defaultResultLimit
    ) throws -> [Artist] {
        guard limit > 0, !candidateNames.isEmpty else { return [] }
        let boundedLimit = min(limit, LibraryScaleGuard.admitMaterialization(count: limit))
        let orderedIDs = SimilarArtistsPolicy.boundedCandidateLookupIDs(
            from: candidateNames,
            excludingArtistID: excludingArtistID,
            excludingArtistName: excludingArtistName
        )
        guard !orderedIDs.isEmpty else { return [] }

        return try reader.read { db in
            let splits = try Self.visibleSplitsLibrary(in: db)
            let filter = splits ? " AND \(Self.visibleArtistProbe("a.key"))" : ""
            let rows = try Row.fetchAll(db, sql: """
                SELECT a.id, a.name, a.albumCount, a.songCount, a.thumbnailPath,
                       (SELECT total(songCount) FROM artistSourceStat st
                           WHERE st.artistRef = a.key AND st.sourceKey IN (\(Self.enabledSourcesSQL)))
                FROM artistRef r
                JOIN artist a ON a.key = r.ref
                WHERE r.id IN (\(Self.placeholders(orderedIDs.count)))\(filter)
                """, arguments: StatementArguments(orderedIDs))

            var matchedByID: [String: Artist] = [:]
            matchedByID.reserveCapacity(rows.count)
            for row in rows {
                let id: String = row[0]
                let visibleCount: Double = row[5]
                matchedByID[id] = Artist(
                    id: id,
                    name: row[1],
                    albumCount: row[2],
                    songCount: splits ? Int(visibleCount) : row[3],
                    thumbnailPath: row[4]
                )
            }

            var result: [Artist] = []
            result.reserveCapacity(min(boundedLimit, matchedByID.count))
            for id in orderedIDs {
                guard let artist = matchedByID[id] else { continue }
                result.append(artist)
                if result.count == boundedLimit { break }
            }
            return result
        }
    }
}
