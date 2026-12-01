import SwiftUI
import PrimuseKit

extension ListeningStatsChartsView {
    /// 上一个同长度范围（本周对上周），用来算「比上期多了几次」。「全部」没有上一期。
    /// 原先是 `ListeningStatsChartsView.swift` 里的私有函数，合并统计也要用它定服务端播放要转多远，
    /// 内容原样搬出来。
    nonisolated static func statsPreviousRangeInterval(
        range: PlayHistoryStore.Range,
        now: Date,
        currentStart: Date,
        calendar: Calendar
    ) -> DateInterval? {
        let component: Calendar.Component
        switch range {
        case .week: component = .weekOfYear
        case .month: component = .month
        case .year: component = .year
        case .all: return nil
        }
        guard let start = calendar.date(byAdding: component, value: -1, to: currentStart),
              let end = calendar.date(byAdding: component, value: -1, to: now) else {
            return nil
        }
        return DateInterval(start: start, end: end)
    }

    /// 合并时只把这个时间之后的服务端播放转成统计记录：当前范围、用来比较的上一期，
    /// 以及日历热力图正在显示的那一年（它不受范围限制）再多留一周，跨年的那几天也画得出来。
    /// 「全部」返回 nil：什么都要。
    nonisolated static func mergedWindowStart(
        range: PlayHistoryStore.Range, displayYear: Int?, now: Date, calendar: Calendar
    ) -> Date? {
        guard range != .all else { return nil }
        let currentStart = range.statisticsStartDate(now: now, calendar: calendar)
        var start = currentStart
        if let previous = statsPreviousRangeInterval(range: range, now: now, currentStart: currentStart, calendar: calendar) {
            start = min(start, previous.start)
        }
        let year = displayYear ?? calendar.component(.year, from: now)
        if let yearStart = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
           let margin = calendar.date(byAdding: .day, value: -7, to: yearStart) {
            start = min(start, margin)
        }
        return start
    }

    /// 现在选的数据来源。`prefersLocalSource` 是从别处点进来「只看本机」时带的，压过存下来的选择。
    var sourceChoice: ListeningStatsSourceChoice {
        .resolve(storedValue: selectedServerSourceID, serverSourceIDs: serverSourceIDs, forcesDevice: prefersLocalSource)
    }

    /// 选择器和导航栏上显示的当前来源名。
    var sourceLabel: String {
        switch sourceChoice {
        case .all: String(localized: "stats_source_all")
        case .device: String(localized: "stats_source_local")
        case .server: selectedServerSource?.name ?? String(localized: "stats_source_local")
        }
    }

    var mergedKey: MergedListeningStatsKey {
        #if os(macOS)
        let rankLimit = 6
        #else
        let rankLimit = 20
        #endif
        return MergedListeningStatsKey(
            range: range, displayYear: heatmapYear, calendar: statsCalendar,
            artistNameConfiguration: artistNameConfiguration, rankLimit: rankLimit
        )
    }

    /// 「全部」算好的合并结果。还没算好、或条件刚变时是 nil，页面先用本机的历史画（和以前一样）。
    var mergedVisibleSnapshot: StatsSnapshot? {
        sourceChoice.isMerged ? merged.visibleSnapshot(for: mergedKey) : nil
    }

    @ViewBuilder
    var mergedNotesView: some View {
        if sourceChoice.isMerged { MergedListeningNotesView(notes: merged.notes) }
    }

    var mergedDriver: MergedListeningStatsDriver {
        MergedListeningStatsDriver(
            isActive: sourceChoice.isMerged, model: merged, key: mergedKey,
            calendar: statsCalendar, sources: serverSources
        )
    }
}
