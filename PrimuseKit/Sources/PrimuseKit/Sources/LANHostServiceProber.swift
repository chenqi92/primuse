import Foundation
import Network

// MARK: - Credential-Free HTTP Fingerprint Classifier & Active Host Prober (Primuse)

public struct LANHostServiceProber: Sendable {
    public typealias HTTPLoader = SourceEndpointResolver.Loader
    public typealias TCPProber = @Sendable (_ host: String, _ port: Int, _ timeout: TimeInterval) async -> Bool

    private let loader: HTTPLoader
    private let tcpProber: TCPProber
    private let httpTimeout: TimeInterval

    /// High-value music & audiobook server ports checked during light `/24` subnet sweeps when a host
    /// emits neither mDNS nor UDP broadcast responses (e.g. Navidrome / Audiobookshelf / OpenList in Docker).
    public static let subnetSweepPorts: [Int] = [4533, 4040, 4747, 13378, 5244, 8096]
    private static let commonWebDAVSubpaths = ["/dav", "/webdav", "/remote.php/webdav"]

    public init(
        loader: @escaping HTTPLoader,
        tcpProber: @escaping TCPProber = Self.defaultTCPProbe,
        httpTimeout: TimeInterval = 1.6
    ) {
        self.loader = loader
        self.tcpProber = tcpProber
        self.httpTimeout = httpTimeout
    }

    // MARK: Classification of Known Public Responses

