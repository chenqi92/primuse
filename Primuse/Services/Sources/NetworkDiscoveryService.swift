import Foundation
import Network
import PrimuseKit

enum NetworkURLBuilder {
    static func baseURLString(host: String, scheme: String, port: Int? = nil) -> String? {
        guard let url = baseURL(host: host, scheme: scheme, port: port) else {
            return nil
        }

        return url.absoluteString.replacingOccurrences(of: "/$", with: "", options: .regularExpression)
    }

    static func baseURL(host: String, scheme: String, port: Int? = nil) -> URL? {
        makeURL(host: host, defaultScheme: scheme, port: port)
    }

    static func makeURL(
        host rawHost: String,
        defaultScheme: String,
        port: Int? = nil,
        path: String? = nil,
        forceScheme: Bool = false
    ) -> URL? {
        let trimmedHost = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedHost.isEmpty == false else {
            return nil
        }

        let hostContainsURL = trimmedHost.contains("://")

        // IPv6 地址只走 NetworkHostAuthority 这一套解析。裸写的 fd00::1 拼进
        // "scheme://\(host)" 会被解析成 host=fd00 加一个非法端口，而地址栏里
        // 常见的 [fd00::1]:5005 与带 zone 的 fe80::1%en0 一旦写进
        // percentEncodedHost，Foundation 会直接断言退出。
        if isIPv6LiteralAddress(trimmedHost) {
            return makeIPv6URL(
                address: trimmedHost,
                defaultScheme: defaultScheme,
                port: port,
                path: path,
                addressPathWins: hostContainsURL,
                forceScheme: forceScheme
            )
        }

        var components: URLComponents
        if hostContainsURL, let parsed = URLComponents(string: trimmedHost) {
            components = parsed
        } else if let parsed = URLComponents(string: "\(defaultScheme)://\(trimmedHost)") {
            components = parsed
        } else {
            components = URLComponents()
            components.scheme = defaultScheme
            assignHost(trimmedHost, to: &components)
        }

        if forceScheme || components.scheme?.isEmpty != false {
            components.scheme = defaultScheme
        }

        if let parsedHost = components.host, parsedHost.isEmpty == false {
            assignHost(parsedHost, to: &components)
        } else if hostContainsURL == false {
            assignHost(trimmedHost, to: &components)
        }

        if let port, components.port == nil {
            components.port = port
        }

        if let path, !(hostContainsURL && components.path.isEmpty == false) {
            components.path = normalizedPath(path)
        }

        return components.url
    }

    static func sanitizedHost(_ host: String) -> String {
        NetworkHostAuthority.canonicalHost(host)
    }

    static func normalizedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return ""
        }

        return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
    }

    private static func authorityPortion(of address: String) -> String {
        var remainder = address
        if let separator = remainder.range(of: "://") {
            remainder = String(remainder[separator.upperBound...])
        }
        if let slash = remainder.firstIndex(of: "/") {
            remainder = String(remainder[..<slash])
        }
        return remainder
    }

    private static func isIPv6LiteralAddress(_ address: String) -> Bool {
        let authority = authorityPortion(of: address)
        let host = NetworkHostAuthority.splitHostAndPort(authority).host
        return NetworkHostAuthority.addressFamily(of: host) == .ipv6
    }

    private static func makeIPv6URL(
        address rawAddress: String,
        defaultScheme: String,
        port: Int?,
        path: String?,
        addressPathWins: Bool,
        forceScheme: Bool
    ) -> URL? {
        var address = rawAddress
        if forceScheme, let separator = address.range(of: "://") {
            address = String(address[separator.upperBound...])
        }

        let addressCarriesPath: Bool = {
            var remainder = address
            if let separator = remainder.range(of: "://") {
                remainder = String(remainder[separator.upperBound...])
            }
            return remainder.contains("/")
        }()
        guard let path, !(addressPathWins && addressCarriesPath) else {
            return NetworkHostAuthority.baseURL(
                address: address,
                defaultScheme: defaultScheme,
                port: port
            )
        }
        return NetworkHostAuthority.baseURL(
            address: authorityPortion(of: address),
            defaultScheme: defaultScheme,
            port: port,
            path: normalizedPath(path)
        )
    }

    private static func assignHost(_ host: String, to components: inout URLComponents) {
        let sanitized = sanitizedHost(host)
        guard sanitized.isEmpty == false else { return }
        if NetworkHostAuthority.addressFamily(of: sanitized) == .ipv6 {
            components.percentEncodedHost = NetworkHostAuthority.percentEncodedURLHost(sanitized)
        } else {
            components.host = sanitized
        }
    }
}

