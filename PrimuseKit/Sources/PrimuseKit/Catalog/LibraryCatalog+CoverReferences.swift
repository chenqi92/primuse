import Foundation
import GRDB

/// Surviving catalog references that overlap a bounded set of candidate removed assets.
public struct LibraryCatalogRetainedAssetMatches: Sendable, Equatable {
    // crash-pattern: allow song-id-collection-property 仅包含与单批待清理候选曲目重叠的存留 ID，受待清理批次约束
    public var retainedSongIDs: Set<String> = []
    public var protectedCoverNames: Set<String> = []
    public var protectedLyricsNames: Set<String> = []

    public init(
        retainedSongIDs: Set<String> = [],
        protectedCoverNames: Set<String> = [],
        protectedLyricsNames: Set<String> = []
    ) {
        self.retainedSongIDs = retainedSongIDs
        self.protectedCoverNames = protectedCoverNames
        self.protectedLyricsNames = protectedLyricsNames
    }
}

// MARK: - 歌里记着的封面文件

/// 只读封面那一列。整首整首地取，四十万首在真机上要二十多秒的处理器时间，退到后台的那点时间里做不完，下一次又从头来。
extension LibraryCatalog {
    private static let localCover = "s.coverArtFileName <> '' AND instr(s.coverArtFileName, '/') = 0"

    /// Checks which candidate song IDs, cover file names, or lyrics file names are still referenced
    /// by any surviving row in `song` without materializing whole-library `[Song]` arrays.
    public func retainedAssetMatches(
        checkingSongIDs songIDs: Set<String>,
        coverNames: Set<String>,
        lyricsNames: Set<String>
    ) throws -> LibraryCatalogRetainedAssetMatches {
        var matches = LibraryCatalogRetainedAssetMatches()
        guard !songIDs.isEmpty || !coverNames.isEmpty || !lyricsNames.isEmpty else { return matches }
        try reader.read { db in
            for chunk in Self.chunks(of: Array(songIDs)) {
                let rows = try String.fetchCursor(
                    db,
                    sql: "SELECT s.id FROM song s WHERE s.id IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                while let id = try rows.next() {
                    matches.retainedSongIDs.insert(id)
                }
            }
            for chunk in Self.chunks(of: Array(coverNames)) {
                let rows = try String.fetchCursor(
                    db,
                    sql: "SELECT DISTINCT s.coverArtFileName FROM song s WHERE s.coverArtFileName IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                while let name = try rows.next() {
                    matches.protectedCoverNames.insert(name)
                }
            }
            for chunk in Self.chunks(of: Array(lyricsNames)) {
                let rows = try String.fetchCursor(
                    db,
                    sql: "SELECT DISTINCT s.lyricsFileName FROM song s WHERE s.lyricsFileName IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                while let name = try rows.next() {
                    matches.protectedLyricsNames.insert(name)
                }
            }
        }
        return matches
    }

    /// Returns surviving local cover file names referenced by any row in `song` that overlap `candidates`.
    public func retainedLocalCoverNames(among candidates: Set<String>) throws -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        return try reader.read { db in
            var retained = Set<String>()
            for chunk in Self.chunks(of: Array(candidates)) {
                let rows = try String.fetchCursor(
                    db,
                    sql: "SELECT DISTINCT s.coverArtFileName FROM song s WHERE s.coverArtFileName IN (\(Self.placeholders(chunk.count)))",
                    arguments: StatementArguments(chunk)
                )
                while let name = try rows.next() {
                    retained.insert(name)
                }
            }
            return retained
        }
    }

    /// 整库（含停用的源）的歌记着的本机封面文件名：不带路径，也不是网址。
    public func localCoverReferences() throws -> Set<String> {
        try reader.read { db in
            var references = Set<String>()
            let rows = try String.fetchCursor(db, sql: "SELECT s.coverArtFileName FROM song s WHERE \(Self.localCover)")
            try rows.forEachReleasingTemporaries { reference in
                references.insert(reference)
                return true
            }
            return references
        }
    }

    /// 同上，只要这些源里的，加上整轨分出来的歌与 .strm（`Song.isCueTrack`、`Song.isStreamDescriptor`）。
    public func localCoverReferences(ofSources sourceIDs: Set<String>) throws -> Set<String> {
        try reader.read { db in
            var sourceKeys: [String] = []
            for sourceID in sourceIDs.sorted() {
                if let key = try Int64.fetchOne(db, sql: "SELECT key FROM source WHERE id = ?", arguments: [sourceID]) { sourceKeys.append("\(key)") }
            }
            let isWanted = "(s.sourceKey IN (\(sourceKeys.joined(separator: ","))) OR s.flags & \(LibraryCatalogSongFlags.cueTrack) <> 0)"
            // 扩展名先粗筛，是不是真的 .strm 照模型的判法。
            let mayDescribeStream = PrimuseConstants.supportedStreamDescriptorExtensions.sorted()
                .map { "s.filePath LIKE '%.\($0)%'" }.joined(separator: " OR ")
            var references = Set<String>()
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.coverArtFileName, CASE WHEN \(isWanted) THEN NULL ELSE s.filePath END
                FROM song s WHERE \(Self.localCover) AND (\(isWanted) OR \(mayDescribeStream))
                """)
            try rows.forEachReleasingTemporaries { row in
                if let filePath: String = row[1], !Song.isStreamDescriptor(filePath: filePath) { return true }
                references.insert(row[0])
                return true
            }
            return references
        }
    }
}
