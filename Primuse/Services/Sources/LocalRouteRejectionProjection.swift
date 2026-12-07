import Foundation
import Observation
import PrimuseKit

/// 记录当前网络代次(`NetworkMonitor.pathGeneration`)下的活动线路代次与内网探测失败状态:
/// 网络一切换,上一代网络的 `activeConnectionRoutes` 在首帧渲染时即不再冒充当前线路;
/// 内网探测或握手失败后立即隐藏未激活的「内网直连」展示,并在网络切换或内网重连成功时自动恢复。
@MainActor
@Observable
final class LocalRouteRejectionProjection {
    private var rejectedGenerationBySourceID: [String: UInt64] = [:]
    private var activeRouteGenerationBySourceID: [String: UInt64] = [:]

    init() {}
}

extension LocalRouteRejectionProjection {
    static let shared = LocalRouteRejectionProjection()

    func recordLocalFailure(sourceID: String, networkGeneration: UInt64? = nil) {
        let generation = networkGeneration ?? NetworkMonitor.shared.pathGeneration
        if activeRouteGenerationBySourceID[sourceID] == generation {
            activeRouteGenerationBySourceID.removeValue(forKey: sourceID)
        }
        guard rejectedGenerationBySourceID[sourceID] != generation else { return }
        rejectedGenerationBySourceID[sourceID] = generation
    }

    func noteActiveRoute(
        _ kind: SourceConnectionCandidateKind?,
        sourceID: String,
        networkGeneration: UInt64? = nil
    ) {
        let generation = networkGeneration ?? NetworkMonitor.shared.pathGeneration
        if let kind {
            if kind == .localAddress {
                clear(sourceID: sourceID)
            }
            if activeRouteGenerationBySourceID[sourceID] != generation {
                activeRouteGenerationBySourceID[sourceID] = generation
            }
        } else if activeRouteGenerationBySourceID[sourceID] != nil {
            activeRouteGenerationBySourceID.removeValue(forKey: sourceID)
        }
    }

    func clear(sourceID: String) {
        guard rejectedGenerationBySourceID[sourceID] != nil else { return }
        rejectedGenerationBySourceID.removeValue(forKey: sourceID)
    }

    func clearAll() {
        if !rejectedGenerationBySourceID.isEmpty {
            rejectedGenerationBySourceID.removeAll()
        }
        if !activeRouteGenerationBySourceID.isEmpty {
            activeRouteGenerationBySourceID.removeAll()
        }
    }

    func isRejected(sourceID: String, networkGeneration: UInt64? = nil) -> Bool {
        let generation = networkGeneration ?? NetworkMonitor.shared.pathGeneration
        return rejectedGenerationBySourceID[sourceID] == generation
    }

    static func effectiveActiveRoute(
        _ active: SourceConnectionCandidateKind?,
        for sourceID: String,
        networkGeneration: UInt64? = nil
    ) -> SourceConnectionCandidateKind? {
        guard let active else { return nil }
        let generation = networkGeneration ?? NetworkMonitor.shared.pathGeneration
        guard let recordedGeneration = shared.activeRouteGenerationBySourceID[sourceID] else {
            return active
        }
        return recordedGeneration == generation ? active : nil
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
        guard source.usesConnectionRoutes else { return nil }
        let monitor = NetworkMonitor.shared
        let generation = monitor.pathGeneration
        let active = effectiveActiveRoute(
            sourceManager.activeConnectionRoutes[source.id],
            for: source.id,
            networkGeneration: generation
        )
        return SourceCardPresentationPolicy.displayedRoute(
            candidates: source.connectionCandidates,
            active: active,
            lastSuccessful: sourceManager.lastSuccessfulConnectionRoutes[source.id],
            selected: source.connectionConfiguration?.effectiveSelectedRoute,
            prefersLocalNetwork: monitor.prefersLocalConnections,
            isLocalRouteUnavailable: shared.isRejected(
                sourceID: source.id,
                networkGeneration: generation
            )
        )
    }
}

extension U115Source: SourceDiagnosticDownloadProbing {}
