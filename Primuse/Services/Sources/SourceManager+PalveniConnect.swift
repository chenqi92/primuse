import Foundation
import PrimuseKit

// Palveni Connect 线路接进音乐源的连接器:隧道的端口要等第一次连接时才拿到,所以路由器里这条线路的连接器
// 按需建(`RoutedConnectorCandidate.resolve`),连接检查先单独开一次隧道。

private actor PalveniConnectResolvedPortTracker {
    private var lastPort: UInt16?

    func record(_ port: UInt16?) {
        lastPort = port
    }

    func needsRefresh(activePort: UInt16?) -> Bool {
        guard let lastPort else { return true }
        return activePort != lastPort
    }

    func takeIfDead(_ error: any Error) -> UInt16? {
        guard PalveniConnectLoopbackFailurePolicy.isDeadLoopbackListener(error), let port = lastPort else { return nil }
        lastPort = nil
        return port
    }
}

actor DiagnosticConnectorHolder {
    private(set) var current: any MusicSourceConnector
    init(_ initial: any MusicSourceConnector) { self.current = initial }
    func replace(with updated: any MusicSourceConnector) { self.current = updated }
}

extension SourceManager {
    /// 组装交给路由器的候选:隧道线路挂上按需解析、后台端口回收刷新与死监听自愈回调。
    func routedConnectorCandidate(
        for source: MusicSource,
        candidate: SourceConnectionCandidate,
        draft: SourceDraftCredentials? = nil,
        ports: any PalveniConnectDiagnosticEndpointOpening = PalveniConnectEndpointPool.shared
    ) -> RoutedConnectorCandidate {
        let placeholder = directConnector(
            for: source.applyingConnectionCandidate(candidate), draft: draft, webDAVRoute: candidate.kind
        )
        guard candidate.kind == .palveniConnect, let binding = source.usablePalveniConnectBinding else {
            let unavailableResolve: (@Sendable () async throws -> any MusicSourceConnector)? =
                candidate.kind == .palveniConnect
                ? { @Sendable in throw PalveniConnectRouteError.routeUnavailable }
                : nil
            return RoutedConnectorCandidate(
                kind: candidate.kind,
                endpoint: candidate.endpoint,
                connector: placeholder,
                resolve: unavailableResolve
            )
        }
        let tracker = PalveniConnectResolvedPortTracker()
        return RoutedConnectorCandidate(
            kind: candidate.kind,
            endpoint: candidate.endpoint,
            connector: placeholder,
            resolve: { [weak self] in
                let resolved = try await source.routedSource(for: candidate, palveniConnectPorts: ports)
                await tracker.record(resolved.port.flatMap(UInt16.init(exactly:)))
                guard let self else { throw CancellationError() }
                return await self.directConnector(for: resolved, draft: draft)
            },
            needsRefresh: {
                let active = await ports.activeLoopbackPort(for: binding)
                return await tracker.needsRefresh(activePort: active)
            },
            invalidateDeadEndpoint: { error in
                guard let deadPort = await tracker.takeIfDead(error) else { return false }
                await ports.invalidateLoopbackPort(deadPort, for: binding)
                return true
            }
        )
    }

