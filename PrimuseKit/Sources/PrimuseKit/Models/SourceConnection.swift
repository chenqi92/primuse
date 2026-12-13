import Foundation
import Network

// MARK: - Adaptive connection routes

/// Synology QuickConnect and Feiniu FN Connect are remote discovery/relay
/// methods, not ordinary URLs. Only one remote method is active at a time, but
/// both the direct endpoint and vendor identifier remain persisted.
public enum SourceRemoteAccessMode: String, Codable, Sendable, CaseIterable {
    case direct
    case vendor
}

/// A complete address entry. Port and transport belong to the endpoint rather
/// than the source so a LAN service port and a public reverse-proxy port never
/// overwrite each other. `pathPrefix` is used only by HTTP-style source types.
public struct SourceConnectionEndpoint: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var useSsl: Bool
    public var pathPrefix: String?

    public init(host: String, port: Int, useSsl: Bool, pathPrefix: String? = nil) {
        self.host = host
        self.port = port
        self.useSsl = useSsl
        self.pathPrefix = pathPrefix
    }

    /// Canonicalizes a full URL or `host:port` entry into the fields consumed
    /// by every connector. A URL's explicit scheme, port and path win over the
    /// adjacent form controls; this keeps reverse-proxy URLs working in older
    /// resolvers that only understand a host plus a separate base path.
    public var normalized: SourceConnectionEndpoint {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.isEmpty == false else { return self }

        // A bare IPv6 literal must never reach URLComponents: `http://fd7a::1`
        // parses the tail of the address as a port, leaving a host of `fd7a`.
        // Both the bare and the bracketed form are canonicalized to the literal
        // sockets want; URL builders re-add brackets via `NetworkHostAuthority`.
        if address.contains("://") == false,
           NetworkHostAuthority.addressFamily(of: address) == .ipv6 || address.hasPrefix("[") {
            let split = NetworkHostAuthority.splitHostAndPort(address)
            if NetworkHostAuthority.addressFamily(of: split.host) == .ipv6 {
                return SourceConnectionEndpoint(
                    host: NetworkHostAuthority.canonicalHost(split.host),
                    port: split.port ?? port,
                    useSsl: useSsl,
                    pathPrefix: Self.normalizedPath(pathPrefix)
                )
            }
        }

        let components: URLComponents? = {
            if address.contains("://") {
                return URLComponents(string: address)
            }
            return URLComponents(string: "http://\(address)")
        }()
        guard let rawParsedHost = components?.host, rawParsedHost.isEmpty == false else {
            var copy = self
            copy.host = NetworkHostAuthority.canonicalHost(address)
            copy.pathPrefix = Self.normalizedPath(pathPrefix)
            return copy
        }
        // Foundation is not consistent about whether a parsed IPv6 host keeps
        // its brackets, so store the canonical literal either way.
        let parsedHost = NetworkHostAuthority.canonicalHost(rawParsedHost)
        guard parsedHost.isEmpty == false else {
            var copy = self
            copy.host = NetworkHostAuthority.canonicalHost(address)
            copy.pathPrefix = Self.normalizedPath(pathPrefix)
            return copy
        }

        let explicitScheme = address.contains("://")
            ? components?.scheme?.lowercased()
            : nil
        let normalizedSSL: Bool
        switch explicitScheme {
        case "https", "wss", "ftps": normalizedSSL = true
        case "http", "ws", "ftp": normalizedSSL = false
        default: normalizedSSL = useSsl
        }

        let urlPath = Self.normalizedPath(components?.percentEncodedPath.removingPercentEncoding)
        // 粘贴进来的反代地址(`https://proxy.example.com/https://nav:4533`)里,
        // 端口属于外层代理,而端口框里预填的是源类型的默认端口(Navidrome 的
        // 4533 之类),一定是错的。地址自己没写端口就按 scheme 取 443/80。
        let proxyPort = ProxyPrefixedBasePathPolicy.embeddedURLProxyPort(
            for: ProxyPrefixedBasePathPolicy.splitAddress(address)
        )
        return SourceConnectionEndpoint(
            host: parsedHost,
            port: components?.port ?? proxyPort ?? port,
            useSsl: normalizedSSL,
            pathPrefix: urlPath ?? Self.normalizedPath(pathPrefix)
        )
    }

    public var isUsable: Bool {
        let endpoint = normalized
        return endpoint.host.isEmpty == false && (1...65_535).contains(endpoint.port)
    }

    /// The host in the form a URL needs: IPv6 literals bracketed. Connectors
    /// that hand the host to a socket keep using `normalized.host`.
    public var urlHost: String {
        NetworkHostAuthority.urlHost(normalized.host)
    }

    /// A compact, credential-free label suitable for source cards. Keeping the
    /// formatting on the endpoint prevents LAN and public addresses from being
    /// flattened into one ambiguous, heavily-truncated summary string.
    public var displayDescription: String {
        let endpoint = normalized
        let hostPart = endpoint.urlHost
        let path = endpoint.pathPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedPath = path.isEmpty || path == "/"
            ? ""
            : (path.hasPrefix("/") ? path : "/\(path)")
        return "\(hostPart):\(endpoint.port)\(normalizedPath)"
    }

    private static func normalizedPath(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false,
              trimmed != "/" else {
            return nil
        }
        return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
    }
}

