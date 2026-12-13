import Foundation

/// 按时间升序接收播放。总量、去重和排行由索引提供，这里只计算需要逐次查看的时段和听歌习惯。
public struct ListeningReportAccumulator: Sendable {
    private let calendar: Calendar
    private let referenceYear: Int
    private var firstPlay: ListeningYearHighlights.Play?
    private var latestNight: ListeningYearHighlights.Play?
    private var lateness = -1

    private var hours = Array(repeating: 0.0, count: 24)
    private var session: ListeningRecap.Session?
    private var streak: ListeningRecap.Streak?
    private var day: ListeningRecap.Day?
    private var dayEnd: Date?
    private var longestSession: ListeningRecap.Session?
    private var longestStreak: ListeningRecap.Streak?
    private var busiestDay: ListeningRecap.Day?
    private var month = Month()
    private var peakMonth: ListeningYearHighlights.Month?
    private var years: [Int: Int] = [:]
    private var genres: [String: (label: String, count: Int)] = [:]
    private var genreNames: [GenreTag: [String]] = [:]
    public private(set) var incompleteGenres = false
    private var datedPlays = 0

    public init(calendar: Calendar, referenceYear: Int) {
        self.calendar = calendar
        self.referenceYear = referenceYear
    }

    public mutating func append(
        _ event: ListeningRecapEvent,
        canonicalID: String? = nil,
        traits: ListeningRecapSongTraits = .init()
    ) {
        let parts = calendar.dateComponents([.year, .month, .hour, .minute, .second], from: event.playedAt)
        if firstPlay == nil { firstPlay = .init(event) }
        datedPlays += 1
        if let value = ListeningYearHighlights.nightLateness(parts), value >= lateness {
            latestNight = .init(event)
            lateness = value
        }
        if let hour = parts.hour, hours.indices.contains(hour) { hours[hour] += event.seconds }
        updateSession(event)
        updateDay(event)
        if month.year != parts.year || month.number != parts.month {
            peakMonth = month.better(than: peakMonth)
            month = Month(year: parts.year, number: parts.month, start: calendar.dateInterval(of: .month, for: event.playedAt)?.start)
        }
        month.append(event, key: canonicalID ?? event.songID)
        if let year = traits.year, year > 1900, year <= referenceYear { years[year, default: 0] += 1 }
        if !incompleteGenres, let genre = traits.genre {
            let tag = GenreTag(raw: genre, slashConvention: GenreSlashConvention.applies(to: traits.format))
            let names = genreNames[tag] ?? GenreTagValues.browseNames(in: genre, format: traits.format)
            if genreNames.count < 128, names.count <= 16 { genreNames[tag] = names }
            for name in names {
                let key = name.lowercased()
                guard genres.count < 1_024 || genres[key] != nil else {
                    incompleteGenres = true
                    break
                }
                genres[key, default: (name, 0)].count += 1
            }
        }
    }

    public var highlights: ListeningYearHighlights {
        var result = ListeningYearHighlights()
        result.firstPlay = firstPlay
        result.latestNight = latestNight
        result.peakMonth = month.better(than: peakMonth)
        return result
    }

    public func recap(
        totals: ListeningRecap.Totals,
        topFiveArtistShare: Double,
        previous: ListeningRecap.Comparison? = nil,
        discoveries: Int? = nil
    ) -> ListeningRecap {
        var result = ListeningRecap()
        result.totals = totals
        result.previous = previous
        result.discoveries = discoveries
        result.topFiveArtistShare = topFiveArtistShare
        result.busiestDay = busiestDay
        result.longestSession = longestSession
        result.longestStreak = longestStreak
        if let peak = hours.indices.max(by: { hours[$0] < hours[$1] }), hours[peak] > 0 {
            result.peakHour = peak
            result.peakDaypart = .of(hour: peak)
            result.nightShare = (hours[18...].reduce(0, +) + hours[..<6].reduce(0, +)) / hours.reduce(0, +)
        }

        let count = years.values.reduce(0, +)
        var median = count / 2
        for year in years.keys.sorted() {
            median -= years[year] ?? 0
            if median < 0 {
                result.medianReleaseYear = year
                break
            }
        }
        let total = genres.values.reduce(0) { $0 + $1.count }
        if total > 0, !incompleteGenres {
            result.genreCount = genres.count
            result.topGenres = genres.sorted {
                $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key
            }.prefix(ListeningRecapBuilder.topGenreCount).map {
                .init(name: $0.value.label, share: Double($0.value.count) / Double(total))
            }
        }
        // 只有累计次数、没有时间的服务器记录不足以推断作息。
        if datedPlays >= ListeningRecapBuilder.personalityMinimumPlays, result.peakHour != nil {
            result.personality = .classify(
                topFiveArtistShare: topFiveArtistShare, genreCount: genres.count,
                medianReleaseYear: result.medianReleaseYear, referenceYear: referenceYear, nightShare: result.nightShare
            )
        }
        return result
    }

