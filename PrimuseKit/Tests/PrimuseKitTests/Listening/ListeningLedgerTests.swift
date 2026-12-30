import Foundation
import GRDB
import Testing

@testable import PrimuseKit

struct ListeningLedgerTests {
    private let start = Date(timeIntervalSince1970: 1_740_000_000)
    private var calendar: Calendar {
        ListeningCalendar.make(locale: Locale(identifier: "zh_CN"), timeZone: TimeZone(secondsFromGMT: 28800)!)
    }

    private func play(_ id: String, _ offset: Int, title: String? = nil, kind: ListeningSpace = .music)
        -> ListeningLedger.Play
    {
        ListeningLedger.Play(
            songID: id, title: title ?? "Song \(id)", artist: "Performer", album: "Spring",
            playedAt: start.addingTimeInterval(Double(offset)), listenedSec: 90, sourceID: "disk",
            kind: kind, duration: 180)
    }

    @Test func chartBreakdownUsesScopedMusicAndUntruncatedArtistCounts() throws {
        let ledger = try ListeningLedger(path: "")
        let today = calendar.startOfDay(for: start)
        let now = today.addingTimeInterval(3_600)
        let window = DateInterval(start: today.addingTimeInterval(-6 * 86_400), end: now)
        let genres = ["Rock; Jazz", "rock", "Ｒｏｃｋ", "Jazz", "Pop", "Folk", "Soul", "Latin", "Punk"]
        let entries = genres.enumerated().map { index, genre in
            ListeningLedger.Play(
                songID: "s\(index)", title: "Track \(index)", artist: "Artist \(index)", album: "Album",
                playedAt: today.addingTimeInterval(Double(index - 2) * 60), listenedSec: 15,
                sourceID: "nas", genre: genre)
        }
        try ledger.insert(entries + [
            .init(songID: "old", title: "Old", artist: "Earlier", album: "A",
                  playedAt: window.start.addingTimeInterval(-1), listenedSec: 30, sourceID: "nas", genre: "Country"),
            .init(songID: "talk", title: "Talk", artist: "Host", album: "B",
                  playedAt: today, listenedSec: 30, sourceID: "nas", kind: .podcast, genre: "Radio")
        ], calendar: calendar)
        let stats = try ledger.statistics(interval: window, calendar: calendar, limit: 1)
        #expect(stats.uniqueArtists == 9)
        #expect(stats.artists.count == 1)
        #expect(stats.genres.first?.plays == 3)
        #expect(stats.genres.count == 6)
        #expect(stats.genres.last == .init(name: nil, plays: 2))
        #expect(stats.genres.reduce(0) { $0 + $1.plays } == 9)
        #expect(stats.streak == .init(current: 2, longest: 2))
        #expect(stats.timeline.dailyStats.count == 7)
        let all = try ledger.statistics(period: .all, now: now, calendar: calendar)
        #expect(all.genres.reduce(0) { $0 + $1.plays } == 10)
    }

