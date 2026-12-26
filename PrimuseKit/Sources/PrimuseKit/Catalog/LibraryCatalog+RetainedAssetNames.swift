import Foundation
import GRDB

public struct LibraryCatalogRetainedAssetMatch: Sendable, Equatable {
    // crash-pattern: allow song-id-collection-property bounded subset of removed-source candidate IDs still present in catalog
    public let survivingCandidateSongIDs: Set<String>
    public let retainedCoverNames: Set<String>
    public let retainedLyricsNames: Set<String>

    public init(
        survivingCandidateSongIDs: Set<String> = [],
        retainedCoverNames: Set<String> = [],
        retainedLyricsNames: Set<String> = []
    ) {
        self.survivingCandidateSongIDs = survivingCandidateSongIDs
        self.retainedCoverNames = retainedCoverNames
        self.retainedLyricsNames = retainedLyricsNames
    }
}

extension LibraryCatalog {
    /// Checks whether the catalog is settled enough to prove that an unreferenced
    /// metadata cache file is truly orphaned (`ARCHITECTURE.md` §4).
    public func isReadyForDestructiveAssetCleanup() throws -> Bool {
        try reader.read { db in
            try Self.isReadyForDestructiveAssetCleanup(in: db)
        }
    }

    /// Streams surviving catalog columns without materializing `[Song]` or a
    /// whole-library ID/filename set, returning only matches within the caller's
    /// bounded candidate sets. Returns `nil` when the catalog is mid-import or
    /// recovering from corruption so callers skip destructive cleanup.
    public func retainedAssetMatches(
        candidateSongIDs: Set<String> = [],
        candidateCoverNames: Set<String> = [],
        candidateLyricsNames: Set<String> = [],
        excludingSourceIDs: Set<String> = []
    ) throws -> LibraryCatalogRetainedAssetMatch? {
        try reader.read { db in
            guard try Self.isReadyForDestructiveAssetCleanup(in: db) else {
                return nil
            }
            if candidateSongIDs.isEmpty && candidateCoverNames.isEmpty && candidateLyricsNames.isEmpty {
                return LibraryCatalogRetainedAssetMatch()
            }

            var excludedSourceKeys: [Int64] = []
            for sourceID in excludingSourceIDs.sorted() {
                if let key = try Int64.fetchOne(
                    db,
                    sql: "SELECT key FROM source WHERE id = ?",
                    arguments: [sourceID]
                ) {
                    excludedSourceKeys.append(key)
                }
            }
            let exclusionClause = excludedSourceKeys.isEmpty
                ? nil
                : "s.sourceKey NOT IN (\(excludedSourceKeys.map(String.init).joined(separator: ",")))"

            var survivingIDs = Set<String>()
            var retainedCovers = Set<String>()
            var retainedLyrics = Set<String>()

            if !candidateSongIDs.isEmpty && candidateCoverNames.isEmpty && candidateLyricsNames.isEmpty {
                let ordered = Array(candidateSongIDs)
                var start = 0
                while start < ordered.count {
                    let end = min(start + 400, ordered.count)
                    let slice = Array(ordered[start..<end])
                    let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                    var sql = "SELECT s.id FROM song s WHERE s.id IN (\(placeholders))"
                    if let exclusionClause { sql += " AND \(exclusionClause)" }
                    let cursor = try String.fetchCursor(db, sql: sql, arguments: StatementArguments(slice))
                    try cursor.forEachReleasingTemporaries { id in
                        survivingIDs.insert(id)
                        return true
                    }
                    start = end
                }
                return LibraryCatalogRetainedAssetMatch(survivingCandidateSongIDs: survivingIDs)
            }

            var whereTerms: [String] = []
            if let exclusionClause { whereTerms.append(exclusionClause) }
            if candidateSongIDs.isEmpty {
                var assetTerms: [String] = []
                if !candidateCoverNames.isEmpty {
                    assetTerms.append("(s.coverArtFileName IS NOT NULL AND s.coverArtFileName <> '')")
                }
                if !candidateLyricsNames.isEmpty {
                    assetTerms.append("(s.lyricsFileName IS NOT NULL AND s.lyricsFileName <> '')")
                }
                if !assetTerms.isEmpty {
                    whereTerms.append("(\(assetTerms.joined(separator: " OR ")))")
                }
            }
            let whereSQL = whereTerms.isEmpty ? "" : " WHERE " + whereTerms.joined(separator: " AND ")
            let sql = "SELECT s.id, s.coverArtFileName, s.lyricsFileName FROM song s\(whereSQL)"
            let rows = try Row.fetchCursor(db, sql: sql)
            try rows.forEachReleasingTemporaries { row in
                if !candidateSongIDs.isEmpty {
                    let id: String = row[0]
                    if candidateSongIDs.contains(id) {
                        survivingIDs.insert(id)
                    }
                }
                if !candidateCoverNames.isEmpty, let cover: String = row[1], candidateCoverNames.contains(cover) {
                    retainedCovers.insert(cover)
                }
                if !candidateLyricsNames.isEmpty, let lyrics: String = row[2], candidateLyricsNames.contains(lyrics) {
                    retainedLyrics.insert(lyrics)
                }
                return true
            }
            return LibraryCatalogRetainedAssetMatch(
                survivingCandidateSongIDs: survivingIDs,
                retainedCoverNames: retainedCovers,
                retainedLyricsNames: retainedLyrics
            )
        }
    }

    private static func isReadyForDestructiveAssetCleanup(in db: Database) throws -> Bool {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT key, value FROM catalogMeta WHERE key IN (?, ?)",
            arguments: [MetaKey.importState, MetaKey.rebuiltAfterCorruptionAt]
        )
        for row in rows {
            let key: String = row[0]
            let value: String = row[1]
            if key == MetaKey.importState, !value.isEmpty, value != "complete" {
                return false
            }
            if key == MetaKey.rebuiltAfterCorruptionAt, !value.isEmpty {
                return false
            }
        }
        return true
    }
}
