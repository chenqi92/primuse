import Foundation
import Network

/// A TCP probe establishes reachability only; the connector still owns service
/// authentication. Preserve probe errors so cancellation and policy denials
/// cannot be relabelled as an unreachable network.
public enum SourceConnectionPreflight {
    /// The default probe used everywhere a route's reachability is checked. Its
    /// budget follows the observed network path and the kind of address, and a
    /// tunnel whose first packet timed out gets exactly one retry: a cold
    /// WireGuard/Tailscale handshake otherwise looked identical to an
    /// unreachable NAS and quarantined a route that was about to work.
    public static func check(_ rawEndpoint: SourceConnectionEndpoint) async throws {
        let condition = await SourceConnectionRuntime.shared.pathCondition()
        try await check(rawEndpoint, condition: condition)
    }

    public static func check(
        _ rawEndpoint: SourceConnectionEndpoint,
        condition: SourceRoutePathCondition
    ) async throws {
        try await check(rawEndpoint, condition: condition, probe: connect)
    }

    static func check(
        _ rawEndpoint: SourceConnectionEndpoint,
        condition: SourceRoutePathCondition,
        probe: @Sendable (SourceConnectionEndpoint, TimeInterval) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        // A default path monitor does not describe the route to this endpoint.
        // Split tunnels can leave the NAS reachable on a different interface.
        let timeout = condition.probeTimeout(for: rawEndpoint)
        do {
            try await probe(rawEndpoint, timeout)
        } catch {
            guard !Task.isCancelled,
                  condition.retriesTimedOutProbe(for: rawEndpoint),
                  SourceRouteFailureReason.classify(error) == .timedOut else {
                throw error
            }
            try await probe(rawEndpoint, timeout)
        }
    }

    /// The probe behind "is this whole source unavailable". That verdict greys
    /// out and skips every uncached song of the source for at least twenty
    /// seconds, so a public route does not lose it to one lost SYN: an
    /// IPv6-only DDNS name on a flaky path answers the second attempt. Private
    /// addresses keep their single LAN-budget attempt, and tunnel routes keep
    /// the retry `check` already gives them.
    public static func availabilityCheck(_ rawEndpoint: SourceConnectionEndpoint) async throws {
        let condition = await SourceConnectionRuntime.shared.pathCondition()
        try await availabilityCheck(rawEndpoint, condition: condition, probe: connect)
    }

    static func availabilityCheck(
        _ rawEndpoint: SourceConnectionEndpoint,
        condition: SourceRoutePathCondition,
        probe: @Sendable (SourceConnectionEndpoint, TimeInterval) async throws -> Void
    ) async throws {
        do {
            try await check(rawEndpoint, condition: condition, probe: probe)
        } catch {
            let host = rawEndpoint.normalized.host
            guard !Task.isCancelled,
                  !condition.retriesTimedOutProbe(for: rawEndpoint),
                  !host.isEmpty,
                  !InsecureHTTPHostPolicy.isLocalNetworkHost(host),
                  !PrivateOverlayHostPolicy.isOverlayHost(host),
                  SourceNetworkFailurePolicy.isNetworkFailure(error) else {
                throw error
            }
            try await check(rawEndpoint, condition: condition, probe: probe)
        }
    }

    public static func connect(
        _ rawEndpoint: SourceConnectionEndpoint,
        timeout: TimeInterval = SourceRoutePathCondition.directProbeTimeout
    ) async throws {
        try Task.checkCancellation()
        let endpoint = rawEndpoint.normalized
        guard endpoint.isUsable,
              let rawPort = UInt16(exactly: endpoint.port),
              let port = NWEndpoint.Port(rawValue: rawPort) else {
            throw URLError(.badURL)
        }
        let connection = NWConnection(host: resolvedHost(endpoint.host), port: port, using: .tcp)
        let race = CancellableResultRace<Void>()
        @Sendable func finish(_ result: Result<Void, Error>) {
            if race.resolve(result) {
                connection.stateUpdateHandler = nil
                connection.cancel()
            }
        }
        let deadline = max(0.2, timeout)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                guard !Task.isCancelled else {
                    finish(.failure(CancellationError()))
                    return
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case .failed(let error): finish(.failure(error))
                    case .waiting(let error) where !SourceNetworkFailurePolicy.isNetworkFailure(error):
                        finish(.failure(error))
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: DispatchQueue.global(qos: .userInitiated))
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + deadline) {
                    finish(.failure(URLError(.timedOut)))
                }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
        try Task.checkCancellation()
    }

    /// Address literals are handed to `NWConnection` as literals. Going through
    /// `.name` would ask DNS to resolve `fd7a::1`, and a bracketed literal never
    /// resolved at all.
    private static func resolvedHost(_ rawHost: String) -> NWEndpoint.Host {
        let literal = NetworkHostAuthority.canonicalHost(rawHost)
        if let ipv4 = IPv4Address(literal) { return .ipv4(ipv4) }
        if let ipv6 = IPv6Address(literal) { return .ipv6(ipv6) }
        return .name(literal, nil)
    }
}

/// Cold-start reachability for a source with several direct addresses. Routes
/// on the same class of network start together, regardless of their form order.
public enum SourceConnectionRouteRace {
    public static func firstReachable(
        in candidates: [SourceConnectionCandidate],
        prefersLocalNetwork: Bool? = nil,
        probe: @escaping SourceNetworkFailurePolicy.EndpointProbe = SourceConnectionPreflight.check
    ) async -> SourceConnectionCandidate? {
        let preferLocal: Bool
        if let prefersLocalNetwork {
            preferLocal = prefersLocalNetwork
        } else {
            preferLocal = await SourceConnectionRuntime.shared.pathCondition().prefersPrivateRouteFirst
        }
        let targets = candidates.compactMap { candidate -> (route: SourceConnectionCandidate, endpoint: SourceConnectionEndpoint, preferred: Bool)? in
            // 回环上的 Palveni Connect 监听一连就通,赢下竞速也说明不了什么。
            guard !candidate.kind.skipsTCPReachabilityProbe,
                  let endpoint = candidate.endpoint, endpoint.isUsable else { return nil }
            let hostClass = SourceAddressFormPolicy.hostClass(ofHost: endpoint.host)
            let isLocal = hostClass == .lan || hostClass == .loopback
            return (candidate, endpoint, isLocal == preferLocal)
        }
        guard !targets.isEmpty, !Task.isCancelled else { return nil }
        let hasPreferred = targets.contains { $0.preferred }
        return await withTaskGroup(of: SourceConnectionCandidate?.self) { group in
            for (candidate, endpoint, preferred) in targets {
                group.addTask {
                    do {
                        if hasPreferred && !preferred { try await Task.sleep(for: .milliseconds(250)) }
                        try Task.checkCancellation()
                        try await probe(endpoint)
                        return candidate
                    } catch {
                        return nil
                    }
                }
            }
            for await winner in group {
                if let winner {
                    group.cancelAll()
                    return winner
                }
            }
            return nil
        }
    }
}
