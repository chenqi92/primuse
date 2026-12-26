import Foundation
import GRDB

extension LibraryCatalog {
    public static let maxMatchingArtistCandidateLimit = 50

    /// 批量按候选艺人名在单次只读事务中查找曲库内的可见艺人（走 `artistRef.id` 唯一索引，零整库扫描），
    /// 保持候选先后顺序、排除指定艺人及占位署名，并限制最多处理 50 个候选。
    public func matchingVisibleArtists(
        candidateNames: [String],
        excludingArtistID: String? = nil,
        excludingArtistName: String? = nil,
        limit: Int = maxMatchingArtistCandidateLimit
    ) throws -> [Artist] {
        guard limit > 0, !candidateNames.isEmpty else { return [] }
        let boundedLimit = min(limit, LibraryScaleGuard.admitMaterialization(count: limit))
        let orderedIDs = Self.boundedMatchingArtistLookupIDs(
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
                           WHERE st.artistRef = a.key AND \(Self.collectedStatTerm) AND st.sourceKey IN (\(Self.enabledSourcesSQL)))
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

    static func boundedMatchingArtistLookupIDs(
        from candidateNames: [String],
        excludingArtistID: String? = nil,
        excludingArtistName: String? = nil,
        maxCandidates: Int = maxMatchingArtistCandidateLimit
    ) -> [String] {
        let cap = min(max(0, maxCandidates), maxMatchingArtistCandidateLimit)
        guard cap > 0, !candidateNames.isEmpty else { return [] }

        var seenKeys = Set<String>()
        var seenIDs = Set<String>()
        if let excludingArtistID, !excludingArtistID.isEmpty {
            seenIDs.insert(excludingArtistID)
        }
        if let excludingArtistName {
            let selfKey = ArtistIdentityPolicy.groupingKey(excludingArtistName)
            if !selfKey.isEmpty {
                seenKeys.insert(selfKey)
                seenIDs.insert(LibraryGroupingReference.hashID(selfKey))
            }
        }

        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(min(candidateNames.count, cap))
        for rawName in candidateNames.prefix(cap) {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !PlaceholderArtistPolicy.isPlaceholder(trimmed),
                  !TagCleanupPolicy.isPlaceholder(trimmed) else { continue }
            let key = ArtistIdentityPolicy.groupingKey(trimmed)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { continue }
            let id = LibraryGroupingReference.hashID(key)
            guard seenIDs.insert(id).inserted else { continue }
            orderedIDs.append(id)
        }
        return orderedIDs
    }
}
