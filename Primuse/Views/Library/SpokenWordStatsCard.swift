import PrimuseKit
import SwiftUI

/// 跨空间复用的有声收听统计条（本周时长 / 历史累计 / 静音跳过节省时间）。
/// 复用 `PlayHistoryStore` 与 `SpokenWordSmartSpeedSavings`，自动按 `ListeningSpace` 染色；
/// 尚无有效收听与省时记录时自动隐藏，不占版面。
struct SpokenWordListeningStatsStrip: View {
    let space: ListeningSpace

    private var history: PlayHistoryStore { PlayHistoryStore.shared }
    private var savings: SpokenWordSmartSpeedSavings { SpokenWordSmartSpeedSavings.shared }

    var body: some View {
        let _ = history.classificationRevision
        let summary = SpokenWordListeningStatsSummary(
            weekSeconds: history.listeningSeconds(for: space, in: .week),
            allTimeSeconds: history.listeningSeconds(for: space, in: .all),
            silenceSkipSavedSeconds: savings.totalSeconds
        )
        if summary.hasAnyActivity {
            HStack(spacing: 12) {
                metricColumn(
                    icon: "calendar",
                    titleKey: "stats_range_week",
                    value: SpokenWordListeningStatsPolicy.formattedDuration(summary.weekSeconds)
                )
                divider
                metricColumn(
                    icon: space.systemImage,
                    titleKey: "stats_all_time_total",
                    value: SpokenWordListeningStatsPolicy.formattedDuration(summary.allTimeSeconds)
                )
                divider
                metricColumn(
                    icon: "gauge.with.dots.needle.67percent",
                    titleKey: "spoken_word_smart_speed_saved",
                    value: SpokenWordListeningStatsPolicy.formattedDuration(summary.silenceSkipSavedSeconds)
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(cardBackground)
            .overlay(cardBorder)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("spokenWord.statsStrip.\(space.rawValue)")
        }
    }

    private func metricColumn(icon: String, titleKey: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(space.tint)
                Text(titleKey)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(verbatim: value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.18))
            .frame(width: 1, height: 26)
    }

    @ViewBuilder
    private var cardBackground: some View {
        #if os(macOS)
        RoundedRectangle(cornerRadius: PMRadius.m10, style: .continuous)
            .fill(PMColor.card)
        #else
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.secondary.opacity(0.08))
        #endif
    }

    @ViewBuilder
    private var cardBorder: some View {
        #if os(macOS)
        RoundedRectangle(cornerRadius: PMRadius.m10, style: .continuous)
            .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        #else
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(space.tint.opacity(0.14), lineWidth: 0.5)
        #endif
    }
}
