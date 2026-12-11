import Darwin
import Foundation
import Network

/// How the active network path relates to a source's private ("内网") route.
///
/// Route selection used to ask only `NWPath.usesInterfaceType(.wifi)` /
/// `.wiredEthernet`. Tailscale, WireGuard and system VPNs are `utun` tunnels
/// that `NWPath` reports as `.other`, so switching one on demoted every private
/// candidate and pushed users who could reach their NAS directly onto the public
/// route instead.
public enum SourceRouteInterfaceClass: String, Sendable, Equatable {
    /// Wi-Fi or wired: the LAN is directly on the path.
    case directLocal
    /// A tunnel interface owns the path. It may carry a tailnet, a corporate
    /// network, or a split tunnel that still reaches the LAN — the interface
    /// type cannot tell, so a private candidate stays eligible.
    case tunnel
    case cellular
    case unavailable
    /// No path observed yet. Keeps the launch-time behavior of trying the
    /// private route first.
    case unknown
}

public struct SourceRoutePathCondition: Sendable, Equatable {
    /// A LAN TCP handshake is a couple of milliseconds; one second has been
    /// enough for direct paths and stays the default.
    public static let directProbeTimeout: TimeInterval = 1
    /// A cold WireGuard tunnel has to complete its own handshake, and a tailnet
    /// peer that cannot be reached directly falls back to a DERP relay. Both
    /// routinely exceed one second on the very first packet.
    public static let tunnelProbeTimeout: TimeInterval = 3
    public static let cellularProbeTimeout: TimeInterval = 2
    public static let unknownProbeTimeout: TimeInterval = 2
    /// A public address has to be resolved and then reached across the
    /// Internet. A DDNS name whose only record is an AAAA is the slowest case:
    /// the lookup happens before the first SYN and there is no second address
    /// family to fall back to. One second is a LAN budget, and applying it to a
    /// public route retired an endpoint whose own handshake is allowed twenty
    /// seconds (`SourceConnectionHandshakePolicy.remoteFallbackTimeout`).
    public static let remoteProbeTimeout: TimeInterval = 4

    public var interfaceClass: SourceRouteInterfaceClass
    /// A tunnel interface is present even if Wi-Fi is still the primary one.
    /// Split tunnels look like `directLocal` while an overlay peer behind them
    /// is as slow to answer as any tunnel.
    public var usesTunnel: Bool
    public var isExpensive: Bool
    public var isConstrained: Bool
    /// Default-path snapshot fields, retained in equality/observation changes.
    /// They do not establish reachability of an endpoint on another interface.
    public var supportsIPv4: Bool
    public var supportsIPv6: Bool
    /// A tunnel hides what it runs over, and `isExpensive` is not reliably
    /// propagated to `utun`. When a tunnelled path has only cellular underneath
    /// it, metered-network gates must keep treating it as cellular instead of
    /// letting a background backfill run over mobile data.
    public var underlyingCellularOnly: Bool

    public init(
        interfaceClass: SourceRouteInterfaceClass,
        usesTunnel: Bool = false,
        isExpensive: Bool = false,
        isConstrained: Bool = false,
        supportsIPv4: Bool = true,
        supportsIPv6: Bool = true,
        underlyingCellularOnly: Bool = false
    ) {
        self.interfaceClass = interfaceClass
        self.usesTunnel = usesTunnel
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        // A cellular class always implies a metered path, however the value was
        // constructed.
        self.underlyingCellularOnly = underlyingCellularOnly || interfaceClass == .cellular
    }

    public static let unknown = SourceRoutePathCondition(interfaceClass: .unknown)

    /// Whether the private candidate should be attempted before the public one.
    /// It is only an ordering hint now: the router probes the alternatives
    /// concurrently, so a wrong guess costs a head start, not a stalled request.
    public var prefersPrivateRouteFirst: Bool {
        switch interfaceClass {
        case .directLocal, .tunnel, .unknown:
            return true
        case .cellular:
            return usesTunnel
        case .unavailable:
            return false
        }
    }

