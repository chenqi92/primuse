import Foundation
import PrimuseKit

extension PlayHistoryStore {
    /// 读取已缓存的播客/有声书本周与累计收听时长，不扫描 `entries`。
    func cachedListeningTotals(for space: ListeningSpace) -> SpokenWordListeningTotals {
        switch space {
        case .podcast:
            return podcastListeningTotals
        case .spokenWord:
            return spokenWordListeningTotals
        case .music, .radio, .ambient:
            return .zero
        }
    }

    /// 跨日/跨周停留在页面时检查当前自然周起点是否变化；只有真正换周时才重算一次。
    func refreshSpaceListeningTotalsIfWeekChanged(
        now: Date = Date(),
        calendar: Calendar = ListeningCalendar.current
    ) {
        let weekStart = Range.week.statisticsStartDate(now: now, calendar: calendar)
        guard spaceListeningTotalsWeekStart != weekStart else { return }
        recomputeSpaceListeningTotals(now: now, calendar: calendar)
    }

    /// 播放历史或内容分类变动时单遍扫描 `entries`，同步更新播客与有声书缓存汇总。
    func recomputeSpaceListeningTotals(
        now: Date = Date(),
        calendar: Calendar = ListeningCalendar.current
    ) {
        let weekStart = Range.week.statisticsStartDate(now: now, calendar: calendar)
        let weekStartRef = weekStart.timeIntervalSinceReferenceDate
        let nowRef = now.timeIntervalSinceReferenceDate
        let context = classification

        var podcastWeek: TimeInterval = 0
        var podcastAll: TimeInterval = 0
        var spokenWeek: TimeInterval = 0
        var spokenAll: TimeInterval = 0

        for entry in entries {
            let listened = entry.listenedSec.isFinite ? max(0, entry.listenedSec) : 0
            guard listened > 0 else { continue }
            let playedRef = entry.playedAt.timeIntervalSinceReferenceDate
            guard playedRef <= nowRef else { continue }
            let inWeek = playedRef >= weekStartRef
            switch context.space(for: entry) {
            case .podcast:
                podcastAll += listened
                if inWeek { podcastWeek += listened }
            case .spokenWord:
                spokenAll += listened
                if inWeek { spokenWeek += listened }
            case .music, .radio, .ambient:
                break
            }
        }

        spaceListeningTotalsWeekStart = weekStart
        spaceListeningTotalsScanCount &+= 1

        let nextPodcast = SpokenWordListeningTotals(weekSeconds: podcastWeek, allTimeSeconds: podcastAll)
        if podcastListeningTotals != nextPodcast {
            podcastListeningTotals = nextPodcast
        }
        let nextSpoken = SpokenWordListeningTotals(weekSeconds: spokenWeek, allTimeSeconds: spokenAll)
        if spokenWordListeningTotals != nextSpoken {
            spokenWordListeningTotals = nextSpoken
        }
    }
}
