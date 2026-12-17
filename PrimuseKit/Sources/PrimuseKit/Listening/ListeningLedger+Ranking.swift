import Foundation
import GRDB

extension ListeningLedger {
    public struct ChartPreview: Equatable, Sendable {
        public let title: String
        public let playCount: Int
    }

    /// 首页三张榜卡共享一次时间范围筛选。只读前三名,不查询上期名次、曲目副本与播放队列。
    public func chartPreviews(
        period: HomeListeningPeriod, now: Date = Date(), calendar: Calendar = ListeningCalendar.current,
        configuration: ArtistNameConfiguration = .defaultValue
    ) throws -> [HomeListeningCategory: [ChartPreview]] {
        try database.write { db in
            defer { Self.discardScope(db) }
            try Self.scope(db, interval: period.interval(now: now, calendar: calendar), all: period == .all)
            var previews: [HomeListeningCategory: [ChartPreview]] = [:]
            for category in [HomeListeningCategory.songs, .artists, .albums] {
                try Task.checkCancellation()
                try Self.prepareBoard(db, category: category, configuration: configuration, folders: nil)
                let rows = try Row.fetchAll(db, sql: """
                    SELECT (
                        SELECT m.title FROM rankMember m JOIN rankScope s ON s.copyID=m.copyID
                        JOIN listenCopy c ON c.id=m.copyID WHERE m.key=r.key
                        ORDER BY s.latest DESC,s.plays DESC,c.songID LIMIT 1
                    ) AS title, r.plays FROM rankedStats r ORDER BY r.plays DESC,r.seconds DESC,r.key LIMIT 3
                    """)
                previews[category] = rows.map { ChartPreview(title: $0[0], playCount: $0[1]) }
            }
            return previews
        }
    }

    /// Temporary results live only for the duration of a single queue operation.
    /// All-time song charts use the covering rank index instead of scanning events.
    public func ranks(
        period: HomeListeningPeriod, category: HomeListeningCategory, limit: Int,
        now: Date = Date(), calendar: Calendar = ListeningCalendar.current,
        configuration: ArtistNameConfiguration = .defaultValue, folders: LibraryFolderIndex? = nil
    ) throws -> [HomeListeningRank] {
        guard limit > 0 else { return [] }
        // Folder lookups read the catalog. Separate the temporary board from the queue
        // used by catalog sorting to read lifetime counts, avoiding opposite lock order.
        let queue: DatabaseQueue
        if category == .folders {
            guard folders != nil else { return [] }
            queue = try DatabaseQueue(path: "")
            try database.backup(to: queue)
        } else {
            queue = database
        }
        return try queue.write { db in
            defer { Self.discardScope(db) }
            let interval = period.interval(now: now, calendar: calendar)
            let all = period == .all
            if all, category == .songs, try Self.isCurrent(db, at: now) {
                return try Self.allTimeSongs(db, limit: limit)
            }
            try Self.scope(db, interval: interval, all: all)
            var result = try Self.board(
                db, category: category, configuration: configuration, folders: folders, limit: limit)
            if !result.isEmpty, let previous = period.previousInterval(now: now, calendar: calendar) {
                try Self.scope(db, interval: previous, all: false, includeEnd: false)
                try Self.prepareBoard(db, category: category, configuration: configuration, folders: folders)
                let prior = try Row.fetchCursor(
                    db, sql: "SELECT key FROM rankedStats ORDER BY plays DESC,seconds DESC,key")
                let wanted = Set(result.map(\.id))
                var index = 0
                var positions: [String: Int] = [:]
                while let row = try prior.next() {
                    let id: String = row[0]
                    if wanted.contains(id) { positions[id] = index }
                    index += 1
                }
                for i in result.indices where index > 0 {
                    result[i].positionsGained = positions[result[i].id].map { $0 - i }
                    result[i].isNewEntry = positions[result[i].id] == nil
                }
            }
            return result
        }
    }

    static func isCurrent(_ db: Database, at date: Date) throws -> Bool {
        let last = try Double.fetchOne(
            db, sql: "SELECT played FROM listenEvent ORDER BY stamp DESC,played DESC LIMIT 1")
        return (last ?? -.infinity) <= date.timeIntervalSince1970
    }

    static func discardScope(_ db: Database) {
        try? db.execute(
            sql: """
                DROP TABLE IF EXISTS temp.rankScope;
                DROP TABLE IF EXISTS temp.rankMember;
                DROP TABLE IF EXISTS temp.rankedStats
                """)
    }

