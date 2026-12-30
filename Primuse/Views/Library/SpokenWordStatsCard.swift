import PrimuseKit
import SwiftUI

/// 播客页「收听统计」区块（受「调整区块」控制）。
/// 复用 `PlayHistoryStore` 缓存的周/累计时长与 `SpokenWordSmartSpeedSavings` 阈值标记，
/// 无有效收听与省时数据时不绘制任何内容（不占 `VStack` 间距）。
struct PodcastListeningStatsSection: View {
    var body: some View {
        let totals = PlayHistoryStore.shared.podcastListeningTotals
        if totals.hasListeningActivity || SpokenWordSmartSpeedSavings.shared.hasMeaningfulSavings {
            SpokenWordListeningStatsStrip(space: .podcast, totals: totals)
                .padding(.horizontal, 16)
        }
    }
}

/// Attached to the section stack so an empty stats card occupies no space.
struct PodcastListeningStatsObservation: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var observer = UUID()

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .onAppear { updateObservation(scenePhase) }
            .onChange(of: scenePhase) { _, phase in updateObservation(phase) }
            .onDisappear { PlayHistoryStore.shared.endObservingPodcastStats(observer) }
    }

    private func updateObservation(_ phase: ScenePhase) {
        if phase == .active {
            PlayHistoryStore.shared.beginObservingPodcastStats(observer)
        } else {
            PlayHistoryStore.shared.endObservingPodcastStats(observer)
        }
    }
}

/// 跨空间复用的有声收听统计条（本周时长 / 历史累计 / 静音跳过节省时间）。
/// 周与累计时长从 `PlayHistoryStore` 缓存直接读取，不在 `body` 里扫描历史；
/// 只有最右侧的省时数字标签单独观察 `SpokenWordSmartSpeedSavings.formattedTotal`。
struct SpokenWordListeningStatsStrip: View {
    let space: ListeningSpace
    let totals: SpokenWordListeningTotals

    var body: some View {
        SpokenWordMetricsLayout {
            metricColumn(
                icon: "calendar",
                titleKey: "stats_range_week",
                value: SpokenWordListeningStatsPolicy.formattedDuration(totals.weekSeconds)
            )
            divider
            metricColumn(
                icon: space.systemImage,
                titleKey: "stats_all_time_total",
                value: SpokenWordListeningStatsPolicy.formattedDuration(totals.allTimeSeconds)
            )
            divider
            SpokenWordSmartSpeedSavedColumn(space: space)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBackground)
        .overlay(cardBorder)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("spokenWord.statsStrip.\(space.rawValue)")
    }

    private func metricColumn(icon: String, titleKey: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(space.tint)
                    .accessibilityHidden(true)
                Text(titleKey)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.18))
            .accessibilityHidden(true)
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

private struct SpokenWordMetricsLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width, subviews: subviews)
        return CGSize(width: frames.last?.maxX ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat?, subviews: Subviews) -> [CGRect] {
        let widths = subviews.indices.map { $0.isMultiple(of: 2) ? subviews[$0].sizeThatFits(.unspecified).width : 1 }
        return Self.frames(width: width, ideal: widths) { index, width in
            subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
    }

    // 奇数位是分隔线。先为每个指标保留完整的一行，放不下时整组改为纵排。
    static func frames(width: CGFloat?, ideal: [CGFloat], height: (Int, CGFloat) -> CGFloat) -> [CGRect] {
        guard !ideal.isEmpty else { return [] }
        let needed = ideal.reduce(0, +) + 12 * CGFloat(ideal.count - 1)
        let available = width.flatMap { $0.isFinite ? max(0, $0) : nil } ?? needed
        let stacked = available < needed
        let extra = (available - needed) / CGFloat(ideal.count / 2 + 1)
        var cursor: CGFloat = 0
        var frames = ideal.indices.map { index in
            let metric = index.isMultiple(of: 2)
            let w = stacked ? available : (metric ? ideal[index] + extra : 1)
            let h = metric ? height(index, w) : (stacked ? 1 : 26)
            defer { cursor += stacked ? h + 8 : w + 12 }
            return CGRect(x: stacked ? 0 : cursor, y: stacked ? cursor : 0, width: w, height: h)
        }
        if !stacked, let tallest = frames.map(\.height).max() {
            for index in frames.indices {
                frames[index].origin.y = (tallest - frames[index].height) / 2
            }
        }
        return frames
    }
}

private struct SpokenWordSmartSpeedSavedColumn: View {
    let space: ListeningSpace

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(space.tint)
                    .accessibilityHidden(true)
                Text("spoken_word_smart_speed_saved")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SpokenWordSmartSpeedSavedValueLabel()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 单独观察「缩短停顿」已节省时间的小视图：播放时钟每拍累加省时时，只影响这个标签，
/// 不会让统计条或播客主页重建，也不会重扫播放历史。
private struct SpokenWordSmartSpeedSavedValueLabel: View {
    private var savings: SpokenWordSmartSpeedSavings { SpokenWordSmartSpeedSavings.shared }

    var body: some View {
        Text(verbatim: savings.formattedTotal)
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