    public var baseProbeTimeout: TimeInterval {
        switch interfaceClass {
        case .directLocal:
            return usesTunnel ? Self.tunnelProbeTimeout : Self.directProbeTimeout
        case .tunnel:
            return Self.tunnelProbeTimeout
        case .cellular:
            return Self.cellularProbeTimeout
        case .unavailable, .unknown:
            return Self.unknownProbeTimeout
        }
    }

    /// An overlay address needs the tunnel budget even when the path looks like
    /// plain Wi-Fi, which is exactly what a split tunnel reports. A public
    /// address is not on the LAN either, whatever interface the device is on,
    /// so it must not be judged by the LAN budget.
    public func probeTimeout(for endpoint: SourceConnectionEndpoint?) -> TimeInterval {
        guard let host = endpoint?.normalized.host, host.isEmpty == false else {
            return baseProbeTimeout
        }
        if PrivateOverlayHostPolicy.isOverlayHost(host) {
            return max(baseProbeTimeout, Self.tunnelProbeTimeout)
        }
        if InsecureHTTPHostPolicy.isLocalNetworkHost(host) {
            return baseProbeTimeout
        }
        return max(baseProbeTimeout, Self.remoteProbeTimeout)
    }

    /// A tunnel that just came up drops the packet that triggers its own
    /// handshake. One retry turns that into a working route instead of a
    /// 30-second quarantine; paths without a tunnel keep their single attempt.
    public func retriesTimedOutProbe(for endpoint: SourceConnectionEndpoint?) -> Bool {
        if usesTunnel || interfaceClass == .tunnel { return true }
        guard let host = endpoint?.normalized.host else { return false }
        return PrivateOverlayHostPolicy.isOverlayHost(host)
    }

}

/// What must change about the network path before remembered route verdicts
/// are thrown away.
///
/// `NWPathMonitor` calls back far more often than the path really changes —
/// a DNS or proxy refresh, a radio waking up, the same interfaces reported
/// again. Treating every callback as a new network cleared the private-route
/// cooldowns every few seconds, so a LAN address that could not answer was
/// handshaked again and again. The app monitor and the kit observer both use
/// this value, so they agree on when the path changed.
public struct SourceNetworkPathFingerprint: Hashable, Sendable {
    public enum Transition: Sendable, Equatable {
        /// The first path seen by this observer.
        case initial
        case unchanged
        case changed
    }

    public var status: String
    /// `type:name` for every available interface, sorted.
    public var interfaces: [String]
    /// Wi-Fi and cellular can both remain available while the path switches between them.
    public var usedInterfaceTypes: Set<NWInterface.InterfaceType>
    /// Gateway endpoints, sorted. Two WLANs on the same interface differ here.
    public var gateways: [String]
    public var supportsIPv4: Bool
    public var supportsIPv6: Bool
    public var supportsDNS: Bool
    public var isExpensive: Bool
    public var isConstrained: Bool
    public var localIPv4Addresses: Set<UInt32>

    public init(
        status: String,
        interfaces: [String],
        gateways: [String],
        supportsIPv4: Bool,
        supportsIPv6: Bool,
        isExpensive: Bool,
        isConstrained: Bool,
        usedInterfaceTypes: Set<NWInterface.InterfaceType> = [],
        supportsDNS: Bool = true,
        localIPv4Addresses: Set<UInt32> = []
    ) {
        self.status = status
        self.interfaces = interfaces.sorted()
        self.usedInterfaceTypes = usedInterfaceTypes
        self.gateways = gateways.sorted()
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.supportsDNS = supportsDNS
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.localIPv4Addresses = localIPv4Addresses
    }

    public static func transition(
        from previous: SourceNetworkPathFingerprint?,
        to next: SourceNetworkPathFingerprint
    ) -> Transition {
        guard let previous else { return .initial }
        return previous == next ? .unchanged : .changed
    }