    static func scope(_ db: Database, interval: DateInterval, all: Bool, includeEnd: Bool = true) throws {
        try db.execute(
            sql: """
                CREATE TEMP TABLE IF NOT EXISTS rankScope(copyID INTEGER PRIMARY KEY, plays INTEGER, seconds REAL, latest REAL);
                DELETE FROM rankScope
                """)
        if all, try isCurrent(db, at: interval.end) {
            try db.execute(
                sql: """
                    INSERT INTO rankScope SELECT id,hits+extra,seconds,max(coalesce(lastAt,0),coalesce(extraAt,0))
                    FROM listenCopy WHERE kind='music' AND hits+extra>0
                    """)
        } else {
            let start = interval.start.timeIntervalSince1970
            let end = interval.end.timeIntervalSince1970
            try db.execute(
                sql: """
                    INSERT INTO rankScope SELECT e.copyID,count(*),sum(e.heard),max(e.played)
                    FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID
                    WHERE e.stamp BETWEEN ? AND ? AND e.played>=? AND e.played \(includeEnd ? "<=" : "<") ? AND c.kind='music'
                    GROUP BY e.copyID
                    """, arguments: [Int64(start), Int64(end), start, end])
            if all {
                try db.execute(
                    sql: """
                        INSERT INTO rankScope SELECT id,extra,0,extraAt FROM listenCopy WHERE extra>0 AND kind='music'
                        ON CONFLICT(copyID) DO UPDATE SET plays=plays+excluded.plays,latest=max(latest,excluded.latest)
                        """)
            }
        }
    }