    /// 连接检查里的登录一步:若隧道回环端口在挂起后失效(`-1004` / `ECONNREFUSED`),作废旧端口并换新连接器重试一次。
    func connectDiagnosticCandidate(
        holder: DiagnosticConnectorHolder,
        source: MusicSource,
        candidate: SourceConnectionCandidate?,
        resolvedCandidate: SourceConnectionCandidate?,
        timeout: TimeInterval,
        ports: any PalveniConnectDiagnosticEndpointOpening
    ) async throws {
        func connectWithSSLRetry(_ target: any MusicSourceConnector) async throws {
            do {
                try await Self.withTimeout(seconds: timeout) { try await target.connect() }
            } catch {
                guard !OperationCancellationPolicy.isCancellation(error),
                      await SSLTrustStore.shared.handleSSLErrorIfNeeded(error) else { throw error }
                try Task.checkCancellation()
                try await Self.withTimeout(seconds: timeout) { try await target.connect() }
            }
        }
        let initial = await holder.current
        do {
            try await connectWithSSLRetry(initial)
        } catch {
            guard candidate?.kind == .palveniConnect,
                  PalveniConnectLoopbackFailurePolicy.isDeadLoopbackListener(error),
                  let binding = source.usablePalveniConnectBinding,
                  let deadPort = resolvedCandidate?.endpoint.flatMap({ UInt16(exactly: $0.port) }) else {
                throw error
            }
            await ports.invalidateLoopbackPort(deadPort, for: binding)
            let freshPort = try await ports.loopbackPort(for: binding, retryingDirectPath: true)
            let freshCandidate = SourceConnectionCandidate(
                kind: .palveniConnect,
                endpoint: SourceConnectionEndpoint(
                    host: PalveniConnectBinding.loopbackHost, port: Int(freshPort), useSsl: binding.usesTLS
                )
            )
            retireConnectorAsynchronously(initial)
            let rebound = directConnector(for: source.applyingConnectionCandidate(freshCandidate))
            do {
                try await connectWithSSLRetry(rebound)
                await holder.replace(with: rebound)
            } catch {
                retireConnectorAsynchronously(rebound)
                throw error
            }
        }
    }

    /// 连接检查里一条线路要不要先多走一步「解析中转 / 开隧道」。
    static func diagnosticRelayStages(_ kind: SourceConnectionCandidateKind?) -> Int {
        kind == .vendorRemote || kind == .palveniConnect ? 1 : 0
    }

    /// 连接检查里的隧道一步:先开隧道拿本机端口,登录与列目录都走这个端口。别的线路原样返回。
    /// 前面的检查没过时这一步记为跳过。
    func palveniConnectDiagnosticCandidate(
        for candidate: SourceConnectionCandidate?,
        source: MusicSource,
        ports: any PalveniConnectDiagnosticEndpointOpening = PalveniConnectEndpointPool.shared,
        available: inout Bool,
        title: (String) -> String,
        perform: (String, @Sendable () async throws -> SourceDiagnosticCheck) async -> Bool,
        skip: (String) async -> Void
    ) async -> SourceConnectionCandidate? {
        guard candidate?.kind == .palveniConnect else { return candidate }
        let tunnelTitle = title(String(localized: "source_diag_palveni_tunnel_title"))
        guard available else {
            await skip(tunnelTitle)
            return candidate
        }
        let tunnel = PalveniConnectDiagnosticTunnel()
        available = await perform(tunnelTitle) { await tunnel.check(source: source, title: tunnelTitle, ports: ports) }
        return await tunnel.candidate ?? candidate
    }

    /// 隧道已经打通之后,登录或列目录阶段在回环转发端口上掉线、被拒或超时,问题出在节点那一侧的目标服务,
    /// 不能再按直连线路提示「确认手机和音乐源在同一局域网或 VPN 下」。认证、权限、证书等业务错误保持原样。
    static func palveniConnectDiagnosticAdvice(
        for error: any Error,
        source: MusicSource,
        routeKind: SourceConnectionCandidateKind?
    ) -> SourceDiagnosticAdvice? {
        guard routeKind == .palveniConnect else { return nil }
        let base = advice(for: error, source: source)
        switch base.kind {
        case .network:
            return SourceDiagnosticAdvice(
                title: base.title,
                message: String(localized: "palveni_connect_diag_service_unreachable"),
                suggestion: String(localized: "palveni_connect_diag_service_suggestion"),
                kind: .network
            )
        case .timeout:
            return SourceDiagnosticAdvice(
                title: base.title,
                message: base.message,
                suggestion: String(localized: "palveni_connect_diag_service_suggestion"),
                kind: .timeout
            )
        case .other:
            return base
        }
    }

