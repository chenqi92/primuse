import Foundation
import GRDB

extension ListeningLedger {
    public struct Server: Sendable {
        let sourceID: String
        let payload: ServerListeningStatsPayload
        let plays: ServerListeningPlayIndex
        let aggregateKeys: [String]

        public init(
            sourceID: String, payload: ServerListeningStatsPayload, plays: ServerListeningPlayIndex,
            aggregateKeys: [String]
        ) {
            self.sourceID = sourceID
            self.payload = payload
            self.plays = plays
            self.aggregateKeys = aggregateKeys
        }
    }

    /// A private temporary SQLite file is discarded on close. Its rows can never
    /// enter a local page or become pending iCloud changes.
    public func merging(_ servers: [Server], calendar: Calendar) throws -> ListeningLedger {
        guard !servers.isEmpty else { return self }
        let result = try ListeningLedger(path: "")
        try database.backup(to: result.database, pagesPerStep: 128) { _ in try Task.checkCancellation() }
        try result.database.write { db in
            try Self.ensureCalendar(db, calendar)
            try db.execute(
                sql: """
                    CREATE TEMP TABLE remoteEvents(song TEXT, played REAL, ref INTEGER, PRIMARY KEY(song,played)) WITHOUT ROWID;
                    CREATE TEMP TABLE unknownDuration(played REAL);
                    CREATE TEMP TABLE remoteCounts(song TEXT PRIMARY KEY, plays INTEGER, last REAL, source INTEGER, ref INTEGER) WITHOUT ROWID
                    """)
            for (index, server) in servers.enumerated() {
                try Task.checkCancellation()
                if server.payload.temporalDetail == .events {
                    try Self.mergeEvents(db, server: server, calendar: calendar)
                }
                let totals =
                    server.payload.temporalDetail == .events
                    ? (server.payload.cumulativeTracks ?? []) : server.payload.tracks
                let add = try db.makeStatement(
                    sql: """
                        INSERT INTO remoteCounts VALUES(?,?,?,?,?) ON CONFLICT(song) DO UPDATE SET
                        plays=plays+excluded.plays,source=iif(excluded.last>last,excluded.source,source),
                        ref=iif(excluded.last>last,excluded.ref,ref),last=max(last,excluded.last)
                        """)
                for (ref, item) in totals.enumerated()
                where item.playCount > 0 && server.aggregateKeys.indices.contains(ref) {
                    try Task.checkCancellation()
                    try add.execute(arguments: [
                        server.aggregateKeys[ref], item.playCount,
                        (item.lastPlayedAt ?? .distantPast).timeIntervalSince1970, index, ref,
                    ])
                }
            }
            var batch = Batch(db: db, calendar: calendar)
            let missing = try Row.fetchCursor(
                db,
                sql: """
                    SELECT r.song,r.plays-coalesce(c.hits,0),r.source,r.ref,c.id,c.groupID
                    FROM remoteCounts r LEFT JOIN listenCopy c ON c.songID=r.song
                    WHERE r.plays>coalesce(c.hits,0)
                    """)
            while let row = try missing.next() {
                try Task.checkCancellation()
                let index: Int = row[2]
                let ref: Int = row[3]
                let extra: Int = row[1]
                let server = servers[index]
                let totals =
                    server.payload.temporalDetail == .events
                    ? (server.payload.cumulativeTracks ?? []) : server.payload.tracks
                let item = totals[ref]
                guard let last = item.lastPlayedAt else { continue }
                let id: Int64
                if let existing: Int64 = row[4] {
                    id = existing
                    batch.dirty.insert(row[5])
                } else {
                    id = try batch.copy(
                        for: Play(
                            songID: row[0], title: item.title, artist: item.artist ?? "", album: item.album ?? "",
                            playedAt: last, listenedSec: 0, sourceID: server.sourceID, filePath: item.content?.filePath,
                            serverLibraryID: item.content?.serverLibraryID, genre: item.content?.genre))
                }
                try db.execute(
                    sql: "UPDATE listenCopy SET extra=?,extraAt=? WHERE id=?",
                    arguments: [extra, last.timeIntervalSince1970, id])
                if batch.dirty.count >= 512 { try batch.finish() }
            }
            try batch.finish()
            try db.execute(
                sql:
                    "DROP TABLE remoteEvents; DROP TABLE remoteCounts; CREATE INDEX missingTime ON unknownDuration(played)"
            )
        }
        return result
    }

    public func hasUnknownDuration(in interval: DateInterval) throws -> Bool {
        try database.read { db in
            guard
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_temp_master WHERE name='unknownDuration')") == true
            else { return false }
            return try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM unknownDuration WHERE played BETWEEN ? AND ?)",
                arguments: [interval.start.timeIntervalSince1970, interval.end.timeIntervalSince1970]) ?? false
        }
    }

    private static func mergeEvents(_ db: Database, server: Server, calendar: Calendar) throws {
        try db.execute(sql: "DELETE FROM remoteEvents")
        let insert = try db.makeStatement(sql: "INSERT OR IGNORE INTO remoteEvents VALUES(?,?,?)")
        let plays = server.plays
        for ref in plays.times.indices {
            try Task.checkCancellation()
            try insert.execute(arguments: [plays.songKey(at: ref), plays.times[ref], ref])
        }
        // Walk local starts in order within each recording. Consume only the earliest
        // still-unmatched event in each window, before the next local start.
        let local = try Row.fetchCursor(
            db,
            sql: """
                SELECT c.songID,e.played,max(e.heard,coalesce(c.duration,0)),
                       lead(e.played) OVER (PARTITION BY e.copyID ORDER BY e.stamp)
                FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID WHERE c.kind='music'
                  AND EXISTS(SELECT 1 FROM remoteEvents r WHERE r.song=c.songID)
                """)
        let remove = try db.makeStatement(
            sql: """
                DELETE FROM remoteEvents WHERE song=? AND played=(
                  SELECT min(played) FROM remoteEvents WHERE song=? AND played>=? AND played<=? AND played<?)
                """)
        while let row = try local.next() {
            try Task.checkCancellation()
            let song: String = row[0]
            let start: Double = row[1]
            let duration: Double = row[2]
            let next: Double? = row[3]
            try remove.execute(arguments: [
                song, song, start - MergedListeningHistory.earlyTolerance,
                start + duration + MergedListeningHistory.lateTolerance, next ?? Double.greatestFiniteMagnitude,
            ])
        }
        var batch = Batch(db: db, calendar: calendar)
        let rows = try Row.fetchCursor(db, sql: "SELECT song,ref FROM remoteEvents ORDER BY song,played DESC")
        while let row = try rows.next() {
            try Task.checkCancellation()
            let ref: Int = row[1]
            let e = server.payload.events[Int(plays.eventPositions[ref])]
            try batch.append(
                Play(
                    songID: row[0], title: e.title, artist: e.artist ?? "", album: e.album ?? "",
                    playedAt: e.playedAt, listenedSec: e.listenedSeconds ?? 0, sourceID: server.sourceID,
                    filePath: e.content?.filePath, serverLibraryID: e.content?.serverLibraryID,
                    genre: e.content?.genre), pending: false)
            if e.listenedSeconds == nil {
                try db.execute(
                    sql: "INSERT INTO unknownDuration VALUES(?)", arguments: [e.playedAt.timeIntervalSince1970])
            }
            if batch.dirty.count >= 512 { try batch.finish() }
        }
        try batch.finish()
    }
}