/// Rebuilds a source-owned absolute resource URL on the endpoint selected at
/// request time. Catalogues often persist artwork URLs containing the LAN host;
/// carrying only the service-relative suffix across routes prevents those URLs
/// from becoming stale after Wi-Fi changes.
public enum SourceConnectionURLRewriter {
    public static func rebasedURL(
        for reference: URL,
        onto baseURL: URL,
        pathMarkers: [String],
        removingQueryItemsNamed namesToRemove: Set<String> = [],
        addingQueryItems: [URLQueryItem] = []
    ) -> URL? {
        guard let referenceScheme = reference.scheme?.lowercased(),
              referenceScheme == "http" || referenceScheme == "https",
              let baseScheme = baseURL.scheme?.lowercased(),
              baseScheme == "http" || baseScheme == "https",
              let referenceComponents = URLComponents(
                url: reference,
                resolvingAgainstBaseURL: false
              ),
              var destination = URLComponents(
                url: baseURL,
                resolvingAgainstBaseURL: false
              ) else {
            return nil
        }

        let sourcePath = referenceComponents.percentEncodedPath
        guard let suffix = pathMarkers.lazy.compactMap({ rawMarker -> String? in
            let marker = rawMarker.hasPrefix("/") ? rawMarker : "/\(rawMarker)"
            guard let range = sourcePath.range(
                of: marker,
                options: [.caseInsensitive]
            ) else {
                return nil
            }
            return String(sourcePath[range.lowerBound...])
        }).first else {
            return nil
        }

        var prefix = destination.percentEncodedPath
        while prefix.count > 1, prefix.hasSuffix("/") {
            prefix.removeLast()
        }
        if prefix == "/" { prefix = "" }
        destination.percentEncodedPath = prefix + suffix

        let replacedNames = Set(
            namesToRemove.map { $0.lowercased() }
                + addingQueryItems.map { $0.name.lowercased() }
        )
        var queryItems = (referenceComponents.queryItems ?? []).filter {
            !replacedNames.contains($0.name.lowercased())
        }
        queryItems.append(contentsOf: addingQueryItems)
        destination.queryItems = queryItems.isEmpty ? nil : queryItems
        destination.fragment = nil
        return destination.url
    }
}

public struct SourceConnectionAlternative: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public var endpoint: SourceConnectionEndpoint

    public init(id: UUID = UUID(), endpoint: SourceConnectionEndpoint) {
        self.id = id
        self.endpoint = endpoint
    }
}

/// Keep the original address slots readable by older clients. Every further
/// direct endpoint has its own identity, including endpoints on the same network.
public struct SourceConnectionConfiguration: Codable, Hashable, Sendable {
    public var localEndpoint: SourceConnectionEndpoint?
    public var publicEndpoint: SourceConnectionEndpoint?
    public var remoteAccessMode: SourceRemoteAccessMode
    public var vendorIdentifier: String?
    public var additionalEndpoints: [SourceConnectionAlternative]
    /// 存盘的手动线路;读写都经 `selectedRoute`(`MusicSource+PalveniConnect.swift`),旧字段绝不写 `palveniConnect`。
    var persistedSelectedRoute: SourceConnectionCandidateKind?
    /// 手动固定走 Palveni Connect：独立布尔键存储，旧版本解码时自动忽略，不会因未知枚举值丢弃整个音乐源。
    var selectsPalveniConnect: Bool = false
    public private(set) var legacyRouteRestriction: LegacyRouteRestriction?

