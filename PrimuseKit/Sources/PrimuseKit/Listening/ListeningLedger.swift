import Foundation
import GRDB

/// Long-lived listening records. Copy identifiers belong to this store, never to the
/// replaceable music catalog. A recording may have several independently playable copies.
public final class ListeningLedger: Sendable {
    public struct Play: Sendable {
        public let songID: String
        public let canonicalID: String
        public let title: String
        public let artist: String
        public let album: String
        public let playedAt: Date
        public let listenedSec: TimeInterval
        public let sourceID: String
        public let kind: ListeningSpace
        public let filePath: String?
        public let serverLibraryID: String?
        public let duration: TimeInterval?
        public let genre: String?
        public let year: Int?
        public let artworkKey: String?

        public init(
            songID: String, canonicalID: String? = nil, title: String, artist: String, album: String,
            playedAt: Date, listenedSec: TimeInterval, sourceID: String, kind: ListeningSpace = .music,
            filePath: String? = nil, serverLibraryID: String? = nil, duration: TimeInterval? = nil,
            genre: String? = nil, year: Int? = nil, artworkKey: String? = nil
        ) {
            self.songID = songID
            self.canonicalID = canonicalID ?? songID
            self.title = title
            self.artist = artist
            self.album = album
            self.playedAt = playedAt
            self.listenedSec = listenedSec.isFinite ? max(0, listenedSec) : 0
            self.sourceID = sourceID
            self.kind = kind
            self.filePath = filePath
            self.serverLibraryID = serverLibraryID
            self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            self.genre = genre
            self.year = year
            self.artworkKey = artworkKey
        }
    }

    public struct Total: Sendable, Equatable {
        public let count: Int
        public let seconds: TimeInterval
        public let last: Date?
    }

    private static func execute(_ db: Database, _ sql: String, _ arguments: StatementArguments) throws {
        try db.cachedStatement(sql: sql).execute(arguments: arguments)
    }

    public enum Failure: Error { case invalidDate, invalidArchive, inconsistentHistory }

    let database: DatabaseQueue
    public static let filename = "listening-history.sqlite"

    public init(path: String) throws {
        var config = Configuration()
        config.label = "Primuse listening history"
        config.busyMode = .timeout(5)
        database = try DatabaseQueue(path: path, configuration: config)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("listening-v1") { db in
            try db.execute(
                sql: """
                    CREATE TABLE ledgerState (name TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
                    CREATE TABLE listenCopy (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, songID TEXT NOT NULL UNIQUE, sourceID TEXT NOT NULL,
                        groupID INTEGER NOT NULL DEFAULT 0, core TEXT NOT NULL,
                        title TEXT NOT NULL, artist TEXT NOT NULL, album TEXT NOT NULL,
                        duration REAL, genre TEXT, releaseYear INTEGER, artworkKey TEXT,
                        filePath TEXT, serverLibraryID TEXT, kind TEXT NOT NULL,
                        hits INTEGER NOT NULL DEFAULT 0, seconds REAL NOT NULL DEFAULT 0,
                        firstAt REAL, lastAt REAL, extra INTEGER NOT NULL DEFAULT 0, extraAt REAL
                    );
                    CREATE INDEX listenCore ON listenCopy(core);
                    CREATE INDEX listenGroup ON listenCopy(groupID);
                    CREATE TABLE listenLink (
                        copyID INTEGER NOT NULL REFERENCES listenCopy(id) ON DELETE CASCADE,
                        visibleID TEXT NOT NULL, fixed INTEGER NOT NULL, PRIMARY KEY(copyID, visibleID)
                    ) WITHOUT ROWID;
                    CREATE INDEX reverseLink ON listenLink(visibleID);
                    CREATE TABLE listenEvent (
                        stamp INTEGER NOT NULL, copyID INTEGER NOT NULL REFERENCES listenCopy(id),
                        played REAL NOT NULL, heard REAL NOT NULL, pending INTEGER NOT NULL,
                        PRIMARY KEY(stamp, copyID)
                    ) WITHOUT ROWID;
                    CREATE INDEX copyTime ON listenEvent(copyID,stamp);
                    CREATE INDEX pendingTime ON listenEvent(stamp) WHERE pending=1;
                    CREATE TABLE trackTotal (
                        groupID INTEGER PRIMARY KEY, stableID TEXT NOT NULL,
                        plays INTEGER NOT NULL, seconds REAL NOT NULL, firstAt REAL, lastAt REAL
                    );
                    CREATE INDEX listenRank ON trackTotal(plays DESC, seconds DESC, stableID);
                    CREATE TABLE listenActivity (
                        day REAL NOT NULL, hour INTEGER NOT NULL, plays INTEGER NOT NULL,
                        seconds REAL NOT NULL, PRIMARY KEY(day,hour)
                    ) WITHOUT ROWID;
                    CREATE TABLE listenCredit (
                        copyID INTEGER NOT NULL REFERENCES listenCopy(id) ON DELETE CASCADE,
                        artistKey TEXT NOT NULL, artist TEXT NOT NULL, PRIMARY KEY(copyID,artistKey)
                    ) WITHOUT ROWID;
                    """)
        }
        migrator.registerMigration("listening-remix-labels") { db in
            // 只重算同一歌名主体下存在不同标题的分组，保留每份文件的播放事件与同步状态。
            var after = ""
            while true {
                let cores = try String.fetchAll(db, sql: """
                    SELECT core FROM listenCopy WHERE core > ?
                    GROUP BY core HAVING min(title) <> max(title) ORDER BY core LIMIT 128
                    """, arguments: [after])
                guard let last = cores.last else { break }
                for core in cores {
                    try Task.checkCancellation()
                    var dirty = Set<Int64>()
                    try Self.regroup(db, core: core, dirty: &dirty)
                    try Self.updateGroups(db, dirty)
                }
                after = last
            }
        }
        try migrator.migrate(database)
    }

