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

// MARK: - 首页的资料库节目

/// 资料库里的一档播客节目(自己的文件标成播客的,或 Audiobookshelf 这类媒体服务的播客库):首页播客那一块要的几样。
public struct LibraryCatalogPodcastShow: Sendable, Equatable, Identifiable {
    /// 节目 id,与节目页、播客页「资料库节目」用的同一个。
    public let id: String
    public let title: String?
    /// 可见的单集有几集。
    public let episodeCount: Int
    /// 最新的几集(歌曲 id),新的在前。
    public let newestEpisodeIDs: [String]

    public init(id: String, title: String?, episodeCount: Int, newestEpisodeIDs: [String]) {
        self.id = id
        self.title = title
        self.episodeCount = episodeCount
        self.newestEpisodeIDs = newestEpisodeIDs
    }
}

extension LibraryCatalog {
    /// 资料库节目按最新一集的日期从新到旧,至多 `limit` 档,每档带最新的 `episodesPerShow` 集。停用源里的单集、有声书不算。
    ///
    /// 日期与节目页的单集列表同一条规则(`SpokenWordBookItem.addedDate`):入库时间与文件修改时间里较早的那个;
    /// Audiobookshelf 的单集入库时把 `dateAdded` 记成发布日期,所以这里就是按发布日期排。
    /// 只沿类别索引看播客单集,不碰音乐;每档再按节目索引取它自己的几集。
    public func recentPodcastShows(limit: Int, episodesPerShow: Int = 1) throws -> [LibraryCatalogPodcastShow] {
        guard limit > 0 else { return [] }
        return try reader.read { db in
            let podcast = LibraryCatalogContentKind.podcast.rawValue
            let scope = LibrarySongScope(kinds: [.podcast])
            let date = """
                CASE WHEN s.lastModified >= \(SpokenWordBookItem.earliestReportedModification)
                     THEN min(s.dateAdded, s.lastModified) ELSE s.dateAdded END
                """

            let (scopeSQL, scopeArguments) = try scope.whereClause(in: db)
            var arguments = scopeArguments
            arguments += [limit]
            let shows = try Row.fetchAll(
                db,
                sql: """
                    SELECT b.bookID, count(*), max(\(date)) AS newest
                    FROM song s CROSS JOIN songBook b ON b.songRowid = s.rowid
                    WHERE \(scopeSQL) AND b.kind = \(podcast) AND b.bookID IS NOT NULL
                    GROUP BY b.bookID
                    ORDER BY newest DESC, b.bookID
                    LIMIT ?
                    """,
                arguments: arguments
            )

            let (filterSQL, filterArguments) = try scope.whereClause(in: db, filterOnly: true)
            return try shows.map { row in
                let showID: String = row[0]
                var arguments: StatementArguments = [showID]
                arguments += filterArguments
                arguments += [max(1, episodesPerShow)]
                let episodeIDs = try String.fetchAll(
                    db,
                    sql: """
                        SELECT s.id FROM songBook b CROSS JOIN song s ON s.rowid = b.songRowid
                        WHERE b.bookID = ? AND b.kind = \(podcast) AND \(filterSQL)
                        ORDER BY \(date) DESC, s.rowid DESC
                        LIMIT ?
                        """,
                    arguments: arguments
                )
                let title = try String.fetchOne(
                    db, sql: "SELECT title FROM book WHERE id = ? AND kind = \(podcast)", arguments: [showID]
                )
                return LibraryCatalogPodcastShow(
                    id: showID, title: title, episodeCount: row[1], newestEpisodeIDs: episodeIDs
                )
            }
        }
    }
}
