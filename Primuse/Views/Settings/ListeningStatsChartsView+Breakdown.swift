import Charts
import PrimuseKit
import SwiftUI

/// 图表页上从播放记录直接算出来的几项(#615)：流派占比、听过几位艺人、连续听歌天数。
/// 流派用记录里存的那首歌的流派，不回头查曲库。
struct ListeningStatsBreakdownSnapshot: Sendable {
    var genres: [ListeningStatsBreakdown.GenreShare] = []
    var uniqueArtists = 0
    var streak = ListeningStatsBreakdown.Streak(current: 0, longest: 0)
}

extension ListeningStatsChartsView {
    /// - Parameters:
    ///   - scoped: 这个时间段里的音乐播放(流派、艺人按它算)。
    ///   - dated: 全部有时刻的音乐播放(连续天数不受时间段限制)。
    ///   - extraEvents: 只有累计次数的来源多出来的几次，艺人数和艺人榜一样算上。
    nonisolated static func makeBreakdown(
        scoped: [PlayHistoryStore.Entry],
        dated: [PlayHistoryStore.Entry],
        extraEvents: [HomeListeningEvent],
        timeline: ListeningActivityTimeline,
        artistNameConfiguration: ArtistNameConfiguration,
        now: Date,
        calendar: Calendar
    ) -> ListeningStatsBreakdownSnapshot {
        // 艺人和艺人榜用同一套分组(合并艺人名的设置也一样)，数出来和榜单对得上。
        let artists = HomeListeningRanking.ranks(
            events: scoped.map(\.listeningEvent) + extraEvents, songs: [:], folders: nil,
            period: .all, category: .artists, now: now, calendar: calendar, songKeys: [:],
            artistNameConfiguration: artistNameConfiguration
        )
        return ListeningStatsBreakdownSnapshot(
            genres: ListeningStatsBreakdown.genreShares(scoped.map { $0.content?.genre }),
            uniqueArtists: artists.count,
            streak: ListeningStatsBreakdown.streak(playDates: dated.lazy.map(\.playedAt), now: now, calendar: calendar)
        )
    }

    /// 按小时那张图的说明，有播放时带上高峰在几点。
    static func hourlyHint(peakHour: Int?) -> LocalizedStringKey {
        guard let peakHour else { return "stats_hourly_hint" }
        return "stats_hourly_hint_peak \(String(format: "%02d:00", peakHour))"
    }

    func activityChartHint(timeline: ListeningActivityTimeline, hourly: Bool) -> Text {
        if hourly {
            return Text(Self.hourlyHint(peakHour: ListeningStatsBreakdown.peakHour(timeline.hourlyCounts)))
        }
        return Text(timeline.trendUsesMonths ? "stats_trend_monthly" : "stats_trend_daily")
    }

    // MARK: 手机、平板