    public var effectiveSelectedRoute: SourceConnectionCandidateKind? {
        if let selectedRoute { return selectedRoute }
        switch legacyRouteRestriction {
        case .localOnly: return .localAddress
        case .remoteOnly: return remoteAccessMode == .vendor ? .vendorRemote : .publicAddress
        case nil: return nil
        }
    }

    public enum LegacyRouteRestriction: String, Codable, Sendable {
        case localOnly
        case remoteOnly
    }

    public init(
        localEndpoint: SourceConnectionEndpoint? = nil,
        publicEndpoint: SourceConnectionEndpoint? = nil,
        remoteAccessMode: SourceRemoteAccessMode = .direct,
        vendorIdentifier: String? = nil,
        additionalEndpoints: [SourceConnectionAlternative] = [],
        selectedRoute: SourceConnectionCandidateKind? = nil
    ) {
        self.localEndpoint = localEndpoint
        self.publicEndpoint = publicEndpoint
        self.remoteAccessMode = remoteAccessMode
        self.vendorIdentifier = vendorIdentifier
        self.additionalEndpoints = additionalEndpoints
        self.selectsPalveniConnect = selectedRoute == .palveniConnect
        self.persistedSelectedRoute = self.selectsPalveniConnect ? nil : selectedRoute?.persistableRoute
        self.legacyRouteRestriction = nil
    }

    private enum CodingKeys: String, CodingKey {
        case localEndpoint, publicEndpoint, remoteAccessMode, vendorIdentifier
        case preference, additionalEndpoints, selectedRoute, selectsPalveniConnect
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        localEndpoint = try c.decodeIfPresent(SourceConnectionEndpoint.self, forKey: .localEndpoint)
        publicEndpoint = try c.decodeIfPresent(SourceConnectionEndpoint.self, forKey: .publicEndpoint)
        remoteAccessMode = try c.decodeIfPresent(
            SourceRemoteAccessMode.self,
            forKey: .remoteAccessMode
        ) ?? .direct
        vendorIdentifier = try c.decodeIfPresent(String.self, forKey: .vendorIdentifier)
        additionalEndpoints = try c.decodeIfPresent([SourceConnectionAlternative].self, forKey: .additionalEndpoints) ?? []
        let storedRoute = try c.decodeIfPresent(SourceConnectionCandidateKind.self, forKey: .selectedRoute)
        let storedTunnel = try c.decodeIfPresent(Bool.self, forKey: .selectsPalveniConnect) ?? false
        selectsPalveniConnect = storedTunnel
        persistedSelectedRoute = storedTunnel ? nil : storedRoute?.persistableRoute
        // Decoded as a raw String rather than an enum so an unrecognized value
        // means "no restriction" instead of failing the whole decode.
        switch try c.decodeIfPresent(String.self, forKey: .preference) {
        case "localOnly": legacyRouteRestriction = .localOnly
        case "remoteOnly": legacyRouteRestriction = .remoteOnly
        default: legacyRouteRestriction = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(localEndpoint, forKey: .localEndpoint)
        try c.encodeIfPresent(publicEndpoint, forKey: .publicEndpoint)
        try c.encode(remoteAccessMode, forKey: .remoteAccessMode)
        try c.encodeIfPresent(vendorIdentifier, forKey: .vendorIdentifier)
        if !additionalEndpoints.isEmpty {
            try c.encode(additionalEndpoints, forKey: .additionalEndpoints)
        }
        try c.encodeIfPresent(persistedSelectedRoute?.persistableRoute, forKey: .selectedRoute)
        if selectsPalveniConnect {
            try c.encode(true, forKey: .selectsPalveniConnect)
        }
        switch legacyRouteRestriction {
        case .localOnly: try c.encode("localOnly", forKey: .preference)
        case .remoteOnly: try c.encode("remoteOnly", forKey: .preference)
        case nil: break
        }
    }

    public mutating func clearLegacyRouteRestriction() {
        legacyRouteRestriction = nil
    }
}

public enum SourceConnectionCandidateKind: RawRepresentable, Codable, Hashable, Sendable {
    case localAddress
    case publicAddress
    case vendorRemote
    case alternative(UUID)
    /// 只在运行时出现,不写进任何持久化字段(见 `MusicSource+PalveniConnect.swift`)。
    case palveniConnect