private struct ResolvedServiceEndpoint: Sendable {
    let host: String
    let port: Int
    let ipv4Addresses: [String]
}

private final class BonjourHostResolver: NSObject, NetServiceDelegate {
    private let service: NetService
    private var continuation: CheckedContinuation<ResolvedServiceEndpoint?, Never>?

    init(name: String, type: String, domain: String) {
        self.service = NetService(domain: domain, type: type, name: name)
        super.init()
        self.service.delegate = self
    }

    func resolve(timeout: TimeInterval = 2.0) async -> ResolvedServiceEndpoint? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            service.resolve(withTimeout: timeout)
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let ipv4s = LANBonjourMetadata.ipv4Addresses(from: sender.addresses ?? [])
        let host = NetworkURLBuilder.sanitizedHost(sender.hostName ?? ipv4s.first ?? "")
        guard host.isEmpty == false, sender.port > 0 else {
            finish(with: nil)
            return
        }

        finish(with: ResolvedServiceEndpoint(host: host, port: sender.port, ipv4Addresses: ipv4s))
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        finish(with: nil)
    }

    private func finish(with result: ResolvedServiceEndpoint?) {
        guard let continuation else {
            return
        }

        self.continuation = nil
        service.stop()
        continuation.resume(returning: result)
    }
}

private final class EndpointResolutionBox: @unchecked Sendable {
    private let connection: NWConnection
    private let continuation: CheckedContinuation<ResolvedServiceEndpoint?, Never>
    private var hasResumed = false

    init(connection: NWConnection, continuation: CheckedContinuation<ResolvedServiceEndpoint?, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func finish(with result: ResolvedServiceEndpoint?) {
        guard hasResumed == false else {
            return
        }

        hasResumed = true
        connection.cancel()
        continuation.resume(returning: result)
    }
}

/// A device or music/audiobook server discovered on the local network via mDNS/Bonjour,
/// UDP broadcast/multicast, or credential-free LAN HTTP fingerprinting.
struct DiscoveredDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let host: String
    let port: Int
    let sourceType: MusicSourceType
    let serviceType: String
    let preferredUseSsl: Bool?
    let pathPrefix: String?

    var hostWithPathPrefix: String {
        guard sourceType.supportsEndpointPathPrefix, let pathPrefix, !pathPrefix.isEmpty else {
            return host
        }
        return "\(host)\(pathPrefix)"
    }

    init(
        name: String,
        host: String,
        port: Int,
        sourceType: MusicSourceType,
        serviceType: String,
        preferredUseSsl: Bool? = nil,
        pathPrefix: String? = nil
    ) {
        let normalizedPath = LANBonjourMetadata.normalizedPathPrefix(pathPrefix)
        self.id = "\(sourceType.rawValue):\(host.lowercased()):\(port)\(normalizedPath ?? "")"
        self.name = name
        self.host = host
        self.port = port
        self.sourceType = sourceType
        self.serviceType = serviceType
        self.preferredUseSsl = preferredUseSsl
        self.pathPrefix = normalizedPath
    }
}

/// Discovers NAS devices, file shares, and music/audiobook servers (Navidrome, Subsonic, Gonic, Airsonic,
/// Audiobookshelf, Synology Audio Station, Feiniu Music, OpenList, Ting Reader, Emby, Jellyfin, Plex, UPnP)
/// on the local network.
@MainActor
@Observable
final class NetworkDiscoveryService {
    private(set) var devices: [DiscoveredDevice] = []
    private(set) var isDiscovering = false
    private(set) var lastDiscoveryTime: Date?
    private var deniedServiceTypes: Set<String> = []