    func summarySection(snapshot: StatsSnapshot) -> some View {
        Section {
            let s = snapshot.summary
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    summaryCell(value: "\(s.totalPlays)",
                                label: String(localized: "stats_total_plays"),
                                icon: "play.fill",
                                color: .accentColor)
                    summaryCell(value: formatHours(s.totalSec),
                                label: String(localized: "stats_total_time"),
                                icon: "clock.fill",
                                color: .green)
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 12) {
                    summaryCell(value: "\(s.activeDays)",
                                label: String(localized: "stats_active_days"),
                                icon: "calendar",
                                color: .orange)
                    summaryCell(value: "\(s.uniqueSongs)",
                                label: String(localized: "stats_unique_songs"),
                                icon: "music.note",
                                color: .purple)
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 12) {
                    summaryCell(value: "\(snapshot.breakdown.uniqueArtists)",
                                label: String(localized: "stats_unique_artists"),
                                icon: "music.mic",
                                color: .pink)
                    summaryCell(value: "\(snapshot.breakdown.streak.current)",
                                label: String(localized: "stats_streak_days"),
                                icon: "flame.fill",
                                color: .red)
                }
                .fixedSize(horizontal: false, vertical: true)
                if snapshot.spokenWordSec > 0 {
                    spokenWordTimeRow(snapshot.spokenWordSec)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func summaryCell(value: String, label: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption).foregroundStyle(color)
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.08)))
    }

    /// 记录里一首都没有流派时不出这一节。
    @ViewBuilder
    func genreSection(snapshot: StatsSnapshot) -> some View {
        let shares = snapshot.breakdown.genres
        if !shares.isEmpty {
            Section {
                HStack(alignment: .center, spacing: 18) {
                    ListeningGenreDonut(shares: shares, primary: .accentColor, totalFont: .title3.weight(.semibold))
                        .frame(width: 116, height: 116)
                    ListeningGenreLegend(shares: shares, primary: .accentColor)
                }
                .padding(.vertical, 6)
            } header: {
                SettingsInfoHeader("stats_genres_title") { Text("stats_genres_footer") }
            }
        }
    }

    // MARK: Mac

    #if os(macOS)
    func macSummarySection(snapshot: StatsSnapshot) -> some View {
        let s = snapshot.summary
        let days = max(snapshot.dailyStats.count, 1)
        let totalMin = Int(s.totalSec / 60)
        let coverage = (Double(s.activeDays) / Double(days) * 100).rounded().finiteInt()
        let coverLabel = String(localized: "stats_coverage")
        let streak = snapshot.breakdown.streak
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 3), spacing: 14) {
            macSummaryCell(value: decimal(s.totalPlays),
                           label: String(localized: "stats_total_plays"),
                           sub: playsDeltaSub(previous: snapshot.previousPlayCount, current: s.totalPlays))
            macSummaryCell(value: "\(totalMin / 60)h \(totalMin % 60)m",
                           label: String(localized: "stats_total_duration"),
                           sub: String(
                               format: String(localized: "stats_minutes_format"),
                               totalMin
                           ))
            macSummaryCell(value: decimal(s.activeDays),
                           label: String(localized: "stats_active_days"),
                           sub: String(
                               format: String(localized: "stats_coverage_format"),
                               coverage,
                               coverLabel
                           ))
            macSummaryCell(value: decimal(s.uniqueSongs),
                           label: String(localized: "stats_unique_songs"),
                           sub: String(
                               format: String(localized: "stats_heavy_rotation_format"),
                               snapshot.heavyRotationCount
                           ))
            macSummaryCell(value: decimal(snapshot.breakdown.uniqueArtists),
                           label: String(localized: "stats_unique_artists"),
                           sub: snapshot.topArtists.first.map {
                               String(format: String(localized: "stats_top_artist_format"), $0.title)
                           } ?? "—")
            macSummaryCell(value: decimal(streak.current),
                           label: String(localized: "stats_streak_days"),
                           sub: String(format: String(localized: "stats_longest_streak_format"), streak.longest))
        }
    }

    @ViewBuilder
    func macGenreCard(snapshot: StatsSnapshot) -> some View {
        let shares = snapshot.breakdown.genres
        if !shares.isEmpty {
            macChartCard(title: "stats_genres_title", subtitle: "stats_genres_footer") {
                HStack(alignment: .center, spacing: 28) {
                    ListeningGenreDonut(shares: shares, primary: PMColor.brand,
                                        totalFont: .system(size: 20, weight: .bold, design: .monospaced))
                        .frame(width: 150, height: 150)
                    ListeningGenreLegend(shares: shares, primary: PMColor.brand, font: .system(size: 12.5),
                                         titleStyle: PMColor.text, valueStyle: PMColor.textMuted)
                        .frame(maxWidth: 320)
                    Spacer(minLength: 0)
                }
            }
        }
    }
    #endif
}

/// 流派占比的颜色、名字和百分比，环图和图例共用。
enum ListeningGenrePalette {
    static func color(at index: Int, of share: ListeningStatsBreakdown.GenreShare, primary: Color) -> Color {
        guard share.name != nil else { return Color.gray.opacity(0.45) }
        let palette: [Color] = [primary, .orange, .green, .pink, .purple, .teal]
        return palette[index % palette.count]
    }

    static func title(_ share: ListeningStatsBreakdown.GenreShare) -> String {
        share.name ?? String(localized: "stats_genre_other")
    }

    static func percent(_ plays: Int, of total: Int) -> String {
        guard total > 0 else { return "" }
        return (Double(plays) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
    }
}

struct ListeningGenreDonut: View {
    let shares: [ListeningStatsBreakdown.GenreShare]
    let primary: Color
    let totalFont: Font

    var body: some View {
        let total = shares.reduce(0) { $0 + $1.plays }
        Chart(Array(shares.enumerated()), id: \.offset) { index, share in
            SectorMark(
                angle: .value(String(localized: "stats_total_plays"), share.plays),
                innerRadius: .ratio(0.64),
                angularInset: 1.5
            )
            .cornerRadius(3)
            .foregroundStyle(ListeningGenrePalette.color(at: index, of: share, primary: primary))
            .accessibilityLabel(ListeningGenrePalette.title(share))
            .accessibilityValue(ListeningGenrePalette.percent(share.plays, of: total))
        }
        .chartLegend(.hidden)
        .overlay {
            VStack(spacing: 0) {
                Text(verbatim: total.formatted(.number))
                    .font(totalFont)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text("stats_genre_plays")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22)
            .accessibilityHidden(true)
        }
    }
}

struct ListeningGenreLegend: View {
    let shares: [ListeningStatsBreakdown.GenreShare]
    let primary: Color
    var font: Font = .subheadline
    var titleStyle: Color = .primary
    var valueStyle: Color = .secondary

    var body: some View {
        let total = shares.reduce(0) { $0 + $1.plays }
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(shares.enumerated()), id: \.offset) { index, share in
                HStack(spacing: 8) {
                    Circle()
                        .fill(ListeningGenrePalette.color(at: index, of: share, primary: primary))
                        .frame(width: 8, height: 8)
                    Text(verbatim: ListeningGenrePalette.title(share))
                        .foregroundStyle(titleStyle)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(verbatim: ListeningGenrePalette.percent(share.plays, of: total))
                        .foregroundStyle(valueStyle)
                        .monospacedDigit()
                }
                .font(font)
                .accessibilityElement(children: .combine)
            }
        }
    }
}
