import Foundation

/// Palveni Connect 控制端的地址:设置里填的,或者 Info.plist 带的默认值(`PrimusePalveniConnectURL`)。
///
/// `ConnectClient` 只接受 https,回环地址上的 http 除外(本机调试用)。没写协议时按 https,
/// 这样 xcconfig 里只写主机名也行(那里「//」后面算注释)。
public enum PalveniConnectServerAddress {
    public enum Issue: Error, Equatable, Sendable {
        case empty
        /// 不是一个带主机名的地址,或者带了用户名、查询串之类控制端用不上的部分。
        case invalid
        /// 非回环地址上的 http。
        case insecure
    }

    /// 去掉首尾空白和末尾的斜杠,协议与主机名小写;端口和路径原样保留。
    public static func normalized(_ raw: String) -> Result<String, Issue> {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            return .failure(.invalid)
        }
        switch scheme {
        case "https":
            break
        case "http":
            guard SourceAddressFormPolicy.hostClass(ofHost: host) == .loopback else { return .failure(.insecure) }
        default:
            return .failure(.invalid)
        }
        components.scheme = scheme
        if host != host.lowercased() { components.host = host.lowercased() }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path
        guard let normalized = components.string else { return .failure(.invalid) }
        return .success(normalized)
    }

    /// 能用就给规范后的地址,空的或不能用时为 nil。
    public static func normalizedOrNil(_ raw: String?) -> String? {
        guard let raw, case .success(let value) = normalized(raw) else { return nil }
        return value
    }

    /// 两个地址指向同一个控制端:规范后相同。有一个不能用时不算。
    public static func isSameServer(_ lhs: String, _ rhs: String) -> Bool {
        guard let lhs = normalizedOrNil(lhs), let rhs = normalizedOrNil(rhs) else { return false }
        return lhs == rhs
    }

    /// 同一个控制端的备用入口:主地址连不上时客户端按顺序换用。`raw` 是空格或逗号隔开的一串地址
    /// (xcconfig 里的写法同主地址),逐个规范;不能用的、和主地址相同的、重复的都去掉。
    public static func alternates(_ raw: String?, primary: String) -> [String] {
        guard let raw else { return [] }
        let primary = normalizedOrNil(primary)
        var result: [String] = []
        for part in raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            guard let address = normalizedOrNil(String(part)),
                  address != primary,
                  !result.contains(address) else { continue }
            result.append(address)
        }
        return result
    }
}

/// 节点上的服务配给哪种音乐源。节点给每个服务带一个类型提示(`ConnectService.kind`:http、https、smb、
/// webdav、subsonic……),选服务时默认只列和源的类型对得上的,用户也可以展开全部。
public enum PalveniConnectServiceKindPolicy {
    /// 这种源该挑哪些类型提示(小写)。走不了隧道的源(FTP 等,见 `MusicSource.supportsPalveniConnectRoute`)
    /// 为空。
    public static func kinds(for type: MusicSourceType) -> Set<String> {
        let web: Set<String> = ["http", "https"]
        switch type {
        case .smb: return ["smb", "cifs", "tcp"]
        case .sftp: return ["sftp", "ssh", "tcp"]
        case .nfs: return ["nfs", "tcp"]
        case .webdav: return web.union(["webdav"])
        case .openList: return web.union(["openlist", "alist"])
        case .s3: return web.union(["s3", "minio"])
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace:
            return web.union(["subsonic", "opensubsonic", "navidrome", "airsonic", "gonic"])
        case .jellyfin: return web.union(["jellyfin"])
        case .emby: return web.union(["emby"])
        case .plex: return web.union(["plex"])
        case .synology, .synologyAudioStation: return web.union(["synology", "dsm", "audiostation"])
        case .qnap: return web.union(["qnap"])
        case .ugreen: return web.union(["ugreen"])
        case .fnMusic: return web.union(["fnos", "fnmusic"])
        case .daoliyu: return web.union(["daoliyu"])
        case .songloft: return web.union(["songloft"])
        case .audiobookshelf: return web.union(["audiobookshelf"])
        case .tingReader: return web.union(["tingreader"])
        default: return []
        }
    }

