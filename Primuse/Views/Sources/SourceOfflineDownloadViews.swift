import PrimuseKit
import SwiftUI

// MARK: - 进度

/// 整源缓存这一轮的计数(#313)。计数在 SourceManager 里,页面重建后也接得上;原来存在页面状态里,
/// 一丢就改成拿「此刻还没下的」当分母、只算正在下的零头,下到九成的进度条还贴着开头。
/// 正在下的那几首的零头不进观察,跑着时每秒自己读一次。
private struct SourceCacheTallyReader<Content: View>: View {
    let sourceID: String
    @ViewBuilder let content: (OfflineSourceCacheTally?, Int64) -> Content

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        if let tally = sourceManager.offlineSourceCacheTallies[sourceID] {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                content(tally, sourceManager.offlineSourceCacheInFlightBytes(sourceID: sourceID))
            }
        } else {
            content(nil, 0)
        }
    }
}

/// 一个源的整源下载进度。计数每下完一首就变,关在这一小块里,不让整张卡片跟着重建。
struct SourceOfflineDownloadProgress: View {
    let sourceID: String
    let flow: SourceOfflineDownloadFlow

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        SourceCacheTallyReader(sourceID: sourceID) { tally, inFlightBytes in
            if let tally {
                line(SourceCacheProgressState(tally: tally, inFlightBytes: inFlightBytes))
            } else if let progress = flow.startingProgress(sourceID: sourceID) {
                line(progress)
            } else if sourceManager.isDownloadingRootFolder(sourceID: sourceID) {
                rootFolderLine
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("sources.download.progress.\(sourceID)")
    }

    private func line(_ progress: SourceCacheProgressState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: progress.fraction)
                .tint(.accentColor)
            HStack {
                Text(SourceOfflineDownloadText.progressMessage(for: progress))
                    .lineLimit(1)
                Spacer()
                Text("\(progress.completedCount)/\(progress.totalCount)")
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    /// 「浏览文件夹」里在根目录上开始的那一轮只记着还剩几首,不进观察,每秒读一次。
    private var rootFolderLine: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let ownerID = SourceManager.rootFolderBatchOwnerID(sourceID: sourceID)
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(verbatim: String(
                    format: String(localized: "offline_batch_in_progress_format"),
                    sourceManager.offlineBatchRemainingCounts[ownerID] ?? 0
                ))
                .monospacedDigit()
                .lineLimit(1)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 入口

private extension SourceOfflineDownloadEntry {
    /// 现在开始不了、但点了会说明原因的两种:画淡一点,不禁用。
    var needsExplanation: Bool {
        switch self {
        case .offlineMode, .blockedByAnotherSource: true
        case .hidden, .available, .preparing, .downloading: false
        }
    }
}

/// 卡片只展示当前任务，停止操作紧挨下载进度，避免和暂停扫描混淆。
struct SourceCardDownloadActivity: View {
    let source: MusicSource
    let flow: SourceOfflineDownloadFlow

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore

    var body: some View {
        let entry = flow.entry(for: source, library: library, sourceManager: sourceManager)
        switch entry {
        case .preparing, .downloading:
            HStack(spacing: 10) {
                if entry.isDownloading {
                    SourceOfflineDownloadProgress(sourceID: source.id, flow: flow)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("source_diag_waiting")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                stopButton(entry)
                    .disabled(entry == .downloading(canStop: false))
                    .accessibilityIdentifier("sources.card.download.\(source.id)")
            }
        case .hidden, .available, .offlineMode, .blockedByAnotherSource:
            EmptyView()
        }
    }

    private func stopButton(_ entry: SourceOfflineDownloadEntry) -> some View {
        let action = {
            flow.tap(entry, source: source, services: SourceOfflineDownloadFlow.Services(
                library: library, sourceManager: sourceManager, sourcesStore: sourcesStore
            ))
        }
        let title: LocalizedStringKey = entry.isDownloading ? "source_cache_stop_action" : "cancel"
        #if os(macOS)
        return MacPillButton(title: title, systemImage: "stop.circle", isLoading: !entry.isDownloading, action: action)
        #else
        return Button(action: action) {
            SourceCardCapsuleLabel(
                title: entry.isDownloading ? nil : Text(title),
                systemImage: "stop.circle", prominence: .neutral, isLoading: !entry.isDownloading
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityHint(entry.isDownloading ? Text("source_cache_stop_hint") : Text(verbatim: ""))
        #endif
    }
}

/// 长按(右键)菜单里的「全部下载 / 停止下载」。菜单是独立宿主,不读 `@Environment`,要用的都从外面传进来。
struct SourceOfflineDownloadMenuButton: View {
    let entry: SourceOfflineDownloadEntry
    let action: () -> Void

    var body: some View {
        switch entry {
        case .hidden:
            EmptyView()
        case .downloading(let canStop):
            Button(role: .destructive, action: action) {
                Label("source_cache_stop_action", systemImage: "stop.circle")
            }
            .disabled(!canStop)
        case .preparing:
            Button(action: action) {
                Label("source_cache_stop_action", systemImage: "stop.circle")
            }
        case .available, .offlineMode, .blockedByAnotherSource:
            Button(action: action) {
                Label("source_cache_all_confirm", systemImage: "arrow.down.circle")
            }
        }
    }
}

/// 详情页头上那一行「全部下载」。下载的状态由来源页放进环境,不是从来源页进来的就没有这一行。
struct SourceOfflineDownloadRow: View {
    let source: MusicSource

    @Environment(SourceOfflineDownloadFlow.self) private var flow: SourceOfflineDownloadFlow?

    var body: some View {
        if let flow {
            SourceOfflineDownloadRowContent(source: source, flow: flow)
        }
    }
}

private struct SourceOfflineDownloadRowContent: View {
    let source: MusicSource
    let flow: SourceOfflineDownloadFlow

    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore

    var body: some View {
        let entry = flow.entry(for: source, library: library, sourceManager: sourceManager)
        switch entry {
        case .hidden:
            EmptyView()
        case .downloading(let canStop):
            HStack(spacing: 12) {
                SourceOfflineDownloadProgress(sourceID: source.id, flow: flow)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // 列表行里的按钮不写明样式,整行都会算成点了停止。
                Button("source_cache_stop_action") { tap(entry) }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    .disabled(!canStop)
                    .accessibilityHint(Text("source_cache_stop_hint"))
                    .accessibilityIdentifier("source.detail.download.stop")
            }
        case .preparing:
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("source_diag_waiting")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("cancel") { tap(entry) }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("source.detail.download.cancel")
            }
        case .available, .offlineMode, .blockedByAnotherSource:
            Button { tap(entry) } label: {
                Label {
                    Text("source_cache_all_confirm")
                        .frame(maxWidth: .infinity, alignment: .leading)
                } icon: {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(entry.needsExplanation ? 0.55 : 1)
            .accessibilityIdentifier("source.detail.download")
        }
    }

    private func tap(_ entry: SourceOfflineDownloadEntry) {
        flow.tap(entry, source: source, services: SourceOfflineDownloadFlow.Services(
            library: library, sourceManager: sourceManager, sourcesStore: sourcesStore
        ))
    }
}

#if os(macOS)
struct MacSourceDownloadProgress: View {
    let source: MusicSource
    let flow: SourceOfflineDownloadFlow

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        if flow.hasActivity(sourceID: source.id, sourceManager: sourceManager) {
            SourceCardDownloadActivity(source: source, flow: flow)
                .padding(10)
                .background(PMColor.bgDeep.opacity(0.5), in: .rect(cornerRadius: 9))
        }
    }
}
#endif