    /// 权限变化不会改变网络或音乐源的配置代次,需要跳过这两者对应的旧探测结果。
    func observePalveniConnectAvailability() {
        let previous = connectAvailability()
        withObservationTracking { _ = connectAvailability() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observePalveniConnectAvailability()
                guard previous != self.connectAvailability(),
                      let sources = try? await self.sourcesProvider() else { return }
                let current = self.connectAvailability()
                await withTaskGroup(of: Void.self) { group in
                    for source in sources where !source.isDeleted && !self.isSourceManuallyOffline(source) {
                        guard let binding = source.usablePalveniConnectBinding,
                              previous.mayReach(binding) != current.mayReach(binding),
                              source.connectionCandidates.contains(where: { $0.kind == .palveniConnect }) else { continue }
                        group.addTask {
                            _ = await self.playbackSourceEndpointsAreUnavailable(for: source, refresh: true)
                        }
                    }
                }
            }
        }
    }

    func sourceRoutesAreUnreachable(
        for source: MusicSource,
        preferredKind: SourceConnectionCandidateKind? = nil,
        probe: @escaping SourceNetworkFailurePolicy.EndpointProbe
    ) async -> Bool {
        let candidates = source.connectionCandidates.sorted { lhs, rhs in
            lhs.kind == preferredKind && rhs.kind != preferredKind
        }
        let backedOff = await SourceConnectionRuntime.shared.isLocalRouteBackedOff(for: source.id)
        let usesConnect = candidates.contains { $0.kind == .palveniConnect }
        while !Task.isCancelled {
            let canUseTunnel = usesConnect && connectAvailability().mayReach(source.palveniConnect)
            let unavailable = await SourceNetworkFailurePolicy.allRoutesAreUnreachable(
                candidates, palveniConnectAvailable: canUseTunnel, localRouteBackedOff: backedOff, probe: probe
            )
            // 探测直连的过程中授权可能变化,不能让旧结果覆盖最新的状态。
            if !usesConnect || canUseTunnel == connectAvailability().mayReach(source.palveniConnect) {
                return unavailable
            }
        }
        return false
    }
}

/// 连接检查里的「隧道」一项:开隧道、拿端口,记下解析好的候选给后面的登录和列目录用。
actor PalveniConnectDiagnosticTunnel {
    private(set) var candidate: SourceConnectionCandidate?

    func check(
        source: MusicSource,
        title: String,
        ports: any PalveniConnectDiagnosticEndpointOpening = PalveniConnectEndpointPool.shared
    ) async -> SourceDiagnosticCheck {
        guard let binding = source.usablePalveniConnectBinding else {
            return SourceDiagnosticCheck(
                status: .failed, title: title,
                message: String(localized: "palveni_connect_error_invalid")
            )
        }
        do {
            // 用户自己点的检查:之前记过这个网络下直连不通、或之前预热过端点,都真去连一次。
            let port = try await ports.loopbackPort(for: binding, retryingDirectPath: true)
            candidate = SourceConnectionCandidate(
                kind: .palveniConnect,
                endpoint: SourceConnectionEndpoint(
                    host: PalveniConnectBinding.loopbackHost, port: Int(port), useSsl: binding.usesTLS
                )
            )
        } catch {
            return SourceDiagnosticCheck(
                status: .failed, title: title,
                message: PalveniConnectEndpointPool.message(for: error),
                suggestion: PalveniConnectEndpointPool.diagnosticSuggestion(for: error)
            )
        }
        let status = await ports.pathStatus(for: binding)
        let path = status.map { String(localized: String.LocalizationValue($0.localizationKey)) }
        return SourceDiagnosticCheck(
            status: status == .waitingForDirect ? .warning : .passed,
            title: title,
            message: path.map {
                String(format: String(localized: "palveni_connect_diag_tunnel_ok_format"), binding.displayDescription, $0)
            } ?? String(format: String(localized: "palveni_connect_diag_tunnel_open_format"), binding.displayDescription)
        )
    }
}
