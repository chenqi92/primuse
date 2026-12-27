import Foundation
import GRDB

// MARK: - Music Source Entity

public struct MusicSource: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var type: MusicSourceType
    public var host: String?
    public var port: Int?
    public var useSsl: Bool
    /// Synology connection entry chosen by the user. `nil` means a legacy
    /// direct host record, so snapshots from older releases keep their exact
    /// connection behavior instead of being reinterpreted as QuickConnect.
    public var synologyConnectionMode: SynologyConnectionMode?
    /// Feiniu Music connection entry chosen by the user. `nil` means a legacy
    /// direct address so sources created before FN Connect support never change
    /// transport behavior after an upgrade.
    public var fnMusicConnectionMode: FnMusicConnectionMode?
    /// Optional adaptive routing configuration. A missing value means a legacy
    /// single-route record and is projected without changing its behavior.
    public var connectionConfiguration: SourceConnectionConfiguration?
    /// Optional FN Connect gateway authentication binding for third-party HTTP
    /// services accessed through fnOS remote relay domains (`*.<fnID>.fnos.net`).
    public var fnConnectGateway: FnConnectGatewayBinding?
    /// 经 Palveni Connect 访问的额外线路;端口只在运行时有(见 `MusicSource+PalveniConnect.swift`)。
    /// 改了它这份源就算认识绑定(合并规则见 `PalveniConnectBindingSync.swift`)。
    public var palveniConnect: PalveniConnectBinding? { didSet { palveniConnectWriter.knowsBinding = true } }
    public var palveniConnectWriter = PalveniConnectWriterMark()
    public var username: String?
    // Password stored in Keychain
    public var basePath: String?
    public var shareName: String? // SMB share name
    public var exportPath: String? // NFS export path
    public var authType: SourceAuthType
    public var ftpEncryption: FTPEncryption?
    /// nil 与 `.automatic` 相同。
    public var ftpDataConnectionMode: FTPDataConnectionMode?
    public var nfsVersion: NFSVersion?
    public var autoConnect: Bool
    public var rememberDevice: Bool // for 2FA
    public var deviceId: String? // Synology device memory
    public var lastScannedAt: Date?
    public var isEnabled: Bool
    public var songCount: Int
    public var extraConfig: String? // JSON for type-specific config
    /// User-facing names for selected scan roots keyed by the stable value in
    /// `scannedDirectories`. Unlike the legacy UserDefaults cache, this travels
    /// with the source through CloudKit and snapshot synchronization.
    public var scannedDirectoryDisplayNames: [String: String]
    /// Wall-clock time of the most recent user edit to this source. Drives
    /// CloudKit conflict resolution: the side with the larger `modifiedAt`
    /// wins on a conflicting save.
    public var modifiedAt: Date
    /// Soft-delete flag. Hidden from the regular UI but kept around so the
    /// 30-day prune can clear it for good once all devices have converged.
    public var isDeleted: Bool
    public var deletedAt: Date?
    /// Set only by an explicit recycle-bin restore. Ordinary edits to an active
    /// source must not be mistaken for a restore that can supersede a deletion.
    public var restoredAt: Date?
    /// Links this mount to its owning `CloudAccount` for OAuth-typed
    /// sources. nil for local / NAS / protocol-typed sources whose
    /// identity is already rooted in host+credentials. Populated by the
    /// OAuth flow when `MusicSourceType.requiresOAuth` is true.
    public var cloudAccountID: String?
    /// Plex 源用账号登录、从服务器清单里选出来时，那台服务器在 plex.tv 上的
    /// clientIdentifier。有它才能在服务器换了地址后用账号重新查到新线路；
    /// 手填地址和 token 的 Plex 源一直是 nil。
    public var plexServerIdentifier: String?
    /// 按库组织的服务器源里不同步的库（Jellyfin/Emby 的库、Plex 的分区、Audiobookshelf 的
    /// library）。存「排除」而不是「包含」：服务器上新建的库默认照常进来，和一直以来的
    /// 整库行为一致；改了它算内容范围变了，下次扫描会重新对账。
    public var excludedServerLibraryIDs: [String]
    /// Google Drive 源的访问方式,授权时写入(见 `GoogleDrivePickerPolicy`)。nil 是这一版之前
    /// 授权的整盘源。旧版本 App 读得出带这个字段的源,但存回去时会丢掉它,所以合并远端改动时
    /// nil 不覆盖本机的值(`GoogleDrivePickerPolicy.mergedStoredAccessMode`)。
    public var googleDriveAccessMode: GoogleDrivePickerPolicy.AccessMode?
    /// 「只读模式」：开着时不改音乐源上的文件，编辑只存在 Primuse。nil 是没设过；旧版本 App 存回来的
    /// 源不带这个字段，所以合并远端改动时 nil 不覆盖本机的值(`keepingWhatItOmits`)。
    public var readOnlyMode: Bool?

    public init(
        id: String = UUID().uuidString,
        name: String,
        type: MusicSourceType,
        host: String? = nil,
        port: Int? = nil,
        useSsl: Bool? = nil,
        synologyConnectionMode: SynologyConnectionMode? = nil,
        fnMusicConnectionMode: FnMusicConnectionMode? = nil,
        connectionConfiguration: SourceConnectionConfiguration? = nil,
        fnConnectGateway: FnConnectGatewayBinding? = nil,
        palveniConnect: PalveniConnectBinding? = nil,
        username: String? = nil,
        basePath: String? = nil,
        shareName: String? = nil,
        exportPath: String? = nil,
        authType: SourceAuthType = .password,
        ftpEncryption: FTPEncryption? = nil,
        ftpDataConnectionMode: FTPDataConnectionMode? = nil,
        nfsVersion: NFSVersion? = nil,
        autoConnect: Bool = false,
        rememberDevice: Bool = false,
        deviceId: String? = nil,
        lastScannedAt: Date? = nil,
        isEnabled: Bool = true,
        songCount: Int = 0,
        extraConfig: String? = nil,
        scannedDirectoryDisplayNames: [String: String] = [:],
        modifiedAt: Date = Date(),
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        restoredAt: Date? = nil,
        cloudAccountID: String? = nil,
        plexServerIdentifier: String? = nil,
        excludedServerLibraryIDs: [String] = [],
        googleDriveAccessMode: GoogleDrivePickerPolicy.AccessMode? = nil,
        readOnlyMode: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.host = host
        let resolvedUseSSL = useSsl ?? type.defaultSSL
        self.port = port ?? type.defaultPort(useSsl: resolvedUseSSL)
        self.useSsl = resolvedUseSSL
        self.synologyConnectionMode = synologyConnectionMode
        self.fnMusicConnectionMode = fnMusicConnectionMode
        self.connectionConfiguration = connectionConfiguration
        self.fnConnectGateway = fnConnectGateway
        self.palveniConnect = palveniConnect
        self.username = username
        self.basePath = basePath
        self.shareName = shareName
        self.exportPath = exportPath
        self.authType = authType
        self.ftpEncryption = ftpEncryption
        self.ftpDataConnectionMode = ftpDataConnectionMode
        self.nfsVersion = nfsVersion
        self.autoConnect = autoConnect
        self.rememberDevice = rememberDevice
        self.deviceId = deviceId
        self.lastScannedAt = lastScannedAt
        self.isEnabled = isEnabled
        self.songCount = songCount
        self.extraConfig = extraConfig
        self.scannedDirectoryDisplayNames = scannedDirectoryDisplayNames
        self.modifiedAt = modifiedAt
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.restoredAt = restoredAt
        self.cloudAccountID = cloudAccountID
        self.plexServerIdentifier = plexServerIdentifier
        self.excludedServerLibraryIDs = excludedServerLibraryIDs
        self.googleDriveAccessMode = googleDriveAccessMode
        self.readOnlyMode = readOnlyMode
    }

    public var supportsRangeStreaming: Bool {
        type.supportsRangeStreaming
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.type = try c.decode(MusicSourceType.self, forKey: .type)
        self.host = try c.decodeIfPresent(String.self, forKey: .host)
        self.port = try c.decodeIfPresent(Int.self, forKey: .port)
        self.useSsl = try c.decode(Bool.self, forKey: .useSsl)
        self.synologyConnectionMode = try c.decodeIfPresent(
            SynologyConnectionMode.self,
            forKey: .synologyConnectionMode
        )
        self.fnMusicConnectionMode = try c.decodeIfPresent(
            FnMusicConnectionMode.self,
            forKey: .fnMusicConnectionMode
        )
        self.connectionConfiguration = try c.decodeIfPresent(
            SourceConnectionConfiguration.self,
            forKey: .connectionConfiguration
        )
        self.fnConnectGateway = (try? c.decodeIfPresent(
            FnConnectGatewayBinding.self,
            forKey: .fnConnectGateway
        )) ?? nil
        self.palveniConnect = (try? c.decodeIfPresent(PalveniConnectBinding.self, forKey: .palveniConnect)) ?? nil
        self.palveniConnectWriter = PalveniConnectWriterMark(decodedFrom: decoder)
        self.username = try c.decodeIfPresent(String.self, forKey: .username)
        self.basePath = try c.decodeIfPresent(String.self, forKey: .basePath)
        self.shareName = try c.decodeIfPresent(String.self, forKey: .shareName)
        self.exportPath = try c.decodeIfPresent(String.self, forKey: .exportPath)
        self.authType = try c.decode(SourceAuthType.self, forKey: .authType)
        self.ftpEncryption = try c.decodeIfPresent(FTPEncryption.self, forKey: .ftpEncryption)
        // 以后加的方式旧版本不认识, 当作没设, 别让整条音乐源读不出来。
        self.ftpDataConnectionMode = (try? c.decodeIfPresent(
            FTPDataConnectionMode.self, forKey: .ftpDataConnectionMode
        )) ?? nil
        self.nfsVersion = try c.decodeIfPresent(NFSVersion.self, forKey: .nfsVersion)
        self.autoConnect = try c.decode(Bool.self, forKey: .autoConnect)
        self.rememberDevice = try c.decode(Bool.self, forKey: .rememberDevice)
        self.deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        self.lastScannedAt = try c.decodeIfPresent(Date.self, forKey: .lastScannedAt)
        self.isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        self.songCount = try c.decode(Int.self, forKey: .songCount)
        self.extraConfig = try c.decodeIfPresent(String.self, forKey: .extraConfig)
        // crash-pattern: allow source-field-omitted-means-default 只是显示用的目录名,下次扫描会重新填
        self.scannedDirectoryDisplayNames = try c.decodeIfPresent(
            [String: String].self,
            forKey: .scannedDirectoryDisplayNames
        ) ?? [:]
        // Default to .distantPast so any subsequent edit on this device wins
        // over the migration default — but loses to a fresh remote write.
        // crash-pattern: allow source-field-omitted-means-default 没有时间就算最旧的一份,合并时不会赢过本机
        self.modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? .distantPast
        // crash-pattern: allow source-field-omitted-means-default 没写就是没删,每个版本都写
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.restoredAt = try c.decodeIfPresent(Date.self, forKey: .restoredAt)
        // decodeIfPresent so old JSON snapshots (pre-CloudAccount) decode
        // cleanly with cloudAccountID = nil. The migration in stage 4
        // will populate this for existing OAuth sources.
        self.cloudAccountID = try c.decodeIfPresent(String.self, forKey: .cloudAccountID)
        self.plexServerIdentifier = try c.decodeIfPresent(String.self, forKey: .plexServerIdentifier)
        // crash-pattern: allow source-field-omitted-means-default 2026-10 起的版本都写它
        self.excludedServerLibraryIDs = try c.decodeIfPresent([String].self, forKey: .excludedServerLibraryIDs) ?? []
        // 以后新加的方式旧版本不认识时当作没写,别让整条音乐源读不出来。
        self.googleDriveAccessMode = (try? c.decodeIfPresent(
            GoogleDrivePickerPolicy.AccessMode.self, forKey: .googleDriveAccessMode
        )) ?? nil
        self.readOnlyMode = try c.decodeIfPresent(Bool.self, forKey: .readOnlyMode)
    }
}

