import Foundation
import GRDB

extension ListeningLedger {
    /// Only the hour buckets and parsed artist credits can be discarded independently.
    /// Song groups, event IDs, migration checkpoints and sync state belong to the history.
    public func cacheBytes() throws -> Int64 {
        try database.read { db in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pragma_module_list WHERE name='dbstat')") == true {
                return try Int64.fetchOne(db, sql: """
                    SELECT coalesce(sum(pgsize-unused),0) FROM dbstat
                    WHERE name IN ('listenActivity','listenCredit') AND (ncell>0 OR pagetype='overflow')
                    """) ?? 0
            }
            // SQLite builds without dbstat can still report the size of the cached payload.
            return try Int64.fetchOne(db, sql: """
                SELECT (SELECT count(*) * 25 FROM listenActivity) +
                    (SELECT coalesce(sum(8+length(CAST(artistKey AS BLOB))+length(CAST(artist AS BLOB))),0)
                     FROM listenCredit)
                """) ?? 0
        }
    }

    public func clearCache() throws {
        try database.write { db in
            try db.execute(sql: """
                DELETE FROM listenActivity;
                DELETE FROM listenCredit;
                DELETE FROM ledgerState WHERE name IN ('zone','artistConfig')
                """)
        }
        if !database.path.isEmpty {
            try SQLiteDiskReclaim.compactIfWorthwhile(
                on: database, path: database.path, minimumFreeBytes: 1, minimumFreeShare: 0)
        }
        database.releaseMemory()
    }

    public struct Summary: Sendable, Equatable {
        public let plays: Int
        public let seconds: Double
        public let days: Int
        public let uniqueSongs: Int
    }

    public struct Statistics: Sendable {
        public let hasHistory: Bool
        public let summary: Summary
        public let timeline: ListeningActivityTimeline
        public let previous: Int?
        public let heavyRotation: Int
        public let songs: [HomeListeningRank]
        public let artists: [HomeListeningRank]
        public let albums: [HomeListeningRank]
        public let spokenWordSeconds: Double
        public let uniqueArtists: Int
        public let genres: [ListeningStatsBreakdown.GenreShare]
        public let streak: ListeningStatsBreakdown.Streak
        public let uniqueAlbums: Int
        public let topFiveArtistShare: Double
        public let discoveries: Int?
        public let years: [Int]
    }

    public func summary(
        period: HomeListeningPeriod, now: Date = Date(), calendar: Calendar = ListeningCalendar.current
    ) throws -> Summary {
        try database.write { db in
            try Self.ensureCalendar(db, calendar)
            let interval = period.interval(now: now, calendar: calendar)
            if period == .all, try Self.isCurrent(db, at: now) {
                let row = try Row.fetchOne(
                    db, sql: "SELECT coalesce(sum(plays),0),coalesce(sum(seconds),0),count(*) FROM trackTotal")
                let days = try Int.fetchOne(db, sql: "SELECT count(DISTINCT day) FROM listenActivity") ?? 0
                return Summary(plays: row?[0] ?? 0, seconds: row?[1] ?? 0, days: days, uniqueSongs: row?[2] ?? 0)
            }
            defer { Self.discardScope(db) }
            try Self.scope(db, interval: interval, all: period == .all)
            let events = try Self.activities(db, through: now, calendar: calendar, from: interval.start)
            return try Self.summaryInScope(db, days: Set(events.map(\.date)).count)
        }
    }

    private static func summaryInScope(_ db: Database, days: Int) throws -> Summary {
        let row = try Row.fetchOne(
            db,
            sql: """
                SELECT coalesce(sum(s.plays),0),coalesce(sum(s.seconds),0),count(DISTINCT c.groupID)
                FROM rankScope s JOIN listenCopy c ON c.id=s.copyID
                """)
        return Summary(plays: row?[0] ?? 0, seconds: row?[1] ?? 0, days: days, uniqueSongs: row?[2] ?? 0)
    }

    private static func activities(
        _ db: Database, through now: Date, calendar: Calendar, from: Date = .distantPast
    ) throws -> [ListeningActivityTimeline.Event] {
        let today = calendar.startOfDay(for: now)
        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT day,hour,plays,seconds FROM listenActivity WHERE day>=? AND day<? ORDER BY day,hour
                """, arguments: [from.timeIntervalSince1970, today.timeIntervalSince1970])
        var result: [ListeningActivityTimeline.Event] = []
        while let row = try cursor.next() {
            try Task.checkCancellation()
            result.append(
                .init(date: Date(timeIntervalSince1970: row[0]), seconds: row[3], count: row[2], hour: row[1]))
        }
        let start = today.timeIntervalSince1970
        let end = now.timeIntervalSince1970
        let partial = try Row.fetchCursor(
            db,
            sql: """
                SELECT played,heard FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID
                WHERE stamp BETWEEN ? AND ? AND played BETWEEN ? AND ? AND c.kind='music'
                """, arguments: [Int64(start), Int64(end), start, end])
        var hours: [Int: (Int, Double)] = [:]
        while let row = try partial.next() {
            let hour = calendar.component(.hour, from: Date(timeIntervalSince1970: row[0]))
            hours[hour, default: (0, 0)].0 += 1
            hours[hour, default: (0, 0)].1 += row[1] as Double
        }
        for (hour, values) in hours {
            result.append(.init(date: today, seconds: values.1, count: values.0, hour: hour))
        }
        return result
    }

    public func statistics(
        period: HomeListeningPeriod, now: Date, calendar: Calendar,
        displayYear: Int? = nil, previous: DateInterval? = nil,
        configuration: ArtistNameConfiguration = .defaultValue, limit: Int = 20
    ) throws -> Statistics {
        try statistics(
            interval: period.interval(now: now, calendar: calendar), calendar: calendar,
            displayYear: displayYear, previous: previous, configuration: configuration, limit: limit)
    }

    /// The report and charts share one calendar interval. Only all-time totals include undated plays.
    public func statistics(
        interval: DateInterval, calendar: Calendar, displayYear: Int? = nil, previous: DateInterval? = nil,
        configuration: ArtistNameConfiguration = .defaultValue, limit: Int = 20, includeChartBreakdown: Bool = true
    ) throws -> Statistics {
        try database.write { db in
            try Self.ensureCalendar(db, calendar)
            defer { Self.discardScope(db) }
            let all = interval.start == .distantPast
            let now = interval.end
            try Self.scope(db, interval: interval, all: all)
            let events = try Self.activities(db, through: now, calendar: calendar)
            let genres = includeChartBreakdown ? try Self.genreSharesInScope(db) : []
            let streak = includeChartBreakdown
                ? ListeningStatsBreakdown.streak(playDates: events.lazy.map(\.date), now: now, calendar: calendar)
                : .init(current: 0, longest: 0)
            let timeline = ListeningActivityTimeline(
                events: events, selectedStart: all ? nil : interval.start,
                displayYear: displayYear, now: now, calendar: calendar)
            let summary = try Self.summaryInScope(db, days: timeline.dailyStats.lazy.filter { $0.count > 0 }.count)
            let first = interval.start.timeIntervalSince1970
            let last = now.timeIntervalSince1970
            let spoken =
                try Double.fetchOne(
                    db,
                    sql: """
                        SELECT sum(heard) FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID
                        WHERE c.kind='spokenWord' AND stamp BETWEEN ? AND ? AND played BETWEEN ? AND ?
                        """, arguments: [Int64(first), Int64(last), first, last]) ?? 0
            let previousCount = try previous.map { range -> Int in
                let a = range.start.timeIntervalSince1970
                let b = range.end.timeIntervalSince1970
                return try Int.fetchOne(
                    db,
                    sql: """
                        SELECT count(*) FROM listenEvent e JOIN listenCopy c ON e.copyID=c.id
                        WHERE stamp BETWEEN ? AND ? AND played>=? AND played<? AND c.kind='music'
                        """, arguments: [Int64(a), Int64(b), a, b]) ?? 0
            }
            let dates = try Double.fetchCursor(db, sql: "SELECT DISTINCT day FROM listenActivity")
            var years = Set<Int>()
            while let time = try dates.next() {
                years.insert(calendar.component(.year, from: Date(timeIntervalSince1970: time)))
            }
            let discoveries =
                all
                ? nil
                : try Int.fetchOne(
                    db, sql: "SELECT count(*) FROM trackTotal WHERE firstAt BETWEEN ? AND ?",
                    arguments: [first, last])
            let songs = try Self.board(db, category: .songs, configuration: configuration, limit: limit)
            let repeated = try Int.fetchOne(db, sql: "SELECT count(*) FROM rankedStats WHERE plays>=5") ?? 0
            let artists = try Self.board(db, category: .artists, configuration: configuration, limit: limit)
            let artistCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM rankedStats") ?? 0
            let topPlays =
                try Int.fetchOne(
                    db, sql: "SELECT sum(plays) FROM (SELECT plays FROM rankedStats ORDER BY plays DESC LIMIT 5)") ?? 0
            let artistPlays = try Int.fetchOne(db, sql: "SELECT sum(plays) FROM rankedStats") ?? 0
            let albums = try Self.board(db, category: .albums, configuration: configuration, limit: limit)
            let albumCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM rankedStats") ?? 0
            let hasHistory = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM listenCopy)") ?? false
            return Statistics(
                hasHistory: hasHistory, summary: summary, timeline: timeline, previous: previousCount,
                heavyRotation: repeated, songs: songs, artists: artists, albums: albums, spokenWordSeconds: spoken,
                uniqueArtists: artistCount, genres: genres, streak: streak, uniqueAlbums: albumCount,
                topFiveArtistShare: Double(topPlays) / Double(max(1, artistPlays)),
                discoveries: discoveries, years: years.sorted(by: >))
        }
    }

    /// Count one primary genre per play. Keep spellings and counts in SQLite so a large
    /// collection of distinct tags never becomes a dictionary of every track in the app.
    private static func genreSharesInScope(_ db: Database) throws -> [ListeningStatsBreakdown.GenreShare] {
        try db.execute(sql: """
            CREATE TEMP TABLE chartGenre(
                key TEXT, name TEXT, plays INTEGER, firstID INTEGER, PRIMARY KEY(key,name)
            ) WITHOUT ROWID
            """)
        defer { try? db.execute(sql: "DROP TABLE temp.chartGenre") }
        let rows = try Row.fetchCursor(db, sql: """
            SELECT c.genre, sum(s.plays), min(c.id)
            FROM rankScope s JOIN listenCopy c ON c.id=s.copyID
            WHERE c.genre IS NOT NULL AND s.plays>0 GROUP BY c.genre
            """)
        let add = try db.makeStatement(sql: """
            INSERT INTO chartGenre VALUES (?,?,?,?)
            ON CONFLICT(key,name) DO UPDATE SET plays=plays+excluded.plays, firstID=min(firstID,excluded.firstID)
            """)
        while let row = try rows.next() {
            try Task.checkCancellation()
            guard let name = GenreTagValues.names(in: row[0]).first else { continue }
            let key = LibraryGenreIndexBuilder.normalizedID(for: name)
            guard !key.isEmpty else { continue }
            try add.execute(arguments: [key, name, row[1] as Int, row[2] as Int64])
        }
        let top = try Row.fetchAll(db, sql: """
            WITH spellings AS (
                SELECT name, sum(plays) OVER (PARTITION BY key) AS n,
                       min(firstID) OVER (PARTITION BY key) AS firstID,
                       row_number() OVER (PARTITION BY key ORDER BY plays DESC, name) AS preferred
                FROM chartGenre
            )
            SELECT name, n, sum(n) OVER () AS total FROM spellings WHERE preferred=1
            ORDER BY n DESC, firstID LIMIT 6
            """)
        var shares = top.map { ListeningStatsBreakdown.GenreShare(name: $0[0], plays: $0[1]) }
        let remainder = (top.first?[2] as Int? ?? 0) - shares.reduce(0) { $0 + $1.plays }
        if remainder > 0, let sixth = shares.popLast() {
            shares.append(.init(name: nil, plays: sixth.plays + remainder))
        }
        return shares
    }

    /// Unusually diverse histories can overflow the bounded streaming counters.
    /// Only those cases need a second, disk-backed aggregation pass.
    public func completeReport(
        recap: inout ListeningRecap, highlights: inout ListeningYearHighlights,
        needsGenres: Bool, interval: DateInterval, calendar: Calendar
    ) throws {
        if let peak = highlights.peakMonth, peak.topSong == nil,
            let end = calendar.date(byAdding: .month, value: 1, to: peak.start)
        {
            let start = max(interval.start, peak.start).timeIntervalSince1970
            let last = min(end.timeIntervalSince1970.nextDown, interval.end.timeIntervalSince1970)
            let row = try database.read { db in
                try Row.fetchOne(
                    db,
                    sql: """
                        SELECT c.songID,c.title,c.artist,min(e.played) earliest,count(*) n,sum(e.heard) seconds
                        FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID
                        WHERE e.stamp BETWEEN ? AND ? AND e.played BETWEEN ? AND ? AND c.kind='music'
                        GROUP BY c.groupID ORDER BY n DESC,seconds DESC,earliest,c.songID LIMIT 1
                        """, arguments: [Int64(start), Int64(last), start, last])
            }
            if let row {
                let top = ListeningYearHighlights.Play(
                    songID: row[0], title: row[1], artist: row[2],
                    playedAt: Date(timeIntervalSince1970: row[3]))
                highlights.peakMonth = .init(
                    start: peak.start, month: peak.month, seconds: peak.seconds,
                    plays: peak.plays, topSong: top, topSongPlays: row[4])
            }
        }
        guard needsGenres else { return }
        try database.write { db in
            try db.execute(
                sql: "CREATE TEMP TABLE rankGenre(key TEXT PRIMARY KEY,name TEXT,plays INTEGER) WITHOUT ROWID")
            defer { try? db.execute(sql: "DROP TABLE temp.rankGenre") }
            let a = interval.start.timeIntervalSince1970
            let b = interval.end.timeIntervalSince1970
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT c.genre,c.filePath,count(*) FROM listenEvent e JOIN listenCopy c ON c.id=e.copyID
                    WHERE c.kind='music' AND c.genre IS NOT NULL AND stamp BETWEEN ? AND ? AND played BETWEEN ? AND ?
                    GROUP BY c.id
                    """, arguments: [Int64(a), Int64(b), a, b])
            let add = try db.makeStatement(
                sql: """
                    INSERT INTO rankGenre VALUES (?,?,?) ON CONFLICT(key) DO UPDATE SET plays=plays+excluded.plays
                    """)
            while let row = try rows.next() {
                try Task.checkCancellation()
                let path: String? = row[1]
                let plays: Int = row[2]
                let format = path.flatMap { AudioFormat.from(fileExtension: ($0 as NSString).pathExtension) }
                for name in GenreTagValues.browseNames(in: row[0], format: format) {
                    try add.execute(arguments: [name.lowercased(), name, plays])
                }
            }
            recap.genreCount = try Int.fetchOne(db, sql: "SELECT count(*) FROM rankGenre") ?? 0
            let total = try Double.fetchOne(db, sql: "SELECT sum(plays) FROM rankGenre") ?? 0
            guard total > 0 else { return }
            recap.topGenres = try Row.fetchAll(
                db, sql: "SELECT name,plays FROM rankGenre ORDER BY plays DESC,key LIMIT ?",
                arguments: [ListeningRecapBuilder.topGenreCount]
            ).map {
                .init(name: $0[0], share: ($0[1] as Double) / total)
            }
        }
    }

    public func dayTotals(_ dates: [Date], calendar: Calendar) throws -> [Date: Total] {
        try database.read { db in
            var result: [Date: Total] = [:]
            for day in Set(dates.map { calendar.startOfDay(for: $0) }) {
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { continue }
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT count(*),coalesce(sum(heard),0) FROM listenEvent WHERE stamp>=? AND stamp<?
                        """, arguments: [Int64(day.timeIntervalSince1970), Int64(next.timeIntervalSince1970)])
                result[day] = Total(count: row?[0] ?? 0, seconds: row?[1] ?? 0, last: nil)
            }
            return result
        }
    }
}
