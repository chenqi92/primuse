import SwiftUI
import PrimuseKit

/// 统计页「全部」下面的说明：哪个服务端还在读、读不到或是旧数据，哪些数据没有时间、哪些播放没有时长。
/// 没有要说的就什么也不画。
struct MergedListeningNotesView: View {
    let notes: MergedListeningNotes

    var body: some View {
        if !notes.isEmpty {
            #if os(macOS)
            VStack(alignment: .leading, spacing: 4) { rows }
                .font(.system(size: 12))
                .foregroundStyle(PMColor.textMuted)
            #else
            Section { rows }
            #endif
        }
    }

    @ViewBuilder
    private var rows: some View {
        ForEach(notes.statuses) { status in
            if let message = status.message {
                Label {
                    Text(verbatim: "\(status.name) · \(message)")
                } icon: {
                    Image(systemName: status.kind == .loading ? "arrow.triangle.2.circlepath" : "exclamationmark.triangle")
                }
                .font(.footnote)
            }
        }
        if notes.includesCountOnlyServer || notes.hasUnknownDuration {
            SettingsInfoLabel("stats_title") {
                if notes.includesCountOnlyServer {
                    Text("stats_merged_note_counts_only")
                }
                if notes.hasUnknownDuration {
                    Text("stats_merged_note_duration")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }
}

/// 「全部」时在页面出现期间维护合并结果：条件、本机历史、任何一个服务端快照变了就重算，
/// 取代进行中的那一次（`.task(id:)` 会取消旧的）。
struct MergedListeningStatsDriver: ViewModifier {
    let isActive: Bool
    let model: MergedListeningStatsModel
    let key: MergedListeningStatsKey
    let calendar: Calendar
    let sources: [MusicSource]

    @Environment(ServerListeningStatsService.self) private var stats: ServerListeningStatsService?
    @Environment(MusicLibrary.self) private var library

    private struct Trigger: Equatable {
        let isActive: Bool
        let key: MergedListeningStatsKey
        let history: PlayHistoryStore.SnapshotRevision
        let membership: Int
        let serverSnapshots: Int
        let sources: [String]
    }

    private var trigger: Trigger {
        Trigger(
            isActive: isActive, key: key, history: PlayHistoryStore.shared.snapshotRevision,
            membership: MergedListeningServers.membershipRevision(of: library),
            serverSnapshots: stats?.snapshotsRevision ?? 0,
            sources: sources.map { $0.id + ":" + ServerListeningStatsFingerprint.configuration(for: $0) }
        )
    }

    func body(content: Content) -> some View {
        content.task(id: trigger) {
            guard isActive else { return }
            await model.update(key: key, calendar: calendar, sources: sources, stats: stats, library: library)
        }
    }
}