    public static func classifyMediaBrowserPublicInfo(
        _ response: SourceServiceFingerprint.ProbeResponse,
        fallbackFlavor: LANDiscoveryPacketParser.MediaBrowserFlavor = .emby
    ) -> (type: MusicSourceType, serverName: String?)? {
        guard SourceServiceFingerprint.evaluate(response, sourceType: .emby) == .confirmed else {
            return nil
        }
        let data = Data(response.bodyPrefix.utf8)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let product = (json?["ProductName"] as? String)?.lowercased() ?? ""
        let rawName = (json?["ServerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let serverName = (rawName?.isEmpty == false) ? rawName : nil

        if product.contains("jellyfin") { return (.jellyfin, serverName) }
        if product.contains("emby") { return (.emby, serverName) }
        if response.bodyPrefix.lowercased().contains("jellyfin") {
            return (.jellyfin, serverName)
        }
        return (fallbackFlavor == .jellyfin ? .jellyfin : .emby, serverName)
    }

    /// Distinguishes Navidrome, Gonic, Airsonic, ZSpace, and generic Subsonic from the credential-free
    /// `/rest/ping.view?f=json` envelope (`{"subsonic-response":{"status":"failed","type":"navidrome",...}}`).
    public static func classifySubsonicPingResponse(
        _ response: SourceServiceFingerprint.ProbeResponse,
        port: Int
    ) -> MusicSourceType? {
        guard SourceServiceFingerprint.evaluate(response, sourceType: .subsonic) == .confirmed else {
            return nil
        }
        if let data = response.bodyPrefix.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let envelope = root["subsonic-response"] as? [String: Any],
           let serverType = (envelope["type"] as? String)?.lowercased() {
            if serverType.contains("navidrome") { return .navidrome }
            if serverType.contains("gonic") { return .gonic }
            if serverType.contains("airsonic") { return .airsonic }
            if serverType.contains("zspace") || serverType.contains("zmusic") { return .zspace }
        }
        let lower = response.bodyPrefix.lowercased()
        if lower.contains("\"navidrome\"") { return .navidrome }
        if lower.contains("\"gonic\"") { return .gonic }
        if lower.contains("\"airsonic") { return .airsonic }

        switch port {
        case 4533: return .navidrome
        case 4747: return .gonic
        case 8025: return .zspace
        default: return .subsonic
        }
    }

    public static func matchesFeiniuMusicFrontend(_ response: SourceServiceFingerprint.ProbeResponse) -> Bool {
        guard response.statusCode == 200 else { return false }
        let body = response.bodyPrefix
        let lower = body.lowercased()
        return body.contains("\u{98DE}\u{725B}\u{97F3}\u{4E50}")
            || lower.contains("trim.music")
            || lower.contains("/music/assets/")
            || lower.contains("fn-music")
    }

    public static func extractOpenListSiteTitle(_ bodyPrefix: String) -> String? {
        guard let data = bodyPrefix.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let settings = json["data"] as? [String: Any],
              let title = (settings["site_title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return nil
        }
        return title
    }

    public static func extractPlexFriendlyName(_ bodyPrefix: String) -> String? {
        if let data = bodyPrefix.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let container = (json["MediaContainer"] as? [String: Any]) ?? json
            if let name = (container["friendlyName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                return name
            }
        }
        if let range = bodyPrefix.range(of: #"friendlyName\s*=\s*"([^"]+)""#, options: .regularExpression) {
            let match = String(bodyPrefix[range])
            if let firstQuote = match.firstIndex(of: "\""),
               let lastQuote = match.lastIndex(of: "\""),
               firstQuote < lastQuote {
                let value = String(match[match.index(after: firstQuote)..<lastQuote])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    // MARK: Endpoint & Host Probing

    public func refineMediaBrowserAnnouncement(
        _ announcement: LANDiscoveryPacketParser.MediaBrowserAnnouncement
    ) async -> LANDiscoveredService {
        let useSsl = announcement.scheme == "https"
        if let url = makeProbeURL(
            host: announcement.host,
            port: announcement.port,
            useSsl: useSsl,
            pathPrefix: announcement.pathPrefix,
            endpointPath: "/System/Info/Public"
        ),
           let response = try? await loadGET(url),
           let classified = Self.classifyMediaBrowserPublicInfo(
               response,
               fallbackFlavor: announcement.suggestedFlavor
           ) {
            return LANDiscoveredService(
                name: classified.serverName ?? announcement.name,
                host: announcement.host,
                port: announcement.port,
                sourceType: classified.type,
                serviceType: "udp:7359",
                useSsl: useSsl,
                pathPrefix: announcement.pathPrefix
            )
        }
        return LANDiscoveredService(
            name: announcement.name,
            host: announcement.host,
            port: announcement.port,
            sourceType: announcement.suggestedFlavor == .jellyfin ? .jellyfin : .emby,
            serviceType: "udp:7359",
            useSsl: useSsl,
            pathPrefix: announcement.pathPrefix
        )
    }

    public func resolveUPnPMediaServer(
        _ announcement: LANDiscoveryPacketParser.SSDPAnnouncement,
        localInterfaceHosts: Set<String>
    ) async -> LANDiscoveredService? {
        guard let location = announcement.location,
              SSDPLocationPolicy.isUsable(
                  location: location,
                  responseHost: announcement.responseHost,
                  localInterfaceHosts: localInterfaceHosts
              ) else {
            return nil
        }
        let probe = SourceEndpointResolver.Probe(
            url: location,
            method: "GET",
            timeout: httpTimeout,
            maximumBodyBytes: 32_768
        )
        guard let response = try? await loader(probe),
              (200..<300).contains(response.statusCode) else {
            return nil
        }
        return LANDiscoveryPacketParser.parseUPnPMediaServerDescription(
            response.bodyPrefix,
            location: location,
            fallbackHost: announcement.responseHost
        )
    }

    /// Checks whether a discovered Synology DSM endpoint also runs an enabled Audio Station package.
    public func probeSynologyAudioStationIfEnabled(
        host: String,
        port: Int,
        useSsl: Bool,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let req = SourceServiceFingerprint.probeRequest(for: .synologyAudioStation),
              let url = makeProbeURL(
                  host: host, port: port, useSsl: useSsl,
                  pathPrefix: nil, endpointPath: req.path, queryItems: req.queryItems
              ),
              let response = try? await loadGET(url),
              SourceServiceFingerprint.evaluate(response, sourceType: .synologyAudioStation) == .confirmed else {
            return nil
        }
        let baseName = nonEmpty(fallbackName) ?? "Synology"
        let displayName = baseName.lowercased().contains("audio")
            ? baseName
            : "\(baseName) Audio Station"
        return LANDiscoveredService(
            name: displayName,
            host: host,
            port: port,
            sourceType: .synologyAudioStation,
            serviceType: serviceType,
            useSsl: useSsl
        )
    }

    public func verifyBonjourHTTPService(
        name: String,
        host: String,
        port: Int,
        useSsl: Bool,
        serviceType: String,
        txtPathPrefix: String?
    ) async -> [LANDiscoveredService] {
        let lowerName = name.lowercased()

        if [4533, 4040, 4747, 8025].contains(port)
            || lowerName.contains("navidrome") || lowerName.contains("subsonic")
            || lowerName.contains("airsonic") || lowerName.contains("gonic") {
            if let sub = await probeSubsonicFamily(
                host: host, port: port, useSsl: useSsl, pathPrefix: txtPathPrefix,
                fallbackName: name, serviceType: serviceType
            ) { return [sub] }
        }
        if port == 13378 || lowerName.contains("audiobookshelf") {
            if let abs = await probeAudiobookshelf(
                host: host, port: port, useSsl: useSsl, pathPrefix: txtPathPrefix,
                fallbackName: name, serviceType: serviceType
            ) { return [abs] }
        }
        if port == 3000 || lowerName.contains("ting") {
            if let ting = await probeTingReader(
                host: host, port: port, useSsl: useSsl,
                fallbackName: name, serviceType: serviceType
            ) { return [ting] }
        }
        if port == 8096 || port == 8920 || lowerName.contains("emby") || lowerName.contains("jellyfin") {
            if let svc = await probeMediaBrowser(
                host: host, port: port, useSsl: useSsl, pathPrefix: txtPathPrefix,
                fallbackName: name, serviceType: serviceType
            ) { return [svc] }
        }
        if port == 32400 || lowerName.contains("plex") {
            if let svc = await probePlex(
                host: host, port: port, useSsl: useSsl, fallbackName: name, serviceType: serviceType
            ) { return [svc] }
        }
        if port == 5244 || port == 5245 || lowerName.contains("openlist") || lowerName.contains("alist") {
            if let svc = await probeOpenList(
                host: host, port: port, useSsl: useSsl, pathPrefix: txtPathPrefix,
                fallbackName: name, serviceType: serviceType
            ) { return [svc] }
        }
        if port == 5666 || port == 5667 || lowerName.contains("fnos")
            || lowerName.contains("fnmusic") || lowerName.contains("trim.music") || lowerName.contains("\u{98DE}\u{725B}") {
            if let svc = await probeFnMusic(
                host: host, port: port, useSsl: useSsl, fallbackName: name, serviceType: serviceType
            ) { return [svc] }
        }
        if port == 5000 || port == 5001 || lowerName.contains("synology") || lowerName.contains("diskstation") {
            let syno = await probeSynologySuite(
                host: host, port: port, useSsl: useSsl, fallbackName: name, serviceType: serviceType
            )
            if !syno.isEmpty { return syno }
        }
        if port == 8080 || lowerName.contains("qnap") {
            if let svc = await probeQNAP(
                host: host, port: port, useSsl: useSsl, fallbackName: name, serviceType: serviceType
            ) { return [svc] }
        }

        if let webdav = await probeConfirmedWebDAV(
            host: host, port: port, useSsl: useSsl, txtPathPrefix: txtPathPrefix,
            fallbackName: name, serviceType: serviceType
        ) {
            return [webdav]
        }
        return []
    }

    /// Probes all Primuse-supported self-hosted music, audiobook, and media services on an active LAN IP.
    public func probeActiveHost(_ host: String, preferredName: String? = nil) async -> [LANDiscoveredService] {
        let cleanHost = NetworkHostAuthority.canonicalHost(host)
        guard !cleanHost.isEmpty, !Task.isCancelled else { return [] }

        return await withTaskGroup(of: [LANDiscoveredService].self) { group in
            // Subsonic / OpenSubsonic family: Navidrome (4533), Subsonic/Airsonic (4040), Gonic (4747), ZSpace (8025)
            for subPort in [4533, 4040, 4747, 8025] {
                group.addTask {
                    if let svc = await self.probeSubsonicFamily(
                        host: cleanHost, port: subPort, useSsl: false, pathPrefix: nil,
                        fallbackName: nil, serviceType: "probe:http"
                    ) { return [svc] }
                    return []
                }
            }
            group.addTask {
                if let svc = await self.probeAudiobookshelf(
                    host: cleanHost, port: 13378, useSsl: false, pathPrefix: nil,
                    fallbackName: nil, serviceType: "probe:http"
                ) { return [svc] }
                return []
            }
            group.addTask {
                if let svc = await self.probeTingReader(
                    host: cleanHost, port: 3000, useSsl: false,
                    fallbackName: nil, serviceType: "probe:http"
                ) { return [svc] }
                return []
            }
            group.addTask {
                if let svc = await self.probeMediaBrowser(
                    host: cleanHost, port: 8096, useSsl: false, pathPrefix: nil,
                    fallbackName: preferredName, serviceType: "probe:http"
                ) { return [svc] }
                return []
            }
            group.addTask {
                if let svc = await self.probeMediaBrowser(
                    host: cleanHost, port: 8920, useSsl: true, pathPrefix: nil,
                    fallbackName: preferredName, serviceType: "probe:https"
                ) { return [svc] }
                return []
            }
            group.addTask {
                if let svc = await self.probePlex(
                    host: cleanHost, port: 32400, useSsl: false,
                    fallbackName: preferredName, serviceType: "probe:http"
                ) { return [svc] }
                return []
            }
            group.addTask {
                if let httpFn = await self.probeFnMusic(
                    host: cleanHost, port: 5666, useSsl: false,
                    fallbackName: preferredName, serviceType: "probe:http"
                ) { return [httpFn] }
                if let httpsFn = await self.probeFnMusic(
                    host: cleanHost, port: 5667, useSsl: true,
                    fallbackName: preferredName, serviceType: "probe:https"
                ) { return [httpsFn] }
                return []
            }
            group.addTask {
                if let httpOpenList = await self.probeOpenList(
                    host: cleanHost, port: 5244, useSsl: false, pathPrefix: nil,
                    fallbackName: preferredName, serviceType: "probe:http"
                ) { return [httpOpenList] }
                if let httpsOpenList = await self.probeOpenList(
                    host: cleanHost, port: 5245, useSsl: true, pathPrefix: nil,
                    fallbackName: preferredName, serviceType: "probe:https"
                ) { return [httpsOpenList] }
                return []
            }
            group.addTask {
                let httpsSyno = await self.probeSynologySuite(
                    host: cleanHost, port: 5001, useSsl: true,
                    fallbackName: preferredName, serviceType: "probe:https"
                )
                if !httpsSyno.isEmpty { return httpsSyno }
                return await self.probeSynologySuite(
                    host: cleanHost, port: 5000, useSsl: false,
                    fallbackName: preferredName, serviceType: "probe:http"
                )
            }

            var services: [LANDiscoveredService] = []
            for await batch in group {
                services.append(contentsOf: batch)
            }
            return services
        }
    }

    public func sweepSubnetHosts(
        _ hosts: [String],
        skipping alreadyProbed: Set<String>,
        ports: [Int] = Self.subnetSweepPorts,
        maxConcurrency: Int = 16,
        tcpTimeout: TimeInterval = 0.22,
        onDiscovered: @Sendable @escaping ([LANDiscoveredService]) async -> Void
    ) async {
        let candidates = hosts.filter { !alreadyProbed.contains($0) }
        guard !candidates.isEmpty, !ports.isEmpty else { return }

        let limit = max(1, min(maxConcurrency, 24))
        var iterator = candidates.makeIterator()

        await withTaskGroup(of: (String, Bool).self) { group in
            for _ in 0..<limit {
                guard !Task.isCancelled, let nextHost = iterator.next() else { break }
                group.addTask {
                    let alive = await self.hasAnyOpenPort(host: nextHost, ports: ports, timeout: tcpTimeout)
                    return (nextHost, alive)
                }
            }

            while let (host, alive) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if alive {
                    let found = await self.probeActiveHost(host)
                    if !found.isEmpty {
                        await onDiscovered(found)
                    }
                }
                if !Task.isCancelled, let nextHost = iterator.next() {
                    group.addTask {
                        let nextAlive = await self.hasAnyOpenPort(host: nextHost, ports: ports, timeout: tcpTimeout)
                        return (nextHost, nextAlive)
                    }
                }
            }
        }
    }

    private func hasAnyOpenPort(host: String, ports: [Int], timeout: TimeInterval) async -> Bool {
        for port in ports {
            if Task.isCancelled { return false }
            if await tcpProber(host, port, timeout) { return true }
        }
        return false
    }

    // MARK: Individual Protocol Fingerprints

    private func loadGET(_ url: URL) async throws -> SourceServiceFingerprint.ProbeResponse {
        try await loader(
            SourceEndpointResolver.Probe(
                url: url,
                method: "GET",
                timeout: httpTimeout,
                maximumBodyBytes: SourceServiceFingerprint.maximumInspectedBodyBytes
            )
        )
    }

    private func probeSubsonicFamily(
        host: String,
        port: Int,
        useSsl: Bool,
        pathPrefix: String?,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let req = SourceServiceFingerprint.probeRequest(for: .navidrome),
              let url = makeProbeURL(
                  host: host, port: port, useSsl: useSsl,
                  pathPrefix: pathPrefix, endpointPath: req.path, queryItems: req.queryItems
              ),
              let response = try? await loadGET(url),
              let subType = Self.classifySubsonicPingResponse(response, port: port) else {
            return nil
        }
        return LANDiscoveredService(
            name: nonEmpty(fallbackName) ?? subType.displayName,
            host: host, port: port,
            sourceType: subType, serviceType: serviceType,
            useSsl: useSsl, pathPrefix: pathPrefix
        )
    }

    private func probeAudiobookshelf(
        host: String,
        port: Int,
        useSsl: Bool,
        pathPrefix: String?,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: pathPrefix, endpointPath: "/status"
        ),
              let response = try? await loadGET(url),
              SourceServiceFingerprint.evaluate(response, sourceType: .audiobookshelf) == .confirmed else {
            return nil
        }
        return LANDiscoveredService(
            name: nonEmpty(fallbackName) ?? "Audiobookshelf",
            host: host, port: port,
            sourceType: .audiobookshelf, serviceType: serviceType,
            useSsl: useSsl, pathPrefix: pathPrefix
        )
    }

    private func probeTingReader(
        host: String,
        port: Int,
        useSsl: Bool,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: nil, endpointPath: "/api/stats"
        ),
              let response = try? await loadGET(url),
              SourceServiceFingerprint.evaluate(response, sourceType: .tingReader) == .confirmed else {
            return nil
        }
        return LANDiscoveredService(
            name: nonEmpty(fallbackName) ?? "Ting Reader",
            host: host, port: port,
            sourceType: .tingReader, serviceType: serviceType,
            useSsl: useSsl
        )
    }

    private func probeFnMusic(
        host: String,
        port: Int,
        useSsl: Bool,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: nil, endpointPath: "/music/"
        ),
              let response = try? await loadGET(url),
              Self.matchesFeiniuMusicFrontend(response) else {
            return nil
        }
        return LANDiscoveredService(
            name: nonEmpty(fallbackName) ?? MusicSourceType.fnMusic.displayName,
            host: host, port: port,
            sourceType: .fnMusic, serviceType: serviceType,
            useSsl: useSsl
        )
    }

    private func probeMediaBrowser(
        host: String,
        port: Int,
        useSsl: Bool,
        pathPrefix: String?,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: pathPrefix, endpointPath: "/System/Info/Public"
        ),
              let response = try? await loadGET(url),
              let classified = Self.classifyMediaBrowserPublicInfo(response) else {
            return nil
        }
        let resolvedName = classified.serverName ?? nonEmpty(fallbackName) ?? classified.type.displayName
        return LANDiscoveredService(
            name: resolvedName, host: host, port: port,
            sourceType: classified.type, serviceType: serviceType,
            useSsl: useSsl, pathPrefix: pathPrefix
        )
    }

    private func probePlex(
        host: String,
        port: Int,
        useSsl: Bool,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: nil, endpointPath: "/identity"
        ),
              let response = try? await loadGET(url),
              SourceServiceFingerprint.evaluate(response, sourceType: .plex) == .confirmed else {
            return nil
        }
        let name = Self.extractPlexFriendlyName(response.bodyPrefix) ?? nonEmpty(fallbackName) ?? "Plex"
        return LANDiscoveredService(
            name: name, host: host, port: port,
            sourceType: .plex, serviceType: serviceType, useSsl: useSsl
        )
    }

