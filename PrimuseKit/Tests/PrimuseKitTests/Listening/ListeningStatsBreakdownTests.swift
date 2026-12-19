import Foundation
import Testing
@testable import PrimuseKit

struct ListeningStatsBreakdownTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    @Test func genreSharesCountFirstGenreMergeSpellingsAndFoldTheTail() {
        let plays: [String?] = [
            "Lantern Pop", "lantern pop", "Lantern Pop; Harbor Jazz", nil, "",
            "Harbor Jazz", "Harbor Jazz",
            "Moss Folk", "Glass Rock", "Tide Ambient", "Ember Soul", "Dune Wave",
        ]
        let shares = ListeningStatsBreakdown.genreShares(plays, limit: 3)
        #expect(shares.map(\.name) == ["Lantern Pop", "Harbor Jazz", "Moss Folk", nil])
        #expect(shares.map(\.plays) == [3, 2, 1, 4])
        #expect(shares.reduce(0) { $0 + $1.plays } == 10)
    }

    @Test func oneGenreBeyondTheLimitIsListedInsteadOfOther() {
        let shares = ListeningStatsBreakdown.genreShares(["Moss Folk", "Glass Rock", "Glass Rock"], limit: 1)
        #expect(shares == [.init(name: "Glass Rock", plays: 2), .init(name: "Moss Folk", plays: 1)])
        #expect(ListeningStatsBreakdown.genreShares([nil, ""]).isEmpty)
    }

    @Test func streakCountsBackFromTodayOrYesterdayAndKeepsTheLongestRun() {
        let now = date(2026, 3, 10, 9)
        let plays = [
            date(2026, 3, 1), date(2026, 3, 2), date(2026, 3, 3), date(2026, 3, 4), date(2026, 3, 4, 22),
            date(2026, 3, 8), date(2026, 3, 9, 23),
            date(2026, 3, 12), // 未来的记录不算
        ]
        let streak = ListeningStatsBreakdown.streak(playDates: plays, now: now, calendar: calendar)
        #expect(streak == .init(current: 2, longest: 4))

        let listenedToday = ListeningStatsBreakdown.streak(playDates: plays + [date(2026, 3, 10, 8)], now: now, calendar: calendar)
        #expect(listenedToday.current == 3)

        let broken = ListeningStatsBreakdown.streak(playDates: [date(2026, 3, 7)], now: now, calendar: calendar)
        #expect(broken == .init(current: 0, longest: 1))
        #expect(ListeningStatsBreakdown.streak(playDates: [Date](), now: now, calendar: calendar) == .init(current: 0, longest: 0))
    }

    @Test func streakIncludesTheCutoffButIgnoresTheFollowingDay() {
        let now = date(2026, 3, 10, 23)
        let streak = ListeningStatsBreakdown.streak(
            playDates: [now, date(2026, 3, 11, 0)], now: now, calendar: calendar
        )
        #expect(streak == .init(current: 1, longest: 1))
    }

    @Test func streakSurvivesDaylightSavingChange() {
        // 2026-03-08 美国西部换夏令时，那一天只有 23 小时。
        let plays = [date(2026, 3, 7), date(2026, 3, 8), date(2026, 3, 9)]
        let streak = ListeningStatsBreakdown.streak(playDates: plays, now: date(2026, 3, 9, 20), calendar: calendar)
        #expect(streak == .init(current: 3, longest: 3))
    }

    @Test func peakHourIsTheEarliestBusiestHour() {
        var hours = [Int](repeating: 0, count: 24)
        #expect(ListeningStatsBreakdown.peakHour(hours) == nil)
        hours[9] = 4
        hours[16] = 6
        hours[21] = 6
        #expect(ListeningStatsBreakdown.peakHour(hours) == 16)
    }
}