    /// Log-safe description: interface kinds and flags, never addresses.
    public func diagnosticSummary(condition: SourceRoutePathCondition) -> String {
        let kinds = interfaces.map { $0.split(separator: ":", maxSplits: 1).first.map(String.init) ?? $0 }
        let hasCellular = kinds.contains("cellular")
        return "status=\(status) class=\(condition.interfaceClass.rawValue) "
            + "interfaces=\(kinds.isEmpty ? "none" : kinds.joined(separator: ",")) "
            + "tunnel=\(condition.usesTunnel) cellular=\(hasCellular) "
            + "cellularOnly=\(condition.underlyingCellularOnly) gateways=\(gateways.count) "
            + "ipv4=\(supportsIPv4) ipv6=\(supportsIPv6) "
            + "expensive=\(isExpensive) constrained=\(isConstrained)"
    }
}

/// How long a private route that answered TCP but could not finish its
/// protocol handshake is skipped in favour of a configured alternative.
///
/// A VPN or proxy in TUN mode completes the TCP handshake for any private
/// address on the device itself, so "port open" says nothing about the NAS.
/// Retrying such a route on every request cost a full handshake budget each
/// time; the cooldown grows with every consecutive failure and resets as soon
/// as the private route completes a handshake or the network path changes.
public enum SourceLocalHandshakeBackoff {
    public static let schedule: [TimeInterval] = [30, 60, 120, 300]

    /// `consecutiveFailures` counts the failure being recorded, starting at 1.
    public static func interval(afterConsecutiveFailures consecutiveFailures: Int) -> TimeInterval {
        let index = min(max(consecutiveFailures, 1), schedule.count) - 1
        return schedule[index]
    }
}

/// How long a private route that timed out waits before it is tried again.
///
/// A timeout is much weaker evidence than a refused connection: a tunnel that
/// is still coming up, or a tailnet peer waiting on a relay, answers a moment
/// later, so the first cooldown stays short. A private address that simply is
/// not reachable from here keeps timing out, though, and retrying it every few
/// seconds cost a full timeout on request after request; consecutive timeouts
/// on an unchanged network path double the wait up to `ceiling`. A success on
/// the private route or a path change starts over.
public enum SourceLocalTimeoutBackoff {
    public static let firstInterval: TimeInterval = 8
    public static let ceiling: TimeInterval = 5 * 60

    /// `consecutiveTimeouts` counts the timeout being recorded, starting at 1.
    public static func interval(afterConsecutiveTimeouts consecutiveTimeouts: Int) -> TimeInterval {
        let doublings = min(max(consecutiveTimeouts, 1) - 1, 16)
        return min(ceiling, firstInterval * Double(1 << doublings))
    }
}

/// Layer-2/Layer-3 snapshot of a BSD network interface read via `getifaddrs`.
///
/// Companion and control links (`awdl*`, `llw*`, `nan*`, `anpi*`, `anri*`, IDS
/// `utun*`) carry either no L3 address or only RFC 3927 / RFC 4291 link-local
/// addresses, while CoreDevice debug channels are point-to-point `mtu >= 16000`
/// ULA-only links. Real user routes and third-party `NEPacketTunnelProvider`
/// tunnels (including split-tunnel Tailscale, WireGuard, and TUN proxies) assign
/// at least one non-link-local IPv4 or IPv6 address.
public struct SourceInterfaceAddressSummary: Equatable, Sendable {
    public enum IPv6Scope: Sendable, Equatable {
        case nonRoutable
        case uniqueLocal
        case globalUnicast
    }

    public var isUp: Bool
    public var isRunning: Bool
    public var isLoopback: Bool
    public var isPointToPoint: Bool
    public var mtu: UInt32
    public var hasRoutableIPv4: Bool
    public var hasGlobalIPv6: Bool
    public var hasUniqueLocalIPv6: Bool
    public var routableIPv4Addresses: Set<UInt32>