    @ObservationIgnored private var browsers: [NWBrowser] = []
    @ObservationIgnored private var discoveredSet: Set<DiscoveredDevice> = []
    @ObservationIgnored private var discoveredEndpointAliases: Set<String> = []
    @ObservationIgnored private var probedActiveHosts: Set<String> = []
    @ObservationIgnored private var backgroundTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var probeSession: SourceEndpointProbeSession?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var pendingResolutionKeys: Set<String> = []
    @ObservationIgnored private let browserQueue = DispatchQueue(label: "com.primuse.network-discovery", qos: .utility)
    @ObservationIgnored private var pendingDevices: [DiscoveredDevice] = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryGeneration = 0
    @ObservationIgnored private var lastScanStartedAt: Date?

    init() {}
}

extension NetworkDiscoveryService {
    var localNetworkDenied: Bool { !deniedServiceTypes.isEmpty }

    // Bonjour 被本地网络隐私策略拦截时通常停在 waiting。没有发现设备本身不代表被拒。
    func observeBrowserState(_ state: NWBrowser.State, serviceType: String) {
        switch state {
        case .waiting(.dns(-65570)), .failed(.dns(-65570)):
            deniedServiceTypes.insert(serviceType)
        case .ready:
            deniedServiceTypes.remove(serviceType)
        default:
            break
        }
    }

    private static let serviceTypes: [(String, MusicSourceType?)] = [
        ("_smb._tcp.", .smb),
        ("_webdav._tcp.", .webdav),
        ("_webdavs._tcp.", .webdav),
        ("_ftp._tcp.", .ftp),
        ("_sftp-ssh._tcp.", .sftp),
        ("_nfs._tcp.", .nfs),
        ("_diskstation._tcp.", .synology),
        ("_synology-dsm._tcp.", .synology),
        ("_qdiscover._tcp.", .qnap),
        ("_http._tcp.", nil),
        ("_https._tcp.", nil),
    ]