    public static func matches(kind: String, for type: MusicSourceType) -> Bool {
        kinds(for: type).contains(normalizedKind(kind))
    }

    /// HTTP 一类的源要选「经隧道用 https 还是 http」;SMB、SFTP、NFS 不走 TLS。
    public static func offersTLSChoice(for type: MusicSourceType) -> Bool {
        switch type {
        case .smb, .sftp, .nfs, .ftp: return false
        default: return !kinds(for: type).isEmpty
        }
    }

    /// 默认用 https 的只有类型提示写明 https 的服务。
    public static func defaultUsesTLS(kind: String, for type: MusicSourceType) -> Bool {
        offersTLSChoice(for: type) && normalizedKind(kind) == "https"
    }

    /// 列表先放类型对得上的,同一组里按名字排。`showsAll` 为 false 时只留对得上的。
    public static func arranged<Service>(
        _ services: [Service],
        for type: MusicSourceType,
        showsAll: Bool,
        kind: (Service) -> String,
        name: (Service) -> String
    ) -> [Service] {
        let decorated = services.map { (service: $0, matches: matches(kind: kind($0), for: type)) }
        return decorated
            .filter { showsAll || $0.matches }
            .sorted { lhs, rhs in
                if lhs.matches != rhs.matches { return lhs.matches }
                return name(lhs.service).localizedStandardCompare(name(rhs.service)) == .orderedAscending
            }
            .map(\.service)
    }

    /// 从节点服务直接新建音乐源时推荐的源类型列表:能唯一识别协议或产品时只返回那一种,
    /// 通用 `http`/`https`/`tcp` 等有多种可能时返回全部匹配的候选供用户点选。
    public static func candidateTypes(
        serviceID: String,
        serviceName: String,
        kind: String,
        among allowedTypes: [MusicSourceType] = MusicSourceType.allCases
    ) -> [MusicSourceType] {
        let allowed = allowedTypes.filter { !$0.isAwaitingPublicAPI && !kinds(for: $0).isEmpty }
        guard !allowed.isEmpty else { return [] }
        let normalized = normalizedKind(kind)
        let haystack = "\(serviceID) \(serviceName)".lowercased()
        func keep(_ candidates: [MusicSourceType]) -> [MusicSourceType] {
            candidates.filter { allowed.contains($0) }
        }

        switch normalized {
        case "smb", "cifs": return keep([.smb])
        case "sftp", "ssh": return keep([.sftp])
        case "nfs": return keep([.nfs])
        case "webdav": return keep([.webdav])
        case "openlist", "alist": return keep([.openList])
        case "s3", "minio": return keep([.s3])
        case "navidrome": return keep([.navidrome])
        case "airsonic": return keep([.airsonic])
        case "gonic": return keep([.gonic])
        case "zspace": return keep([.zspace])
        case "jellyfin": return keep([.jellyfin])
        case "emby": return keep([.emby])
        case "plex": return keep([.plex])
        case "audiostation": return keep([.synologyAudioStation])
        case "synology", "dsm": return keep([.synology, .synologyAudioStation])
        case "qnap": return keep([.qnap])
        case "ugreen": return keep([.ugreen])
        case "fnmusic", "fnos": return keep([.fnMusic])
        case "daoliyu": return keep([.daoliyu])
        case "songloft": return keep([.songloft])
        case "audiobookshelf", "abs": return keep([.audiobookshelf])
        case "tingreader": return keep([.tingReader])
        case "subsonic", "opensubsonic":
            if let specific = inferredSubsonicType(in: haystack, exactName: serviceName) {
                let kept = keep([specific])
                if !kept.isEmpty { return kept }
            }
            return keep([.navidrome, .subsonic, .airsonic, .gonic, .zspace])
        default:
            break
        }

        if ["http", "https", "tcp"].contains(normalized) {
            let inferred = inferredProductTypes(in: haystack)
            let kept = keep(inferred)
            if !kept.isEmpty { return kept }
            if isKnownNonMusicProduct(in: haystack) { return [] }
        }

        return allowed.filter { matches(kind: normalized, for: $0) }
    }

