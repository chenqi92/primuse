import Foundation
import Testing
@testable import PrimuseKit

struct ListeningActivityTimelineTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        calendar.firstWeekday = 2
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    @Test func weightedHourlyRowsRetainDayTotalsOutsideTheSelectedPeriod() {
        let today = date(2024, 3, 10, 0)
        let earlier = date(2024, 3, 9)
        let events: [ListeningActivityTimeline.Event] = [
            .init(date: today, seconds: 75, count: 3, hour: 4),
            .init(date: today, seconds: .infinity, count: 2, hour: 8),
            .init(date: earlier, seconds: 120, count: 5, hour: 4),
            .init(date: date(2024, 3, 10, 9), seconds: -1, hour: 24),
            .init(date: today, seconds: 30, count: 2, hour: 4),
            .init(date: date(2024, 3, 10, 17), seconds: 40, hour: 17)
        ]
        let timeline = ListeningActivityTimeline(events: events, selectedStart: date(2024, 3, 10, 10),
            displayYear: 2024, now: date(2024, 3, 10), calendar: calendar)
        #expect(timeline.dailyStats.map(\.count) == [8])
        #expect(timeline.dailyStats.first?.totalSec == 105)
        #expect(timeline.calendarDays.first { $0.date == calendar.startOfDay(for: earlier) }?.count == 5)
        #expect(timeline.hourlyCounts[4] == 5)
        #expect(timeline.hourlyCounts[8] == 2)
        #expect(timeline.hourlyCounts[9] == 1)
        #expect(timeline.hourlyCounts.reduce(0, +) == 8)
    }

    @Test func rollingCalendarKeepsEveryDateAcrossNewYearAndDaylightSavingTime() {
        let now = date(2024, 3, 12)
        let start = date(2023, 12, 14)
        let model = ListeningActivityCalendar(counts: [(date(2024, 3, 10, 0), 4)], now: now, calendar: calendar)
        let cells = model.cells(from: date(2024, 2, 12), through: date(2024, 3, 15))
        #expect(cells.compactMap { $0 }.count == 30)
        #expect(cells.compactMap { $0 }.filter { $0.count == 4 }.count == 1)
        let timeline = ListeningActivityTimeline(events: [], selectedStart: start, displayYear: nil, now: now, calendar: calendar)
        #expect(timeline.trend.count == 90)
        #expect(!timeline.trendUsesMonths)
        #expect(timeline.availableYears == [2024, 2023])
        #expect(model.cells(from: start, through: now).firstIndex { $0 != nil } == 3)
    }

    @Test func periodChangesPreserveFullLeapYearCalendarAndHistoricalCounts() {
        let now = date(2024, 3, 12)
        let events: [ListeningActivityTimeline.Event] = [
            .init(date: date(2024, 2, 29), seconds: 90),
            .init(date: date(2024, 3, 12, 8), seconds: 60),
            .init(date: date(2024, 3, 13), seconds: 100)
        ]
        let week = ListeningActivityTimeline(events: events, selectedStart: date(2024, 3, 11, 0),
                                             displayYear: nil, now: now, calendar: calendar)
        let year = ListeningActivityTimeline(events: events, selectedStart: date(2024, 1, 1, 0),
                                             displayYear: nil, now: now, calendar: calendar)
        #expect(week.calendarDays.map(\.date) == year.calendarDays.map(\.date))
        #expect(week.calendarDays.filter { $0.date >= week.yearInterval.start && $0.date < week.yearInterval.end }.count == 366)
        #expect(week.calendarDays.first { calendar.isDate($0.date, inSameDayAs: date(2024, 2, 29)) }?.count == 1)
        #expect(week.dailyStats.map(\.count) == [0, 1])
        #expect(week.hourlyCounts[8] == 1)
        #expect(week.hourlyCounts.reduce(0, +) == 1)
        #expect(year.dailyStats.reduce(0) { $0 + $1.totalSec } == 150)
        #expect(year.calendarDays.filter { $0.date > now }.allSatisfy { $0.count == 0 })
    }

    @Test func newYearWeekIncludesPreviousYearAndFutureDaysStayEmpty() {
        let now = date(2026, 1, 2)
        let start = calendar.dateInterval(of: .weekOfYear, for: now)!.start
        let timeline = ListeningActivityTimeline(events: [.init(date: date(2025, 12, 31), seconds: 120)],
            selectedStart: start, displayYear: nil, now: now, calendar: calendar)
        #expect(timeline.calendarDays.first?.date == start)
        #expect(timeline.dailyStats.reduce(0) { $0 + $1.count } == 1)
        #expect(timeline.calendarDays.first { calendar.isDate($0.date, inSameDayAs: date(2025, 12, 31)) }?.count == 1)
        #expect(timeline.calendarDays.filter { $0.date >= timeline.yearInterval.start && $0.date < timeline.yearInterval.end }.count == 365)
        #expect(timeline.availableYears == [2026, 2025])
    }

    @Test func allHistoryKeepsCoverageDenominatorAndMonthTotalsBeyond740Days() {
        let now = date(2026, 9, 5)
        let events: [ListeningActivityTimeline.Event] = [
            .init(date: date(2023, 1, 1), seconds: 30),
            .init(date: date(2026, 9, 5, 7), seconds: 90)
        ]
        let timeline = ListeningActivityTimeline(events: events, selectedStart: nil,
            displayYear: 2023, now: now, calendar: calendar)
        #expect(timeline.dailyStats.count == 1344)
        #expect(timeline.trendUsesMonths)
        #expect(timeline.trend.count == 45)
        #expect(timeline.trend.reduce(0) { $0 + $1.totalSec } == 120)
        #expect(timeline.trend.reduce(0) { $0 + $1.count } == 2)
        #expect(calendar.component(.year, from: timeline.yearInterval.start) == 2023)
    }

    @Test func emptyPeriodAndDSTProduceZeroFilledCalendarDays() {
        let timeline = ListeningActivityTimeline(events: [], selectedStart: date(2024, 3, 9, 0),
            displayYear: nil, now: date(2024, 3, 11), calendar: calendar)
        #expect(timeline.dailyStats.count == 3)
        #expect(timeline.dailyStats.allSatisfy { $0.count == 0 && $0.totalSec == 0 })
        #expect(timeline.hourlyCounts == [Int](repeating: 0, count: 24))
        #expect(!timeline.trendUsesMonths)
        #expect(timeline.dailyStats[2].date.timeIntervalSince(timeline.dailyStats[1].date) == 23 * 3600)
    }

    @Test func mobileMonthKeepsLeapDayAndRespectsFirstWeekday() {
        let model = ListeningActivityCalendar(counts: [(date(2024, 2, 29), 8)],
                                              now: date(2024, 3, 1), calendar: calendar)
        let cells = model.monthCells(containing: date(2024, 2, 1))
        #expect(cells.count == 42)
        #expect(cells.prefix(3).allSatisfy { $0 == nil })
        #expect(cells.compactMap { $0 }.count == 29)
        #expect(cells[31]?.count == 8)
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        let sundayModel = ListeningActivityCalendar(counts: [], now: date(2024, 3, 1), calendar: sundayFirst)
        #expect(sundayModel.monthCells(containing: date(2024, 2, 1)).prefix(4).allSatisfy { $0 == nil })
    }

    @Test func mobileWeekCrossesYearAndDistinguishesFutureFromInactiveDays() {
        let model = ListeningActivityCalendar(counts: [(date(2025, 12, 31), 4), (date(2026, 1, 3), 8)],
                                              now: date(2026, 1, 2), calendar: calendar)
        let days = model.days(in: .weekOfYear, containing: date(2026, 1, 2))
        #expect(days.count == 7)
        #expect(days.map(\.count) == [0, 0, 4, 0, 0, nil, nil])
        #expect(model.availableYears == [2026, 2025])
    }

    @Test func mobileYearPreservesAllMonthsAndHistoricalActivity() {
        let model = ListeningActivityCalendar(counts: [(date(2023, 1, 1), 3), (date(2026, 9, 5), 2)],
                                              now: date(2026, 9, 5), calendar: calendar)
        #expect(model.availableYears == [2026, 2025, 2024, 2023])
        let months = model.months(in: 2024)
        #expect(months.count == 12)
        #expect(months.flatMap { model.monthCells(containing: $0).compactMap { $0 } }.count == 366)
        #expect(model.days(in: .month, containing: date(2023, 1, 1)).first?.count == 3)
        #expect(model.days(in: .weekOfYear, containing: date(2024, 3, 10)).count == 7)
    }
}