public enum SourceDirectoryLabelPolicy {
    /// Returns a readable path-derived fallback, or nil when the provider uses
    /// opaque identifiers that must never be exposed as labels.
    public static func readableFallback(path: String, sourceType: MusicSourceType) -> String? {
        guard !sourceType.usesOpaqueDirectoryIdentifiers else { return nil }
        let component = (path as NSString).lastPathComponent
        return component.isEmpty ? (path.isEmpty ? nil : path) : component
    }
}

public extension MusicSource {
    /// 「只读模式」开着。
    var isReadOnly: Bool {
        get { readOnlyMode ?? false }
        set { readOnlyMode = newValue }
    }

    /// 别的设备传来的这一份里没带的字段(旧版本 App 不认识、存回来时丢了)沿用本机的:
    /// 没带不等于改回默认值。
    func keepingWhatItOmits(from local: MusicSource) -> MusicSource {
        var merged = self
        merged.googleDriveAccessMode = GoogleDrivePickerPolicy.mergedStoredAccessMode(
            local: local.googleDriveAccessMode, remote: googleDriveAccessMode
        )
        merged.readOnlyMode = readOnlyMode ?? local.readOnlyMode
        return merged
    }

    /// Legacy Synology sources had only host/port/SSL, so they remain direct.
    var effectiveSynologyConnectionMode: SynologyConnectionMode {
        if let synologyConnectionMode { return synologyConnectionMode }
        return .address
    }

