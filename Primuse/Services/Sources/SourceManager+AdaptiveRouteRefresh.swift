import Foundation
import PrimuseKit

/// 在网络路径变化、音乐源列表展现或退出离线模式时,自动为启用了多线路自适应的音乐源重探活动线路,
/// 让音乐源列表无需点进卡片即可在「内网直连」与「公网/远程线路」之间实时切换。
@MainActor
private final class AdaptiveRouteRefreshCoordinator {
    static let shared = AdaptiveRouteRefreshCoordinator()

    private struct ManagerState {
        weak var manager: SourceManager?
        var scheduledTask: Task<Void, Never>?
        var inFlightSourceIDs: Set<String> = []
        var settledGenerationBySourceID: [String: UInt64] = [:]
    }

    private var states: [ObjectIdentifier: ManagerState] = [:]
    private var sessionObserver: (any NSObjectProtocol)?

    private init() {
        sessionObserver = NotificationCenter.default.addObserver(
            forName: PalveniConnectService.sessionDidBecomeReadyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePalveniConnectSessionReady()
            }
        }
    }

    private func handlePalveniConnectSessionReady() {
        let managers = states.values.compactMap(\.manager)
        for manager in managers {
            scheduleIfNeeded(for: manager, forceUnresolvedRecheck: true, delay: .milliseconds(50))
        }
    }

    func handleNetworkPathChange(for manager: SourceManager) {
        let id = ObjectIdentifier(manager)
        states[id, default: ManagerState()].manager = manager
        states[id]?.scheduledTask?.cancel()
        states[id]?.scheduledTask = nil
        states[id]?.settledGenerationBySourceID.removeAll()
        manager.clearActiveConnectionRoutesForNetworkChange()
        schedule(for: manager, delay: .milliseconds(450))
    }

    func scheduleIfNeeded(
        for manager: SourceManager,
        sources: [MusicSource]? = nil,
        forceUnresolvedRecheck: Bool = false,
        delay: Duration = .milliseconds(100)
    ) {
        let id = ObjectIdentifier(manager)
        states[id, default: ManagerState()].manager = manager
        if forceUnresolvedRecheck {
            states[id]?.settledGenerationBySourceID.removeAll()
        }
        guard states[id]?.scheduledTask == nil else { return }
        if let sources {
            let generation = NetworkMonitor.shared.pathGeneration
            let state = states[id] ?? ManagerState()
            let hasPending = sources.contains { source in
                manager.isEligibleForAdaptiveRouteRefresh(source)
                    && LocalRouteRejectionProjection.effectiveActiveRoute(
                        manager.activeConnectionRoutes[source.id],
                        for: source.id,
                        networkGeneration: generation
                    ) == nil
                    && state.settledGenerationBySourceID[source.id] != generation
                    && !state.inFlightSourceIDs.contains(source.id)
            }
            guard hasPending else { return }
        }
        schedule(for: manager, delay: delay)
    }

    private func schedule(for manager: SourceManager, delay: Duration) {
        let id = ObjectIdentifier(manager)
        states[id, default: ManagerState()].scheduledTask?.cancel()
        states[id, default: ManagerState()].scheduledTask = Task { @MainActor [weak self, weak manager] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let manager else { return }
            self.states[id]?.scheduledTask = nil
            await self.runPass(for: manager)
        }
    }

    func runPass(for manager: SourceManager, explicitSources: [MusicSource]? = nil) async {
        guard NetworkMonitor.shared.allowsAutomaticInternetRequests else { return }
        let monitor = NetworkMonitor.shared
        let targetGeneration = monitor.pathGeneration
        if let fingerprint = monitor.latestPathFingerprint {
            await SourceConnectionRuntime.shared.observeNetworkPath(
                fingerprint: fingerprint,
                condition: monitor.routePathCondition
            )
        }
        guard !Task.isCancelled, NetworkMonitor.shared.pathGeneration == targetGeneration else { return }
        let allSources: [MusicSource]
        if let explicitSources {
            allSources = explicitSources
        } else {
            guard let loaded = try? await manager.sourcesProvider() else { return }
            allSources = loaded
        }
        guard !Task.isCancelled, NetworkMonitor.shared.pathGeneration == targetGeneration else { return }

        let id = ObjectIdentifier(manager)
        var state = states[id] ?? ManagerState()
        let targets = allSources.filter { source in
            manager.isEligibleForAdaptiveRouteRefresh(source)
                && LocalRouteRejectionProjection.effectiveActiveRoute(
                    manager.activeConnectionRoutes[source.id],
                    for: source.id,
                    networkGeneration: targetGeneration
                ) == nil
                && state.settledGenerationBySourceID[source.id] != targetGeneration
                && !state.inFlightSourceIDs.contains(source.id)
        }
        guard !targets.isEmpty else { return }

        let targetIDs = Set(targets.map(\.id))
        state.inFlightSourceIDs.formUnion(targetIDs)
        states[id] = state

        let pairs: [(sourceID: String, connector: any MusicSourceConnector)] = targets.map { source in
            (source.id, manager.connector(for: source))
        }

        let palveniSessionWasSettling = PalveniConnectService.shared.isSettlingSession
        let palveniSourceIDs = Set(targets.filter { $0.usablePalveniConnectBinding != nil }.map(\.id))

        await SourceAuthAlert.$suppressesAlerts.withValue(true) {
            await withTaskGroup(of: Void.self) { group in
                for pair in pairs {
                    group.addTask {
                        try? await pair.connector.connect()
                    }
                }
            }
        }

        var updated = states[id] ?? ManagerState()
        updated.manager = manager
        updated.inFlightSourceIDs.subtract(targetIDs)
        if !Task.isCancelled, NetworkMonitor.shared.pathGeneration == targetGeneration {
            let awaitPalveniReady = palveniSessionWasSettling || PalveniConnectService.shared.isSettlingSession
            for sourceID in targetIDs {
                if awaitPalveniReady,
                   palveniSourceIDs.contains(sourceID),
                   LocalRouteRejectionProjection.effectiveActiveRoute(
                       manager.activeConnectionRoutes[sourceID],
                       for: sourceID,
                       networkGeneration: targetGeneration
                   ) == nil {
                    continue
                }
                updated.settledGenerationBySourceID[sourceID] = targetGeneration
            }
        }
        states[id] = updated
    }
}

extension SourceManager {
    func isEligibleForAdaptiveRouteRefresh(_ source: MusicSource) -> Bool {
        source.isEnabled
            && !source.isDeleted
            && !isSourceManuallyOffline(source)
            && source.type.supportsAdaptiveConnections
            && source.usesConnectionRoutes
            && source.connectionCandidates.count > 1
            && source.connectionConfiguration?.effectiveSelectedRoute == nil
            && catalogScanIsActive?(source.id) != true
    }

    func handleObservedNetworkPathChangeForAdaptiveRoutes() {
        AdaptiveRouteRefreshCoordinator.shared.handleNetworkPathChange(for: self)
    }

    func scheduleAdaptiveRouteRefreshIfNeeded(
        sources: [MusicSource]? = nil,
        forceUnresolvedRecheck: Bool = false
    ) {
        AdaptiveRouteRefreshCoordinator.shared.scheduleIfNeeded(
            for: self,
            sources: sources,
            forceUnresolvedRecheck: forceUnresolvedRecheck
        )
    }

    func refreshAdaptiveConnectionRoutesNow(sources: [MusicSource]? = nil) async {
        await AdaptiveRouteRefreshCoordinator.shared.runPass(for: self, explicitSources: sources)
    }
}
