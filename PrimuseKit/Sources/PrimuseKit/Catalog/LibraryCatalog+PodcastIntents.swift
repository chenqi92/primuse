import Foundation
import GRDB

/// Siri 播客起播计划(`podcastPlanForIntent`、`podcastPlanForInProgressEpisode`、`PlayMediaIntentHandler.resolvePodcast`)
/// 在歌曲模型不在内存里时要问目录的两件事:
/// - 一档本机播客节目下可见(且可播)的单集行号,按库内顺序(同 `localPodcastSongs.filter { $0.isPlayable && localPodcastBookIDs[$0.id] == showID }`);
/// - 有收听进度的那些 id 里哪些是可见(且可播)的本机播客单集、各在哪档节目里(同 `PodcastResumeItem` 装着模型时的判定)。
extension LibraryCatalog {
    /// 一档本机播客节目下可见单集的行号,按库内顺序。排除停用源、同名 id 的有声书以及(当 `playableOnly` 为真时)不可播放的条目。
    public func podcastShowRowList(showID: String, playableOnly: Bool = true) throws -> LibraryRowList {
        try reader.read { db in
            let revision = try Self.revision(in: db)
            let read = LibraryCatalogVersionRead(db: db)
            return LibraryRowList(
                rowids: try read.podcastShowRowids(showID: showID, playableOnly: playableOnly),
                revision: revision
            )
        }
    }

    /// 给定 id 里属于可见本机播客单集的节目归属(节目 id 与节目名)。排除停用源和有声书;`playableOnly` 为真时只留可播单集。
    public func visiblePodcastShowPlacements(
        songIDs: some Collection<String>,
        playableOnly: Bool = false
    ) throws -> [String: LibraryCatalogShowPlacement] {
        try reader.read { db in
            try LibraryCatalogVersionRead(db: db).visiblePodcastShowPlacements(
                songIDs: songIDs,
                playableOnly: playableOnly
            )
        }
    }
}

extension LibraryCatalogVersionRead {
    /// 一档本机播客节目下可见单集的行号,按库内顺序(`s.rowid`)。走 `songBook_book` 索引,只触碰该节目的单集。
    public func podcastShowRowids(showID: String, playableOnly: Bool = true) throws -> ContiguousArray<Int32> {
        guard !showID.isEmpty else { return [] }
        let scope = LibrarySongScope(kinds: [.podcast], playableOnly: playableOnly)
        let (scopeSQL, scopeArguments) = try scope.whereClause(in: db)
        var arguments: StatementArguments = [showID, LibraryCatalogContentKind.podcast.rawValue]
        arguments += scopeArguments
        var rowids = ContiguousArray<Int32>()
        let cursor = try Int64.fetchCursor(
            db,
            sql: """
                SELECT s.rowid FROM songBook b
                JOIN song s ON s.rowid = b.songRowid
                JOIN source ON source.key = s.sourceKey
                WHERE b.bookID = ? AND b.kind = ? AND \(scopeSQL)
                ORDER BY s.rowid
                """,
            arguments: arguments
        )
        while let rowid = try cursor.next() {
            rowids.append(try LibraryCatalog.rowid32(rowid))
        }
        return rowids
    }

    /// 给定 id 里属于可见本机播客单集的节目归属(节目 id 与节目名),在同一个目录版本里分批查询。
    public func visiblePodcastShowPlacements(
        songIDs: some Collection<String>,
        playableOnly: Bool = false
    ) throws -> [String: LibraryCatalogShowPlacement] {
        let requested = Array(Set(songIDs))
        guard !requested.isEmpty else { return [:] }
        let scope = LibrarySongScope(kinds: [.podcast], playableOnly: playableOnly)
        let (scopeSQL, scopeArguments) = try scope.whereClause(in: db, filterOnly: true)
        var placements: [String: LibraryCatalogShowPlacement] = [:]
        for chunk in LibraryCatalog.chunks(of: requested) {
            var arguments = StatementArguments(Array(chunk))
            arguments += [LibraryCatalogContentKind.podcast.rawValue]
            arguments += scopeArguments
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.id, b.bookID, k.title FROM song s
                    JOIN source ON source.key = s.sourceKey
                    JOIN songBook b ON b.songRowid = s.rowid
                    LEFT JOIN book k ON k.id = b.bookID AND k.kind = b.kind
                    WHERE s.id IN (\(LibraryCatalog.placeholders(chunk.count)))
                      AND b.kind = ? AND b.bookID IS NOT NULL
                      AND \(scopeSQL)
                    """,
                arguments: arguments
            )
            while let row = try rows.next() {
                placements[row[0]] = LibraryCatalogShowPlacement(showID: row[1], title: row[2])
            }
        }
        return placements
    }
}