    public init(
        isUp: Bool = true,
        isRunning: Bool = true,
        isLoopback: Bool = false,
        isPointToPoint: Bool = false,
        mtu: UInt32 = 1500,
        hasRoutableIPv4: Bool = false,
        hasGlobalIPv6: Bool = false,
        hasUniqueLocalIPv6: Bool = false,
        routableIPv4Addresses: Set<UInt32> = []
    ) {
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
        self.isPointToPoint = isPointToPoint
        self.mtu = mtu
        self.hasRoutableIPv4 = hasRoutableIPv4 || !routableIPv4Addresses.isEmpty
        self.hasGlobalIPv6 = hasGlobalIPv6
        self.hasUniqueLocalIPv6 = hasUniqueLocalIPv6
        self.routableIPv4Addresses = routableIPv4Addresses
    }

    public var hasRoutableAddress: Bool {
        guard isUp, isRunning else { return false }
        if isLoopback { return true }
        if hasRoutableIPv4 || hasGlobalIPv6 { return true }
        if hasUniqueLocalIPv6 {
            if isPointToPoint, mtu >= 16_000 { return false }
            return true
        }
        return false
    }

    public static func isRoutableIPv4(_ hostOrderAddress: UInt32) -> Bool {
        let firstOctet = hostOrderAddress >> 24
        if firstOctet == 0 || firstOctet == 127 || firstOctet >= 224 { return false }
        if (hostOrderAddress >> 16) == 0xA9FE { return false } // 169.254.0.0/16 link-local
        return true
    }

    public static func classifyIPv6(_ bytes: [UInt8]) -> IPv6Scope {
        guard bytes.count == 16 else { return .nonRoutable }
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && (bytes[15] == 0 || bytes[15] == 1) {
            return .nonRoutable
        }
        let b0 = bytes[0]
        let b1 = bytes[1]
        if b0 == 0xFF || (b0 == 0xFE && (b1 & 0xC0) == 0x80) {
            return .nonRoutable
        }
        if (b0 & 0xFE) == 0xFC {
            return .uniqueLocal
        }
        return .globalUnicast
    }

    public static func currentInterfaces() -> [String: SourceInterfaceAddressSummary] {
        var firstPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstPointer) == 0, let firstPointer else { return [:] }
        defer { freeifaddrs(firstPointer) }

        var summaries: [String: SourceInterfaceAddressSummary] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstPointer
        while let current = cursor {
            let entry = current.pointee
            cursor = entry.ifa_next
            guard let cName = entry.ifa_name else { continue }
            let name = String(
                decoding: UnsafeRawBufferPointer(start: cName, count: strlen(cName)),
                as: UTF8.self
            )
            let flags = Int32(bitPattern: entry.ifa_flags)
            var summary = summaries[name] ?? SourceInterfaceAddressSummary(
                isUp: false, isRunning: false, mtu: 0
            )
            if (flags & IFF_UP) != 0 { summary.isUp = true }
            if (flags & IFF_RUNNING) != 0 { summary.isRunning = true }
            if (flags & IFF_LOOPBACK) != 0 { summary.isLoopback = true }
            if (flags & IFF_POINTOPOINT) != 0 { summary.isPointToPoint = true }

            if let addr = entry.ifa_addr {
                switch Int32(addr.pointee.sa_family) {
                case AF_LINK:
                    if let data = entry.ifa_data?.assumingMemoryBound(to: if_data.self) {
                        summary.mtu = max(summary.mtu, data.pointee.ifi_mtu)
                    }
                case AF_INET:
                    let ipv4 = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                    }
                    if isRoutableIPv4(ipv4) {
                        summary.hasRoutableIPv4 = true
                        summary.routableIPv4Addresses.insert(ipv4)
                    }
                case AF_INET6:
                    let bytes = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ptr in
                        withUnsafeBytes(of: ptr.pointee.sin6_addr) { Array($0) }
                    }
                    switch classifyIPv6(bytes) {
                    case .globalUnicast: summary.hasGlobalIPv6 = true
                    case .uniqueLocal: summary.hasUniqueLocalIPv6 = true
                    case .nonRoutable: break
                    }
                default:
                    break
                }
            }
            summaries[name] = summary
        }
        return summaries
    }
}

