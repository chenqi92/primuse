import Darwin
import Foundation
import Network

// MARK: - Discovered LAN Endpoint Candidate

public struct LANDiscoveredService: Hashable, Sendable {
    public let name: String
    public let host: String
    public let port: Int
    public let sourceType: MusicSourceType
    public let serviceType: String
    public let useSsl: Bool
    public let pathPrefix: String?

    public init(
        name: String,
        host: String,
        port: Int,
        sourceType: MusicSourceType,
        serviceType: String,
        useSsl: Bool,
        pathPrefix: String? = nil
    ) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.host = NetworkHostAuthority.canonicalHost(host)
        self.port = port
        self.sourceType = sourceType
        self.serviceType = serviceType
        self.useSsl = useSsl
        self.pathPrefix = LANBonjourMetadata.normalizedPathPrefix(pathPrefix)
    }
}

// MARK: - Bonjour TXT & Path Helpers

public enum LANBonjourMetadata {
    public static func normalizedPathPrefix(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let components = URLComponents(string: trimmed) {
            trimmed = components.path
        }
        if let queryIndex = trimmed.firstIndex(of: "?") {
            trimmed = String(trimmed[..<queryIndex])
        }
        while trimmed.hasSuffix("/") && trimmed.count > 1 {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty, trimmed != "/" else { return nil }
        return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
    }

    public static func extractPathPrefix(from txtDictionary: [String: String]) -> String? {
        let candidateKeys = ["path", "p", "u", "url", "uri"]
        for key in candidateKeys {
            if let direct = txtDictionary[key], let normalized = normalizedPathPrefix(direct) {
                return normalized
            }
            if let matched = txtDictionary.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value,
               let normalized = normalizedPathPrefix(matched) {
                return normalized
            }
        }
        return nil
    }

    public static func extractPathPrefix(from metadata: NWBrowser.Result.Metadata) -> String? {
        guard case .bonjour(let txtRecord) = metadata else { return nil }
        return extractPathPrefix(from: txtRecord.dictionary)
    }

    public static func ipv4Addresses(from sockaddrDataList: [Data]) -> [String] {
        var results: [String] = []
        var seen: Set<String> = []
        for data in sockaddrDataList where data.count >= MemoryLayout<sockaddr_in>.size {
            let address: String? = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return nil }
                let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
                guard family == sa_family_t(AF_INET) else { return nil }
                var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else {
                    return nil
                }
                return buffer.withUnsafeBufferPointer { ptr in
                    ptr.baseAddress.map { String(cString: $0) }
                }
            }
            if let address, LANSubnetTopology.isPrivateIPv4(address), seen.insert(address).inserted {
                results.append(address)
            }
        }
        return results
    }
}

// MARK: - Local IPv4 Subnet & Interface Topology

public struct LANIPv4SubnetInterface: Hashable, Sendable {
    public let name: String
    public let addressHostOrder: UInt32
    public let netmaskHostOrder: UInt32
    public let addressString: String
    public let broadcastString: String

    public init(name: String, addressHostOrder: UInt32, netmaskHostOrder: UInt32) {
        self.name = name
        self.addressHostOrder = addressHostOrder
        self.netmaskHostOrder = netmaskHostOrder
        self.addressString = LANSubnetTopology.ipv4String(hostOrder: addressHostOrder)
        let broadcast = (addressHostOrder & netmaskHostOrder) | (~netmaskHostOrder)
        self.broadcastString = LANSubnetTopology.ipv4String(hostOrder: broadcast)
    }
}

public enum LANSubnetTopology {
    private static let excludedInterfacePrefixes = [
        "lo", "utun", "ipsec", "ppp", "awdl", "llw", "anpi", "gif", "stf", "tun", "tap", "wg", "tailscale"
    ]

