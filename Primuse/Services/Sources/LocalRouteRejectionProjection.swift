import Foundation
import Observation
import PrimuseKit

/// 记录当前网络代次(`NetworkMonitor.pathGeneration`)下内网探测或握手已失败的音乐源,
/// 供来源卡片与详情头部立即隐藏未激活的「内网直连」展示,并在网络切换时自动失效。
@MainActor
@Observable
final class LocalRouteRejectionProjection {
    private var rejectedGenerationBySourceID: [String: UInt64] = [:]

    init() {}
}

extension LocalRouteRejectionProjection {
    static let shared = LocalRouteRejectionProjection()

    func recordLocalFailure(sourceID: String, networkGeneration: UInt64? = nil) {
        let generation = networkGeneration ?? NetworkMonitor.shared.pathGeneration
        guard rejectedGenerationBySourceID[sourceID] != generation else { return }
        rejectedGenerationBySourceID[sourceID] = generation
    }

    func clear(sourceID: String) {
        guard rejectedGenerationBySourceID[sourceID] != nil else { return }
        rejectedGenerationBySourceID.removeValue(forKey: sourceID)
    }

    func clearAll() {
        guard !rejectedGenerationBySourceID.isEmpty else { return }
        rejectedGenerationBySourceID.removeAll()
    }

    func isRejected(sourceID: String, networkGeneration: UInt64? = nil) -> Bool {
        let generation = networkGeneration ?? NetworkMonitor.shared.pathGeneration
        return rejectedGenerationBySourceID[sourceID] == generation
    }

    static func suppressesUnconfirmedLocalRoute(for sourceID: String) -> Bool {
        let monitor = NetworkMonitor.shared
        return !monitor.prefersLocalConnections
            || shared.isRejected(sourceID: sourceID, networkGeneration: monitor.pathGeneration)
    }

    static func displayedRoute(
        for source: MusicSource,
        in sourceManager: SourceManager
    ) -> SourceConnectionCandidate? {
        guard let configuration = source.connectionConfiguration else { return nil }
        let monitor = NetworkMonitor.shared
        return SourceCardPresentationPolicy.displayedRoute(
            candidates: source.connectionCandidates,
            active: sourceManager.activeConnectionRoutes[source.id],
            lastSuccessful: sourceManager.lastSuccessfulConnectionRoutes[source.id],
            selected: configuration.effectiveSelectedRoute,
            prefersLocalNetwork: monitor.prefersLocalConnections,
            isLocalRouteUnavailable: shared.isRejected(
                sourceID: source.id,
                networkGeneration: monitor.pathGeneration
            )
        )
    }
}

extension U115Source: SourceDiagnosticDownloadProbing {}