    static func value(_ db: Database, _ name: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM ledgerState WHERE name=?", arguments: [name])
    }

    static func set(_ db: Database, _ name: String, _ value: String) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO ledgerState VALUES (?,?)", arguments: [name, value])
    }

    public func checkpoint(_ name: String) throws -> String? {
        try database.read { try Self.value($0, name) }
    }

    public func mark(_ name: String, _ value: String) throws {
        try database.write { try Self.set($0, name, value) }
    }

    static func cutoff(_ db: Database) throws -> Double {
        try value(db, "clear").flatMap(Double.init) ?? Date.distantPast.timeIntervalSince1970
    }

    /// Keep the high-water mark even when the recent window is already empty.
    public func clear(before instant: Date, all: Bool = false) throws {
        try database.write { db in
            let bound = max(try Self.cutoff(db), instant.timeIntervalSince1970)
            try Self.set(db, "clear", String(bound))
            if all {
                try db.execute(
                    sql:
                        "DELETE FROM listenEvent; DELETE FROM listenCopy; DELETE FROM trackTotal; DELETE FROM listenActivity"
                )
            } else {
                try db.execute(sql: "DELETE FROM listenEvent WHERE played < ?", arguments: [bound])
                guard db.changesCount > 0 else { return }
                try db.execute(
                    sql: """
                        DELETE FROM listenCopy WHERE NOT EXISTS (SELECT 1 FROM listenEvent WHERE copyID=listenCopy.id);
                        UPDATE listenCopy SET
                          (hits,seconds,firstAt,lastAt)=(SELECT count(*),sum(heard),min(played),max(played)
                              FROM listenEvent WHERE copyID=listenCopy.id);
                        DELETE FROM trackTotal;
                        """)
                try Self.repairGroups(db)
                try Self.set(db, "zone", "")
            }
        }
    }

    /// Every source with conflicting metadata is resolved in the same deterministic
    /// order as the existing recording matcher. Data stays separate at the copy level.
    static func regroup(_ db: Database, core: String, dirty: inout Set<Int64>) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id,songID,title,artist,duration,groupID FROM listenCopy
                WHERE core=? ORDER BY songID LIMIT 5000
                """, arguments: [core])
        if rows.count == 1, let row = rows.first, row[0] as Int64 == row[5] as Int64 { return }
        let candidates = rows.map { row in
            ListeningSongIdentity.Member(songID: row[1], title: row[2], artists: [row[3]], duration: row[4])
        }
        let groups = ListeningSongIdentity.groupKeys(candidates)
        let ids: [String: Int64] = Dictionary(uniqueKeysWithValues: rows.map { ($0[1], $0[0]) })
        for row in rows {
            let original: Int64 = row[0]
            let songID: String = row[1]
            let previous: Int64 = row[5]
            let id = groups[songID].flatMap { ids[$0] } ?? original
            guard id != previous else { continue }
            dirty.insert(previous)
            dirty.insert(id)
            try db.execute(sql: "UPDATE listenCopy SET groupID=? WHERE id=?", arguments: [id, original])
        }
    }

    static func updateGroups(_ db: Database, _ dirty: Set<Int64>) throws {
        for id in dirty where id != 0 {
            try execute(db, "DELETE FROM trackTotal WHERE groupID=?", [id])
            try execute(
                db,
                """
                INSERT INTO trackTotal
                SELECT groupID,min(songID),sum(hits+extra),sum(seconds),min(firstAt),max(lastAt)
                FROM listenCopy WHERE groupID=? AND kind='music' GROUP BY groupID HAVING sum(hits+extra)>0
                """, [id])
        }
    }

    static func repairGroups(_ db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO trackTotal
                SELECT groupID,min(songID),sum(hits+extra),sum(seconds),min(firstAt),max(lastAt)
                FROM listenCopy WHERE kind='music' GROUP BY groupID HAVING sum(hits+extra)>0
                """)
    }

    static func activity(_ db: Database, _ date: Date, _ seconds: Double, _ calendar: Calendar) throws {
        let day = calendar.startOfDay(for: date).timeIntervalSince1970
        try execute(
            db,
            """
            INSERT INTO listenActivity VALUES (?,?,1,?)
            ON CONFLICT(day,hour) DO UPDATE SET plays=plays+1,seconds=seconds+excluded.seconds
            """, [day, calendar.component(.hour, from: date), seconds])
    }

    static func ensureCalendar(_ db: Database, _ calendar: Calendar) throws {
        let zone = "\(calendar.identifier):\(calendar.timeZone.identifier)"
        guard try value(db, "zone") != zone else { return }
        try db.execute(sql: "DELETE FROM listenActivity")
        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT e.played,e.heard FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID WHERE c.kind='music'
                """)
        while let row = try cursor.next() {
            try Task.checkCancellation()
            try activity(db, Date(timeIntervalSince1970: row[0]), row[1], calendar)
        }
        try set(db, "zone", zone)
    }

    @discardableResult
    public func insert(
        _ plays: [Play], pending: Bool = true, calendar: Calendar = ListeningCalendar.current,
        progress: (name: String, value: String)? = nil
    ) throws -> Int {
        try database.write { db in
            try Self.ensureCalendar(db, calendar)
            let cutoff = try Self.cutoff(db)
            var batch = Batch(db: db, calendar: calendar)
            for play in plays where play.playedAt.timeIntervalSince1970 >= cutoff {
                try Task.checkCancellation()
                try batch.append(play, pending: pending)
            }
            try batch.finish()
            if let progress { try Self.set(db, progress.name, progress.value) }
            return batch.added
        }
    }

    struct Batch {
        let db: Database
        let calendar: Calendar
        var dirty = Set<Int64>()
        var cores = Set<String>()
        var added = 0

        mutating func copy(for play: Play) throws -> Int64 {
            let old = try Row.fetchOne(
                db.cachedStatement(
                    sql: """
                        SELECT id,groupID,core,title,artist,album,duration,kind,lastAt,genre,releaseYear,artworkKey,filePath,serverLibraryID FROM listenCopy WHERE songID=?
                        """), arguments: [play.songID])
            let timestamp = play.playedAt.timeIntervalSince1970
            if let old {
                let id: Int64 = old[0]
                let group: Int64 = old[1]
                dirty.insert(group)
                let last: Double? = old[8]
                guard last == nil || timestamp >= (last ?? 0) else { return id }
                let duration: Double? = old[6]
                if old[3] as String == play.title, old[4] as String == play.artist, old[5] as String == play.album,
                    play.duration == nil || play.duration == duration, old[7] as String == play.kind.rawValue,
                    play.genre == nil || play.genre == old[9], play.year == nil || play.year == old[10],
                    play.artworkKey == nil || play.artworkKey == old[11],
                    play.filePath == nil || play.filePath == old[12],
                    play.serverLibraryID == nil || play.serverLibraryID == old[13]
                {
                    return id
                }
                if old[3] as String != play.title || old[4] as String != play.artist
                    || (play.duration != nil && play.duration != duration)
                {
                    cores.insert(old[2])
                    cores.insert(ListeningSongIdentity.cachedCoreTitle(play.title))
                }
                if old[7] as String != play.kind.rawValue { try ListeningLedger.set(db, "zone", "") }
                if old[4] as String != play.artist { try ListeningLedger.set(db, "artistConfig", "") }
                try db.execute(
                    sql: """
                        UPDATE listenCopy SET core=?,title=?,artist=?,album=?,duration=coalesce(?,duration),
                           genre=coalesce(?,genre),releaseYear=coalesce(?,releaseYear),artworkKey=coalesce(?,artworkKey),
                           filePath=coalesce(?,filePath),serverLibraryID=coalesce(?,serverLibraryID),kind=? WHERE id=?
                        """,
                    arguments: [
                        ListeningSongIdentity.cachedCoreTitle(play.title), play.title, play.artist, play.album,
                        play.duration, play.genre, play.year, play.artworkKey, play.filePath, play.serverLibraryID,
                        play.kind.rawValue, id,
                    ])
                return id
            }
            let core = ListeningSongIdentity.cachedCoreTitle(play.title)
            try db.execute(
                sql: """
                    INSERT INTO listenCopy(songID,sourceID,core,title,artist,album,duration,genre,releaseYear,artworkKey,filePath,serverLibraryID,kind)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """,
                arguments: [
                    play.songID, play.sourceID, core, play.title, play.artist, play.album, play.duration,
                    play.genre, play.year, play.artworkKey, play.filePath, play.serverLibraryID, play.kind.rawValue,
                ])
            let id = db.lastInsertedRowID
            try db.execute(sql: "UPDATE listenCopy SET groupID=? WHERE id=?", arguments: [id, id])
            dirty.insert(id)
            if !core.isEmpty { cores.insert(core) }
            return id
        }

        mutating func append(_ play: Play, pending: Bool) throws {
            let time = play.playedAt.timeIntervalSince1970
            guard let stamp = Int64(exactly: time.rounded(.towardZero)) else { throw Failure.invalidDate }
            let id = try copy(for: play)
            try ListeningLedger.execute(
                db, "INSERT OR IGNORE INTO listenEvent VALUES(?,?,?,?,?)",
                [stamp, id, time, play.listenedSec, pending ? 1 : 0])
            guard db.changesCount == 1 else {
                if !pending {
                    try ListeningLedger.execute(
                        db, "UPDATE listenEvent SET pending=0 WHERE stamp=? AND copyID=?", [stamp, id])
                }
                return
            }
            added += 1
            try ListeningLedger.execute(
                db,
                """
                UPDATE listenCopy SET hits=hits+1,seconds=seconds+?,
                    firstAt=min(coalesce(firstAt,?),?),lastAt=max(coalesce(lastAt,?),?) WHERE id=?
                """, [play.listenedSec, time, time, time, time, id])
            if play.kind == .music {
                try ListeningLedger.activity(db, play.playedAt, play.listenedSec, calendar)
            }
        }

        mutating func finish() throws {
            for core in cores { try ListeningLedger.regroup(db, core: core, dirty: &dirty) }
            try ListeningLedger.updateGroups(db, dirty)
            dirty.removeAll(keepingCapacity: true)
            cores.removeAll(keepingCapacity: true)
        }
    }
}
