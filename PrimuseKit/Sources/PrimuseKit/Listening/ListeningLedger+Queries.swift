import Foundation
import GRDB

extension ListeningLedger {
    static let metadata = """
        c.songID,c.sourceID,c.title,c.artist,c.album,c.kind,c.filePath,c.serverLibraryID,
        c.duration,c.genre,c.releaseYear,c.artworkKey,coalesce(t.stableID,c.songID)
        """
    static let joined = """
        FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID
        LEFT JOIN trackTotal t ON t.groupID=c.groupID
        """

    static func play(_ row: Row) -> Play {
        Play(
            songID: row[0], canonicalID: row[12], title: row[2], artist: row[3], album: row[4],
            playedAt: Date(timeIntervalSince1970: row[13]), listenedSec: row[14], sourceID: row[1],
            kind: ListeningSpace(rawValue: row[5]) ?? .music, filePath: row[6],
            serverLibraryID: row[7], duration: row[8], genre: row[9], year: row[10], artworkKey: row[11])
    }

    public func page(
        before: (date: Date, id: String)? = nil, after: (date: Date, id: String)? = nil,
        since: Date? = nil, limit: Int,
        pendingOnly: Bool = false, musicOnly: Bool = false
    ) throws -> [Play] {
        guard limit > 0 else { return [] }
        return try database.read { db in
            var predicates = ["1"]
            var args: StatementArguments = []
            if let before {
                let time = before.date.timeIntervalSince1970
                predicates.append("e.stamp<=? AND (e.played, c.songID||'-'||e.stamp)<(?,?)")
                args += [Int64(time), time, before.id]
            }
            if let after {
                let time = after.date.timeIntervalSince1970
                predicates.append("e.stamp>=? AND (e.played, c.songID||'-'||e.stamp)>(?,?)")
                args += [Int64(time), time, after.id]
            }
            if let since {
                predicates.append("e.stamp>=? AND e.played>=?")
                args += [Int64(since.timeIntervalSince1970), since.timeIntervalSince1970]
            }
            if pendingOnly { predicates.append("e.pending=1") }
            if musicOnly { predicates.append("c.kind='music'") }
            args += [min(limit, 5000)]
            let direction = after == nil ? "DESC" : "ASC"
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT \(Self.metadata),e.played,e.heard \(Self.joined)
                    WHERE \(predicates.joined(separator: " AND "))
                    ORDER BY e.stamp \(direction),e.played \(direction),c.songID||'-'||e.stamp \(direction) LIMIT ?
                    """, arguments: args
            ).map(Self.play)
            return after == nil ? rows : Array(rows.reversed())
        }
    }

    public func forEachMusic(since: Date = .distantPast, _ visit: (Play) throws -> Void) throws {
        try database.read { db in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(Self.metadata),e.played,e.heard \(Self.joined)
                    WHERE e.stamp>=? AND e.played>=? AND c.kind='music' ORDER BY e.stamp,e.played,e.copyID
                    """, arguments: [Int64(since.timeIntervalSince1970), since.timeIntervalSince1970])
            while let row = try rows.next() {
                try Task.checkCancellation()
                try visit(Self.play(row))
            }
        }
    }

    public func copies(after index: Int64 = 0, limit: Int = 512) throws -> [(id: Int64, play: Play)] {
        try database.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT \(Self.metadata),coalesce(c.lastAt,c.extraAt,0),0,c.id FROM listenCopy c
                    LEFT JOIN trackTotal t ON t.groupID=c.groupID WHERE c.id>? ORDER BY c.id LIMIT ?
                    """, arguments: [index, min(5000, max(1, limit))]
            ).map { ($0[15], Self.play($0)) }
        }
    }

    public func acknowledge(_ ids: [(songID: String, date: Date)]) throws {
        try database.write { db in
            let statement = try db.makeStatement(
                sql: """
                    UPDATE listenEvent SET pending=0 WHERE stamp=? AND copyID=(SELECT id FROM listenCopy WHERE songID=?)
                    """)
            for id in ids {
                try statement.execute(arguments: [Int64(id.date.timeIntervalSince1970), id.songID])
            }
        }
    }

    public func resetPending() throws {
        try database.write { try $0.execute(sql: "UPDATE listenEvent SET pending=1 WHERE pending=0") }
    }

    /// Links never replace the immutable identity that other devices use for deduplication.
    @discardableResult
    public func link(_ replacements: [String: [String]], permanent: Bool = false) throws -> Bool {
        try database.write { db in
            var changed = false
            for (id, targets) in replacements {
                guard let key = try Int64.fetchOne(db, sql: "SELECT id FROM listenCopy WHERE songID=?", arguments: [id])
                else { continue }
                let wanted = Set(targets.filter { $0 != id })
                let current = try Set(
                    String.fetchAll(
                        db, sql: "SELECT visibleID FROM listenLink WHERE copyID=? AND fixed=?",
                        arguments: [key, permanent]))
                guard current != wanted else { continue }
                try db.execute(sql: "DELETE FROM listenLink WHERE copyID=? AND fixed=?", arguments: [key, permanent])
                for target in wanted {
                    try db.execute(
                        sql: """
                            INSERT INTO listenLink VALUES (?,?,?)
                            ON CONFLICT(copyID,visibleID) DO UPDATE SET fixed=max(fixed,excluded.fixed)
                            """, arguments: [key, target, permanent])
                }
                changed = true
            }
            return changed
        }
    }

    @discardableResult
    public func refreshMetadata(_ plays: [Play]) throws -> Bool {
        try database.write { db in
            var batch = Batch(db: db, calendar: ListeningCalendar.current)
            var changed = false
            for play in plays {
                try Task.checkCancellation()
                guard
                    try Bool.fetchOne(
                        db,
                        sql: """
                            SELECT kind<>? OR coalesce(duration,0)<>coalesce(?,0) OR releaseYear IS NOT ?
                                OR genre IS NOT ? OR artworkKey IS NOT ? FROM listenCopy WHERE songID=?
                            """,
                        arguments: [
                            play.kind.rawValue, play.duration, play.year, play.genre, play.artworkKey, play.songID,
                        ]) == true
                else { continue }
                _ = try batch.copy(for: play)
                changed = true
            }
            try batch.finish()
            return changed
        }
    }

    private static func readTotals(
        _ db: Database, ids: [String]?, since: Date?,
        _ body: ([String: Total]) throws -> Void
    ) throws {
        var args: StatementArguments = []
        if let since { args += [Int64(since.timeIntervalSince1970), since.timeIntervalSince1970] }
        var condition = ""
        if let ids {
            guard !ids.isEmpty else { return }
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            condition = "WHERE visibleID IN (\(placeholders))"
            args += StatementArguments(ids)
        }
        let terms: String
        let events: String
        if since != nil {
            terms = "count(*),sum(e.heard),max(e.played)"
            events = "JOIN listenEvent e ON e.copyID=c.id AND e.stamp>=? AND e.played>=?"
        } else {
            terms = "sum(c.hits),sum(c.seconds),max(c.lastAt)"
            events = ""
        }
        let rows = try Row.fetchCursor(
            db,
            sql: """
                WITH identifiers(visibleID,copyID) AS (
                    SELECT songID,id FROM listenCopy UNION ALL SELECT visibleID,copyID FROM listenLink
                )
                SELECT visibleID,\(terms) FROM identifiers i JOIN listenCopy c ON c.id=i.copyID
                \(events) \(condition) GROUP BY visibleID ORDER BY visibleID COLLATE BINARY
                """, arguments: args)
        var result: [String: Total] = [:]
        while let row = try rows.next() {
            try Task.checkCancellation()
            let time: Double? = row[3]
            result[row[0]] = Total(count: row[1], seconds: row[2], last: time.map(Date.init(timeIntervalSince1970:)))
            if result.count >= 512 {
                try body(result)
                result.removeAll(keepingCapacity: true)
            }
        }
        if !result.isEmpty { try body(result) }
    }

    public func totals(for ids: [String], since: Date? = nil) throws -> [String: Total] {
        try database.read { db in
            var result: [String: Total] = [:]
            for offset in stride(from: 0, to: ids.count, by: 512) {
                try Self.readTotals(db, ids: Array(ids[offset...].prefix(512)), since: since) {
                    result.merge($0, uniquingKeysWith: { a, _ in a })
                }
            }
            return result
        }
    }

    public func forEachTotalsPage(_ body: ([String: Total]) throws -> Void) throws {
        try database.read { try Self.readTotals($0, ids: nil, since: nil, body) }
    }
}