    public static func activeLANInterfaces() -> [LANIPv4SubnetInterface] {
        var interfaceList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaceList) == 0, let first = interfaceList else { return [] }
        defer { freeifaddrs(interfaceList) }

        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        let rejectedFlags = UInt32(IFF_LOOPBACK | IFF_POINTOPOINT)
        var byAddress: [UInt32: LANIPv4SubnetInterface] = [:]

        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let node = current {
            defer { current = node.pointee.ifa_next }
            let flags = UInt32(node.pointee.ifa_flags)
            guard flags & requiredFlags == requiredFlags,
                  flags & rejectedFlags == 0,
                  let addrPtr = node.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  let maskPtr = node.pointee.ifa_netmask,
                  maskPtr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: node.pointee.ifa_name)
            guard isPhysicalLANInterfaceName(name) else { continue }

            let addrNet = UnsafeRawPointer(addrPtr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            let maskNet = UnsafeRawPointer(maskPtr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            let addrHost = UInt32(bigEndian: addrNet)
            let maskHost = UInt32(bigEndian: maskNet)
            guard addrHost != 0, maskHost != 0, isPrivateIPv4(hostOrder: addrHost) else { continue }

            let entry = LANIPv4SubnetInterface(name: name, addressHostOrder: addrHost, netmaskHostOrder: maskHost)
            if let existing = byAddress[addrHost] {
                if interfacePriority(entry.name) < interfacePriority(existing.name) {
                    byAddress[addrHost] = entry
                }
            } else {
                byAddress[addrHost] = entry
            }
        }

        return byAddress.values.sorted { lhs, rhs in
            let lp = interfacePriority(lhs.name)
            let rp = interfacePriority(rhs.name)
            if lp != rp { return lp < rp }
            return lhs.name < rhs.name
        }
    }