    /// Legacy Feiniu Music sources stored a concrete host/port and remain
    /// direct. Only an explicit new field enables FN Connect resolution.
    var effectiveFnMusicConnectionMode: FnMusicConnectionMode {
        if let fnMusicConnectionMode { return fnMusicConnectionMode }
        return .address
    }

    /// FN Connect gateway hosts referenced by this source's configured endpoints.
    /// Excludes `.fnMusic`, which uses Feiniu Music's own direct/relay API.
    var fnConnectGatewayAddresses: [FnConnectGatewayAddress] {
        guard type != .fnMusic, type.usesHTTPTransport else { return [] }
        var rawHosts: [String] = []
        if effectiveConnectionConfiguration != nil {
            for candidate in configuredConnectionCandidates {
                if let endpoint = candidate.endpoint, endpoint.isUsable {
                    rawHosts.append(endpoint.host)
                }
            }
        }
        if rawHosts.isEmpty, let host = host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            rawHosts.append(host)
        }
        var seen = Set<String>()
        var result: [FnConnectGatewayAddress] = []
        for raw in rawHosts {
            let hostValue: String
            if raw.contains("://"), let urlHost = URL(string: raw)?.host {
                hostValue = urlHost
            } else {
                hostValue = raw
            }
            guard let parsed = FnConnectGatewayAddress.parseHost(hostValue),
                  seen.insert(parsed.host).inserted else { continue }
            result.append(parsed)
        }
        return result
    }

    /// Explicit multi-route data when present; otherwise a compatibility view
    /// over the legacy host/port fields. Legacy direct hosts are classified only
    /// to choose a UI slot — with one candidate their actual behavior is exact.
    var effectiveConnectionConfiguration: SourceConnectionConfiguration? {
        guard type.supportsAdaptiveConnections else { return nil }
        if let connectionConfiguration { return connectionConfiguration }

        let trimmedHost = host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmedHost.isEmpty == false else {
            return SourceConnectionConfiguration()
        }

        if type.usesSynologyConnectionMode, effectiveSynologyConnectionMode == .quickConnect {
            return SourceConnectionConfiguration(
                remoteAccessMode: .vendor,
                vendorIdentifier: trimmedHost
            )
        }
        if type == .fnMusic, effectiveFnMusicConnectionMode == .fnConnect {
            return SourceConnectionConfiguration(
                remoteAccessMode: .vendor,
                vendorIdentifier: trimmedHost
            )
        }

        let endpoint = SourceConnectionEndpoint(
            host: trimmedHost,
            port: port ?? type.defaultPort(useSsl: useSsl),
            useSsl: useSsl,
            pathPrefix: type.supportsEndpointSpecificPath ? basePath : nil
        ).normalized
        if Self.isLikelyLocalEndpoint(trimmedHost) {
            return SourceConnectionConfiguration(localEndpoint: endpoint)
        }
        return SourceConnectionConfiguration(publicEndpoint: endpoint)
    }

    /// Candidates that scanners, players and connection tests may actually contact.
    var connectionCandidates: [SourceConnectionCandidate] {
        guard let configuration = effectiveConnectionConfiguration else { return [] }
        if let selection = configuration.effectiveSelectedRoute {
            let matched = configuredConnectionCandidates.filter { $0.kind == selection }
            if matched.isEmpty, selection == .palveniConnect {
                return configuredConnectionCandidates
            }
            return matched
        }
        return configuredConnectionCandidates
    }

    /// All active configuration rows, including alternatives hidden by a manual selection.
    var configuredConnectionCandidates: [SourceConnectionCandidate] {
        guard let configuration = effectiveConnectionConfiguration else { return [] }
        let vendorMode = type.supportsVendorRemoteAccess && configuration.remoteAccessMode == .vendor
        return allStoredConnectionCandidates.filter { candidate in
            if let endpoint = candidate.endpoint, !endpoint.isUsable { return false }
            switch candidate.kind {
            case .vendorRemote: return vendorMode
            case .publicAddress: return !vendorMode
            case .localAddress, .alternative, .palveniConnect: return true
            }
        }
    }

    private var allStoredConnectionCandidates: [SourceConnectionCandidate] {
        guard let configuration = effectiveConnectionConfiguration else { return [] }
        var candidates: [SourceConnectionCandidate] = []
        func appendEndpoint(_ endpoint: SourceConnectionEndpoint?, kind: SourceConnectionCandidateKind) {
            guard let value = endpoint?.normalized else { return }
            candidates.append(SourceConnectionCandidate(kind: kind, endpoint: value))
        }
        appendEndpoint(configuration.localEndpoint, kind: .localAddress)
        appendEndpoint(configuration.publicEndpoint, kind: .publicAddress)
        if type.supportsVendorRemoteAccess,
           let identifier = configuration.vendorIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            candidates.append(SourceConnectionCandidate(kind: .vendorRemote, vendorIdentifier: identifier))
        }
        for route in configuration.additionalEndpoints {
            appendEndpoint(route.endpoint, kind: .alternative(route.id))
        }
        if let tunnel = palveniConnectCandidate { candidates.append(tunnel) }
        return candidates
    }

    var diagnosticConnectionCandidates: [SourceConnectionCandidate] {
        if effectiveConnectionConfiguration?.selectedRoute != nil { return connectionCandidates }
        // Historical restrictions only affected routing; keep their diagnostic behavior.
        return allStoredConnectionCandidates
    }

    /// Applies one candidate to the legacy fields consumed by existing source
    /// connectors and stream resolvers. The full configuration stays attached.
    func applyingConnectionCandidate(_ candidate: SourceConnectionCandidate) -> MusicSource {
        var projected = self
        switch candidate.kind {
        case .localAddress, .publicAddress, .alternative:
            guard let endpoint = candidate.endpoint else { return projected }
            if (type == .synology || type == .qnap || type == .ugreen || type == .s3),
               endpoint.pathPrefix != nil {
                projected.host = Self.addressEmbeddingPath(for: endpoint)
            } else {
                projected.host = endpoint.host.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            projected.port = endpoint.port
            projected.useSsl = endpoint.useSsl
            if type.supportsEndpointSpecificPath {
                projected.basePath = endpoint.pathPrefix
            }
            if type.usesSynologyConnectionMode { projected.synologyConnectionMode = .address }
            if type == .fnMusic { projected.fnMusicConnectionMode = .address }
        case .palveniConnect: return projectingPalveniConnect(candidate)
        case .vendorRemote:
            guard let identifier = candidate.vendorIdentifier else { return projected }
            projected.host = identifier
            projected.port = type.defaultPort(useSsl: true)
            projected.useSsl = true
            if type.usesSynologyConnectionMode {
                projected.synologyConnectionMode = .quickConnect
                // QuickConnect 解析出的就是 DSM 根地址,反代前缀只属于直连端点。
                if type == .synologyAudioStation { projected.basePath = nil }
            } else if type == .fnMusic {
                projected.fnMusicConnectionMode = .fnConnect
                projected.basePath = nil
            }
        }
        return projected
    }

    /// A LAN HTTPS endpoint is commonly reached by a private IP while the NAS
    /// presents the publicly trusted certificate used by its Internet name.
    /// For a projected LAN candidate, return that configured public identity so
    /// the transport can validate the certificate without sending traffic over
    /// the public route or pinning every routine certificate renewal to the IP.
    ///
    /// This is intentionally unavailable for vendor relay mode, cleartext
    /// endpoints, public-to-public pairs, and legacy single-route records. The
    /// transport must still pass normal system trust for this exact hostname.
    /// A copy resolved onto the Palveni Connect loopback uses the binding's `originalHost`.
    var alternateTLSValidationHostname: String? {
        guard useSsl,
              let configuration = connectionConfiguration,
              configuration.remoteAccessMode == .direct,
              let local = configuration.localEndpoint?.normalized,
              let remote = configuration.publicEndpoint?.normalized,
              local.isUsable,
              remote.isUsable,
              local.useSsl,
              remote.useSsl,
              Self.isLikelyLocalEndpoint(local.host),
              !Self.isLikelyLocalEndpoint(remote.host),
              let currentHost = host.flatMap(InsecureHTTPHostPolicy.normalizedHost),
              let localHost = InsecureHTTPHostPolicy.normalizedHost(local.host),
              let remoteHost = InsecureHTTPHostPolicy.normalizedHost(remote.host),
              currentHost == localHost,
              (port ?? type.defaultPort(useSsl: useSsl)) == local.port else {
            return palveniConnectTLSValidationHostname
        }
        return remoteHost
    }

    /// Keeps legacy consumers functional by mirroring the first enabled stored
    /// route (never Palveni Connect) into host/port/useSsl, keeping every route.
    func projectingPreferredConnectionForLegacy() -> MusicSource {
        guard let candidate = connectionCandidates.first(where: \.kind.isPersistable) else { return self }
        return applyingConnectionCandidate(candidate)
    }

    /// Compact user-facing summary of the currently enabled routes. Each
    /// endpoint always includes its own port so different LAN/WAN mappings are
    /// visible without opening the edit form.
    var connectionSummary: String? {
        guard connectionConfiguration != nil else {
            guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines),
                  host.isEmpty == false else {
                return nil
            }
            guard let port, port > 0 else { return host }
            return Self.endpointDescription(
                SourceConnectionEndpoint(
                    host: host,
                    port: port,
                    useSsl: useSsl,
                    pathPrefix: basePath
                )
            )
        }

        let parts = connectionCandidates.compactMap { candidate -> String? in
            switch candidate.kind {
            case .localAddress:
                guard let endpoint = candidate.endpoint else { return nil }
                return "\(PMString("source_connection_local")) \(endpoint.displayDescription)"
            case .publicAddress:
                guard let endpoint = candidate.endpoint else { return nil }
                return "\(PMString("source_connection_public_direct")) \(endpoint.displayDescription)"
            case .alternative:
                return candidate.endpoint?.displayDescription
            case .vendorRemote:
                guard let identifier = candidate.vendorIdentifier else { return nil }
                let label = type.usesSynologyConnectionMode
                    ? PMString("synology_connection_quickconnect")
                    : PMString("fnmusic_connection_fnconnect")
                return "\(label) \(identifier)"
            case .palveniConnect: return palveniConnectSummary
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func endpointDescription(_ endpoint: SourceConnectionEndpoint) -> String {
        endpoint.displayDescription
    }

    private static func addressEmbeddingPath(for endpoint: SourceConnectionEndpoint) -> String {
        let endpoint = endpoint.normalized
        // Assembled through the shared builder rather than URLComponents: an
        // IPv6 literal needs its brackets applied before the string is parsed,
        // which the components setter does not guarantee.
        let url = NetworkHostAuthority.baseURL(
            address: endpoint.host,
            defaultScheme: endpoint.useSsl ? "https" : "http",
            port: endpoint.port,
            path: endpoint.pathPrefix
        )
        return url?.absoluteString ?? endpoint.host
    }

    private static func isLikelyLocalEndpoint(_ rawHost: String) -> Bool {
        let host: String
        if let components = URLComponents(string: rawHost), let parsedHost = components.host {
            host = parsedHost
        } else if let components = URLComponents(string: "http://\(rawHost)"),
                  let parsedHost = components.host {
            host = parsedHost
        } else {
            host = rawHost
        }
        return PrivateOverlayHostPolicy.isPrivateOrOverlayHost(host)
    }
}

// MARK: - extraConfig accessors

/// `extraConfig` is overloaded. Every source persists its user-selected scan
/// directory list there as a bare `[String]` JSON array — *except* S3, which
/// also has to stash its region. For S3 the slot holds a JSON object
/// `{"region":..., "dirs":[...]}` so region and the dir list coexist; every
/// other type keeps a bare array, and these helpers preserve that so old
/// snapshots stay readable. All scan-dir / S3-region access must go through
/// here so the two layouts never collide again.
public extension MusicSource {
    /// Google Drive 源授权时存下的是「已选文件」。没存(这一版之前授权的)按整盘算。
    var usesGoogleDrivePickedFiles: Bool {
        type == .googleDrive
            && GoogleDrivePickerPolicy.effectiveMode(stored: googleDriveAccessMode) == .pickedFiles
    }

    /// User-selected scan directories persisted in `extraConfig`.
    var scannedDirectories: [String] { Self.decodeScannedDirectories(extraConfig, type: type) }

    var hasStoredDirectorySelection: Bool {
        type == .s3 ? Self.decodeS3Config(extraConfig).dirs != nil : extraConfig != nil
    }

    /// S3 region persisted in `extraConfig`; nil for non-S3 sources.
    var s3Region: String? {
        guard type == .s3 else { return nil }
        return MusicSource.decodeS3Config(extraConfig).region
    }

    static func decodeScannedDirectories(_ config: String?, type: MusicSourceType) -> [String] {
        if type == .s3 {
            return repairedS3DirectoryPrefixes(decodeS3Config(config).dirs ?? [])
        }
        guard let config, let data = config.data(using: .utf8),
              let dirs = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return dirs
    }

    /// Write `dirs` back into `extraConfig`, preserving S3's region key.
    static func encodeScannedDirectories(_ dirs: [String], into config: String?, type: MusicSourceType) -> String? {
        if type == .s3 {
            var cfg = decodeS3Config(config)
            cfg.dirs = dirs
            return cfg.encoded()
        }
        return (try? JSONEncoder().encode(dirs)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Write the S3 `region` into `extraConfig`, preserving the dir list.
    static func encodeS3Region(_ region: String, into config: String?) -> String? {
        var cfg = decodeS3Config(config)
        cfg.region = region
        return cfg.encoded()
    }

    /// The S3 list parser of 1.10.1–1.11.1 appended the indentation of
    /// Backblaze B2's XML to every CommonPrefix, so folders picked then were
    /// saved as `"Music/\n    "`. A real S3 directory prefix always ends with
    /// the `/` delimiter, so whitespace after that final `/` can only be that
    /// artifact and is dropped; anything else is returned untouched.
    static func repairedS3DirectoryPrefixes(_ dirs: [String]) -> [String] {
        var seen: Set<String> = []
        return dirs.compactMap { dir in
            var repaired = dir
            while let last = repaired.last, last.isWhitespace { repaired.removeLast() }
            if !repaired.hasSuffix("/") { repaired = dir }
            return seen.insert(repaired).inserted ? repaired : nil
        }
    }
}

/// S3's `extraConfig` payload — region plus the scanned-directory list. Both
/// fields are optional so an old `{"region":...}` snapshot (no dirs yet) still
/// decodes cleanly and a partially-filled config never drops the other half.
private struct S3ExtraConfig: Codable {
    var region: String?
    var dirs: [String]?

    func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

private extension MusicSource {
    static func decodeS3Config(_ config: String?) -> S3ExtraConfig {
        guard let data = config?.data(using: .utf8) else { return S3ExtraConfig() }
        return (try? JSONDecoder().decode(S3ExtraConfig.self, from: data)) ?? S3ExtraConfig()
    }
}

extension MusicSource: FetchableRecord, PersistableRecord {
    public static var databaseTableName: String { "sources" }
}