    public static func makePrefill(
        controlURL: String,
        nodeID: String,
        nodeName: String,
        serviceID: String,
        serviceName: String,
        serviceKind: String,
        sourceType: MusicSourceType
    ) -> PalveniConnectSourcePrefill {
        let usesTLS = defaultUsesTLS(kind: serviceKind, for: sourceType)
        let trimmedService = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNode = nodeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if !trimmedService.isEmpty, !trimmedNode.isEmpty,
           trimmedService.caseInsensitiveCompare(trimmedNode) != .orderedSame {
            resolvedName = "\(trimmedNode) · \(trimmedService)"
        } else if !trimmedService.isEmpty {
            resolvedName = trimmedService
        } else if !trimmedNode.isEmpty {
            resolvedName = trimmedNode
        } else {
            resolvedName = sourceType.displayName
        }
        let binding = PalveniConnectBinding(
            controlURL: PalveniConnectServerAddress.normalizedOrNil(controlURL) ?? controlURL,
            nodeID: nodeID,
            nodeName: nodeName,
            serviceID: serviceID,
            serviceName: serviceName,
            scheme: usesTLS ? "https" : "http"
        )
        return PalveniConnectSourcePrefill(sourceType: sourceType, name: resolvedName, binding: binding)
    }

    private static func inferredSubsonicType(in haystack: String, exactName: String) -> MusicSourceType? {
        if haystack.contains("navidrome") { return .navidrome }
        if haystack.contains("airsonic") { return .airsonic }
        if haystack.contains("gonic") { return .gonic }
        if haystack.contains("zspace") { return .zspace }
        if exactName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "subsonic" { return .subsonic }
        return nil
    }

    private static func inferredProductTypes(in haystack: String) -> [MusicSourceType] {
        if haystack.contains("navidrome") { return [.navidrome] }
        if haystack.contains("airsonic") { return [.airsonic] }
        if haystack.contains("gonic") { return [.gonic] }
        if haystack.contains("zspace") { return [.zspace] }
        if haystack.contains("subsonic") { return [.subsonic] }
        let hasJellyfin = haystack.contains("jellyfin")
        let hasEmby = haystack.contains("emby")
        if hasJellyfin && hasEmby { return [.jellyfin, .emby] }
        if hasJellyfin { return [.jellyfin] }
        if hasEmby { return [.emby] }
        if haystack.contains("plex") { return [.plex] }
        if haystack.contains("audiobookshelf") { return [.audiobookshelf] }
        if haystack.contains("tingreader") { return [.tingReader] }
        if haystack.contains("songloft") { return [.songloft] }
        if haystack.contains("daoliyu") { return [.daoliyu] }
        if haystack.contains("openlist") || haystack.contains("alist") { return [.openList] }
        if haystack.contains("webdav") { return [.webdav] }
        if haystack.contains("fnmusic") || haystack.contains("\u{98DE}\u{725B}\u{97F3}\u{4E50}") { return [.fnMusic] }
        if haystack.contains("audiostation") || haystack.contains("audio station") { return [.synologyAudioStation] }
        if haystack.contains("synology") || haystack.contains("dsm") { return [.synology, .synologyAudioStation] }
        if haystack.contains("qnap") { return [.qnap] }
        if haystack.contains("ugreen") { return [.ugreen] }
        if haystack.contains("minio") { return [.s3] }
        return []
    }

    private static func isKnownNonMusicProduct(in haystack: String) -> Bool {
        haystack.contains("\u{98DE}\u{725B}\u{5F71}\u{89C6}")
            || haystack.contains("fnvideo")
            || haystack.contains("immich")
            || haystack.contains("photoprism")
            || haystack.contains("komga")
            || haystack.contains("calibre-web")
            || haystack.contains("calibre")
    }