    public static func isPhysicalLANInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return !excludedInterfacePrefixes.contains { lower.hasPrefix($0) }
    }

    public static func isPrivateIPv4(_ address: String) -> Bool {
        guard let hostOrder = parseIPv4HostOrder(address) else { return false }
        return isPrivateIPv4(hostOrder: hostOrder)
    }

    public static func isPrivateIPv4(hostOrder ip: UInt32) -> Bool {
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        return false
    }

    public static func parseIPv4HostOrder(_ text: String) -> UInt32? {
        var addr = in_addr()
        guard text.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    public static func ipv4String(hostOrder: UInt32) -> String {
        var addr = in_addr(s_addr: hostOrder.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { return "" }
        return buffer.withUnsafeBufferPointer { ptr in
            ptr.baseAddress.map { String(cString: $0) } ?? ""
        }
    }

    public static func subnetSweepHosts(
        for interface: LANIPv4SubnetInterface,
        maxHosts: Int = 254
    ) -> [String] {
        guard isPrivateIPv4(hostOrder: interface.addressHostOrder),
              interface.netmaskHostOrder >= 0xFFFF_FF00,
              interface.netmaskHostOrder < 0xFFFF_FFFE else {
            return []
        }
        let network = interface.addressHostOrder & interface.netmaskHostOrder
        let broadcast = network | (~interface.netmaskHostOrder)
        guard broadcast > network + 1 else { return [] }

        var hosts: [String] = []
        hosts.reserveCapacity(min(maxHosts, Int(broadcast - network - 1)))
        var candidate = network + 1
        while candidate < broadcast && hosts.count < maxHosts {
            if candidate != interface.addressHostOrder {
                hosts.append(ipv4String(hostOrder: candidate))
            }
            candidate += 1
        }
        return hosts
    }

    public static func normalizedServerHost(
        reportedHost: String?,
        responseHost: String,
        interfaces: [LANIPv4SubnetInterface]
    ) -> String {
        let cleanResponse = NetworkHostAuthority.canonicalHost(responseHost)
        guard let rawReported = reportedHost?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawReported.isEmpty else {
            return cleanResponse
        }
        let cleanReported = NetworkHostAuthority.canonicalHost(rawReported)
        if cleanReported == "0.0.0.0" || cleanReported == "::" || cleanReported == "localhost" || cleanReported.hasPrefix("127.") {
            return cleanResponse
        }
        guard let reportedIP = parseIPv4HostOrder(cleanReported),
              let responseIP = parseIPv4HostOrder(cleanResponse) else {
            return cleanReported
        }
        if reportedIP == responseIP { return cleanReported }
        if !interfaces.isEmpty {
            let reportedOnLocalSubnet = interfaces.contains {
                ($0.addressHostOrder & $0.netmaskHostOrder) == (reportedIP & $0.netmaskHostOrder)
            }
            let responseOnLocalSubnet = interfaces.contains {
                ($0.addressHostOrder & $0.netmaskHostOrder) == (responseIP & $0.netmaskHostOrder)
            }
            if !reportedOnLocalSubnet && responseOnLocalSubnet {
                return cleanResponse
            }
        } else if (reportedIP & 0xFFF0_0000) == 0xAC10_0000 && (responseIP & 0xFFFF_0000) == 0xC0A8_0000 {
            return cleanResponse
        }
        return cleanReported
    }

    private static func interfacePriority(_ name: String) -> Int {
        if name == "en0" { return 0 }
        if name == "en1" { return 1 }
        if name.hasPrefix("en") { return 2 }
        return 3
    }
}

// MARK: - Pure Packet Parsers (Emby/Jellyfin 7359, Plex GDM 32414, SSDP/UPnP 1900)

public enum LANDiscoveryPacketParser {
    public enum MediaBrowserFlavor: String, Sendable {
        case emby
        case jellyfin
    }

    public struct MediaBrowserAnnouncement: Hashable, Sendable {
        public let serverID: String?
        public let name: String
        public let scheme: String
        public let host: String
        public let port: Int
        public let pathPrefix: String?
        public let suggestedFlavor: MediaBrowserFlavor
    }

    public struct PlexGDMAnnouncement: Hashable, Sendable {
        public let resourceIdentifier: String?
        public let name: String
        public let host: String
        public let port: Int
    }

    public struct SSDPAnnouncement: Hashable, Sendable {
        public let location: URL?
        public let responseHost: String
        public let searchTarget: String
        public let usn: String
    }

    public static let embyDiscoveryQuery = "who is EmbyServer?"
    public static let jellyfinDiscoveryQuery = "Who is JellyfinServer?"
    public static let plexGDMSearchPacket = "M-SEARCH * HTTP/1.0\r\n\r\n"

    public static func parseMediaBrowserPacket(
        _ data: Data,
        fromHost responseHost: String,
        defaultFlavor: MediaBrowserFlavor,
        interfaces: [LANIPv4SubnetInterface] = []
    ) -> MediaBrowserAnnouncement? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawAddress = json["Address"] as? String else {
            return nil
        }
        let trimmedAddress = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else { return nil }
        let urlString = trimmedAddress.contains("://") ? trimmedAddress : "http://\(trimmedAddress)"
        guard let components = URLComponents(string: urlString) else { return nil }

        let scheme = (components.scheme ?? "http").lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        let useSsl = scheme == "https"
        let port = components.port ?? (useSsl ? 8920 : 8096)
        guard (1...65535).contains(port) else { return nil }

        let host = LANSubnetTopology.normalizedServerHost(
            reportedHost: components.host,
            responseHost: responseHost,
            interfaces: interfaces
        )
        guard !host.isEmpty else { return nil }

        let rawName = (json["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let serverID = (json["Id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let flavor: MediaBrowserFlavor
        if defaultFlavor == .jellyfin {
            flavor = .jellyfin
        } else if let endpointAddr = json["EndpointAddress"], !(endpointAddr is NSNull) {
            flavor = .emby
        } else {
            flavor = defaultFlavor
        }
        let fallbackName = flavor == .jellyfin ? "Jellyfin" : "Emby"

        return MediaBrowserAnnouncement(
            serverID: serverID?.isEmpty == false ? serverID : nil,
            name: rawName.isEmpty ? fallbackName : rawName,
            scheme: scheme,
            host: host,
            port: port,
            pathPrefix: LANBonjourMetadata.normalizedPathPrefix(components.path),
            suggestedFlavor: flavor
        )
    }

    public static func parsePlexGDMPacket(
        _ rawText: String,
        fromHost responseHost: String
    ) -> PlexGDMAnnouncement? {
        let lines = rawText.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
        guard let statusLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              statusLine.hasPrefix("HTTP/1."),
              statusLine.contains("200") else {
            return nil
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { headers[key] = value }
        }
        guard let contentType = headers["content-type"]?.lowercased(),
              contentType.contains("plex/media-server") else {
            return nil
        }
        let host = NetworkHostAuthority.canonicalHost(responseHost)
        guard !host.isEmpty else { return nil }
        let port = headers["port"].flatMap(Int.init) ?? 32400
        guard (1...65535).contains(port) else { return nil }
        let name = headers["name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resourceID = headers["resource-identifier"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        return PlexGDMAnnouncement(
            resourceIdentifier: resourceID?.isEmpty == false ? resourceID : nil,
            name: name.isEmpty ? "Plex" : name,
            host: host,
            port: port
        )
    }

    public static func parseSSDPPacket(
        _ rawText: String,
        fromHost responseHost: String
    ) -> SSDPAnnouncement? {
        let lines = rawText.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
        guard let firstLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              firstLine.contains("200 OK") || firstLine.hasPrefix("NOTIFY ") else {
            return nil
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { headers[key] = value }
        }
        let location = headers["location"].flatMap(URL.init(string:))
        let st = headers["st"] ?? headers["nt"] ?? ""
        let usn = headers["usn"] ?? ""
        return SSDPAnnouncement(
            location: location,
            responseHost: NetworkHostAuthority.canonicalHost(responseHost),
            searchTarget: st,
            usn: usn
        )
    }

    public static func parseUPnPMediaServerDescription(
        _ xmlBody: String,
        location: URL,
        fallbackHost: String
    ) -> LANDiscoveredService? {
        let lower = xmlBody.lowercased()
        guard lower.contains("urn:schemas-upnp-org:device:mediaserver:")
                || lower.contains("urn:schemas-upnp-org:service:contentdirectory:") else {
            return nil
        }
        let friendlyName = extractFirstXMLTag("friendlyName", in: xmlBody) ?? "UPnP Media Server"
        let host = NetworkHostAuthority.canonicalHost(location.host ?? fallbackHost)
        guard !host.isEmpty else { return nil }
        let useSsl = location.scheme?.lowercased() == "https"
        let port = location.port ?? (useSsl ? 443 : 80)

        return LANDiscoveredService(
            name: friendlyName,
            host: host,
            port: port,
            sourceType: .upnp,
            serviceType: "ssdp:upnp",
            useSsl: useSsl
        )
    }

    private static func extractFirstXMLTag(_ tag: String, in xml: String) -> String? {
        let pattern = "<\(tag)[^>]*>([^<]+)</\(tag)>"
        guard let range = xml.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let matched = String(xml[range])
        guard let closeBracket = matched.firstIndex(of: ">"),
              let endTag = matched.range(of: "</", options: .backwards),
              closeBracket < endTag.lowerBound else {
            return nil
        }
        let rawValue = String(matched[matched.index(after: closeBracket)..<endTag.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decoded = decodeXMLEntities(rawValue)
        return decoded.isEmpty ? nil : decoded
    }

    private static func decodeXMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}

// MARK: - UDP Broadcast & Multicast LAN Scanner

public enum LANBroadcastScanner {
    public struct ScanSnapshot: Sendable {
        public var mediaBrowserAnnouncements: [LANDiscoveryPacketParser.MediaBrowserAnnouncement] = []
        public var plexAnnouncements: [LANDiscoveryPacketParser.PlexGDMAnnouncement] = []
        public var ssdpAnnouncements: [LANDiscoveryPacketParser.SSDPAnnouncement] = []
        public var observedHosts: Set<String> = []

        public init() {}
    }

    private static let ssdpSearchTargets = [
        "urn:schemas-upnp-org:device:MediaServer:1",
        "urn:schemas-upnp-org:service:ContentDirectory:1",
        "upnp:rootdevice"
    ]

    public static func scanAll(timeout: TimeInterval = 1.4) async -> ScanSnapshot {
        let lanInterfaces = LANSubnetTopology.activeLANInterfaces()
        let multicastInterfaces = SSDPNetworkInterfaces.discoveryCandidates()
        return await Task.detached(priority: .utility) {
            runBlockingScan(
                lanInterfaces: lanInterfaces,
                multicastInterfaces: multicastInterfaces,
                timeout: timeout
            )
        }.value
    }

    private struct TrackedSocket {
        enum Kind { case emby, jellyfin, plex, ssdp }
        let fd: Int32
        let kind: Kind
    }

    private static func runBlockingScan(
        lanInterfaces: [LANIPv4SubnetInterface],
        multicastInterfaces: [SSDPIPv4Interface],
        timeout: TimeInterval
    ) -> ScanSnapshot {
        var snapshot = ScanSnapshot()
        let localAddresses = Set(lanInterfaces.map(\.addressString))
        var sockets: [TrackedSocket] = []
        defer { for sock in sockets { Darwin.close(sock.fd) } }

        let broadcastTargets: [String] = {
            var targets = lanInterfaces.map(\.broadcastString).filter { !$0.isEmpty }
            targets.append("255.255.255.255")
            var unique: [String] = []
            var seen: Set<String> = []
            for t in targets where seen.insert(t).inserted { unique.append(t) }
            return unique
        }()

        if let embyFD = makeUDPSocket(enableBroadcast: true, multicastInterface: nil) {
            sockets.append(TrackedSocket(fd: embyFD, kind: .emby))
            for host in broadcastTargets {
                sendUDP(fd: embyFD, payload: LANDiscoveryPacketParser.embyDiscoveryQuery, host: host, port: 7359)
            }
        }
        if let jellyfinFD = makeUDPSocket(enableBroadcast: true, multicastInterface: nil) {
            sockets.append(TrackedSocket(fd: jellyfinFD, kind: .jellyfin))
            for host in broadcastTargets {
                sendUDP(fd: jellyfinFD, payload: LANDiscoveryPacketParser.jellyfinDiscoveryQuery, host: host, port: 7359)
            }
        }

        for iface in multicastInterfaces {
            if let plexFD = makeUDPSocket(enableBroadcast: true, multicastInterface: iface) {
                sockets.append(TrackedSocket(fd: plexFD, kind: .plex))
                sendUDP(fd: plexFD, payload: LANDiscoveryPacketParser.plexGDMSearchPacket, host: "239.0.0.250", port: 32414)
                for host in broadcastTargets {
                    sendUDP(fd: plexFD, payload: LANDiscoveryPacketParser.plexGDMSearchPacket, host: host, port: 32414)
                }
            }
            if let ssdpFD = makeUDPSocket(enableBroadcast: false, multicastInterface: iface) {
                sockets.append(TrackedSocket(fd: ssdpFD, kind: .ssdp))
                for st in ssdpSearchTargets {
                    let packet = [
                        "M-SEARCH * HTTP/1.1",
                        "HOST: 239.255.255.250:1900",
                        "MAN: \"ssdp:discover\"",
                        "MX: 1",
                        "ST: \(st)",
                        "USER-AGENT: Primuse/1.0 UPnP/1.1",
                        "",
                        ""
                    ].joined(separator: "\r\n")
                    sendUDP(fd: ssdpFD, payload: packet, host: "239.255.255.250", port: 1900)
                }
            }
        }

        guard !sockets.isEmpty else { return snapshot }

        var seenMediaBrowser: Set<LANDiscoveryPacketParser.MediaBrowserAnnouncement> = []
        var seenPlex: Set<LANDiscoveryPacketParser.PlexGDMAnnouncement> = []
        var seenSSDPKeys: Set<String> = []

        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }

            var pollFDs = sockets.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let sliceMs = Int32(min(150, max(15, Int(remaining * 1000))))
            let ready = poll(&pollFDs, nfds_t(pollFDs.count), sliceMs)
            if ready <= 0 { continue }

            for (idx, pfd) in pollFDs.enumerated() where (pfd.revents & Int16(POLLIN)) != 0 {
                let tracked = sockets[idx]
                drainSocket(tracked.fd) { data, senderHost in
                    if !localAddresses.contains(senderHost), LANSubnetTopology.isPrivateIPv4(senderHost) {
                        snapshot.observedHosts.insert(senderHost)
                    }
                    switch tracked.kind {
                    case .emby, .jellyfin:
                        let flavor: LANDiscoveryPacketParser.MediaBrowserFlavor = tracked.kind == .jellyfin ? .jellyfin : .emby
                        if let parsed = LANDiscoveryPacketParser.parseMediaBrowserPacket(
                            data, fromHost: senderHost, defaultFlavor: flavor, interfaces: lanInterfaces
                        ), seenMediaBrowser.insert(parsed).inserted {
                            snapshot.mediaBrowserAnnouncements.append(parsed)
                            if LANSubnetTopology.isPrivateIPv4(parsed.host), !localAddresses.contains(parsed.host) {
                                snapshot.observedHosts.insert(parsed.host)
                            }
                        }
                    case .plex:
                        let text = String(decoding: data, as: UTF8.self)
                        if let parsed = LANDiscoveryPacketParser.parsePlexGDMPacket(text, fromHost: senderHost),
                           seenPlex.insert(parsed).inserted {
                            snapshot.plexAnnouncements.append(parsed)
                        }
                    case .ssdp:
                        let text = String(decoding: data, as: UTF8.self)
                        if let parsed = LANDiscoveryPacketParser.parseSSDPPacket(text, fromHost: senderHost) {
                            let dedupKey = "\(parsed.location?.absoluteString ?? senderHost)|\(parsed.usn)"
                            if seenSSDPKeys.insert(dedupKey).inserted {
                                snapshot.ssdpAnnouncements.append(parsed)
                            }
                        }
                    }
                }
            }
        }
        return snapshot
    }

    private static func makeUDPSocket(enableBroadcast: Bool, multicastInterface: SSDPIPv4Interface?) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if enableBroadcast {
            _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        if let iface = multicastInterface, iface.address != INADDR_ANY {
            var addr = in_addr(s_addr: iface.address)
            _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &addr, socklen_t(MemoryLayout<in_addr>.size))
        }
        var ttl: UInt8 = 2
        _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bindRC = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func sendUDP(fd: Int32, payload: String, host: String, port: UInt16) {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &target.sin_addr) }) == 1 else { return }

        payload.withCString { ptr in
            let len = strlen(ptr)
            _ = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(fd, ptr, len, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func drainSocket(_ fd: Int32, onPacket: (Data, String) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &sender) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(fd, base, rawBuf.count, 0, $0, &senderLen)
                    }
                }
            }
            guard count > 0 else { break }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = sender.sin_addr
            guard inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(ipBuf.count)) != nil else { continue }
            let host = ipBuf.withUnsafeBufferPointer { ptr in
                ptr.baseAddress.map { String(cString: $0) } ?? ""
            }
            guard !host.isEmpty else { continue }
            onPacket(Data(buffer.prefix(count)), host)
        }
    }
}