/// Publishes the first material network change immediately (0ms latency) and opens
/// a refractory cooldown window that coalesces rapid follow-up bring-up bursts or
/// oscillations with bounded exponential backoff (`1s -> 2s -> 4s -> 8s`), resetting
/// as soon as one quiet window elapses.
public struct SourceNetworkPathStabilizer: Sendable {
    public static let cooldownScheduleSeconds: [TimeInterval] = [1, 2, 4, 8]

    public enum ObserveAction: Sendable, Equatable {
        case none
        case publishImmediately(
            SourceNetworkPathFingerprint.Transition,
            cooldownToken: UInt64?,
            cooldownSeconds: TimeInterval
        )
    }

    public enum CooldownResult: Sendable, Equatable {
        case settled
        case publishTrailing(
            SourceNetworkPathFingerprint,
            nextCooldownToken: UInt64,
            cooldownSeconds: TimeInterval
        )
    }

    public private(set) var committed: SourceNetworkPathFingerprint?
    public private(set) var pendingFingerprint: SourceNetworkPathFingerprint?
    public private(set) var activeCooldownToken: UInt64?
    public private(set) var consecutiveCoalescedBursts: Int = 0
    private var nextToken: UInt64 = 0

    public init() {}

    public static func cooldownSeconds(forBurstCount burstCount: Int) -> TimeInterval {
        let index = min(max(burstCount, 0), cooldownScheduleSeconds.count - 1)
        return cooldownScheduleSeconds[index]
    }

    public mutating func observe(_ fingerprint: SourceNetworkPathFingerprint) -> ObserveAction {
        guard let committed else {
            self.committed = fingerprint
            self.pendingFingerprint = nil
            self.activeCooldownToken = nil
            self.consecutiveCoalescedBursts = 0
            return .publishImmediately(.initial, cooldownToken: nil, cooldownSeconds: 0)
        }
        if committed.status != fingerprint.status {
            self.committed = fingerprint
            self.pendingFingerprint = nil
            self.consecutiveCoalescedBursts = 0
            nextToken &+= 1
            self.activeCooldownToken = nextToken
            let seconds = Self.cooldownSeconds(forBurstCount: 0)
            return .publishImmediately(.changed, cooldownToken: nextToken, cooldownSeconds: seconds)
        }
        guard activeCooldownToken != nil else {
            guard fingerprint != committed else { return .none }
            self.committed = fingerprint
            self.pendingFingerprint = nil
            self.consecutiveCoalescedBursts = 0
            nextToken &+= 1
            self.activeCooldownToken = nextToken
            let seconds = Self.cooldownSeconds(forBurstCount: 0)
            return .publishImmediately(.changed, cooldownToken: nextToken, cooldownSeconds: seconds)
        }
        if fingerprint == committed {
            self.pendingFingerprint = nil
        } else {
            self.pendingFingerprint = fingerprint
        }
        return .none
    }

    public mutating func finishCooldown(token: UInt64) -> CooldownResult {
        guard activeCooldownToken == token else { return .settled }
        guard let candidate = pendingFingerprint, candidate != committed else {
            self.pendingFingerprint = nil
            self.activeCooldownToken = nil
            self.consecutiveCoalescedBursts = 0
            return .settled
        }
        self.committed = candidate
        self.pendingFingerprint = nil
        self.consecutiveCoalescedBursts += 1
        nextToken &+= 1
        self.activeCooldownToken = nextToken
        let seconds = Self.cooldownSeconds(forBurstCount: consecutiveCoalescedBursts)
        return .publishTrailing(
            candidate,
            nextCooldownToken: nextToken,
            cooldownSeconds: seconds
        )
    }
}