    private static func normalizedKind(_ kind: String) -> String {
        kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// 向 Palveni Connect 控制端同步本机所属的应用分组(`PUT /v1/devices/{id}/scopes`)。
public enum PalveniConnectDeviceScopeAPI {
    private struct Body: Encodable {
        let scopes: [String]
    }

    /// 返回 `true` 表示当前会话无需再试:更新成功(2xx)、旧控制端未实现(404),或票据会话已由服务端固定(403)。
    @discardableResult
    public static func syncScopes(
        _ scopes: [String],
        controlURL: String,
        deviceID: String,
        sessionToken: String,
        session: URLSession = .shared
    ) async -> Bool {
        guard let base = PalveniConnectServerAddress.normalizedOrNil(controlURL),
              !deviceID.isEmpty,
              !sessionToken.isEmpty,
              let encodedID = deviceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(base)/v1/devices/\(encodedID)/scopes"),
              let payload = try? JSONEncoder().encode(Body(scopes: scopes)) else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 5
        request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
                || http.statusCode == 404
                || http.statusCode == 403
        } catch {
            return false
        }
    }
}

/// 从 Palveni Connect 节点服务一键唤起新建音乐源表单时的预填参数。
public struct PalveniConnectSourcePrefill: Identifiable, Hashable, Sendable {
    public var sourceType: MusicSourceType
    public var name: String
    public var binding: PalveniConnectBinding

    public var id: String { "\(sourceType.rawValue)|\(binding.nodeID)|\(binding.serviceID)" }

    public init(sourceType: MusicSourceType, name: String, binding: PalveniConnectBinding) {
        self.sourceType = sourceType
        self.name = name
        self.binding = binding
    }
}

public extension PalveniConnectBinding {
    /// 在节点的服务列表里选中一项后写进源的绑定。经隧道用 https 时证书按源里已经有的主机名校验:
    /// 公网地址优先,其次内网地址、旧字段里的主机名;一个都没有时不带(按回环地址校验,通常要用户信任)。
    static func make(
        controlURL: String,
        nodeID: String,
        nodeName: String,
        serviceID: String,
        serviceName: String,
        usesTLS: Bool,
        for source: MusicSource
    ) -> PalveniConnectBinding {
        let tls = usesTLS && PalveniConnectServiceKindPolicy.offersTLSChoice(for: source.type)
        return PalveniConnectBinding(
            controlURL: PalveniConnectServerAddress.normalizedOrNil(controlURL) ?? controlURL,
            nodeID: nodeID,
            nodeName: nodeName,
            serviceID: serviceID,
            serviceName: serviceName,
            scheme: tls ? "https" : "http"
        ).fillingCertificateHost(from: source)
    }

    /// 表单里选服务时源还没建好:保存时按源的地址补上证书主机名(经隧道用 https、还没有主机名时)。
    /// 走不了 TLS 的源一律按 http,不带主机名。
    func fillingCertificateHost(from source: MusicSource) -> PalveniConnectBinding {
        var filled = self
        guard usesTLS, PalveniConnectServiceKindPolicy.offersTLSChoice(for: source.type) else {
            if !PalveniConnectServiceKindPolicy.offersTLSChoice(for: source.type) {
                filled.scheme = "http"
                filled.originalHost = nil
            }
            return filled
        }
        guard tlsValidationHostname == nil else { return filled }
        let configuration = source.connectionConfiguration
        filled.originalHost = [configuration?.publicEndpoint?.host, configuration?.localEndpoint?.host, source.host]
            .lazy
            .compactMap { $0.flatMap(InsecureHTTPHostPolicy.normalizedHost) }
            .first { $0 != PalveniConnectBinding.loopbackHost }
        return filled
    }

    /// 绑定指向这个节点上的这个服务。
    func refers(toNodeID nodeID: String, serviceID: String) -> Bool {
        self.nodeID.trimmingCharacters(in: .whitespacesAndNewlines) == nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
            && self.serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
                == serviceID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
