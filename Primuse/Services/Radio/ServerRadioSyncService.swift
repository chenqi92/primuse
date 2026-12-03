#if !os(tvOS)
import Foundation
import PrimuseKit

@MainActor
enum ServerRadioSyncService {
    @discardableResult
    static func sync(
        source: MusicSource,
        sourceManager: SourceManager,
        store: RadioStationsStore,
        applyFence: ServerMirrorApplyFence = { true }
    ) async -> ServerRadioSyncResult {
        do {
            guard let snapshot = try await sourceManager.fetchServerRadioStations(for: source) else {
                return ServerRadioSyncResult()
            }
            guard applyFence() else { return ServerRadioSyncResult() }
            let result = store.reconcileServerStations(source: source, snapshot: snapshot)
            plog(
                "📻 Server radio '\(source.name)' synchronized "
                    + "\(result.synchronizedCount)/\(result.discoveredCount), removed \(result.removedCount)"
            )
            return result
        } catch is CancellationError {
            return ServerRadioSyncResult()
        } catch {
            plog("⚠️ Server radio '\(source.name)' sync failed: \(error.localizedDescription)")
            return ServerRadioSyncResult()
        }
    }
}
#endif