    public var isAlternative: Bool {
        if case .alternative = self { return true }
        return false
    }

    public var rawValue: String {
        switch self {
        case .localAddress: return "localAddress"
        case .publicAddress: return "publicAddress"
        case .vendorRemote: return "vendorRemote"
        case let .alternative(id): return "alternative:" + id.uuidString
        case .palveniConnect: return "palveniConnect"
        }
    }

    public init?(rawValue: String) {
        switch rawValue {
        case "localAddress": self = .localAddress
        case "publicAddress": self = .publicAddress
        case "vendorRemote": self = .vendorRemote
        case "palveniConnect": self = .palveniConnect
        default:
            let prefix = "alternative:"
            guard rawValue.hasPrefix(prefix),
                  let id = UUID(uuidString: String(rawValue.dropFirst(prefix.count))) else { return nil }
            self = .alternative(id)
        }
    }
}

/// Bounds the protocol/authentication handshake only when a route can safely
/// fall back. TCP reachability alone does not prove that the private address is
/// the user's server: another device on a different WLAN may accept the port
/// and then stall during TLS or application login.
public enum SourceConnectionHandshakePolicy {
    public static let localFallbackTimeout: TimeInterval = 8
    /// A public route crosses the Internet and may have to wake a sleeping NAS
    /// through a reverse proxy, so its budget is wider than the LAN's — but it
    /// is no longer unbounded. An unbounded remote handshake is what made the
    /// first playback or scan hang when the public address accepted the TCP
    /// connection and then stalled: a router without NAT hairpinning, or a proxy
    /// waiting on a dead upstream.
    public static let remoteFallbackTimeout: TimeInterval = 20
    /// Vendor relays (QuickConnect, FN Connect) and the Palveni Connect tunnel
    /// negotiate the relay itself before the service handshake can even start.
    public static let vendorFallbackTimeout: TimeInterval = 25
    /// A source with no alternative route has nothing to fall back to, so this is
    /// not a fallback budget but a hang breaker. Without any deadline a peer that
    /// accepts the TCP connection and then stalls in TLS or application login —
    /// another device answering the same private address on a visited network —
    /// leaves `connect()` awaiting for as long as the transport allows, and the
    /// UI spins with no error to show. Wide enough for a cold NAS, a vendor relay
    /// negotiation, or a user tapping through a certificate prompt; a granted
    /// trust decision is persisted even if this attempt is abandoned, so the next
    /// one no longer waits on it.
    public static let soleRouteTimeout: TimeInterval = 45

    public static func timeout(
        for candidate: SourceConnectionCandidateKind,
        availableKinds: [SourceConnectionCandidateKind]
    ) -> TimeInterval? {
        // Only a route that has somewhere to fall back to may be abandoned on its
        // own short budget; a single-route source keeps waiting for its own
        // errors, but not forever.
        guard availableKinds.contains(where: { $0 != candidate }) else {
            return soleRouteTimeout
        }
        switch candidate {
        case .localAddress: return localFallbackTimeout
        case .publicAddress, .alternative: return remoteFallbackTimeout
        case .vendorRemote, .palveniConnect: return vendorFallbackTimeout
        }
    }
}

/// Presentation state for one route card. A transient disconnect falls back
/// to the last confirmed route instead of making the selected endpoint flash
/// off while the router is attempting the same or another route.
public enum SourceConnectionRoutePresentationState: Equatable, Sendable {
    case idle
    case active
    case recent

    public static func resolve(
        candidate: SourceConnectionCandidateKind,
        active: SourceConnectionCandidateKind?,
        lastSuccessful: SourceConnectionCandidateKind?
    ) -> Self {
        if candidate == active { return .active }
        if active == nil, candidate == lastSuccessful { return .recent }
        return .idle
    }
}

/// Runtime-only candidate produced from a persisted configuration.
public struct SourceConnectionCandidate: Hashable, Sendable, Identifiable {
    public let kind: SourceConnectionCandidateKind
    public let endpoint: SourceConnectionEndpoint?
    public let vendorIdentifier: String?

    public init(
        kind: SourceConnectionCandidateKind,
        endpoint: SourceConnectionEndpoint? = nil,
        vendorIdentifier: String? = nil
    ) {
        self.kind = kind
        self.endpoint = endpoint
        self.vendorIdentifier = vendorIdentifier
    }

