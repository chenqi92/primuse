import PrimuseKit
import SwiftUI

struct MetadataReadingStatusView: View {
    @Environment(MetadataBackfillService.self) private var backfill
    let sourceID: String

    var body: some View {
        if backfill.activeSourceIDs.contains(sourceID)
            || backfill.batchRereadingSourceIDs.contains(sourceID) {
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                let constraint = backfill.readingConstraint(forSource: sourceID)
                let status = MetadataReadingText.string(
                    constraint == .none ? backfill.readingMode.rawValue : constraint.rawValue
                )
                HStack(spacing: 5) {
                    Text(status)
                    if constraint != .cooling,
                       let rate = backfill.readingProgress[sourceID]?.songsPerMinute(at: .now) {
                        Text("·")
                        Text(String(
                            format: MetadataReadingText.string("rate"),
                            rate
                        ))
                        .monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 音乐源卡片上「读标签」那一条,点开是标签检查页。
struct SourceMetadataStatusCard<IdleContent: View>: View {
    @Environment(MetadataBackfillService.self) private var backfill
    let sourceID: String
    /// 用户点的重读读到第几首也在这里说。页面上另有一条带暂停、取消的(`TagRereadStrip`)时不重复。
    var showsReread = true
    let openDetails: () -> Void
    @ViewBuilder var idleContent: () -> IdleContent

    var body: some View {
        let summary = backfill.sourceStatusSummary(forSource: sourceID)
        let remaining = max(summary.activeQueueCount, backfill.remainingCount(forSource: sourceID))
        // 没有用户点的那一批时,占着这个源的是「恢复文件标签」或文件夹扫描里的重读。
        let isReading = backfill.activeSourceIDs.contains(sourceID)
            || (reread == nil ? backfill.batchRereadingSourceIDs.contains(sourceID) : showsReread)
        if summary.showsSourceCard(isReading: isReading, remainingCount: remaining) {
            Button(action: openDetails) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        if isReading, !isPaused {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: summary.cardProblemCount > 0
                                  ? "exclamationmark.circle" : "clock")
                        }
                        Text(title(isReading: isReading, remaining: remaining))
                            .font(.caption.weight(.semibold))
                        Spacer(minLength: 8)
                        Text("metadata_status_open")
                            .font(.caption2.weight(.semibold))
                        Image(systemName: "chevron.forward")
                            .font(.caption2.weight(.semibold))
                    }
                    Text(String(format: String(localized: "metadata_status_health_summary_format"),
                                remaining, summary.problemCount))
                        .font(.caption2)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    MetadataReadingStatusView(sourceID: sourceID)
                }
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sources.metadataStatus.\(sourceID)")
        } else {
            idleContent()
        }
    }

    /// 用户点的那一批,读着、暂停着、等着的都算。
    private var reread: MetadataTagRereadQueue? {
        guard let batch = backfill.userTagReread(forSource: sourceID), batch.isActive else { return nil }
        return batch
    }

    private var isPaused: Bool {
        if showsReread, let reread { return reread.phase == .paused }
        return backfill.readingMode == .paused
    }

    private func title(isReading: Bool, remaining: Int) -> String {
        if showsReread, let reread { return TagRereadText.status(reread, hold: backfill.tagRereadHolds[sourceID]) }
        if backfill.readingMode == .paused, isReading || remaining > 0 {
            return MetadataReadingText.string("paused")
        }
        switch backfill.activityState(forSource: sourceID) {
        case .running, .retrying: return String(localized: "backfill_in_progress")
        case .waitingForWiFi: return String(localized: "backfill_waiting_for_wifi")
        case .retryPending: return String(localized: "metadata_status_state_retry")
        case .idle, .pending:
            return isReading ? String(localized: "backfill_in_progress")
                : String(localized: "metadata_status_title")
        }
    }
}