/// Runs `SourceNetworkPathStabilizer` on a serial `DispatchQueue` for `NWPathMonitor` observers.
public final class SourceQueuedPathStabilizer: @unchecked Sendable {
    private let queue: DispatchQueue
    private var stabilizer = SourceNetworkPathStabilizer()
    private var latestCondition: SourceRoutePathCondition = .unknown
    private var cooldownWorkItem: DispatchWorkItem?
    private let onPublish: @Sendable (SourceNetworkPathFingerprint, SourceRoutePathCondition) -> Void

    public init(
        queue: DispatchQueue,
        onPublish: @escaping @Sendable (SourceNetworkPathFingerprint, SourceRoutePathCondition) -> Void
    ) {
        self.queue = queue
        self.onPublish = onPublish
    }

    public func observe(fingerprint: SourceNetworkPathFingerprint, condition: SourceRoutePathCondition) {
        latestCondition = condition
        switch stabilizer.observe(fingerprint) {
        case .none:
            break
        case .publishImmediately(_, let token, let seconds):
            cooldownWorkItem?.cancel()
            cooldownWorkItem = nil
            onPublish(fingerprint, condition)
            if let token, seconds > 0 { arm(token: token, seconds: seconds) }
        }
    }

    private func arm(token: UInt64, seconds: TimeInterval) {
        cooldownWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            switch self.stabilizer.finishCooldown(token: token) {
            case .settled:
                self.cooldownWorkItem = nil
            case .publishTrailing(let committed, let nextToken, let nextSeconds):
                self.onPublish(committed, self.latestCondition)
                self.arm(token: nextToken, seconds: nextSeconds)
            }
        }
        cooldownWorkItem = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }
}

public extension SourceRoutePathCondition {
    init(
        path: NWPath,
        interfaceAddresses: [String: SourceInterfaceAddressSummary] = SourceInterfaceAddressSummary.currentInterfaces()
    ) {
        let satisfied = path.status == .satisfied
        let available = path.availableInterfaces
        let hasRoutableTunnel = available.contains {
            $0.type == .other && (interfaceAddresses[$0.name]?.hasRoutableAddress == true)
        }
        let usesTunnel = path.usesInterfaceType(.other) || (satisfied && hasRoutableTunnel)
        let interfaceClass: SourceRouteInterfaceClass
        if satisfied == false {
            interfaceClass = .unavailable
        } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
            interfaceClass = .directLocal
        } else if usesTunnel {
            interfaceClass = .tunnel
        } else if path.usesInterfaceType(.cellular) {
            interfaceClass = .cellular
        } else {
            interfaceClass = .unknown
        }
        let hasCellular = available.contains {
            $0.type == .cellular
                && (interfaceAddresses.isEmpty || interfaceAddresses[$0.name]?.hasRoutableAddress == true)
        }
        let hasDirectLocal = available.contains {
            ($0.type == .wifi || $0.type == .wiredEthernet)
                && (interfaceAddresses.isEmpty || interfaceAddresses[$0.name]?.hasRoutableAddress == true)
        }
        self.init(
            interfaceClass: interfaceClass,
            usesTunnel: usesTunnel,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: path.supportsIPv6,
            underlyingCellularOnly: interfaceClass == .cellular
                || (usesTunnel && hasCellular && hasDirectLocal == false)
        )
    }
}

/// Why a route was retired. Only used to size the private-route cooldown: a
/// refused connection is durable evidence, a timeout usually is not.
public enum SourceRouteFailureReason: String, Sendable, Equatable {
    case timedOut
    case refused

    public static func classify(_ error: any Error) -> SourceRouteFailureReason {
        classify(error, depth: 0)
    }

