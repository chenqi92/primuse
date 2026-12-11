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

    private static func normalizedKind(_ kind: String) -> String {
        kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