    private func probeOpenList(
        host: String,
        port: Int,
        useSsl: Bool,
        pathPrefix: String?,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: pathPrefix, endpointPath: "/api/public/settings"
        ),
              let response = try? await loadGET(url),
              SourceServiceFingerprint.evaluate(response, sourceType: .openList) == .confirmed else {
            return nil
        }
        let title = Self.extractOpenListSiteTitle(response.bodyPrefix) ?? nonEmpty(fallbackName) ?? "OpenList"
        return LANDiscoveredService(
            name: title, host: host, port: port,
            sourceType: .openList, serviceType: serviceType,
            useSsl: useSsl, pathPrefix: pathPrefix
        )
    }

    /// Probes both Synology DSM (`SYNO.API.Auth`) and Audio Station (`SYNO.AudioStation.Info`)
    /// in a single round-trip so an Audio Station-enabled NAS presents both connection options.
    private func probeSynologySuite(
        host: String,
        port: Int,
        useSsl: Bool,
        fallbackName: String?,
        serviceType: String
    ) async -> [LANDiscoveredService] {
        let queryItems = [
            URLQueryItem(name: "api", value: "SYNO.API.Info"),
            URLQueryItem(name: "version", value: "1"),
            URLQueryItem(name: "method", value: "query"),
            URLQueryItem(name: "query", value: "SYNO.API.Auth,SYNO.AudioStation.Info")
        ]
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: nil, endpointPath: "/webapi/query.cgi", queryItems: queryItems
        ),
              let response = try? await loadGET(url) else {
            return []
        }
        var items: [LANDiscoveredService] = []
        let baseName = nonEmpty(fallbackName) ?? "Synology"
        if SourceServiceFingerprint.evaluate(response, sourceType: .synology) == .confirmed {
            items.append(LANDiscoveredService(
                name: baseName, host: host, port: port,
                sourceType: .synology, serviceType: serviceType, useSsl: useSsl
            ))
        }
        if SourceServiceFingerprint.evaluate(response, sourceType: .synologyAudioStation) == .confirmed {
            let audioName = baseName.lowercased().contains("audio") ? baseName : "\(baseName) Audio Station"
            items.append(LANDiscoveredService(
                name: audioName, host: host, port: port,
                sourceType: .synologyAudioStation, serviceType: serviceType, useSsl: useSsl
            ))
        }
        return items
    }

    private func probeQNAP(
        host: String,
        port: Int,
        useSsl: Bool,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        guard let url = makeProbeURL(
            host: host, port: port, useSsl: useSsl,
            pathPrefix: nil, endpointPath: "/cgi-bin/authLogin.cgi"
        ),
              let response = try? await loadGET(url),
              response.statusCode == 200,
              response.bodyPrefix.contains("QDocRoot") else {
            return nil
        }
        return LANDiscoveredService(
            name: nonEmpty(fallbackName) ?? "QNAP",
            host: host, port: port,
            sourceType: .qnap, serviceType: serviceType, useSsl: useSsl
        )
    }

    private func probeConfirmedWebDAV(
        host: String,
        port: Int,
        useSsl: Bool,
        txtPathPrefix: String?,
        fallbackName: String?,
        serviceType: String
    ) async -> LANDiscoveredService? {
        var candidatePaths: [String?] = [txtPathPrefix]
        if txtPathPrefix != nil { candidatePaths.append(nil) }
        let base = LANBonjourMetadata.normalizedPathPrefix(txtPathPrefix) ?? ""
        if !Self.commonWebDAVSubpaths.contains(where: { base.lowercased().hasSuffix($0) }) {
            for sub in Self.commonWebDAVSubpaths { candidatePaths.append(base + sub) }
        }
        for candidatePath in candidatePaths {
            guard let url = makeProbeURL(
                host: host, port: port, useSsl: useSsl,
                pathPrefix: candidatePath, endpointPath: "/"
            ) else { continue }
            let probe = SourceEndpointResolver.Probe(
                url: url,
                method: "OPTIONS",
                timeout: httpTimeout,
                maximumBodyBytes: SourceServiceFingerprint.maximumInspectedBodyBytes
            )
            if let response = try? await loader(probe),
               SourceServiceFingerprint.evaluate(response, sourceType: .webdav) == .confirmed {
                return LANDiscoveredService(
                    name: nonEmpty(fallbackName) ?? "WebDAV",
                    host: host, port: port,
                    sourceType: .webdav, serviceType: serviceType,
                    useSsl: useSsl, pathPrefix: candidatePath
                )
            }
        }
        return nil
    }

    private func makeProbeURL(
        host: String,
        port: Int,
        useSsl: Bool,
        pathPrefix: String?,
        endpointPath: String,
        queryItems: [URLQueryItem] = []
    ) -> URL? {
        let prefix = LANBonjourMetadata.normalizedPathPrefix(pathPrefix) ?? ""
        let cleanEndpoint = endpointPath.hasPrefix("/") ? endpointPath : "/\(endpointPath)"
        let combinedPath = cleanEndpoint == "/" ? (prefix.isEmpty ? "/" : prefix) : (prefix + cleanEndpoint)
        guard let base = NetworkHostAuthority.baseURL(
            address: host,
            defaultScheme: useSsl ? "https" : "http",
            port: port,
            path: combinedPath
        ) else { return nil }
        guard !queryItems.isEmpty,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.queryItems = queryItems
        return components.url
    }

    private func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public static func defaultTCPProbe(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = TCPProbeGate(connection: connection, continuation: continuation)
                let queue = DispatchQueue(label: "com.primuse.lan-tcp-probe", qos: .utility)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: gate.finish(true)
                    case .failed, .cancelled: gate.finish(false)
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) { gate.finish(false) }
            }
        } onCancel: {
            connection.cancel()
        }
    }
}

private final class TCPProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private let connection: NWConnection
    private var continuation: CheckedContinuation<Bool, Never>?

    init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func finish(_ value: Bool) {
        let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        guard let cont else { return }
        connection.cancel()
        cont.resume(returning: value)
    }
}
