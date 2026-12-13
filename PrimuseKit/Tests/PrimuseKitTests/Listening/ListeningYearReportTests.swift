import Foundation
import Testing
@testable import PrimuseKit

struct ListeningYearReportTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private static func event(_ songID: String, at playedAt: Date, seconds: TimeInterval = 180) -> ListeningRecapEvent {
        ListeningRecapEvent(
            songID: songID, title: "Song \(songID)", artist: "Artist", album: "Album",
            playedAt: playedAt, seconds: seconds
        )
    }

    @Test func yearIncludesOpeningMidnightButExcludesNextYear() {
        let start = Self.date(2025, 1, 1, 0)
        let end = Self.date(2026, 1, 1, 0)
        let events = [
            Self.event("before", at: start.addingTimeInterval(-0.25)),
            Self.event("opening", at: start),
            Self.event("next", at: end, seconds: 600)
        ]
        let highlights = ListeningYearHighlights.build(
            events: events, interval: DateInterval(start: start, end: end), calendar: Self.calendar
        )
        #expect(highlights.firstPlay?.songID == "opening")
        #expect(highlights.peakMonth?.topSong?.songID == "opening")
    }

    @Test func onePlayShowsTheRecapWithoutAProfile() {
        var accumulator = ListeningReportAccumulator(calendar: Self.calendar, referenceYear: 2026)
        let first = Self.event("first", at: Self.date(2024, 8, 10))
        accumulator.append(first)
        var totals = ListeningRecap.Totals()
        totals.plays = 1
        totals.seconds = first.seconds
        let report = accumulator.recap(totals: totals, topFiveArtistShare: 1)
        #expect(!report.isEmpty)
        #expect(report.personality == nil)
        #expect(accumulator.highlights.firstPlay?.playedAt == first.playedAt)
        #expect(report.previous == nil)
    }

    @Test func sameMonthInDifferentYearsIsSeparateAndCopiesShareTheMonthlyRank() throws {
        var accumulator = ListeningReportAccumulator(calendar: Self.calendar, referenceYear: 2026)
        accumulator.append(Self.event("january", at: Self.date(2024, 1, 13), seconds: 390))
        accumulator.append(Self.event("local", at: Self.date(2024, 12, 30), seconds: 200), canonicalID: "same")
        accumulator.append(Self.event("remote", at: Self.date(2024, 12, 30, 12, 4), seconds: 200), canonicalID: "same")
        accumulator.append(Self.event("other", at: Self.date(2024, 12, 31), seconds: 300))
        accumulator.append(Self.event("january", at: Self.date(2025, 1, 1), seconds: 400))
        let peak = try #require(accumulator.highlights.peakMonth)
        #expect(peak.start == Self.date(2024, 12, 1, 0))
        #expect(peak.seconds == 700)
        #expect(peak.topSongPlays == 2)
        #expect(peak.topSong?.songID == "local")
        let report = accumulator.recap(totals: .init(), topFiveArtistShare: 1)
        #expect(report.longestStreak?.days == 3)
        #expect(report.longestSession?.songs == 2)
        #expect(report.longestSession?.start == Self.date(2024, 12, 30))
        #expect(report.busiestDay?.date == Self.date(2024, 12, 30, 0))
    }

    @Test func allTimeProfileMatchesDatedListeningAndDoesNotInferHoursFromCounters() {
        var accumulator = ListeningReportAccumulator(calendar: Self.calendar, referenceYear: 2026)
        var totals = ListeningRecap.Totals()
        totals.plays = 6_000
        totals.seconds = 4_200
        #expect(accumulator.recap(totals: totals, topFiveArtistShare: 1).personality == nil)
        let events = (0..<21).map { Self.event("song", at: Self.date(2025, 11, $0 + 1, 23), seconds: 200) }
        let traits = ListeningRecapSongTraits(genre: "Jazz", year: 2016)
        for event in events { accumulator.append(event, traits: traits) }
        let report = accumulator.recap(totals: totals, topFiveArtistShare: 1)
        let dated = ListeningRecapBuilder.build(
            events: events, interval: nil, previousInterval: nil, traits: ["song": traits],
            calendar: Self.calendar, referenceYear: 2026
        )
        #expect(report.totals.plays == 6_000)
        #expect(report.personality == dated.personality)
        #expect(report.personality != nil)
        #expect(report.topGenres == dated.topGenres)
        #expect(report.longestStreak == dated.longestStreak)
        #expect(report.peakDaypart == .lateNight)
        #expect(report.nightShare == 1)
    }

    @Test func oversizedMonthKeepsAllTimeTotalsWithoutGuessingATopSong() {
        var accumulator = ListeningReportAccumulator(calendar: Self.calendar, referenceYear: 2026)
        let start = Self.date(2025, 12, 1)
        for index in 0..<6_000 {
            accumulator.append(Self.event("track-\(index)", at: start.addingTimeInterval(Double(index) * 200)))
        }
        #expect(accumulator.highlights.peakMonth?.plays == 6_000)
        #expect(accumulator.highlights.peakMonth?.seconds == 1_080_000)
        #expect(accumulator.highlights.peakMonth?.topSong == nil)
    }

    @Test func thisYearComparesWithTheSameStretchOfLastYear() throws {
        let now = Self.date(2026, 10, 4, 15)
        let thisYear = try #require(ListeningYearReportPolicy.interval(year: 2026, now: now, calendar: Self.calendar))
        #expect(thisYear.start == Self.date(2026, 1, 1, 0))
        #expect(thisYear.end == now)
        #expect(ListeningYearReportPolicy.isInProgress(thisYear, year: 2026, calendar: Self.calendar))

        let lastYearSoFar = try #require(ListeningYearReportPolicy.comparisonInterval(for: thisYear, calendar: Self.calendar))
        #expect(lastYearSoFar.start == Self.date(2025, 1, 1, 0))
        #expect(lastYearSoFar.end == Self.date(2025, 10, 4, 15))

        let past = try #require(ListeningYearReportPolicy.interval(year: 2025, now: now, calendar: Self.calendar))
        #expect(past.end == Self.date(2026, 1, 1, 0))
        #expect(!ListeningYearReportPolicy.isInProgress(past, year: 2025, calendar: Self.calendar))
        #expect(ListeningYearReportPolicy.comparisonInterval(for: past, calendar: Self.calendar)?.start == Self.date(2024, 1, 1, 0))

        #expect(ListeningYearReportPolicy.interval(year: 2027, now: now, calendar: Self.calendar) == nil)
    }

    @Test func highlightsFindTheFirstSongTheLatestNightAndThePeakMonth() throws {
        let year = DateInterval(start: Self.date(2026, 1, 1, 0), end: Self.date(2027, 1, 1, 0))
        let events = [
            Self.event("old", at: Self.date(2025, 12, 31, 23, 50)),
            Self.event("first", at: Self.date(2026, 1, 1, 0, 5)),
            Self.event("late", at: Self.date(2026, 3, 9, 3, 40)),
            Self.event("evening", at: Self.date(2026, 3, 10, 22, 0)),
            Self.event("morning", at: Self.date(2026, 7, 2, 6, 0)),
            Self.event("loop", at: Self.date(2026, 8, 1, 10), seconds: 200),
            Self.event("loop", at: Self.date(2026, 8, 2, 10), seconds: 200),
            Self.event("other", at: Self.date(2026, 8, 3, 10), seconds: 300),
        ]
        let highlights = ListeningYearHighlights.build(events: events, interval: year, calendar: Self.calendar)

        #expect(highlights.firstPlay?.songID == "first")
        // 凌晨三点四十比前一晚十点、元旦零点零五都晚。
        #expect(highlights.latestNight?.songID == "late")

        let peak = try #require(highlights.peakMonth)
        #expect(peak.month == 8)
        #expect(peak.plays == 3)
        #expect(peak.seconds == 700)
        #expect(peak.topSong?.songID == "loop")
        #expect(peak.topSong?.playedAt == Self.date(2026, 8, 1, 10))
        #expect(peak.topSongPlays == 2)
    }

    @Test func noNightPlaysMeansNoLatestNight() {
        let year = DateInterval(start: Self.date(2026, 1, 1, 0), end: Self.date(2027, 1, 1, 0))
        let events = [Self.event("a", at: Self.date(2026, 5, 1, 9)), Self.event("b", at: Self.date(2026, 5, 1, 20, 59))]
        let highlights = ListeningYearHighlights.build(events: events, interval: year, calendar: Self.calendar)
        #expect(highlights.latestNight == nil)
        #expect(highlights.peakMonth?.month == 5)
        #expect(ListeningYearHighlights.build(events: [], interval: year, calendar: Self.calendar) == ListeningYearHighlights())
    }
}