    static func ensureCredits(_ db: Database, configuration: ArtistNameConfiguration) throws {
        let config = configuration.normalized()
        if try value(db, "artistConfig") != config.cacheSignature {
            try db.execute(sql: "DELETE FROM listenCredit")
            try set(db, "artistConfig", config.cacheSignature)
        }
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT c.id,c.artist FROM listenCopy c JOIN rankScope s ON s.copyID=c.id
                WHERE NOT EXISTS (SELECT 1 FROM listenCredit WHERE copyID=c.id)
                """)
        let insert = try db.makeStatement(sql: "INSERT OR IGNORE INTO listenCredit VALUES(?,?,?)")
        while let row = try rows.next() {
            try Task.checkCancellation()
            let id: Int64 = row[0]
            let names = ArtistNameParser.names(rawName: row[1], sourceNames: nil, configuration: config)
                .filter { !PlaceholderArtistPolicy.isPlaceholder($0) }
            for name in names.isEmpty ? [""] : names {
                try insert.execute(arguments: [id, ArtistIdentityPolicy.groupingKey(name), name])
            }
        }
    }

    static func prepareBoard(
        _ db: Database, category: HomeListeningCategory, configuration: ArtistNameConfiguration,
        folders: LibraryFolderIndex?
    ) throws {
        try db.execute(
            sql: """
                DROP TABLE IF EXISTS temp.rankedStats;
                CREATE TEMP TABLE IF NOT EXISTS rankMember(
                    key TEXT, copyID INTEGER, title TEXT, subtitle TEXT, PRIMARY KEY(key,copyID)
                ) WITHOUT ROWID;
                DELETE FROM rankMember
                """)
        switch category {
        case .songs:
            try db.execute(
                sql: """
                    INSERT INTO rankMember SELECT json_array('songs',t.stableID),c.id,c.title,c.artist
                    FROM rankScope s JOIN listenCopy c ON c.id=s.copyID JOIN trackTotal t ON t.groupID=c.groupID
                    """)
        case .artists:
            try ensureCredits(db, configuration: configuration)
            try db.execute(
                sql: """
                    INSERT INTO rankMember SELECT json_array('artists',a.artistKey),a.copyID,a.artist,''
                    FROM rankScope s JOIN listenCredit a ON a.copyID=s.copyID WHERE a.artist<>''
                    """)
        case .albums:
            try db.execute(
                sql: """
                    INSERT INTO rankMember SELECT json_array('albums',c.album,c.artist),c.id,c.album,c.artist
                    FROM rankScope s JOIN listenCopy c ON c.id=s.copyID WHERE trim(c.album)<>''
                    """)
        case .folders:
            if let folders { try folderMembers(db, folders) }
        }
        try db.execute(
            sql: """
                CREATE TEMP TABLE rankedStats AS
                SELECT m.key,sum(s.plays) plays,sum(s.seconds) seconds,count(DISTINCT c.groupID) songs
                FROM rankMember m JOIN rankScope s ON s.copyID=m.copyID JOIN listenCopy c ON c.id=m.copyID GROUP BY m.key
                """)
    }

    static func folderMembers(_ db: Database, _ folders: LibraryFolderIndex) throws {
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT c.id,c.songID,c.sourceID,l.visibleID FROM rankScope s
                JOIN listenCopy c ON c.id=s.copyID LEFT JOIN listenLink l ON l.copyID=c.id
                """)
        let insert = try db.makeStatement(sql: "INSERT OR IGNORE INTO rankMember VALUES (?,?,?,?)")
        while true {
            try Task.checkCancellation()
            var batch: [(Int64, String, String, String?)] = []
            while batch.count < 512, let row = try rows.next() { batch.append((row[0], row[1], row[2], row[3])) }
            guard !batch.isEmpty else { return }
            let nodes = folders.nodeIDs(containingSongIDs: Set(batch.flatMap { [$0.1, $0.3].compactMap { $0 } }))
            for (copy, song, source, link) in batch {
                guard let id = nodes[song] ?? link.flatMap({ nodes[$0] }), id.sourceID == source || source.isEmpty,
                    let node = folders.node(withID: id), node.kind == .folder || node.kind == .scanRoot
                else { continue }
                let key = HomeListeningRanking.GroupKey(
                    category: .folders,
                    components: [
                        id.sourceID, id.kind.rawValue, id.normalizedRelativePath,
                    ]
                ).id
                try insert.execute(arguments: [
                    key, copy, node.displayName ?? "", folders.sourceNode(for: id.sourceID)?.displayName ?? "",
                ])
            }
        }
    }

    static func allTimeSongs(_ db: Database, limit: Int) throws -> [HomeListeningRank] {
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT groupID,json_array('songs',stableID),plays,seconds FROM trackTotal
                ORDER BY plays DESC,seconds DESC,stableID LIMIT ?
                """, arguments: [min(500, limit)])
        var result: [HomeListeningRank] = []
        while let row = try rows.next() {
            try Task.checkCancellation()
            let group: Int64 = row[0]
            let copies = try Row.fetchCursor(
                db,
                sql: """
                    SELECT c.id,c.songID,c.groupID,c.title,c.artist,max(coalesce(c.lastAt,0),coalesce(c.extraAt,0)) recent
                    FROM listenCopy c WHERE c.groupID=? AND c.kind='music'
                    ORDER BY c.hits+c.extra DESC,recent DESC,c.songID LIMIT 512
                    """, arguments: [group])
            let rank = try makeRank(db, id: row[1], plays: row[2], seconds: row[3], songCount: 1, copies: copies)
            result.append(rank)
        }
        return result
    }

    static func board(
        _ db: Database, category: HomeListeningCategory, configuration: ArtistNameConfiguration,
        folders: LibraryFolderIndex? = nil, limit: Int
    ) throws -> [HomeListeningRank] {
        try prepareBoard(db, category: category, configuration: configuration, folders: folders)
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT key,plays,seconds,songs FROM rankedStats ORDER BY plays DESC,seconds DESC,key LIMIT ?
                """, arguments: [min(500, max(0, limit))])
        var result: [HomeListeningRank] = []
        while let row = try rows.next() {
            try Task.checkCancellation()
            let id: String = row[0]
            let copies = try Row.fetchCursor(
                db,
                sql: """
                    SELECT c.id,c.songID,c.groupID,m.title,m.subtitle,s.latest FROM rankMember m
                    JOIN rankScope s ON s.copyID=m.copyID JOIN listenCopy c ON c.id=m.copyID
                    WHERE m.key=? ORDER BY s.plays DESC,s.latest DESC,c.songID LIMIT ?
                    """, arguments: [id, category == .songs ? 512 : max(25, 5000 / max(1, limit))])
            result.append(try makeRank(db, id: id, plays: row[1], seconds: row[2], songCount: row[3], copies: copies))
        }
        return result
    }

    static func makeRank(
        _ db: Database, id: String, plays: Int, seconds: Double, songCount: Int, copies: RowCursor
    ) throws -> HomeListeningRank {
        var positions: [Int64: Int] = [:]
        var groups: [[String]] = []
        var title = ""
        var subtitle = ""
        var latest = -Double.infinity
        var folderID: LibraryFolderNodeID?
        if let key = try? JSONDecoder().decode([String].self, from: Data(id.utf8)), key.count == 4,
            key[0] == "folders", let kind = LibraryFolderNodeKind(rawValue: key[2])
        {
            folderID = .init(sourceID: key[1], kind: kind, normalizedRelativePath: key[3])
        }
        while let row = try copies.next() {
            let copy: Int64 = row[0]
            let songID: String = row[1]
            let group: Int64 = row[2]
            let recent: Double = row[5]
            if recent > latest {
                latest = recent
                title = row[3]
                subtitle = row[4]
            }
            let i = positions[group] ?? groups.count
            if i == groups.count {
                groups.append([])
                positions[group] = i
            }
            if !groups[i].contains(songID) { groups[i].append(songID) }
            let aliases = try String.fetchAll(
                db, sql: "SELECT visibleID FROM listenLink WHERE copyID=? ORDER BY fixed DESC LIMIT 8",
                arguments: [copy])
            for alias in aliases where !groups[i].contains(alias) { groups[i].append(alias) }
        }
        return HomeListeningRank(
            id: id, title: title, subtitle: subtitle, songIDs: groups.flatMap { $0 }, songGroups: groups,
            artworkSongID: groups.first?.first, folderID: folderID, playCount: plays, listenedSeconds: seconds,
            positionsGained: nil, totalSongCount: songCount
        )
    }
}