    @Test func chartPreviewsMatchFullChartsWithoutIncludingOtherPeriodsOrPodcasts() throws {
        let ledger = try ListeningLedger(path: "")
        let now = start.addingTimeInterval(300)
        #expect(try ledger.chartPreviews(period: .week, now: now, calendar: calendar).values.allSatisfy(\.isEmpty))
        let events = ["A", "B", "B", "C", "D", "D", "D"].enumerated().map { play($1, $0) }
            + (0..<6).map { play("earlier", $0 - 10 * 86_400) }
            + (0..<8).map { play("episode", $0, kind: .podcast) }
        _ = try ledger.insert(events, calendar: calendar)
        for period in HomeListeningPeriod.allCases {
            let preview = try ledger.chartPreviews(period: period, now: now, calendar: calendar)
            for category in [HomeListeningCategory.songs, .artists, .albums] {
                let full = try ledger.ranks(period: period, category: category, limit: 200, now: now, calendar: calendar)
                #expect(preview[category]?.map(\.title) == full.prefix(3).map(\.title))
                #expect(preview[category]?.map(\.playCount) == full.prefix(3).map(\.playCount))
            }
            if period == .week { #expect(preview[.songs]?.first?.title == "Song D") }
            if period == .all { #expect(preview[.songs]?.first?.title == "Song earlier") }
        }
    }

    @Test func clearingCachePreservesHistorySyncAndRankingsAfterRestart() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let now = start.addingTimeInterval(1_300 * 3_600)
        let previous: ListeningLedger.Statistics
        do {
            let ledger = try ListeningLedger(path: file.path)
            #expect(try ledger.cacheBytes() == 0)
            try ledger.clear(before: start)
            try ledger.insert((0..<1_200).map { play("song-\($0 % 40)", $0 * 3_600) },
                              calendar: calendar, progress: ("archive", "done"))
            try ledger.acknowledge([("song-0", start)])
            _ = try ledger.link(["song-0": ["new-local-id"]])
            previous = try ledger.statistics(period: .all, now: now, calendar: calendar)
            let cache = try ledger.cacheBytes()
            #expect(cache > 0)
            #expect(cache < SQLiteDiskReclaim.fileSizes(atPath: file.path).database)
            try ledger.clearCache()
            try ledger.clearCache()
            #expect(try ledger.cacheBytes() == 0)
        }
        let reopened = try ListeningLedger(path: file.path)
        #expect(try reopened.cacheBytes() == 0)
        #expect(try reopened.checkpoint("archive") == "done")
        #expect(try reopened.page(limit: 2_000).count == 1_200)
        #expect(try reopened.page(limit: 2_000, pendingOnly: true).count == 1_199)
        #expect(try reopened.totals(for: ["new-local-id"])["new-local-id"]?.count == 30)
        #expect(try reopened.ranks(period: .all, category: .songs, limit: 1, now: now).first?.playCount == 30)
        let rebuilt = try reopened.statistics(period: .all, now: now, calendar: calendar)
        #expect(rebuilt.summary == previous.summary)
        #expect(rebuilt.artists.map(\.playCount) == previous.artists.map(\.playCount))
        #expect(rebuilt.timeline.hourlyCounts == previous.timeline.hourlyCounts)
        #expect(try reopened.cacheBytes() > 0)
        #expect(try reopened.insert([play("deleted", -60)], calendar: calendar) == 0)
    }

    @Test func rankingsAndSummaryIncludeArchivedListens() throws {
        let ledger = try ListeningLedger(path: "")
        let older = (0..<33).map { play($0 < 11 ? "A" : "old", $0) }
        let recent = (0..<5000).map { i in
            play(i < 86 ? "A" : i < 178 ? "B" : "other-\(i % 95)", i + 33)
        }
        for offset in stride(from: 0, to: recent.count, by: 500) {
            try ledger.insert(Array(recent[offset...].prefix(500)), calendar: calendar)
        }
        #expect(try ledger.insert(older + recent.prefix(20), calendar: calendar) == 33)
        let now = start.addingTimeInterval(5200)
        let home = try ledger.ranks(period: .all, category: .songs, limit: 5, now: now, calendar: calendar)
        let report = try ledger.statistics(period: .all, now: now, calendar: calendar)
        #expect(home.map(\.id) == report.songs.prefix(5).map(\.id))
        #expect(home.first?.title == "Song A")
        #expect(home.first?.playCount == 97)
        #expect(report.songs.first?.playCount == 97)
        #expect(report.summary.plays == 5033)
        #expect(report.summary.seconds == 5033 * 90)
        #expect(report.timeline.hourlyCounts.reduce(0, +) == 5033)
        #expect(try ledger.summary(period: .all, now: now, calendar: calendar) == report.summary)
        #expect(try ledger.totals(for: ["A"])["A"]?.count == 97)
        #expect(try ledger.totals(for: ["A"], since: start.addingTimeInterval(33))["A"]?.count == 86)
        #expect(try ledger.page(limit: 50).count == 50)
        #expect(try ledger.dayTotals([start], calendar: calendar)[calendar.startOfDay(for: start)]?.count == 5033)
    }

    @Test func differentCopiesUseOneRankAndKeepTheirOwnUploadIdentity() throws {
        let ledger = try ListeningLedger(path: "")
        try ledger.insert(
            [
                play("b", 10, title: "Spring rain"), play("a", 10, title: "Spring rain"),
                play("a", 11, title: "Spring rain"), play("narration", 12, kind: .spokenWord),
            ], calendar: calendar)
        try ledger.link(["a": ["new"]])
        let now = start.addingTimeInterval(60)
        let songs = try ledger.ranks(period: .all, category: .songs, limit: 10, now: now)
        #expect(songs.count == 1)
        #expect(songs.first?.playCount == 3)
        #expect(songs.first?.songGroups.count == 1)
        #expect(songs.first?.songIDs.contains("new") == true)
        #expect(try ledger.totals(for: ["new"])["new"]?.count == 2)
        var ids: [String] = []
        try ledger.forEachTotalsPage { ids += $0.keys.sorted() }
        #expect(ids == ["a", "b", "narration", "new"])
        let report = try ledger.statistics(period: .year, now: now, calendar: calendar)
        #expect(report.spokenWordSeconds == 90)
        #expect(report.summary.uniqueSongs == 1)
        #expect(report.artists.first?.playCount == 3)
        #expect(report.albums.first?.playCount == 3)
        var stream: [String] = []
        try ledger.forEachMusic { stream.append($0.canonicalID) }
        #expect(stream == ["a", "a", "a"])
        let first = try ledger.page(limit: 3)
        let cursor = try #require(first.last)
        let id = cursor.songID + "-" + String(Int64(cursor.playedAt.timeIntervalSince1970))
        let next = try ledger.page(before: (cursor.playedAt, id), limit: 3)
        #expect(first.map(\.songID) == ["narration", "a", "b"])
        #expect(next.map(\.songID) == ["a"])
        try ledger.acknowledge(first.map { ($0.songID, $0.playedAt) })
        #expect(try ledger.page(limit: 10, pendingOnly: true).count == 1)
        try ledger.insert([play("a", 10, title: "Spring rain")], pending: false)
        #expect(try ledger.page(limit: 10, pendingOnly: true).isEmpty)
        try ledger.resetPending()
        #expect(try ledger.page(limit: 10, pendingOnly: true).count == 4)
    }

    @Test func timeZoneChangesRebuildTheCalendarWithoutChangingAllTimeCounts() throws {
        let ledger = try ListeningLedger(path: "")
        var utc = calendar
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let night = utc.startOfDay(for: start).addingTimeInterval(23 * 3600)
        let events = [night, night.addingTimeInterval(7200)].map {
            ListeningLedger.Play(
                songID: "s", title: "One", artist: "Solo", album: "", playedAt: $0,
                listenedSec: 90, sourceID: "nas", genre: "Jazz")
        }
        try ledger.insert(events, calendar: utc)
        let end = night.addingTimeInterval(7300)
        let local = try ledger.statistics(period: .all, now: end, calendar: calendar)
        let before = try ledger.statistics(period: .all, now: end, calendar: utc)
        #expect(local.summary.days == 1)
        #expect(before.summary.days == 2)
        #expect(local.summary.plays == before.summary.plays)
        #expect(local.timeline.hourlyCounts[7] == 1)
        #expect(before.timeline.hourlyCounts[23] == 1)
        let first = try #require(try ledger.page(limit: 1).first)
        let id = first.songID + "-" + String(Int64(first.playedAt.timeIntervalSince1970))
        let last = try #require(try ledger.page(before: (first.playedAt, id), limit: 1).first)
        let lastID = last.songID + "-" + String(Int64(last.playedAt.timeIntervalSince1970))
        #expect(try ledger.page(after: (last.playedAt, lastID), limit: 1).first?.playedAt == first.playedAt)
        var highlights = ListeningYearHighlights()
        let monthStart = try #require(utc.dateInterval(of: .month, for: night)?.start)
        highlights.peakMonth = .init(start: monthStart, month: 2, seconds: 180, plays: 2, topSong: nil, topSongPlays: 0)
        var recap = ListeningRecap()
        try ledger.completeReport(
            recap: &recap, highlights: &highlights, needsGenres: true,
            interval: .init(start: night, end: end), calendar: utc)
        #expect(highlights.peakMonth?.topSongPlays == 2)
        #expect(highlights.peakMonth?.topSong?.title == "One")
        #expect(recap.topGenres.first?.name == "Jazz")
        #expect(recap.genreCount == 1)
    }

    @Test func aClearSurvivesAnEmptyWindowAndRepeatedImports() throws {
        let ledger = try ListeningLedger(path: "")
        let cutoff = start.addingTimeInterval(10)
        try ledger.clear(before: cutoff)
        try ledger.insert([play("a", 0), play("b", 10), play("b", 12)], progress: ("archive", "3"))
        #expect(try ledger.checkpoint("archive") == "3")
        #expect(try ledger.page(limit: 10).count == 2)
        try ledger.clear(before: start.addingTimeInterval(11))
        #expect(try ledger.totals(for: ["b"])["b"]?.count == 1)
        try ledger.clear(before: start.addingTimeInterval(13), all: true)
        try ledger.insert([play("b", 12)], pending: false)
        #expect(try ledger.page(limit: 10).isEmpty)
        #expect(try ledger.summary(period: .all).plays == 0)
    }

    @Test func serverCountersStayWithTheirRemixWithoutDuplicatingLocalPlays() throws {
        let ledger = try ListeningLedger(path: "")
        let local = play("a", 0, title: "Lantern [Sky Club. Remix]")
        try ledger.insert([local], calendar: calendar)
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "demo", temporalDetail: .aggregate, tracks: [
                .init(remoteTrackID: "a", title: local.title, artist: local.artist, playCount: 281, lastPlayedAt: start),
                .init(remoteTrackID: "b", title: "Lantern (Harbour Remix)", artist: local.artist, playCount: 451, lastPlayedAt: start)
            ])
        let index = try ServerListeningPlayIndex(events: [], songKey: { $0.remoteTrackID })
        let merged = try ledger.merging(
            [.init(sourceID: local.sourceID, payload: payload, plays: index, aggregateKeys: ["a", "b"])], calendar: calendar)
        let now = start.addingTimeInterval(60)
        let stats = try merged.statistics(period: .all, now: now, calendar: calendar)
        #expect(stats.summary.plays == 732)
        #expect(stats.summary.uniqueSongs == 2)
        #expect(stats.songs.map(\.playCount) == [451, 281])
        #expect(stats.songs.last?.title == local.title)
        #expect(try ledger.summary(period: .all, now: now, calendar: calendar).plays == 1)
    }

