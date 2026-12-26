import SwiftUI
import PrimuseKit

extension ListeningStatsChartsView {
    /// 曲库尚未就绪时不将榜单行误置灰（`ARCHITECTURE.md` §4.1）；仅在曲库已就绪且确认不可播时降为半透明。
    static func rankingRowOpacity(isLibraryReady: Bool, isPlayable: Bool?) -> Double {
        guard isLibraryReady else { return 1.0 }
        return isPlayable == true ? 1.0 : 0.5
    }
}

#if os(macOS)
extension ListeningStatsChartsView {
    @MainActor
    private static let cachedRangeSubtitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .none
        return formatter
    }()

    func statsRangeSubtitle(days: [ListeningActivityTimeline.Day]) -> String {
        let start = days.first?.date ?? Date()
        let formatter = Self.cachedRangeSubtitleFormatter
        let targetLocale = statsCalendar.locale ?? .current
        if formatter.locale != targetLocale { formatter.locale = targetLocale }
        if formatter.timeZone != statsCalendar.timeZone { formatter.timeZone = statsCalendar.timeZone }
        if formatter.calendar != statsCalendar { formatter.calendar = statsCalendar }
        return String(
            format: String(localized: "stats_range_subtitle_format"),
            formatter.string(from: start),
            days.count
        )
    }

    var macEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 48))
                .foregroundStyle(PMColor.textFaint)
            Text("stats_empty_title")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PMColor.text)
            Text("stats_empty_desc")
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 96)
        .background(PMColor.card.opacity(0.60), in: .rect(cornerRadius: 12))
    }

    var macReadFailedState: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(PMColor.warn)
            Text("similar_failed")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PMColor.text)
            Text("Primuse is still loading your library. Try again in a moment.")
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            Button("retry") {
                retryStatsLoad()
            }
            .buttonStyle(.bordered)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
        .background(PMColor.card.opacity(0.60), in: .rect(cornerRadius: 12))
        .accessibilityIdentifier("statistics.charts.readFailed")
    }

    var macLoadingState: some View {
        LoadingSkeletonGroup {
            VStack(alignment: .leading, spacing: 18) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 180), spacing: 14)],
                    spacing: 14
                ) {
                    ForEach(0..<4, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 9) {
                            statsSkeletonBlock(width: 96 + CGFloat(index * 10), height: 28)
                            statsSkeletonBlock(width: 80, height: 11)
                            statsSkeletonBlock(width: 118, height: 9)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                        .background(PMColor.card.opacity(0.78), in: .rect(cornerRadius: 12))
                    }
                }

                statsSkeletonBlock(height: 230, cornerRadius: 12)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        statsSkeletonBlock(height: 210, cornerRadius: 12).frame(minWidth: 320)
                        statsSkeletonBlock(height: 210, cornerRadius: 12).frame(minWidth: 320)
                    }
                    VStack(spacing: 14) {
                        statsSkeletonBlock(height: 210, cornerRadius: 12)
                        statsSkeletonBlock(height: 210, cornerRadius: 12)
                    }
                }
            }
        }
    }

    func statsSkeletonBlock(width: CGFloat? = nil, height: CGFloat, cornerRadius: CGFloat = 5) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(PMColor.glassBtn)
            .frame(width: width, height: height)
    }

    var macClearHistorySection: some View {
        HStack(spacing: 12) {
            Text("stats_recap_privacy_footer")
                .font(.system(size: 11.5))
                .foregroundStyle(PMColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Button(role: .destructive) { showClearConfirm = true } label: {
                Label("stats_clear_action", systemImage: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PMColor.bad)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(PMColor.bad.opacity(0.12), in: .rect(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("statistics.charts.clear")
        }
        .padding(16)
        .background(PMColor.card.opacity(0.78), in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(PMColor.cardBorder, lineWidth: 0.5) }
    }

    func macTopCards(snapshot: StatsSnapshot) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 220), spacing: 14)],
            alignment: .leading,
            spacing: 14
        ) {
            macTopCard(title: String(localized: "stats_top_songs"), items: snapshot.topSongs)
            macTopCard(title: String(localized: "stats_top_artists"), items: snapshot.topArtists)
            macTopCard(title: String(localized: "stats_top_albums"), items: snapshot.topAlbums)
        }
    }

    private func macTopCard(title: String, items: [PlayHistoryStore.RankedItem]) -> some View {
        let isLibraryReady = library?.isReady == true
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.text)
                .padding(.bottom, 10)
            if items.isEmpty {
                Text("stats_rank_empty")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textFaint)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx != 0 {
                        Rectangle().fill(PMColor.divider).frame(height: 0.5)
                    }
                    let playable = isLibraryReady ? item.artworkSong(in: library)?.isPlayable : nil
                    macTopRow(rank: idx + 1, item: item)
                        .opacity(Self.rankingRowOpacity(isLibraryReady: isLibraryReady, isPlayable: playable))
                        .padding(.vertical, 5)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(16)
        .background(PMColor.card.opacity(0.78), in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
    }

    private func macTopRow(rank: Int, item: PlayHistoryStore.RankedItem) -> some View {
        HStack(spacing: 10) {
            Text("\(rank)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PMColor.textFaint)
                .frame(width: 18, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text("\(item.playCount)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PMColor.textMuted)
        }
    }
}
#endif