    public var id: String { kind.rawValue }
}

/// Device-local route memory shared by scanners and stream resolvers. It never
/// enters source JSON or CloudKit; a network-path change invalidates it so the
/// next request can prefer a newly available LAN route again.
public actor SourceConnectionRuntime {
    public static let shared = SourceConnectionRuntime()

    private var activeKinds: [String: SourceConnectionCandidateKind] = [:]
    /// Throttle failed LAN probes without making a temporary outage sticky for
    /// the lifetime of an otherwise unchanged Wi-Fi connection.
    public static let localRetryInterval: TimeInterval = 30
    /// The first cooldown after a timeout; consecutive ones grow (`SourceLocalTimeoutBackoff`).
    public static let localTimeoutRetryInterval = SourceLocalTimeoutBackoff.firstInterval
    /// Failed public/additional routes step aside briefly so sibling connectors can reach a working route or tunnel.
    public static let remoteRetryInterval: TimeInterval = 30
    private var rejectedLocalSources: [String: Date] = [:]
    private var rejectedDirectRoutes: [String: [SourceConnectionCandidateKind: Date]] = [:]
    /// Consecutive timeouts of the private route on this path; a success or a path change clears it.
    private var localTimeoutCounts: [String: Int] = [:]
    /// Private routes that accepted TCP and then could not finish their
    /// protocol handshake on this path, with the consecutive-failure count that
    /// sizes the next cooldown (`SourceLocalHandshakeBackoff`). Shared by every
    /// connector instance of a source: playback, scanning and write-back
    /// connectors are separate routers and must not each pay for the same
    /// dead private route.
    private var localHandshakeFailureCounts: [String: Int] = [:]
    private var localHandshakeBackoffUntil: [String: Date] = [:]
    private var observedCondition: SourceRoutePathCondition?
    private var observedFingerprint: SourceNetworkPathFingerprint?
    private var generation: UInt64 = 0

    public init() {
        _ = SourceConnectionNetworkObserver.shared
    }

    public func orderedCandidates(
        for source: MusicSource,
        prefersLocalNetwork: Bool? = nil
    ) -> [SourceConnectionCandidate] {
        let candidates = source.connectionCandidates
        guard let preferredKind = preferredKind(
            for: source.id,
            availableKinds: candidates.map(\.kind),
            prefersLocalNetwork: prefersLocalNetwork
        ),
        let preferredIndex = candidates.firstIndex(where: { $0.kind == preferredKind }),
        preferredIndex > 0 else {
            return candidates
        }
        var ordered = candidates
        let preferred = ordered.remove(at: preferredIndex)
        ordered.insert(preferred, at: 0)
        return ordered
    }

    /// Resolves the route to try next from the current interface and the LAN
    /// verdict for this exact network path. Wi-Fi/wired paths try an unknown LAN
    /// once, then retry after a short network-failure cooldown or path change.
    /// Cellular paths start with the public/vendor route.
    public func preferredKind(
        for sourceID: String,
        availableKinds: [SourceConnectionCandidateKind],
        prefersLocalNetwork: Bool? = nil,
        now: Date = Date()
    ) -> SourceConnectionCandidateKind? {
        guard availableKinds.isEmpty == false else { return nil }

        let prefersLocalNetwork = prefersLocalNetwork
            ?? observedCondition?.prefersPrivateRouteFirst
            ?? true
        let activeKind = activeKinds[sourceID].flatMap { active in
            availableKinds.contains(active) ? active : nil
        }
        // A successful race between same-network addresses remains valid on this
        // path. Keep a scheduled retry of a previously failed LAN endpoint.
        if let activeKind, availableKinds.contains(where: \.isAlternative),
           rejectedLocalSources[sourceID] == nil, localHandshakeBackoffUntil[sourceID] == nil {
            return activeKind
        }
        let localKind: SourceConnectionCandidateKind? = availableKinds.contains(.localAddress)
            ? .localAddress
            : nil
        let remoteKind = availableKinds.first { $0 != .localAddress && !isDirectRouteRejected($0, for: sourceID, now: now) }
            ?? availableKinds.first { $0 != .localAddress }

        if prefersLocalNetwork, let localKind {
            if let remoteKind, isLocalRouteBackedOff(for: sourceID, now: now) {
                return activeKind.flatMap { $0 == localKind ? nil : $0 } ?? remoteKind
            }
            if activeKind == localKind { return localKind }
            if let retryAt = rejectedLocalSources[sourceID], now < retryAt {
                return activeKind ?? remoteKind ?? localKind
            }
            rejectedLocalSources.removeValue(forKey: sourceID)
            return localKind
        }

        if let remoteKind {
            return activeKind.flatMap { $0 == .localAddress ? nil : $0 } ?? remoteKind
        }
        return activeKind ?? localKind ?? availableKinds.first
    }

    public func activeKind(for sourceID: String) -> SourceConnectionCandidateKind? {
        activeKinds[sourceID]
    }

    public func record(_ kind: SourceConnectionCandidateKind, for sourceID: String) {
        activeKinds[sourceID] = kind
        rejectedDirectRoutes[sourceID]?[kind] = nil
        if kind == .localAddress {
            rejectedLocalSources.removeValue(forKey: sourceID)
            localTimeoutCounts.removeValue(forKey: sourceID)
            localHandshakeFailureCounts.removeValue(forKey: sourceID)
            localHandshakeBackoffUntil.removeValue(forKey: sourceID)
        }
    }

    /// How long a connection check's "the private route does not work here"
    /// holds. The check tried every route end to end, which is far stronger
    /// evidence than one timed-out probe; without it, the folder picker opened
    /// right afterwards waited out the dead LAN address all over again. A
    /// network change still clears it at once.
    public static let diagnosedLocalFailureHold: TimeInterval = 5 * 60

    /// Takes over what a connection check (`SourceDiagnosedRoutePolicy`)
    /// learned: the route that worked becomes the active one, and a private
    /// route that failed is only a last resort for `diagnosedLocalFailureHold`.
    public func recordDiagnosis(_ verdict: SourceDiagnosedRouteVerdict, for sourceID: String, now: Date = Date()) {
        if verdict.workingKind == .localAddress {
            record(.localAddress, for: sourceID)
            return
        }
        activeKinds[sourceID] = verdict.workingKind
        guard verdict.localFailed else { return }
        let until = now.addingTimeInterval(Self.diagnosedLocalFailureHold)
        localHandshakeBackoffUntil[sourceID] = max(localHandshakeBackoffUntil[sourceID] ?? until, until)
    }

    /// The private route answered (or seemed to answer) TCP but its protocol
    /// handshake timed out, dropped or failed TLS while an alternative route
    /// exists. Callers only report this when the source has an alternative;
    /// a LAN-only source must keep trying its one route.
    /// - Returns: the cooldown that was applied.
    @discardableResult
    public func recordLocalHandshakeFailure(for sourceID: String, now: Date = Date()) -> TimeInterval {
        let failures = (localHandshakeFailureCounts[sourceID] ?? 0) + 1
        localHandshakeFailureCounts[sourceID] = failures
        let interval = SourceLocalHandshakeBackoff.interval(afterConsecutiveFailures: failures)
        let until = now.addingTimeInterval(interval)
        localHandshakeBackoffUntil[sourceID] = max(localHandshakeBackoffUntil[sourceID] ?? until, until)
        if activeKinds[sourceID] == .localAddress { activeKinds.removeValue(forKey: sourceID) }
        return interval
    }

    /// Whether the private route is inside a handshake cooldown on this path.
    public func isLocalRouteBackedOff(for sourceID: String, now: Date = Date()) -> Bool {
        guard let until = localHandshakeBackoffUntil[sourceID] else { return false }
        return now < until
    }

    /// Whether the private route is currently suppressed on this path by either a failed probe or handshake cooldown.
    public func isLocalRouteRejected(for sourceID: String, now: Date = Date()) -> Bool {
        if isLocalRouteBackedOff(for: sourceID, now: now) { return true }
        guard let until = rejectedLocalSources[sourceID] else { return false }
        return now < until
    }

    /// Whether a public or additional direct route is currently cooling down after a transport/handshake failure.
    public func isDirectRouteRejected(
        _ kind: SourceConnectionCandidateKind,
        for sourceID: String,
        now: Date = Date()
    ) -> Bool {
        guard kind == .publicAddress || kind.isAlternative,
              let until = rejectedDirectRoutes[sourceID]?[kind] else { return false }
        return now < until
    }

    public func localHandshakeFailureCount(for sourceID: String) -> Int {
        localHandshakeFailureCounts[sourceID] ?? 0
    }

    /// Retires a route after a transport failure. A failed private endpoint gets a bounded retry cooldown
    /// (longer with each consecutive timeout); a source with no remote alternative still uses its only LAN route.
    public func recordFailure(
        of kind: SourceConnectionCandidateKind,
        for sourceID: String,
        reason: SourceRouteFailureReason = .refused,
        now: Date = Date()
    ) {
        if activeKinds[sourceID] == kind {
            activeKinds.removeValue(forKey: sourceID)
        }
        if kind == .localAddress {
            if reason == .timedOut { localTimeoutCounts[sourceID, default: 0] += 1 }
            let interval = reason == .timedOut
                ? SourceLocalTimeoutBackoff.interval(afterConsecutiveTimeouts: localTimeoutCounts[sourceID] ?? 1)
                : Self.localRetryInterval
            rejectedLocalSources[sourceID] = now.addingTimeInterval(interval)
        } else if kind == .publicAddress || kind.isAlternative {
            rejectedDirectRoutes[sourceID, default: [:]][kind] = now.addingTimeInterval(Self.remoteRetryInterval)
        }
    }

    /// Deduplicates path observations across monitors by fingerprint so only a material change advances generation once.
    public func observeNetworkPath(fingerprint: SourceNetworkPathFingerprint, condition: SourceRoutePathCondition) {
        let transition = SourceNetworkPathFingerprint.transition(from: observedFingerprint, to: fingerprint)
        observedFingerprint = fingerprint
        observeNetworkPath(condition: condition, pathChanged: transition == .changed)
    }

    public func observeNetworkPath(condition: SourceRoutePathCondition, pathChanged: Bool) {
        observedCondition = condition
        guard pathChanged else { return }
        activeKinds.removeAll()
        rejectedLocalSources.removeAll()
        rejectedDirectRoutes.removeAll()
        localTimeoutCounts.removeAll()
        localHandshakeFailureCounts.removeAll()
        localHandshakeBackoffUntil.removeAll()
        generation &+= 1
    }

    /// Convenience for callers that only know whether the private route should
    /// be preferred, without the rest of the path classification.
    public func observeNetworkPath(prefersLocalNetwork: Bool, pathChanged: Bool) {
        observeNetworkPath(
            condition: SourceRoutePathCondition(interfaceClass: prefersLocalNetwork ? .directLocal : .cellular),
            pathChanged: pathChanged
        )
    }

    /// The last observed path, for probe budgets and diagnostics. Defaults to
    /// `.unknown`, which keeps private routes eligible before the first path
    /// arrives.
    public func pathCondition() -> SourceRoutePathCondition {
        observedCondition ?? .unknown
    }

    public func invalidate(sourceID: String) {
        activeKinds.removeValue(forKey: sourceID)
        rejectedLocalSources.removeValue(forKey: sourceID)
        rejectedDirectRoutes.removeValue(forKey: sourceID)
        localTimeoutCounts.removeValue(forKey: sourceID)
        localHandshakeFailureCounts.removeValue(forKey: sourceID)
        localHandshakeBackoffUntil.removeValue(forKey: sourceID)
    }

    public func invalidateAll() {
        activeKinds.removeAll()
        rejectedLocalSources.removeAll()
        rejectedDirectRoutes.removeAll()
        localTimeoutCounts.removeAll()
        localHandshakeFailureCounts.removeAll()
        localHandshakeBackoffUntil.removeAll()
        generation &+= 1
    }

    public func routeGeneration() -> UInt64 {
        generation
    }
}

private final class SourceConnectionNetworkObserver: @unchecked Sendable {
    static let shared = SourceConnectionNetworkObserver()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.primuse.connection-routes.network")
    private lazy var driver = SourceQueuedPathStabilizer(queue: queue) { fingerprint, condition in
        Task { await SourceConnectionRuntime.shared.observeNetworkPath(fingerprint: fingerprint, condition: condition) }
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = SourceInterfaceAddressSummary.currentInterfaces()
            self?.driver.observe(
                fingerprint: SourceNetworkPathFingerprint(path: path, interfaceAddresses: interfaces),
                condition: SourceRoutePathCondition(path: path, interfaceAddresses: interfaces)
            )
        }
        monitor.start(queue: queue)
    }
}