    @Test func oldMergedRemixRanksSeparateOnUpgradeAndKeepSyncState() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let now = start.addingTimeInterval(60)
        do {
            let ledger = try ListeningLedger(path: file.path)
            try ledger.insert([
                play("a", 0, title: "Lantern [Sky Club Remix]"),
                play("b", 1, title: "Lantern (Sky Club Remix)"),
                play("c", 2, title: "Lantern (Sky Club Remix)")
            ], calendar: calendar)
            try ledger.acknowledge([("a", start)])
            // 还原旧版账本中标题不同、但三份记录共用一个榜单位置的情况。
            try ledger.database.write { db in
                try db.execute(sql: "UPDATE listenCopy SET title='Lantern (Harbour Remix)' WHERE songID='c'")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier='listening-remix-labels'")
            }
            #expect(try ledger.ranks(period: .all, category: .songs, limit: 5, now: now).map(\.playCount) == [3])
        }
        let upgraded = try ListeningLedger(path: file.path)
        #expect(try upgraded.ranks(period: .all, category: .songs, limit: 5, now: now).map(\.playCount) == [2, 1])
        #expect(try upgraded.summary(period: .all, now: now, calendar: calendar).uniqueSongs == 2)
        #expect(try upgraded.page(limit: 5).count == 3)
        #expect(try upgraded.page(limit: 5, pendingOnly: true).map(\.songID) == ["c", "b"])
    }

    @Test func serverProjectionMatchesOnceAndDoesNotInventDatesOrLocalHistory() throws {
        let ledger = try ListeningLedger(path: "")
        try ledger.insert([play("a", 0), play("a", 500)], calendar: calendar)
        let events = [100, 100, 110, 550].enumerated().map { i, t in
            ServerListeningEvent(
                id: String(i), remoteTrackID: "a", title: "A", artist: "Performer", album: "Spring",
                playedAt: start.addingTimeInterval(Double(t)), listenedSeconds: nil)
        }
        let payload = ServerListeningStatsPayload(
            accountFingerprint: "demo", temporalDetail: .events, events: events,
            cumulativeTracks: [
                ServerListeningTrackAggregate(remoteTrackID: "a", title: "A", playCount: 10, lastPlayedAt: start)
            ]
        )
        let index = try ServerListeningPlayIndex(events: events, songKey: { $0.remoteTrackID })
        let projection = try ledger.merging(
            [.init(sourceID: "test", payload: payload, plays: index, aggregateKeys: ["a"])], calendar: calendar)
        let now = start.addingTimeInterval(1000)
        let report = try projection.statistics(period: .all, now: now, calendar: calendar)
        #expect(report.summary.plays == 10)
        #expect(report.summary.seconds == 180)
        #expect(report.timeline.hourlyCounts.reduce(0, +) == 3)
        #expect(try projection.summary(period: .month, now: now, calendar: calendar).plays == 3)
        #expect(try projection.hasUnknownDuration(in: DateInterval(start: start, end: now)))
        #expect(try ledger.page(limit: 10).count == 2)
        #expect(try ledger.page(limit: 10, pendingOnly: true).count == 2)
    }
}