    private static func classify(_ error: any Error, depth: Int) -> SourceRouteFailureReason {
        guard depth < 8 else { return .refused }
        if let networkError = error as? NWError {
            if case .posix(let code) = networkError {
                return Int(code.rawValue) == Int(ETIMEDOUT) ? .timedOut : .refused
            }
            // A name that only resolves inside the tunnel fails to resolve while
            // the tunnel is still coming up.
            if case .dns = networkError { return .timedOut }
            return .refused
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsError.code) {
            case .timedOut, .cannotFindHost, .dnsLookupFailed:
                return .timedOut
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ETIMEDOUT) {
            return .timedOut
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return classify(underlying, depth: depth + 1)
        }
        return .refused
    }
}

public extension SourceNetworkPathFingerprint {
    /// Stable identity of the active L3 route for tunnel pools and route memories.
    /// Omits `isExpensive` and `isConstrained` so a brief iOS Wi-Fi Assist or Low
    /// Data Mode toggle on the same interface, IP and gateway does not tear down tunnels.
    var routeSignature: String {
        let used = usedInterfaceTypes.map(Self.typeName).sorted().joined(separator: ",")
        let ipv4 = localIPv4Addresses.sorted().map { String($0, radix: 16) }.joined(separator: ",")
        return [
            status,
            used,
            interfaces.joined(separator: ","),
            gateways.joined(separator: ","),
            "\(supportsIPv4),\(supportsIPv6),\(supportsDNS)",
            ipv4,
        ].joined(separator: "|")
    }

    /// Retains only interfaces that hold a routable L3 IPv4/IPv6 address in `getifaddrs`,
    /// avoiding interface-name blacklists while preserving split-tunnel third-party
    /// extensions (`NEPacketTunnelProvider` / `DriverKit`) even when the default route
    /// remains on Wi-Fi or cellular.
    static func routableInterfaces(
        _ interfaces: [(type: String, name: String)],
        interfaceAddresses: [String: SourceInterfaceAddressSummary]
    ) -> [String] {
        guard !interfaceAddresses.isEmpty else {
            return interfaces.map { "\($0.type):\($0.name)" }
        }
        return interfaces.compactMap { entry in
            guard interfaceAddresses[entry.name]?.hasRoutableAddress == true else {
                return nil
            }
            return "\(entry.type):\(entry.name)"
        }
    }

    /// Masks standby cellular radio wakeups while Wi-Fi or Ethernet owns the path.
    /// On an IPv4-only WLAN, iOS periodically wakes `pdp_ip*` IPv6 in standby, which
    /// otherwise flips `gateways` (`1 <-> 2`) and `supportsIPv6` (`false <-> true`) every
    /// few seconds without changing the active WLAN route.
    static func activeRouteProjection(
        availableInterfaces: [(type: NWInterface.InterfaceType, name: String)],
        usedInterfaceTypes: Set<NWInterface.InterfaceType>,
        gateways: [String],
        supportsIPv6: Bool,
        interfaceAddresses: [String: SourceInterfaceAddressSummary]
    ) -> (
        interfaces: [(type: NWInterface.InterfaceType, name: String)],
        gateways: [String],
        supportsIPv6: Bool,
        localIPv4Addresses: Set<UInt32>
    ) {
        let ignoresStandbyCellular = !usedInterfaceTypes.contains(.cellular)
            && (usedInterfaceTypes.contains(.wifi) || usedInterfaceTypes.contains(.wiredEthernet))
        let standbyCellularNames: Set<String> = ignoresStandbyCellular
            ? Set(availableInterfaces.filter { $0.type == .cellular }.map(\.name))
            : []
        let activeInterfaces = ignoresStandbyCellular
            ? availableInterfaces.filter { $0.type != .cellular }
            : availableInterfaces
        let ipv4Set = Set(
            activeInterfaces.flatMap { interfaceAddresses[$0.name]?.routableIPv4Addresses ?? [] }
        )
        guard ignoresStandbyCellular else {
            return (activeInterfaces, gateways, supportsIPv6, ipv4Set)
        }
        let activeHasIPv6: Bool = if interfaceAddresses.isEmpty {
            supportsIPv6
        } else {
            activeInterfaces.contains { entry in
                guard let summary = interfaceAddresses[entry.name], summary.isUp, summary.isRunning else {
                    return false
                }
                return summary.hasGlobalIPv6 || summary.hasUniqueLocalIPv6
            }
        }
        let effectiveSupportsIPv6 = supportsIPv6 && activeHasIPv6
        let filteredGateways = gateways.filter { gateway in
            if standbyCellularNames.contains(where: { gateway.contains("%\($0)") }) {
                return false
            }
            if !effectiveSupportsIPv6, Self.isIPv6GatewayDescription(gateway) {
                return false
            }
            return true
        }
        return (activeInterfaces, filteredGateways, effectiveSupportsIPv6, ipv4Set)
    }