    func startDiscovery(clearingExisting: Bool = true) {
        guard !isDiscovering else { return }

        stopDiscovery()
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        let queue = browserQueue
        deniedServiceTypes.removeAll()
        isDiscovering = true
        lastScanStartedAt = Date()
        pendingResolutionKeys.removeAll()
        pendingDevices.removeAll()
        probedActiveHosts.removeAll()
        if clearingExisting {
            discoveredSet.removeAll()
            discoveredEndpointAliases.removeAll()
            if !devices.isEmpty { devices.removeAll() }
        } else {
            discoveredSet = Set(devices)
            discoveredEndpointAliases = Set(devices.map { Self.aliasKey(type: $0.sourceType, host: $0.host, port: $0.port, path: $0.pathPrefix) })
        }

        let session = SourceEndpointProbeSession()
        probeSession = session
        let prober = LANHostServiceProber(loader: session.loader())

        plog("🔍 NetworkDiscovery: Starting multi-protocol LAN scan...")

        let params = NWParameters()
        params.includePeerToPeer = true

        for (serviceType, sourceType) in Self.serviceTypes {
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: serviceType, domain: nil)
            let browser = NWBrowser(for: descriptor, using: params)

            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.discoveryGeneration == generation else { return }
                    self.observeBrowserState(state, serviceType: serviceType)
                    if case .failed(let error) = state {
                        plog("⚠️ NetworkDiscovery: Browser failed for \(serviceType): \(error)")
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self, generation] results, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.discoveryGeneration == generation else { return }
                    self.handleResults(
                        results,
                        serviceType: serviceType,
                        sourceType: sourceType,
                        prober: prober,
                        generation: generation
                    )
                }
            }

            browser.start(queue: queue)
            browsers.append(browser)
        }

        startBroadcastAndHostProbes(prober: prober, generation: generation)

        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, self.discoveryGeneration == generation else { return }
            self.finishDiscovery()
        }
    }

    func stopDiscovery() {
        discoveryGeneration &+= 1
        timeoutTask?.cancel()
        timeoutTask = nil
        for task in backgroundTasks {
            task.cancel()
        }
        backgroundTasks.removeAll()
        probeSession?.invalidate()
        probeSession = nil
        flushTask?.cancel()
        flushTask = nil
        flushPendingDevices()

        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        pendingResolutionKeys.removeAll()

        if isDiscovering {
            isDiscovering = false
        }
    }

    func startDiscoveryIfNeeded(maxAge: TimeInterval = 60, now: Date = Date()) {
        guard !isDiscovering else { return }
        if !devices.isEmpty,
           let anchor = lastDiscoveryTime ?? lastScanStartedAt,
           now.timeIntervalSince(anchor) < maxAge {
            return
        }
        startDiscovery(clearingExisting: devices.isEmpty)
    }

    func enqueueDiscoveredDevice(
        _ device: DiscoveredDevice,
        alternateHosts: [String] = [],
        coalesceDelay: Duration = .milliseconds(180)
    ) {
        guard !device.sourceType.isHiddenFromSourceCatalog else { return }
        let primaryAlias = Self.aliasKey(type: device.sourceType, host: device.host, port: device.port, path: device.pathPrefix)
        let extraAliases = alternateHosts.map { Self.aliasKey(type: device.sourceType, host: $0, port: device.port, path: device.pathPrefix) }
        if discoveredEndpointAliases.contains(primaryAlias)
            || extraAliases.contains(where: { discoveredEndpointAliases.contains($0) }) {
            return
        }
        guard discoveredSet.insert(device).inserted else { return }
        discoveredEndpointAliases.insert(primaryAlias)
        for alias in extraAliases { discoveredEndpointAliases.insert(alias) }

        pendingDevices.append(device)
        plog("🔍 NetworkDiscovery: Found \(device.name) (\(device.sourceType)) at \(device.host):\(device.port)")
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: coalesceDelay)
            guard !Task.isCancelled else { return }
            self?.flushPendingDevices()
        }
    }

    func flushPendingDevices() {
        flushTask = nil
        guard !pendingDevices.isEmpty else { return }
        devices.append(contentsOf: pendingDevices)
        pendingDevices.removeAll(keepingCapacity: true)
    }

    // MARK: - Broadcast (Emby/Jellyfin 7359, Plex GDM 32414, SSDP 1900) & Active Host Probing

    private func startBroadcastAndHostProbes(prober: LANHostServiceProber, generation: Int) {
        #if targetEnvironment(simulator)
        return
        #else
        let broadcastTask = Task { @MainActor [weak self] in
            let snapshot = await LANBroadcastScanner.scanAll(timeout: 1.4)
            guard !Task.isCancelled, let self, self.isDiscovering, self.discoveryGeneration == generation else { return }

            for host in snapshot.observedHosts {
                self.scheduleActiveHostProbe(host: host, preferredName: nil, prober: prober, generation: generation)
            }

            for plex in snapshot.plexAnnouncements {
                let device = DiscoveredDevice(
                    name: plex.name,
                    host: plex.host,
                    port: plex.port,
                    sourceType: .plex,
                    serviceType: "udp:gdm",
                    preferredUseSsl: false
                )
                self.enqueueDiscoveredDevice(device)
            }

            for mb in snapshot.mediaBrowserAnnouncements {
                let task = Task { @MainActor [weak self] in
                    let refined = await prober.refineMediaBrowserAnnouncement(mb)
                    guard !Task.isCancelled, let self, self.isDiscovering, self.discoveryGeneration == generation else { return }
                    self.enqueueLANDiscoveredService(refined)
                }
                self.backgroundTasks.append(task)
            }

            let localHosts = Set(SSDPNetworkInterfaces.activeIPv4MulticastInterfaces().map(\.addressString))
            for ssdp in snapshot.ssdpAnnouncements where ssdp.location != nil {
                let task = Task { @MainActor [weak self] in
                    guard let upnp = await prober.resolveUPnPMediaServer(ssdp, localInterfaceHosts: localHosts),
                          !Task.isCancelled, let self, self.isDiscovering, self.discoveryGeneration == generation else {
                        return
                    }
                    self.enqueueLANDiscoveredService(upnp)
                }
                self.backgroundTasks.append(task)
            }
        }
        backgroundTasks.append(broadcastTask)

        let sweepTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1_100))
            guard !Task.isCancelled, let self, self.isDiscovering, self.discoveryGeneration == generation else { return }
            guard let primaryInterface = LANSubnetTopology.activeLANInterfaces().first else { return }
            let subnetHosts = LANSubnetTopology.subnetSweepHosts(for: primaryInterface)
            guard !subnetHosts.isEmpty else { return }
            let alreadyProbed = self.probedActiveHosts

            await prober.sweepSubnetHosts(subnetHosts, skipping: alreadyProbed) { [weak self] services in
                await MainActor.run {
                    guard let self, self.isDiscovering, self.discoveryGeneration == generation else { return }
                    for service in services {
                        self.enqueueLANDiscoveredService(service)
                    }
                }
            }
        }
        backgroundTasks.append(sweepTask)
        #endif
    }

    private func scheduleActiveHostProbe(
        host: String,
        preferredName: String?,
        prober: LANHostServiceProber,
        generation: Int
    ) {
        let cleanHost = NetworkURLBuilder.sanitizedHost(host)
        guard LANSubnetTopology.isPrivateIPv4(cleanHost),
              probedActiveHosts.insert(cleanHost).inserted else {
            return
        }
        let task = Task { @MainActor [weak self] in
            let found = await prober.probeActiveHost(cleanHost, preferredName: preferredName)
            guard !Task.isCancelled, let self, self.isDiscovering, self.discoveryGeneration == generation else { return }
            for svc in found {
                self.enqueueLANDiscoveredService(svc)
            }
        }
        backgroundTasks.append(task)
    }

    private func enqueueLANDiscoveredService(_ service: LANDiscoveredService, alternateHosts: [String] = []) {
        let device = DiscoveredDevice(
            name: service.name,
            host: service.host,
            port: service.port,
            sourceType: service.sourceType,
            serviceType: service.serviceType,
            preferredUseSsl: service.useSsl,
            pathPrefix: service.pathPrefix
        )
        enqueueDiscoveredDevice(device, alternateHosts: alternateHosts)
    }

    // MARK: - Bonjour Handling

    private func handleResults(
        _ results: Set<NWBrowser.Result>,
        serviceType: String,
        sourceType: MusicSourceType?,
        prober: LANHostServiceProber,
        generation: Int
    ) {
        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else {
                continue
            }

            let resolutionKey = "\(name)|\(type)|\(domain)"
            guard pendingResolutionKeys.insert(resolutionKey).inserted else {
                continue
            }
            let txtPath = LANBonjourMetadata.extractPathPrefix(from: result.metadata)

            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.pendingResolutionKeys.remove(resolutionKey) }

                guard let resolved = await self.resolveEndpoint(
                    for: result.endpoint,
                    name: name,
                    type: type,
                    domain: domain
                ) else {
                    return
                }

                guard self.isDiscovering, self.discoveryGeneration == generation else {
                    return
                }

                var candidateIPs = resolved.ipv4Addresses
                if LANSubnetTopology.isPrivateIPv4(resolved.host) {
                    candidateIPs.append(resolved.host)
                }
                for ip in candidateIPs {
                    self.scheduleActiveHostProbe(host: ip, preferredName: name, prober: prober, generation: generation)
                }

                if let explicitType = sourceType {
                    let useSsl = self.preferredUseSsl(for: serviceType, sourceType: explicitType, port: resolved.port)
                    let device = DiscoveredDevice(
                        name: name,
                        host: resolved.host,
                        port: resolved.port,
                        sourceType: explicitType,
                        serviceType: serviceType,
                        preferredUseSsl: useSsl,
                        pathPrefix: txtPath
                    )
                    self.enqueueDiscoveredDevice(device, alternateHosts: resolved.ipv4Addresses)

                    // When a Synology DiskStation announces itself via Bonjour, also check if Audio Station
                    // is enabled on that exact endpoint so users can pick Audio Station directly.
                    if explicitType == .synology {
                        if let audioStation = await prober.probeSynologyAudioStationIfEnabled(
                            host: resolved.host,
                            port: resolved.port,
                            useSsl: useSsl ?? false,
                            fallbackName: name,
                            serviceType: serviceType
                        ), !Task.isCancelled, self.isDiscovering, self.discoveryGeneration == generation {
                            self.enqueueLANDiscoveredService(audioStation, alternateHosts: resolved.ipv4Addresses)
                        }
                    }
                } else {
                    let isHTTPS = serviceType == "_https._tcp."
                    let confirmed = await prober.verifyBonjourHTTPService(
                        name: name,
                        host: resolved.host,
                        port: resolved.port,
                        useSsl: isHTTPS,
                        serviceType: serviceType,
                        txtPathPrefix: txtPath
                    )
                    guard !Task.isCancelled, self.isDiscovering, self.discoveryGeneration == generation else {
                        return
                    }
                    for svc in confirmed {
                        self.enqueueLANDiscoveredService(svc, alternateHosts: resolved.ipv4Addresses)
                    }
                }
            }
            backgroundTasks.append(task)
        }
    }

    private func resolveEndpoint(
        for endpoint: NWEndpoint,
        name: String,
        type: String,
        domain: String
    ) async -> ResolvedServiceEndpoint? {
        if let resolvedByBonjour = await BonjourHostResolver(name: name, type: type, domain: domain).resolve() {
            return resolvedByBonjour
        }

        return await resolveHostPort(for: endpoint)
    }

    private func resolveHostPort(for endpoint: NWEndpoint) async -> ResolvedServiceEndpoint? {
        let queue = browserQueue
        return await withCheckedContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            let resolution = EndpointResolutionBox(connection: connection, continuation: continuation)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let endpoint = connection.currentPath?.remoteEndpoint,
                       case .hostPort(let host, let port) = endpoint {
                        let hostString = NetworkURLBuilder.sanitizedHost(
                            "\(host)".replacingOccurrences(
                                of: "%.*",
                                with: "",
                                options: .regularExpression
                            )
                        )
                        let ipv4s = LANSubnetTopology.isPrivateIPv4(hostString) ? [hostString] : []
                        resolution.finish(with: ResolvedServiceEndpoint(
                            host: hostString,
                            port: Int(port.rawValue),
                            ipv4Addresses: ipv4s
                        ))
                    } else {
                        resolution.finish(with: nil)
                    }
                case .failed, .cancelled:
                    resolution.finish(with: nil)
                default:
                    break
                }
            }

            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + 2) {
                resolution.finish(with: nil)
            }
        }
    }

    private func preferredUseSsl(for serviceType: String, sourceType: MusicSourceType, port: Int) -> Bool? {
        switch serviceType {
        case "_webdavs._tcp.", "_https._tcp.":
            return true
        case "_webdav._tcp.", "_http._tcp.":
            return false
        default:
            switch sourceType {
            case .webdav:
                if port == 80 { return false }
                if port == 443 { return true }
                return sourceType.defaultSSL
            case .synology, .synologyAudioStation:
                if port == 5001 || port == 443 { return true }
                if port == 5000 || port == 80 { return false }
                return nil
            case .qnap:
                if port == 443 { return true }
                if port == 8080 || port == 80 { return false }
                return nil
            default:
                return nil
            }
        }
    }

    private func finishDiscovery() {
        stopDiscovery()
        lastDiscoveryTime = Date()
        plog("🔍 NetworkDiscovery: Scan complete, found \(devices.count) device(s)")
    }

    private static func aliasKey(type: MusicSourceType, host: String, port: Int, path: String?) -> String {
        let normalizedPath = LANBonjourMetadata.normalizedPathPrefix(path) ?? ""
        return "\(type.rawValue)|\(host.lowercased())|\(port)|\(normalizedPath)"
    }
}
