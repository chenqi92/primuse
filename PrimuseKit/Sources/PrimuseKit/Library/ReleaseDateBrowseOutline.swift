import Foundation

/// 发行日期页在曲库目录上的骨架(U10):与 `ReleaseDateBrowseLayout` 同样的年代、年份、计数与分布图,
/// 只是年份里不放专辑,只记它们在整列键里的位置;专辑按页物化(歌曲模型不在内存里时不建整库的专辑数组)。
public struct ReleaseDateBrowseOutline: Sendable, Equatable {
    public struct Year: Identifiable, Sendable, Equatable {
        /// nil 表示「未知年份」那一组。
        public let year: Int?
        /// 这一年的专辑在整列里的位置(首尾相接、按页面顺序)。
        public let range: Range<Int>

        public var id: String { ReleaseDateBrowseOutline.yearID(year) }
    }

    public struct Decade: Identifiable, Sendable, Equatable {
        public let era: ReleaseDateBrowseLayout.Era
        public let years: [Year]
        public let albumCount: Int

        public var id: String { era.id }
    }

    /// 与 `ReleaseDateBrowseLayout.decades` 同序:新的年代在前,然后「更早」,最后「未知」。
    public let decades: [Decade]
    /// 与 `ReleaseDateBrowseLayout.chartBars` 同一种排法。
    public let chartBars: [ReleaseDateBrowseLayout.ChartBar]
    public let albumCount: Int

    public static let empty = ReleaseDateBrowseOutline(sections: [], currentYear: 2000)

    /// 分段名就是年份的 id(`ReleaseDateBrowseLayout.Year.id`:「year-1999」「year-unknown」)。
    static func yearID(_ year: Int?) -> String { year.map { "year-\($0)" } ?? "year-unknown" }

    static func year(fromID id: String) -> Int?? {
        if id == "year-unknown" { return .some(nil) }
        guard id.hasPrefix("year-"), let value = Int(id.dropFirst("year-".count)) else { return nil }
        return .some(value)
    }

    /// - Parameter sections: 一年一段(`ReleaseDateBrowseLayoutBuilder.releaseDateOrder` 切的,或筛过之后
    ///   用 `LibraryBrowseLayout.sections(_:keeping:)` 重切的);认不出的段名整份不要(返回空骨架)。
    public init(sections: [LibraryBrowseSection], currentYear: Int) {
        var years: [Year] = []
        for section in sections {
            guard let year = Self.year(fromID: section.bucket) else {
                self.init(decades: [], chartBars: [], albumCount: 0)
                return
            }
            years.append(Year(year: year, range: section.range))
        }
        // 年份从新到旧排好的:同一年代的年份连成一片,「更早」在各年代之后,「未知」最后。
        var decades: [Decade] = []
        var run: [Year] = []
        var runEra: ReleaseDateBrowseLayout.Era?
        func closeRun() {
            guard let runEra, !run.isEmpty else { return }
            decades.append(Decade(era: runEra, years: run, albumCount: run.reduce(0) { $0 + $1.range.count }))
        }
        for year in years {
            let era = ReleaseDateBrowseLayoutBuilder.era(for: year.year, currentYear: currentYear)
            if era != runEra {
                closeRun()
                run = []
                runEra = era
            }
            run.append(year)
        }
        closeRun()

        var chartBars: [ReleaseDateBrowseLayout.ChartBar] = []
        if let earlier = decades.first(where: { $0.era == .earlier }) {
            chartBars.append(.init(era: .earlier, albumCount: earlier.albumCount))
        }
        let counts = Dictionary(decades.compactMap { decade -> (Int, Int)? in
            if case .decade(let start) = decade.era { return (start, decade.albumCount) }
            return nil
        }, uniquingKeysWith: +)
        if let first = counts.keys.min(), let last = counts.keys.max() {
            for start in stride(from: first, through: last, by: 10) {
                chartBars.append(.init(era: .decade(start), albumCount: counts[start] ?? 0))
            }
        }
        if let unknown = decades.first(where: { $0.era == .unknown }) {
            chartBars.append(.init(era: .unknown, albumCount: unknown.albumCount))
        }
        self.init(decades: decades, chartBars: chartBars, albumCount: years.reduce(0) { $0 + $1.range.count })
    }

    init(decades: [Decade], chartBars: [ReleaseDateBrowseLayout.ChartBar], albumCount: Int) {
        self.decades = decades
        self.chartBars = chartBars
        self.albumCount = albumCount
    }
}

extension ReleaseDateBrowseLayoutBuilder {
    /// 发行日期页的先后,按位置给:输入是按专辑墙「按艺术家」排好的专辑各自像样的发行年份
    /// (`plausibleYear`,不像样的为 nil),输出是重排后的位置与一年一段的分段。
    /// 与 `layout(albums:currentYear:unknownArtistName:)` 同一个分法:按年份稳定分桶(同一年里保持艺术家顺序),
    /// 年份从新到旧(各年代在前、「更早」随后,年份本身的先后就是这个顺序),没有像样年份的最后。
    public static func releaseDateOrder(plausibleYears years: [Int?]) -> (positions: [Int], sections: [LibraryBrowseSection]) {
        var positionsByYear: [Int: [Int]] = [:]
        var unknown: [Int] = []
        for (position, year) in years.enumerated() {
            if let year {
                positionsByYear[year, default: []].append(position)
            } else {
                unknown.append(position)
            }
        }
        var positions: [Int] = []
        positions.reserveCapacity(years.count)
        var sections: [LibraryBrowseSection] = []
        for year in positionsByYear.keys.sorted(by: >) {
            let members = positionsByYear[year] ?? []
            sections.append(LibraryBrowseSection(
                bucket: ReleaseDateBrowseOutline.yearID(year),
                range: positions.count..<(positions.count + members.count)
            ))
            positions.append(contentsOf: members)
        }
        if !unknown.isEmpty {
            sections.append(LibraryBrowseSection(
                bucket: ReleaseDateBrowseOutline.yearID(nil),
                range: positions.count..<(positions.count + unknown.count)
            ))
            positions.append(contentsOf: unknown)
        }
        return (positions, sections)
    }
}
