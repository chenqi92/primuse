import PrimuseKit
import SwiftUI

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
                Task {
                    for source in sourcesStore.sources where source.type == .synology {
                        scanService.removeSynologyAPI(for: source.id)
                    }
                }
            }
    }
}
