import PrimuseKit
import SwiftUI

/// 网络路径一变:停在网络上的扫描早点接着扫,补读、标签写回、播放回报按新网络重新排期,群晖的 API 缓存作废
/// (从 `PrimuseApp.swift` 挪出)。
/// 放在场景根下一个不占地方的视图里:挂在根上会让每次路径回调都让整棵视图树失效。
struct NetworkPathChangeObserver: View {
    @Environment(\.scenePhase) private var scenePhase

    let metadataBackfill: MetadataBackfillService
    let sourcesStore: SourcesStore
    let scanService: ScanService

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: NetworkMonitor.shared.pathGeneration) { _, _ in
                metadataBackfill.networkPathChanged(
                    startImmediately: scenePhase == .background
                )
                PendingTagWritebackStore.shared.scheduleAutomaticRetry(after: .seconds(10))
                PendingServerPlaybackReportStore.shared.scheduleFlush(reason: "network changed", after: .seconds(5))
                scanService.networkPathChanged()
                Task {
                    for source in sourcesStore.sources where source.type == .synology {
                        scanService.removeSynologyAPI(for: source.id)
                    }
                }
            }
    }
}