    private mutating func updateSession(_ event: ListeningRecapEvent) {
        let end = event.playedAt.addingTimeInterval(event.seconds)
        if let previous = session, event.playedAt.timeIntervalSince(previous.end) <= ListeningRecapBuilder.sessionGap {
            session = .init(
                start: previous.start, end: max(previous.end, end),
                seconds: previous.seconds + event.seconds, songs: previous.songs + 1
            )
        } else {
            session = .init(start: event.playedAt, end: end, seconds: event.seconds, songs: 1)
        }
        if let session, session.seconds > (longestSession?.seconds ?? -1) { longestSession = session }
    }

    private mutating func updateDay(_ event: ListeningRecapEvent) {
        if let previous = day, let dayEnd, event.playedAt < dayEnd {
            day = .init(date: previous.date, seconds: previous.seconds + event.seconds, plays: previous.plays + 1)
        } else if let interval = calendar.dateInterval(of: .day, for: event.playedAt) {
            let date = interval.start
            if let current = streak, date == dayEnd {
                streak = .init(start: current.start, days: current.days + 1)
            } else {
                streak = .init(start: date, days: 1)
            }
            if let streak, streak.days >= (longestStreak?.days ?? 0) { longestStreak = streak }
            day = .init(date: date, seconds: event.seconds, plays: 1)
            dayEnd = interval.end
        }
        if let day, day.seconds > (busiestDay?.seconds ?? -1)
            || (day.seconds == busiestDay?.seconds && day.plays >= (busiestDay?.plays ?? 0)) {
            busiestDay = day
        }
    }

    private struct GenreTag: Hashable, Sendable {
        let raw: String
        let slashConvention: Bool
    }

    /// 月份结束即释放明细，只留冠军。海量导入超限时仍统计整月，不用残缺的排行猜冠军。
    private struct Month: Sendable {
        var year: Int?
        var number: Int?
        var start: Date?
        var seconds: TimeInterval = 0
        var plays = 0
        var tracks: [String: (plays: Int, seconds: TimeInterval, first: ListeningYearHighlights.Play)] = [:]
        var incomplete = false

        mutating func append(_ event: ListeningRecapEvent, key: String) {
            seconds += event.seconds
            plays += 1
            guard !incomplete else { return }
            if var known = tracks[key] {
                known.plays += 1
                known.seconds += event.seconds
                tracks[key] = known
            } else if tracks.count < 4_096 {
                tracks[key] = (1, event.seconds, .init(event))
            } else {
                incomplete = true
                tracks.removeAll()
            }
        }

        func better(than previous: ListeningYearHighlights.Month?) -> ListeningYearHighlights.Month? {
            guard let number, let start, seconds > (previous?.seconds ?? 0) else { return previous }
            let top = tracks.values.max {
                if $0.plays != $1.plays { return $0.plays < $1.plays }
                if $0.seconds != $1.seconds { return $0.seconds < $1.seconds }
                return $0.first.playedAt > $1.first.playedAt
            }
            return .init(
                start: start, month: number, seconds: seconds, plays: plays,
                topSong: top?.first, topSongPlays: top?.plays ?? 0
            )
        }
    }
}
