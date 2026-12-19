import Foundation

/// 听歌统计图表页上的流派占比、连续听歌天数和一天里的高峰时段(#615)。
/// 只读传进来的播放记录，不查曲库。
public enum ListeningStatsBreakdown {
    public struct GenreShare: Equatable, Sendable {
        /// nil 是「其他」：排在前几名之后的流派合成的一项。
        public let name: String?
        public let plays: Int

        public init(name: String?, plays: Int) {
            self.name = name
            self.plays = plays
        }
    }

    /// 每次播放按这首歌的第一个流派计一次，没有流派的不算。按次数从多到少取前 `limit` 个，
    /// 其余合成最后一项「其他」；只多出一个流派时直接列出来，不合成「其他」。
    /// 大小写、空格不同的写法算同一个流派，显示出现最多的那种写法。
    public static func genreShares(
        _ genres: [String?],
        limit: Int = 5,
        names: (String?) -> [String] = { GenreTagValues.names(in: $0) }
    ) -> [GenreShare] {
        var counts: [String: Int] = [:]
        var spellings: [String: [String: Int]] = [:]
        var firstSeen: [String: Int] = [:]
        for (index, value) in genres.enumerated() {
            guard let primary = names(value).first else { continue }
            let key = LibraryGenreIndexBuilder.normalizedID(for: primary)
            guard !key.isEmpty else { continue }
            counts[key, default: 0] += 1
            spellings[key, default: [:]][primary, default: 0] += 1
            if firstSeen[key] == nil { firstSeen[key] = index }
        }
        let ranked = counts.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : firstSeen[lhs.key, default: 0] < firstSeen[rhs.key, default: 0]
        }
        let keep = ranked.count <= max(0, limit) + 1 ? ranked.count : max(0, limit)
        var result = ranked.prefix(keep).map { key, plays in
            GenreShare(name: displayName(spellings[key] ?? [:]), plays: plays)
        }
        let rest = ranked.dropFirst(keep).reduce(0) { $0 + $1.value }
        if rest > 0 { result.append(GenreShare(name: nil, plays: rest)) }
        return result
    }

    private static func displayName(_ spellings: [String: Int]) -> String {
        spellings.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
        }?.key ?? ""
    }

    public struct Streak: Equatable, Sendable {
        /// 截到今天连续有播放的天数。今天还没听时从昨天数起，免得一早打开就显示断了。
        public let current: Int
        public let longest: Int

        public init(current: Int, longest: Int) {
            self.current = current
            self.longest = longest
        }
    }

    public static func streak(playDates: some Sequence<Date>, now: Date, calendar: Calendar) -> Streak {
        let today = calendar.startOfDay(for: now)
        var days = Set<Date>()
        let cutoff = now.timeIntervalSinceReferenceDate
        for date in playDates where date.timeIntervalSinceReferenceDate <= cutoff {
            days.insert(calendar.startOfDay(for: date))
        }
        func previousDay(_ day: Date) -> Date? {
            calendar.date(byAdding: .day, value: -1, to: day).map { calendar.startOfDay(for: $0) }
        }

        var current = 0
        var cursor = days.contains(today) ? today : previousDay(today)
        while let day = cursor, days.contains(day) {
            current += 1
            cursor = previousDay(day)
        }

        var longest = 0
        for day in days {
            // 只从一段的第一天往后数，每一天只被数一次。
            if let before = previousDay(day), days.contains(before) { continue }
            var length = 0
            var next: Date? = day
            while let value = next, days.contains(value) {
                length += 1
                next = calendar.date(byAdding: .day, value: 1, to: value).map { calendar.startOfDay(for: $0) }
            }
            longest = max(longest, length)
        }
        return Streak(current: current, longest: longest)
    }

    /// 一天里播放次数最多的那个小时；都没有播放时为 nil，并列时取最早的。
    public static func peakHour(_ hourlyCounts: [Int]) -> Int? {
        var best: Int?
        for (hour, count) in hourlyCounts.enumerated() where count > 0 {
            if let current = best, hourlyCounts[current] >= count { continue }
            best = hour
        }
        return best
    }
}