    private static func isIPv6GatewayDescription(_ gateway: String) -> Bool {
        if gateway.hasPrefix("[") { return true }
        let colons = gateway.utf8.filter { $0 == UInt8(ascii: ":") }.count
        return colons >= 2
    }

    init(
        path: NWPath,
        interfaceAddresses: [String: SourceInterfaceAddressSummary] = SourceInterfaceAddressSummary.currentInterfaces()
    ) {
        let status: String
        switch path.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "unsatisfied"
        case .requiresConnection: status = "requiresConnection"
        @unknown default: status = "unknown"
        }
        let usedTypes = Set([NWInterface.InterfaceType.wifi, .wiredEthernet, .cellular, .other, .loopback]
            .filter(path.usesInterfaceType))
        let projection = Self.activeRouteProjection(
            availableInterfaces: path.availableInterfaces.map { ($0.type, $0.name) },
            usedInterfaceTypes: usedTypes,
            gateways: path.gateways.map { "\($0)" },
            supportsIPv6: path.supportsIPv6,
            interfaceAddresses: interfaceAddresses
        )
        self.init(
            status: status,
            interfaces: Self.routableInterfaces(
                projection.interfaces.map { (Self.typeName($0.type), $0.name) },
                interfaceAddresses: interfaceAddresses
            ),
            gateways: projection.gateways,
            supportsIPv4: path.supportsIPv4,
            supportsIPv6: projection.supportsIPv6,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            usedInterfaceTypes: usedTypes,
            supportsDNS: path.supportsDNS,
            localIPv4Addresses: projection.localIPv4Addresses
        )
    }

    private static func typeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wiredEthernet: return "wired"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }
}

/// What a connection check found out about routing, in the terms the route
/// memory keeps.
public struct SourceDiagnosedRouteVerdict: Equatable, Sendable {
    public var workingKind: SourceConnectionCandidateKind
    public var localFailed: Bool

    public init(workingKind: SourceConnectionCandidateKind, localFailed: Bool) {
        self.workingKind = workingKind
        self.localFailed = localFailed
    }
}

public enum SourceDiagnosedRoutePolicy {
    /// - Parameter results: each route the check tried, in the order tried,
    ///   and whether it got all the way through (reachable, signed in, listed).
    /// - Returns: nil when no route worked, or the check did not decide
    ///   anything between routes — a source with only one route keeps its
    ///   usual behaviour.
    public static func verdict(
        results: [(kind: SourceConnectionCandidateKind, isAvailable: Bool)]
    ) -> SourceDiagnosedRouteVerdict? {
        guard results.count > 1 else { return nil }
        let localFailed = results.contains { $0.kind == .localAddress && !$0.isAvailable }
        if results.contains(where: { $0.kind == .localAddress && $0.isAvailable }) {
            return SourceDiagnosedRouteVerdict(workingKind: .localAddress, localFailed: false)
        }
        guard let working = results.first(where: \.isAvailable) else { return nil }
        return SourceDiagnosedRouteVerdict(workingKind: working.kind, localFailed: localFailed)
    }
}
