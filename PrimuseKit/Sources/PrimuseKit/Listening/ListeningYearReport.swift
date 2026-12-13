import Foundation

/// 整年或今年至今的回顾区间。
public enum ListeningYearReportPolicy {
    /// 一年的回顾区间：过完的年份是整年，今年是一月一日到现在。
    public static func interval(year: Int, now: Date, calendar: Calendar) -> DateInterval? {
        guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
              let next = calendar.date(byAdding: .year, value: 1, to: start),
              start.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate else { return nil }
        return DateInterval(start: start, end: min(next, now))
    }

    /// 还没过完的一年只和去年的同一段比（十月初对去年十月初），过完的年份和去年整年比。
    public static func comparisonInterval(for interval: DateInterval, calendar: Calendar) -> DateInterval? {
        guard let start = calendar.date(byAdding: .year, value: -1, to: interval.start),
              let end = calendar.date(byAdding: .year, value: -1, to: interval.end),
              start < end else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// 这一年是否还没过完。
    public static func isInProgress(_ interval: DateInterval, year: Int, calendar: Calendar) -> Bool {
        guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
              let next = calendar.date(byAdding: .year, value: 1, to: start) else { return false }
        return interval.end < next
    }
}

/// 听歌统计中的几个时刻：所选期间的第一首、夜里最晚的一首、听得最多的月份。
public struct ListeningYearHighlights: Sendable, Equatable {
    public struct Play: Sendable, Equatable {
        public let songID: String
        public let title: String
        public let artist: String
        public let playedAt: Date
    }

    public struct Month: Sendable, Equatable {
        public let start: Date
        public let month: Int
        public let seconds: TimeInterval
        public let plays: Int
        /// 这个月听得最多的歌。
        public let topSong: Play?
        public let topSongPlays: Int
    }

    public var firstPlay: Play?
    /// 晚上九点到凌晨五点之间、钟点最晚的一次（凌晨的算在前一晚之后）。
    public var latestNight: Play?
    public var peakMonth: Month?

    public init() {}

    /// 夜里从几点算起、到几点为止。
    public static let nightStartHour = 21
    public static let nightEndHour = 5

    public static func build(events: [ListeningRecapEvent], interval: DateInterval, calendar: Calendar) -> ListeningYearHighlights {
        var accumulator = ListeningReportAccumulator(calendar: calendar, referenceYear: calendar.component(.year, from: interval.start))
        let scoped = events.filter {
            $0.playedAt.timeIntervalSinceReferenceDate >= interval.start.timeIntervalSinceReferenceDate
                && $0.playedAt < interval.end
        }
        for event in scoped.sorted(by: { $0.playedAt < $1.playedAt }) {
            accumulator.append(event)
        }
        return accumulator.highlights
    }

    /// 夜里的钟点换算成「过了晚上九点多少秒」，凌晨接在午夜之后；不在夜里为 nil。
    static func nightLateness(_ parts: DateComponents) -> Int? {
        guard let hour = parts.hour else { return nil }
        let clock = (parts.minute ?? 0) * 60 + (parts.second ?? 0)
        if hour >= nightStartHour { return (hour - nightStartHour) * 3_600 + clock }
        if hour < nightEndHour { return (hour + 24 - nightStartHour) * 3_600 + clock }
        return nil
    }
}

extension ListeningYearHighlights.Play {
    init(_ event: ListeningRecapEvent) {
        self.init(songID: event.songID, title: event.title, artist: event.artist, playedAt: event.playedAt)
    }
}
