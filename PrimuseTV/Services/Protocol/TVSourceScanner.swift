#if os(tvOS)
import AMSMB2
import CryptoKit
import Foundation
import PrimuseKit
import UIKit

/// 目录项(浏览/扫描用)。
struct TVDirEntry: Sendable, Identifiable, Hashable {
    let name: String
    let isDir: Bool
    let size: Int64
    let path: String      // share 内相对路径(与 SMBByteReader.resolve 一致,供播放复用)
    let providerID: String?
    let parentPath: String?
    let modifiedDate: Date?
    let revision: String?

    init(
        name: String,
        isDir: Bool,
        size: Int64,
        path: String,
        providerID: String? = nil,
        parentPath: String? = nil,
        modifiedDate: Date? = nil,
        revision: String? = nil
    ) {
        self.name = name
        self.isDir = isDir
        self.size = size
        self.path = path
        self.providerID = providerID
        self.parentPath = parentPath
        self.modifiedDate = modifiedDate
        self.revision = revision
    }

    var id: String { path }
}

extension TVDirEntry: SidecarDirectoryItem {
    var sidecarName: String { name }
    var sidecarPath: String { path }
    var sidecarIsDirectory: Bool { isDir }
    var sidecarSize: Int64 { size }
    var sidecarModifiedDate: Date? { modifiedDate }
    var sidecarRevision: String? { revision }
    var sidecarProviderID: String? { providerID }
}

/// 目录列举器(浏览源的文件夹树)。先实现 SMB,其它协议后续补。
protocol TVDirectoryLister: Sendable {
    var usesStableProviderSongIdentity: Bool { get }
    func list(_ path: String) async throws -> [TVDirEntry]
}

extension TVDirectoryLister {
    var usesStableProviderSongIdentity: Bool { false }
}

private struct TVRoutedDirectoryListerCandidate: Sendable {
    let kind: SourceConnectionCandidateKind
    let endpoint: SourceConnectionEndpoint?
    let lister: any TVDirectoryLister
}

/// Directory browsing is read-only, so a failed list operation can safely be
/// replayed against the next saved route without duplicating a mutation.
private actor TVRoutedDirectoryLister: TVDirectoryLister {
    private let sourceID: String
    private let candidates: [TVRoutedDirectoryListerCandidate]
    private var activeIndex: Int?
    private var routeGeneration: UInt64?

    init(sourceID: String, candidates: [TVRoutedDirectoryListerCandidate]) {
        self.sourceID = sourceID
        self.candidates = candidates
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard candidates.isEmpty == false else { throw TVScanError.connectFailed }
        let currentGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if routeGeneration != currentGeneration {
            activeIndex = nil
            routeGeneration = currentGeneration
        }
        var lastError: Error = TVScanError.connectFailed
        let runtime = SourceConnectionRuntime.shared
        var activeKind = await runtime.preferredKind(
            for: sourceID, availableKinds: candidates.map(\.kind)
        )
        if activeIndex == nil, candidates.count > 1, candidates.contains(where: { $0.kind.isAlternative }) {
            let routes = candidates.map { SourceConnectionCandidate(kind: $0.kind, endpoint: $0.endpoint) }
            if let winner = await runtime.probeAdditionalRoutes(routes, for: sourceID) {
                activeKind = winner
            }
            try Task.checkCancellation()
        }
        let orderedIndices = candidates.indices.sorted { lhs, rhs in
            if candidates[lhs].kind == activeKind { return true }
            if candidates[rhs].kind == activeKind { return false }
            if lhs == activeIndex { return true }
            if rhs == activeIndex { return false }
            return lhs < rhs
        }

        for index in orderedIndices {
            do {
                let entries = try await candidates[index].lister.list(path)
                activeIndex = index
                await SourceConnectionRuntime.shared.record(
                    candidates[index].kind,
                    for: sourceID
                )
                return entries
            } catch where PalveniConnectRouteError.isRouteUnavailable(error) {
                // 没登录 Palveni Connect:当作没有这条线路。
                continue
            } catch {
                lastError = error
                if TVSourceConnectionFailoverPolicy.abandonsStalledPrivateRoute(
                    after: error,
                    kind: candidates[index].kind,
                    hasAlternative: candidates.count > 1,
                    routeEstablished: activeIndex == index
                ) {
                    await SourceConnectionRuntime.shared.recordLocalHandshakeFailure(for: sourceID)
                    continue
                }
                guard await TVSourceConnectionFailoverPolicy.confirmsUnreachableEndpoint(
                    after: error, endpoint: candidates[index].endpoint
                ) else {
                    throw error
                }
                activeIndex = nil
                await SourceConnectionRuntime.shared.recordFailure(of: candidates[index].kind, for: sourceID)
            }
        }
        throw lastError
    }
}

/// 飞牛音乐是服务端整库，不提供文件夹树。扫描流程仍需要一个 lister 来完成
/// 进入页面时的真实连接校验；返回空目录后 UI 会以当前根目录启动整库扫描。
actor TVFnMusicLister: TVDirectoryLister {
    private let client: FnMusicServiceClient

    init(client: FnMusicServiceClient) {
        self.client = client
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        _ = try await client.validateConnection()
        return []
    }
}

/// 道理鱼同样是整库源；根目录浏览只执行真实登录和曲库探测。
actor TVDaoLiYuLister: TVDirectoryLister {
    private let client: DaoLiYuServiceClient

    init(client: DaoLiYuServiceClient) {
        self.client = client
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        _ = try await client.validateConnection()
        return []
    }
}

/// Audiobookshelf 同样是整库源;根目录浏览只做真实登录和资料库列举。
actor TVAudiobookshelfLister: TVDirectoryLister {
    private let client: AudiobookshelfServiceClient

    init(client: AudiobookshelfServiceClient) {
        self.client = client
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        _ = try await client.validateConnection()
        return []
    }
}

/// Ting Reader 同样是整库源;根目录浏览只做真实登录和存储库列举。
actor TVTingReaderLister: TVDirectoryLister {
    private let client: TingReaderServiceClient

    init(client: TingReaderServiceClient) {
        self.client = client
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        _ = try await client.validateConnection()
        return []
    }
}

actor TVSongloftLister: TVDirectoryLister {
    private let client: SongloftServiceClient

    init(client: SongloftServiceClient) {
        self.client = client
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        _ = try await client.validateConnection()
        return []
    }
}

/// 群晖 Audio Station 同样是整库源,没有文件夹可选。根目录浏览只做真实登录,并确认
/// 这个账号有 Audio Station 权限;要验证码时抛 `needs2FA`,扫描页据此直接弹输入页。
actor TVSynologyAudioStationLister: TVDirectoryLister {
    private let client: SynologyAudioStationClient

    init(client: SynologyAudioStationClient) {
        self.client = client
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        do {
            _ = try await client.info()
        } catch {
            throw SynologyAudioStationStreamResolver.streamError(from: error)
        }
        return []
    }
}

// MARK: - 群晖 FileStation 目录列举
//
// 直接复用 iOS / macOS 那份 `SynologyAPI`(纯 Foundation + PrimuseKit,tvOS 能编),
// 电视端只需要把 FileStation 的列目录结果映射成 `TVDirEntry`。根目录列共享文件夹,
// 其余路径走 SYNO.FileStation.List。播放侧的 SynologyStreamResolver 早已在
// PrimuseKit 注册,所以补上这一层之后电视就能自己建库。
actor TVSynologyLister: TVDirectoryLister {
    private let api: SynologyAPI
    private let account: String
    private let password: String
    private let deviceId: String?
    private var didLogin = false

    init?(source: MusicSource, credential: SourceCredential?) {
        let host = (source.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              let account = credential?.username, !account.isEmpty,
              let password = credential?.password, !password.isEmpty
        else { return nil }
        let useSsl = source.useSsl
        self.api = SynologyAPI(
            host: host,
            port: source.port ?? MusicSourceType.synology.defaultPort(useSsl: useSsl),
            useSsl: useSsl,
            connectionMode: source.effectiveSynologyConnectionMode
        )
        self.account = account
        self.password = password
        self.deviceId = source.deviceId
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        try await ensureLogin()
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRoot = normalized.isEmpty || normalized == "/"
        let items = isRoot
            ? try await api.listSharedFolders()
            : try await api.listDirectory(path: normalized)
        return items.map { item in
            TVDirEntry(
                name: item.name,
                isDir: item.isDirectory,
                size: item.size,
                path: item.path,
                parentPath: isRoot ? "/" : normalized,
                modifiedDate: item.modifiedTime
            )
        }
    }

    /// 会话过期后 FileStation 会返回未登录,这里按需重新登录一次。
    /// 需要两步验证时抛 `needs2FA`,由扫描页引导去输验证码。
    private func ensureLogin() async throws {
        if didLogin, await api.isLoggedIn { return }
        let result = await api.login(
            account: account,
            password: password,
            deviceName: "Apple TV",
            deviceId: deviceId
        )
        if result.success {
            didLogin = true
            return
        }
        didLogin = false
        if result.needs2FA { throw StreamResolveError.needs2FA }
        throw StreamResolveError.authFailed
    }
}

// MARK: - S3 / S3 兼容对象存储列举

/// 用 PrimuseKit 里那份 SigV4 预签名(播放也用它)签一个 ListObjectsV2 请求,
/// 按 `delimiter=/` 把对象键当成目录树浏览:CommonPrefixes 是子目录,Contents 是文件。
actor TVS3Lister: TVDirectoryLister {
    private let source: MusicSource
    private let accessKey: String
    private let secretKey: String
    private let bucket: String
    private let session: URLSession
    private var clockOffset: TimeInterval

    init?(source: MusicSource, credential: SourceCredential?) {
        let accessKey = credential?.username ?? source.username ?? ""
        guard let secretKey = credential?.password, !secretKey.isEmpty, !accessKey.isEmpty else {
            return nil
        }
        let bucket = (source.basePath ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !bucket.isEmpty else { return nil }
        self.source = source
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.bucket = bucket
        self.clockOffset = S3ClockSkewPolicy.storedOffset(for: source.id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        self.session = URLSession(
            configuration: configuration,
            delegate: TVInsecureTLSDelegate(),
            delegateQueue: nil
        )
    }

    deinit { session.invalidateAndCancel() }

    func list(_ path: String) async throws -> [TVDirEntry] {
        let prefix = TVS3PathPolicy.prefix(for: path)
        let endpoint = (source.host ?? "s3.amazonaws.com").trimmingCharacters(in: .whitespaces)
        let scheme = source.useSsl ? "https" : "http"
        // 桶在路径里还是域名里(阿里云 OSS)、签名地域,与播放的预签名地址同一套。
        let target = S3AddressingPolicy.target(endpoint: endpoint, port: source.port, scheme: scheme,
                                               bucket: bucket, configuredRegion: S3StreamResolver.region(from: source.extraConfig))
        var query: [(String, String)] = [
            ("delimiter", "/"),
            ("list-type", "2"),
            ("max-keys", "1000"),
        ]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }

        var entries: [TVDirEntry] = []
        var continuationToken: String?
        var seenTokens: Set<String> = []
        repeat {
            var pageQuery = query
            if let continuationToken {
                pageQuery.append(("continuation-token", continuationToken))
            }
            let page = try await fetchPage(
                scheme: scheme,
                host: target.host,
                canonicalURI: target.canonicalURI(forKey: ""),
                region: target.region,
                query: pageQuery,
                prefix: prefix
            )
            for item in page.entries {
                entries.append(TVDirEntry(
                    name: item.name,
                    isDir: item.isDirectory,
                    size: item.size,
                    path: TVS3PathPolicy.browsePath(forKey: item.path),
                    modifiedDate: item.modifiedDate,
                    revision: item.revision
                ))
            }
            if page.isTruncated, let nextToken = page.nextContinuationToken {
                guard seenTokens.insert(nextToken).inserted else {
                    throw TVScanError.connectFailed
                }
                continuationToken = nextToken
            } else {
                continuationToken = nil
            }
            try Task.checkCancellation()
        } while continuationToken != nil

        return entries.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private func fetchPage(
        scheme: String,
        host: String,
        canonicalURI: String,
        region: String,
        query: [(String, String)],
        prefix: String
    ) async throws -> S3ParsedListPage {
        for attempt in 0..<2 {
            let signedAt = Date().addingTimeInterval(clockOffset)
            let (amzDate, dateStamp) = S3StreamResolver.timestamps(signedAt)
            guard let url = S3StreamResolver.presignedURL(
                method: "GET",
                scheme: scheme,
                host: host,
                canonicalURI: canonicalURI,
                accessKey: accessKey,
                secretKey: secretKey,
                region: region,
                service: "s3",
                amzDate: amzDate,
                dateStamp: dateStamp,
                expires: 600,
                additionalQuery: query
            ) else {
                throw TVScanError.connectFailed
            }
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { throw TVScanError.connectFailed }
            if attempt == 0,
               let offset = S3ClockSkewPolicy.learnedOffset(
                statusCode: http.statusCode,
                serverDateHeader: http.value(forHTTPHeaderField: "Date"),
                responseBody: data,
                for: source.id
               ) {
                clockOffset = offset
                continue
            }
            if let synced = S3ClockSkewPolicy.synchronizeIfNeeded(
                statusCode: http.statusCode,
                serverDateHeader: http.value(forHTTPHeaderField: "Date"),
                currentOffset: clockOffset,
                for: source.id
            ) {
                clockOffset = synced
            }
            if (400..<500).contains(http.statusCode) {
                plog("⚠️ TV S3 list rejected: HTTP \(http.statusCode) code=\(S3ErrorResponseClassifier.errorCode(in: data) ?? "none")")
            }
            switch http.statusCode {
            case 200...299:
                do {
                    return try S3ListBucketResultParser.parse(data: data, prefix: prefix)
                } catch {
                    throw TVScanError.connectFailed
                }
            case 403 where S3ErrorResponseClassifier.deniesOnlyPrefix(statusCode: 403, code: S3ErrorResponseClassifier.errorCode(in: data), prefix: prefix): throw RemoteLocationUnreadableError.accessDenied(prefix)
            case 401, 403:
                throw StreamResolveError.authFailed
            case 404:
                throw SourceError.pathNotFound(bucket)
            default:
                throw TVScanError.connectFailed
            }
        }
        throw TVScanError.connectFailed
    }
}

/// 对象键与浏览路径的换算:浏览路径以 `/` 开头,对象键不带前导 `/`,目录键以 `/` 结尾。
/// 首尾空格属于合法 S3 键名的一部分,不能在此处裁剪。
enum TVS3PathPolicy {
    static func prefix(for path: String) -> String {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        var key = path
        while key.hasPrefix("/") { key.removeFirst() }
        guard !key.isEmpty else { return "" }
        if !key.hasSuffix("/") { key += "/" }
        return key
    }

    static func browsePath(forKey key: String) -> String {
        var value = key
        while value.hasSuffix("/") { value.removeLast() }
        return value.hasPrefix("/") ? value : "/" + value
    }

    static func displayName(forKey key: String) -> String {
        var value = key
        while value.hasSuffix("/") { value.removeLast() }
        guard let slash = value.lastIndex(of: "/") else { return value }
        return String(value[value.index(after: slash)...])
    }
}

// MARK: - NFS 目录列举

/// 和 `NFSByteReader` 一样用 libnfs(`LibNFSSession`)。根目录列出服务器导出的 export;
/// 进入某个 export 之后走该 export 内的相对路径。路径沿用 `NFSByteReader.parseSelection`
/// 认得的 `nfs::<export>::<相对路径>` 形式,这样扫描出来的歌能直接被播放侧解析。
/// 子路径和修改时间沿用之前 NFSKit 的算法,已扫描的歌不会被当成新文件。
actor TVNFSLister: TVDirectoryLister {
    private let host: String
    private let configuredExport: String?
    private var session: LibNFSSession?
    private var connectedExport: String?

    init?(source: MusicSource) {
        let host = (source.host ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !host.isEmpty else { return nil }
        guard (source.nfsVersion ?? .auto).canStartWithV3OnlyBackend else { return nil }
        self.host = host
        let export = (source.basePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.configuredExport = export.isEmpty ? nil : export
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        let selection = TVNFSPathPolicy.selection(path: path, configuredExport: configuredExport)
        guard let export = selection.export else {
            return try await listExports()
        }
        let relative = selection.relative
        let entries: [LibNFSSession.DirectoryEntry]
        do {
            let session = try await connect(to: export)
            entries = try await session.listDirectory(relative)
        } catch {
            await resetAfterFailure(error)
            throw RemoteLocationUnreadableError.listingFailure(error, path: (export as NSString).appendingPathComponent(relative)) ?? error
        }
        return entries.map { entry in
            TVDirEntry(
                name: entry.name,
                isDir: entry.isNFS3Directory,
                size: Int64(clamping: entry.size),
                path: TVNFSPathPolicy.selectionPath(
                    export: export,
                    relative: (relative as NSString).appendingPathComponent(entry.name)
                ),
                parentPath: path,
                modifiedDate: NFSv3EntryDatePolicy.modifiedDate(
                    seconds: entry.mtimeSeconds,
                    nanoseconds: entry.mtimeNanoseconds
                )
            )
        }
        .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// 根目录:服务器上有哪些 export。源里配置了固定 export 时不再列,直接进去。
    private func listExports() async throws -> [TVDirEntry] {
        if let configuredExport {
            return [
                TVDirEntry(
                    name: (configuredExport as NSString).lastPathComponent,
                    isDir: true,
                    size: 0,
                    path: TVNFSPathPolicy.selectionPath(export: configuredExport, relative: "/"),
                    parentPath: "/"
                )
            ]
        }
        let exports = try await LibNFSSession.exports(
            host: host,
            timeout: RemoteRequestDeadline.standardStallTimeout
        )
        return exports.map { export in
            TVDirEntry(
                name: (export as NSString).lastPathComponent,
                isDir: true,
                size: 0,
                path: TVNFSPathPolicy.selectionPath(export: export, relative: "/"),
                parentPath: "/"
            )
        }
    }

    private func connect(to export: String) async throws -> LibNFSSession {
        let session = self.session ?? LibNFSSession(
            configuration: .init(
                host: host,
                port: nil,
                version: .v3,
                timeout: RemoteRequestDeadline.standardStallTimeout
            ),
            label: "tv.lister"
        )
        self.session = session
        if connectedExport == export { return session }
        try await session.mount(exportPath: export)
        // 等待期间另一次列举可能已经换了会话。
        if self.session === session {
            connectedExport = export
        }
        return session
    }

    /// 请求出错后换一个新会话,下一次列举重新挂载。
    private func resetAfterFailure(_ error: Error) async {
        guard !(error is CancellationError) else { return }
        let stale = session
        session = nil
        connectedExport = nil
        await stale?.unmount()
    }
}

/// NFS 的浏览路径编码。必须与播放侧 `NFSByteReader.parseSelection` 完全一致:
/// `nfs::<base64url(export)>::<base64url(export 内相对路径)>`。用 base64 是因为
/// export 和文件名里都可能出现分隔符,直接拼接会解析歧义。
enum TVNFSPathPolicy {
    static func selectionPath(export: String, relative: String) -> String {
        "nfs::" + base64url(normalizeExport(export)) + "::" + base64url(normalizeRelative(relative))
    }

    static func selection(
        path: String,
        configuredExport: String?
    ) -> (export: String?, relative: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" { return (nil, "/") }
        guard trimmed.hasPrefix("nfs::") else {
            // 没编码过的裸路径:只有源里配置了固定 export 时才可解释。
            return (configuredExport, normalizeRelative(trimmed))
        }
        let payload = String(trimmed.dropFirst("nfs::".count))
        guard let separator = payload.range(of: "::"),
              let export = base64urlDecode(String(payload[..<separator.lowerBound])),
              let relative = base64urlDecode(String(payload[separator.upperBound...]))
        else {
            return (configuredExport, "/")
        }
        return (normalizeExport(export), normalizeRelative(relative))
    }

    static func normalizeExport(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "/" }
        return text.hasPrefix("/") ? text : "/" + text
    }

    static func normalizeRelative(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "/" else { return "/" }
        if !text.hasPrefix("/") { text = "/" + text }
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        return text
    }

    static func base64url(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64urlDecode(_ value: String) -> String? {
        var text = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = text.count % 4
        if padding != 0 { text += String(repeating: "=", count: 4 - padding) }
        guard let data = Data(base64Encoded: text) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - 整库型来源(媒体服务器 / Subsonic 系)

/// 这些来源没有目录树,扫描等于把服务端曲库整体拉下来。连接器本身
/// (`MediaServerSource` / `SubsonicSource`)早就编进了 tvOS target,
/// 这里只负责按来源配置把它们建出来,列举与扫描两处共用。
enum TVServerCatalogConnectorFactory {
    static func make(
        source: MusicSource,
        credential: SourceCredential?
    ) -> (any SongScanningConnector)? {
        let username = credential?.username ?? source.username ?? ""
        let secret = credential?.password ?? ""
        switch source.type {
        case .jellyfin, .emby, .plex:
            guard let kind = MediaServerSource.Kind(sourceType: source.type) else { return nil }
            return MediaServerSource(
                sourceID: source.id,
                kind: kind,
                host: source.host ?? "",
                port: source.port,
                useSsl: source.useSsl,
                basePath: source.basePath,
                username: username,
                secret: secret,
                authType: source.authType,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname,
                excludedLibraryIDs: Set(source.excludedServerLibraryIDs)
            )
        case .subsonic, .navidrome, .airsonic, .gonic, .zspace:
            return SubsonicSource(
                sourceID: source.id,
                sourceType: source.type,
                host: source.host ?? "",
                port: source.port,
                useSsl: source.useSsl,
                basePath: source.basePath,
                username: username,
                password: secret,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname,
                excludedLibraryIDs: Set(source.excludedServerLibraryIDs)
            )
        case .songloft:
            // 扫描仍走更早接通的 `TVSongloftLister`;这里造连接器是为了取歌单与收藏。
            return SongloftSource(
                sourceID: source.id,
                host: source.host ?? "",
                port: source.port,
                useSSL: source.useSsl,
                basePath: source.basePath,
                username: username,
                password: secret,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname
            )
        default:
            return nil
        }
    }
}

/// 整库型来源的「目录浏览」:没有目录可选,只验证能不能连上。
actor TVServerCatalogLister: TVDirectoryLister {
    private let source: MusicSource
    private let credential: SourceCredential?

    init(source: MusicSource, credential: SourceCredential?) {
        self.source = source
        self.credential = credential
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        guard path == "/" else { return [] }
        guard let connector = TVServerCatalogConnectorFactory.make(
            source: source,
            credential: credential
        ) else {
            throw TVScanError.unsupported
        }
        try await connector.connect()
        await connector.disconnect()
        return []
    }
}

// MARK: - 威联通 File Station 目录列举

/// 与群晖同构:复用 iOS / macOS 那份 `QnapAPI`(纯 Foundation),电视端只做映射。
actor TVQnapLister: TVDirectoryLister {
    private let api: QnapAPI
    private let account: String
    private let password: String
    private var didLogin = false

    init?(source: MusicSource, credential: SourceCredential?) {
        let host = (source.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              let account = credential?.username, !account.isEmpty,
              let password = credential?.password, !password.isEmpty
        else { return nil }
        let useSsl = source.useSsl
        self.api = QnapAPI(
            host: host,
            port: source.port ?? MusicSourceType.qnap.defaultPort(useSsl: useSsl),
            useSsl: useSsl
        )
        self.account = account
        self.password = password
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        try await ensureLogin()
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRoot = normalized.isEmpty || normalized == "/"
        let items = isRoot
            ? try await api.listSharedFolders()
            : try await api.listDirectory(path: normalized)
        return items.map { item in
            TVDirEntry(
                name: item.name,
                isDir: item.isDirectory,
                size: item.size,
                path: item.path,
                parentPath: isRoot ? "/" : normalized,
                modifiedDate: item.modifiedDate
            )
        }
    }

    private func ensureLogin() async throws {
        if didLogin, await api.sid != nil { return }
        let result = await api.login(account: account, password: password)
        if result.success {
            didLogin = true
            return
        }
        didLogin = false
        if result.needs2FA { throw StreamResolveError.needs2FA }
        throw StreamResolveError.authFailed
    }
}

// MARK: - 绿联 NAS 目录列举

actor TVUgreenLister: TVDirectoryLister {
    private let api: UgreenAPI
    private let account: String
    private let password: String
    private var didLogin = false

    init?(source: MusicSource, credential: SourceCredential?) {
        let host = (source.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty,
              let account = credential?.username, !account.isEmpty,
              let password = credential?.password, !password.isEmpty
        else { return nil }
        let useSsl = source.useSsl
        self.api = UgreenAPI(
            host: host,
            port: source.port ?? MusicSourceType.ugreen.defaultPort(useSsl: useSsl),
            useSsl: useSsl
        )
        self.account = account
        self.password = password
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        try await ensureLogin()
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRoot = normalized.isEmpty || normalized == "/"
        let items = isRoot
            ? try await api.listSharedFolders()
            : try await api.listDirectory(path: normalized)
        return items.map { item in
            TVDirEntry(
                name: item.name,
                isDir: item.isDirectory,
                size: item.size,
                path: item.path,
                parentPath: isRoot ? "/" : normalized
            )
        }
    }

    private func ensureLogin() async throws {
        if didLogin, await api.isLoggedIn { return }
        let result = await api.login(account: account, password: password)
        if result.success {
            didLogin = true
            return
        }
        didLogin = false
        if result.needs2FA { throw StreamResolveError.needs2FA }
        throw StreamResolveError.authFailed
    }
}

/// 源内相对路径与服务器上完整路径之间的换算(源可以配置一个基准目录)。
enum TVServerPathPolicy {
    static func providerPath(base: String, path: String) -> String {
        let cleanBase = normalize(base)
        let cleanPath = normalize(path)
        if cleanBase.isEmpty { return cleanPath.isEmpty ? "/" : cleanPath }
        if cleanPath.isEmpty { return cleanBase }
        return cleanBase + cleanPath
    }

    static func sourcePath(base: String, providerPath: String) -> String {
        let cleanBase = normalize(base)
        let cleanProvider = normalize(providerPath)
        guard !cleanBase.isEmpty, cleanProvider.hasPrefix(cleanBase) else {
            return cleanProvider.isEmpty ? "/" : cleanProvider
        }
        let stripped = String(cleanProvider.dropFirst(cleanBase.count))
        return stripped.isEmpty ? "/" : stripped
    }

    /// 统一成「以 / 开头、不以 / 结尾」;根目录归一成空串,便于直接拼接。
    private static func normalize(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != "/" else { return "" }
        if !text.hasPrefix("/") { text = "/" + text }
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

// MARK: - SMB 目录列举(AMSMB2)

actor TVSMBLister: TVDirectoryLister {
    private let serverURL: URL
    private let credential: URLCredential
    private let configuredShare: String
    private var manager: SMB2Manager?
    private var connectedShare: String?

    init?(source: MusicSource, credential cred: SourceCredential?) {
        let host = (source.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        let port = source.port ?? 445
        guard let url = SMBURLPolicy.serverURL(connectHost: host, port: port) else { return nil }
        serverURL = url
        // 和 iOS 的 SMBSource 一样:用户名去掉两端空白,密码原样用(密码里的空格也是密码)。
        let user = NetworkCredentialPolicy.username(cred?.username ?? source.username ?? "")
        let pass = NetworkCredentialPolicy.password(cred?.password ?? "")
        let isGuest = user.isEmpty && pass.isEmpty
        credential = URLCredential(user: isGuest ? "guest" : user, password: pass, persistence: .forSession)
        configuredShare = (source.shareName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    deinit {
        // 释放仍连着的会话时 AMSMB2 会在放手的那个线程上同步登出;这里留着的会话
        // 没有在途请求(卡住的已退役),登出沿用 AMSMB2 原来的等待上限。
        manager?.timeout = RemoteRequestDeadline.standardStallTimeout
    }

    private func ensureManager() throws -> SMB2Manager {
        if let manager { return manager }
        guard let m = SMB2Manager(url: serverURL, credential: credential) else {
            throw TVScanError.connectFailed
        }
        // 会话本身不放弃请求,时限由 `awaitRequest` 在外面计(见 `RemoteRequestDeadline`)。
        m.timeout = RemoteRequestDeadline.libraryTimeout
        manager = m
        return m
    }

    func list(_ path: String) async throws -> [TVDirEntry] {
        let m = try ensureManager()
        do {
            return try await listWhileConnected(path, on: m)
        } catch {
            retireManagerIfRequestAbandoned(m, after: error)
            throw RemoteLocationUnreadableError.listingFailure(error, path: path) ?? error
        }
    }

    /// See `SMBSessionDisposalPolicy`: a session whose request was abandoned
    /// before its reply arrived must not be closed or released, so it is parked
    /// in the retirement store and simply stops being used. The session is
    /// passed in because a concurrent listing may already have replaced it.
    private func retireManagerIfRequestAbandoned(_ session: SMB2Manager, after error: Error) {
        let nsError = error as NSError
        guard SMBSessionDisposalPolicy.mayHaveAbandonedRequest(
                  errorDomain: nsError.domain,
                  errorCode: nsError.code
              ) else { return }
        RemoteRetiredSessions.shared.retire(session)
        if manager === session {
            manager = nil
            connectedShare = nil
        }
    }

    /// Every AMSMB2 call goes through here: the session never gives up on a
    /// request by itself, this stops waiting after AMSMB2's former 60 s and
    /// reports `ETIMEDOUT`, and `list` then retires the still busy session.
    private static func awaitRequest<T: Sendable>(
        stallTimeout: TimeInterval = RemoteRequestDeadline.standardStallTimeout,
        _ operation: @escaping @Sendable (RemoteRequestDeadline.Activity) async throws -> T
    ) async throws -> T {
        try await RemoteRequestDeadline.run(stallTimeout: stallTimeout, operation: operation)
    }

    private func listWhileConnected(_ path: String, on m: SMB2Manager) async throws -> [TVDirEntry] {
        let (share, rel) = SMBByteReader.resolve(share: configuredShare, path: path)
        // 服务器根(未指定 share):列出可见共享当作一级目录。
        if share.isEmpty {
            let shares = try await Self.awaitRequest { _ in try await m.listShares(enumerateHidden: true) }
            return shares
                .filter { SMBURLPolicy.isUserVisibleShare($0.name) }
                .map { TVDirEntry(name: $0.name, isDir: true, size: 0, path: "/\($0.name)") }
                .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        }
        if connectedShare != share {
            if connectedShare != nil {
                connectedShare = nil
                do {
                    try await Self.awaitRequest { _ in try await m.disconnectShare() }
                } catch {
                    // 断开失败本来无所谓,但卡在请求中间的会话不能再拿去连新 share。
                    let nsError = error as NSError
                    if SMBSessionDisposalPolicy.mayHaveAbandonedRequest(
                        errorDomain: nsError.domain,
                        errorCode: nsError.code
                    ) {
                        throw error
                    }
                }
            }
            try await Self.awaitRequest { _ in try await m.connectShare(name: share) }
            connectedShare = share
        }
        return try await Self.awaitRequest(stallTimeout: RemoteRequestDeadline.listingStallTimeout) { _ in
            let items = try await m.contentsOfDirectory(atPath: rel)
            return items.compactMap { item -> TVDirEntry? in
                let name = item[.nameKey] as? String ?? ""
                guard !name.isEmpty, !name.hasPrefix(".") else { return nil }
                let isDir = (item[.fileResourceTypeKey] as? URLFileResourceType) == .directory
                let size = item[.fileSizeKey] as? Int64 ?? 0
                let modifiedDate = item[.contentModificationDateKey] as? Date
                let revision = modifiedDate.map {
                    "smb:\(size):\(Int64($0.timeIntervalSince1970))"
                }
                return TVDirEntry(
                    name: name,
                    isDir: isDir,
                    size: size,
                    path: Self.append(path, name),
                    parentPath: path,
                    modifiedDate: modifiedDate,
                    revision: revision
                )
            }
            .sorted { ($0.isDir ? 0 : 1, $0.name) < ($1.isDir ? 0 : 1, $1.name) }
        }
    }

    private static func append(_ base: String, _ name: String) -> String {
        base == "/" ? "/\(name)" : "\(base)/\(name)"
    }
}

enum TVScanError: Error { case connectFailed, unsupported, maximumDepthExceeded }

private enum TVScanPipelineError: Error {
    case skeletonDelivery(String)
    case metadataDelivery(String)

    var message: String {
        switch self {
        case .skeletonDelivery(let message), .metadataDelivery(let message):
            return message
        }
    }
}

private enum TVScanBatchKind {
    case skeleton
    case metadata
}

struct TVScanResult: Sendable {
    // crash-pattern: allow library-array-property 单个源一轮走查交回的结果行(剪枝提交后即放掉)
    let songs: [Song]
    let enumerationCompleted: Bool
    let metadataCompleted: Bool
    let metadataFailureCount: Int
    let completion: TVScanCompletion
    let resumeState: SourceScanResumeState
    /// The server added or removed rows while the walk paged. Everything read
    /// is kept, but rows that slid past the cursor were never seen, so their
    /// absence is no reason to remove them.
    var catalogDriftObserved = false
    /// A directory an older checkpoint still listed was gone and got skipped.
    /// Songs under it were not listed this time, so this walk cannot vouch for
    /// their removal either; the next full walk lists its parent and can.
    var listingGapObserved = false

    /// The walk reached the end: its songs may be committed as a finished scan.
    var canCommit: Bool {
        guard enumerationCompleted else { return false }
        switch completion {
        case .completed, .completedWithMetadataFailures:
            return true
        case .enumerationFailed, .skeletonDeliveryFailed,
             .metadataDeliveryFailed, .cancelled:
            return false
        }
    }

    /// The walk also saw one still catalogue, so songs it did not list are gone.
    var canPrune: Bool {
        canCommit && !catalogDriftObserved && !listingGapObserved
    }
}

typealias TVScanBatchHandler = @MainActor @Sendable ([Song]) async throws -> Void
typealias TVScanCheckpointHandler = @MainActor @Sendable (
    SourceScanResumeState
) async throws -> Void

// MARK: - 扫描服务(走查选中目录 → 路径式建 Song)

@MainActor
@Observable
final class TVSourceScanner {

    var phase: Phase = .idle
    var indexed: Int = 0
    var currentFile: String = ""
    var metadataIssueCount = 0
    var needsTwoFactor = false
    /// Set by a server-catalogue walk that saw the catalogue move under it.
    @ObservationIgnored private var catalogDriftObserved = false
    private let metadataInspections: TVMetadataInspectionStore
    @ObservationIgnored var readingEnvironment: (Bool) -> MetadataReadingEnvironment
    @ObservationIgnored private let readingMode: () -> MetadataReadingMode
    @ObservationIgnored private let readMetadata: @Sendable (
        Song, SidecarDirectoryIndex<TVDirEntry>, TVMetadataReaderPool
    ) async -> TVMetadataEnrichmentResult
    @ObservationIgnored private var metadataScheduler: MetadataReadScheduler<Int, TVMetadataEnrichmentResult>?
    /// 读标签阶段每 100 首打一行耗时拆分(见 `logScanReadWindow`)。
    @ObservationIgnored private var scanReadWindow = TVScanReadStatistics()
    @ObservationIgnored private var scanReadWindowStartedAt: TimeInterval = 0

    init(
        metadataInspections: TVMetadataInspectionStore = .shared,
        readingEnvironment: @escaping (Bool) -> MetadataReadingEnvironment = {
            .current(playbackActive: false, offlineSource: $0)
        },
        readingMode: @escaping () -> MetadataReadingMode = {
            MetadataReadingMode.resolve(
                storedValue: UserDefaults.standard.string(forKey: MetadataBackfillExecutionPolicy.readingModeDefaultsKey),
                legacyFastEnabled: UserDefaults.standard.bool(forKey: MetadataBackfillExecutionPolicy.highPerformanceAfterScanDefaultsKey)
            )
        },
        readMetadata: @escaping @Sendable (
            Song, SidecarDirectoryIndex<TVDirEntry>, TVMetadataReaderPool
        ) async -> TVMetadataEnrichmentResult = {
            await TVMetadataEnricher.enrich(song: $0, sidecars: $1, using: $2)
        }
    ) {
        self.metadataInspections = metadataInspections
        self.readingEnvironment = readingEnvironment
        self.readingMode = readingMode
        self.readMetadata = readMetadata
    }

    private var fnMusicClients: [String: FnMusicClientCacheEntry] = [:]
}

extension TVSourceScanner {
    enum Phase: Equatable { case idle, browsing, scanning, done, failed(String) }

    /// 一行拆出读标签的耗时:每首从开始读到读完(songMs)、其中花在远端请求上的
    /// (netMsPerSong,并发时各请求分别计时)、请求延迟分位、失败与超时,以及当时的
    /// 并发、请求间休息和热状态。songMs 与 netMsPerSong 的差大致是解析、写封面歌词与排队。
    private func logScanReadWindow(
        _ readerPool: TVMetadataReaderPool,
        limits: MetadataBackfillExecutionLimits,
        final: Bool
    ) async {
        var window = scanReadWindow
        scanReadWindow = TVScanReadStatistics()
        window.merge(await readerPool.takeReadStatistics())
        let now = ProcessInfo.processInfo.systemUptime
        let wall = now - scanReadWindowStartedAt
        scanReadWindowStartedAt = now
        guard window.songs > 0 || window.requests > 0 else { return }
        let readSongs = max(1, window.songs - window.reusedSongs)
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        let networkMsPerSong = Int(window.networkSeconds * 1000 / Double(readSongs))
        let kilobytesPerSong = window.bytes / 1024 / Int64(readSongs)
        let fields: [String] = [
            "songs=\(window.songs)",
            "reused=\(window.reusedSongs)",
            "wall=" + String(format: "%.1f", wall) + "s",
            "songMs=\(window.averageReadSongMilliseconds)",
            "netMsPerSong=\(networkMsPerSong)",
            "requests=\(window.requests)",
            "KBPerSong=\(kilobytesPerSong)",
            "reqP50Ms=\(Int(window.requestPercentile(0.5) * 1000))",
            "reqP90Ms=\(Int(window.requestPercentile(0.9) * 1000))",
            "failures=\(window.failures)",
            "timeouts=\(window.timeouts)",
            "workers=\(limits.workerCount)",
            "delayMs=\(Int(limits.interRequestDelay * 1000))",
            "thermal=" + thermal,
        ]
        plog("📡 TV scan reads " + fields.joined(separator: " ") + (final ? " final" : ""))
    }

    func readingConfigurationChanged() {
        metadataScheduler?.configurationChanged()
    }

    private static let maximumScanDepth = 64
    /// 整库型来源:没有目录树,扫描 = 把服务端曲库整体拉下来。
    static let serverCatalogTypes: Set<MusicSourceType> = [
        .fnMusic, .daoliyu, .songloft, .audiobookshelf, .synologyAudioStation, .tingReader,
        .jellyfin, .emby, .plex,
        .subsonic, .navidrome, .airsonic, .gonic, .zspace,
    ]

    private static let daoLiYuPageSize = 100

    private struct DirectoryWork: Sendable {
        let path: String
        let depth: Int
    }

    private struct ScanItem: Sendable {
        var song: Song
        let candidate: Song
        let existing: Song?
        let sidecars: SidecarDirectoryIndex<TVDirEntry>
    }

    /// 一次扫描里对文件夹封面图版本的核对(见 `SidecarCoverRevisionTracker`)。
    private struct CoverRevisionPass {
        let sourceID: String
        var tracker: SidecarCoverRevisionTracker?
        /// 丢掉了缓存封面的歌和专辑,扫完让在屏封面重读。
        var refreshedIDs: Set<String> = []
        var checkedAlbumIDs: Set<String> = []
    }

    private struct CueTrackDescriptor: Sendable {
        let cuePath: String
        /// Listed name of the sheet. On ID-addressed providers `cuePath` is an
        /// opaque identifier, and per-track lyric names can be keyed off this.
        let cueName: String
        let albumTitle: String?
        let albumPerformer: String?
        let genre: String?
        let year: Int?
        let format: AudioFormat
        let track: CueTrack
    }

    private struct FnMusicClientConfiguration: Equatable {
        let host: String?
        let port: Int?
        let useSSL: Bool
        let basePath: String?
        let connectionMode: FnMusicConnectionMode
        let sourceUsername: String?
        let credential: SourceCredential?
    }

    private struct FnMusicClientCacheEntry {
        let configuration: FnMusicClientConfiguration
        let client: FnMusicServiceClient
    }

    /// 构造源对应的目录列举器。飞牛音乐没有目录树，lister 只校验真实音乐服务。
    func makeLister(source: MusicSource, credential: SourceCredential?) -> TVDirectoryLister? {
        if source.usesConnectionRoutes {
            let candidates = source.connectionCandidates.compactMap { candidate -> TVRoutedDirectoryListerCandidate? in
                if candidate.kind == .palveniConnect {
                    guard let lister = palveniConnectLister(candidate, source: source, credential: credential) else { return nil }
                    return TVRoutedDirectoryListerCandidate(kind: candidate.kind, endpoint: nil, lister: lister)
                }
                let routedSource = source.applyingConnectionCandidate(candidate)
                guard let lister = makeSingleLister(source: routedSource, credential: credential) else {
                    return nil
                }
                return TVRoutedDirectoryListerCandidate(kind: candidate.kind, endpoint: candidate.endpoint, lister: lister)
            }
            guard candidates.isEmpty == false else { return nil }
            return TVRoutedDirectoryLister(sourceID: source.id, candidates: candidates)
        }
        return makeSingleLister(source: source, credential: credential)
    }

    func makeSingleLister(
        source: MusicSource,
        credential: SourceCredential?
    ) -> TVDirectoryLister? {
        switch source.type {
        case .local where TVLocalTransferSource.isOwned(source): return TVLocalDirectoryLister()
        case .smb: return TVSMBLister(source: source, credential: credential)
        case let type where TVCloudConnectorFactory.supportedTypes.contains(type):
            // 云盘全部走 iOS / macOS 那套连接器,列目录逻辑三端同码。
            guard let connector = TVCloudConnectorFactory.makeConnector(source: source) else {
                return nil
            }
            let sourceID = source.id
            let sourceType = source.type
            return TVConnectorLister(
                connector: connector,
                usesStableProviderSongIdentity: true,
                prepare: {
                    await TVCloudConnectorFactory.seedKeychainIfNeeded(
                        sourceID: sourceID, type: sourceType, credential: credential
                    )
                }
            )
        case .sftp:
            guard let connector = TVSFTPConnectorFactory.make(source: source, credential: credential) else {
                return nil
            }
            return TVConnectorLister(connector: connector)
        case .upnp:
            // UPnP 的「根」是 ContentDirectory 的 0 号容器,不是文件系统路径。
            return TVConnectorLister(connector: UPnPSource(sourceID: source.id))
        case .synology:
            return TVSynologyLister(source: source, credential: credential)
        case .qnap:
            return TVQnapLister(source: source, credential: credential)
        case .webdav, .infiniCloud:
            return TVWebDAVDirectoryLister(source: source, credential: credential)
        case .ftp:
            return TVFTPLister(source: source, credential: credential)
        case .jellyfin, .emby, .plex, .subsonic, .navidrome, .airsonic, .gonic, .zspace:
            return TVServerCatalogLister(source: source, credential: credential)
        case .nfs:
            return TVNFSLister(source: source)
        case .s3:
            return TVS3Lister(source: source, credential: credential)
        case .ugreen:
            return TVUgreenLister(source: source, credential: credential)
        case .fnMusic:
            return TVFnMusicLister(client: fnMusicClient(source: source, credential: credential))
        case .daoliyu:
            return TVDaoLiYuLister(client: DaoLiYuServiceClient(source: source, credential: credential))
        case .audiobookshelf:
            return TVAudiobookshelfLister(client: AudiobookshelfServiceClient(source: source, credential: credential))
        case .tingReader:
            return TVTingReaderLister(client: TingReaderServiceClient(source: source, credential: credential))
        case .songloft:
            return TVSongloftLister(client: SongloftServiceClient(source: source, credential: credential))
        case .synologyAudioStation:
            return TVSynologyAudioStationLister(
                client: SynologyAudioStationClient(
                    source: source, credential: credential,
                    deviceName: source.deviceId?.isEmpty == false ? SynologyAudioStationStreamResolver.trustedDeviceName : nil
                )
            )
        default: return nil
        }
    }

    var supportsScanning: Bool { false }   // 占位,实例方法在 makeLister 判定

    /// 浏览一层目录(给选目录页用)。
    func browse(lister: TVDirectoryLister, path: String) async throws -> [TVDirEntry] {
        try Task.checkCancellation()
        let entries = try await lister.list(path)
        try Task.checkCancellation()
        return entries
    }

    /// 两阶段扫描：目录枚举每满 20 首立即发布可播放骨架，完整枚举后再以有限
    /// 并发读取标签并回填。只有 `enumerationCompleted` 的结果可用于删除未见歌曲；
    /// 扫描器不会自行进入 `.done`，必须等 Store 持久化成功后调用
    /// `markPersistedScanComplete()`。
    func scan(
        source: MusicSource,
        lister: TVDirectoryLister,
        dirs: [String],
        credential: SourceCredential?,
        existingSongs: [Song],
        rereadMetadata: Bool = false,
        defersMetadata: Bool = false,
        scanStartedAt: Date = Date(),
        resumeState: SourceScanResumeState? = nil,
        onCheckpoint: TVScanCheckpointHandler? = nil,
        onSkeletonBatch: @escaping TVScanBatchHandler,
        onMetadataBatch: @escaping TVScanBatchHandler
    ) async -> TVScanResult {
        phase = .scanning
        indexed = 0
        currentFile = ""
        metadataIssueCount = 0
        needsTwoFactor = false
        if Self.serverCatalogTypes.contains(source.type) {
            return await scanServerCatalog(
                source: source,
                credential: credential,
                existingSongs: existingSongs,
                rereadMetadata: rereadMetadata,
                onSkeletonBatch: onSkeletonBatch
            )
        }
        return await scanDirectories(
            source: source,
            lister: lister,
            dirs: dirs,
            credential: credential,
            existingSongs: existingSongs,
            rereadMetadata: rereadMetadata,
            defersMetadata: defersMetadata && !rereadMetadata,
            localImportDate: source.type == .local ? ServerSongCatalogMergePolicy.normalizedAddedDate(scanStartedAt) : nil,
            resumeState: rereadMetadata ? nil : resumeState,
            onCheckpoint: onCheckpoint,
            onSkeletonBatch: onSkeletonBatch,
            onMetadataBatch: onMetadataBatch
        )
    }

    func prepareDeferredMetadata(sourceID: String, index: [String: SourceSyncIndexedItem]) async {
        await metadataInspections.observeCommittedIndex(sourceID: sourceID, index: index)
    }

    /// Inventory already contains sidecar references; no directory walk is needed here.
    @discardableResult
    func enrichDeferredMetadata(
        songs: [Song], source: MusicSource, credential: SourceCredential?,
        apply: @escaping TVScanBatchHandler
    ) async throws -> Set<String> {
        let pool = TVMetadataReaderPool(source: source, credential: credential)
        var batch: [Song] = []
        var failedIDs: Set<String> = []
        do {
            for song in songs {
                try Task.checkCancellation()
                if await metadataInspections.isCurrent(song) { continue }
                let result = await readMetadata(song, SidecarDirectoryIndex<TVDirEntry>([]), pool)
                try Task.checkCancellation()
                if result.status != .enriched || !result.inspectionComplete { failedIDs.insert(song.id) }
                if result.status == .enriched {
                    batch.append(result.song)
                    await metadataInspections.record(result.song, complete: result.inspectionComplete)
                }
                if batch.count >= 16 {
                    try await apply(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty { try await apply(batch) }
            await metadataInspections.flush()
            await pool.closeAll()
            return failedIDs
        } catch {
            await metadataInspections.flush()
            await pool.closeAll()
            throw error
        }
    }

    /// Temporary source-compatibility wrapper for callers migrating to the
    /// streaming contract. It intentionally does not mark the scan done.
    func scan(
        source: MusicSource,
        lister: TVDirectoryLister,
        dirs: [String],
        credential: SourceCredential?
    ) async -> [Song]? {
        let result = await scan(
            source: source,
            lister: lister,
            dirs: dirs,
            credential: credential,
            existingSongs: [],
            onSkeletonBatch: { _ in },
            onMetadataBatch: { _ in }
        )
        switch result.completion {
        case .completed, .completedWithMetadataFailures:
            return result.songs
        case .enumerationFailed, .skeletonDeliveryFailed,
             .metadataDeliveryFailed, .cancelled:
            return nil
        }
    }

    func markPersistedScanComplete() {
        phase = .done
        currentFile = ""
    }

    private func scanServerCatalog(
        source: MusicSource,
        credential: SourceCredential?,
        existingSongs: [Song],
        rereadMetadata: Bool,
        onSkeletonBatch: @escaping TVScanBatchHandler
    ) async -> TVScanResult {
        catalogDriftObserved = false
        let existingByID = Self.existingSongsByCanonicalID(existingSongs)
        let existingByLocation = Self.existingSongsByLocation(existingSongs)
        // Navidrome 0.64 换掉了几乎所有歌曲 ID；按路径里的服务端 ID 接回原来那一行，
        // 否则整库都会变成新歌，旧行随后被当成删除。
        let songIDsByServerSongID: [String: String] = source.type.isSubsonicFamily
            ? SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(existingSongs) {
                NavidromeCanonicalIDPolicy.canonicalID($0)
            }
            : [:]
        var songsByID: [String: Song] = [:]
        var songOrder: [String] = []
        var discoveredIDs: Set<String> = []
        var pendingBatch: [Song] = []

        let accept: (Song) async throws -> Void = { rawSong in
            try Task.checkCancellation()
            var candidate = rawSong
            candidate.id = TVScanPipelinePolicy.canonicalSongID(candidate.id)
            if let carried = SubsonicSongIdentityCarryPolicy.carriedSongID(
                for: candidate,
                isExistingSongID: { existingByID[TVScanPipelinePolicy.canonicalSongID($0)] != nil },
                songIDsByServerSongID: songIDsByServerSongID
            ) {
                candidate.id = TVScanPipelinePolicy.canonicalSongID(carried)
            }
            let existing = existingByID[candidate.id]
                ?? existingByLocation[Self.locationKey(candidate)]
            let song = rereadMetadata
                ? Self.rereadServerSong(existing: existing, incoming: candidate)
                : TVScanPipelinePolicy.reconciledSkeleton(existing: existing, candidate: candidate)
            if discoveredIDs.insert(song.id).inserted {
                songOrder.append(song.id)
            }
            songsByID[song.id] = song
            pendingBatch.append(song)
            self.indexed = discoveredIDs.count
            self.currentFile = song.title
            if pendingBatch.count >= TVScanPipelinePolicy.publicationBatchSize {
                let batch = Array(
                    pendingBatch.prefix(TVScanPipelinePolicy.publicationBatchSize)
                )
                do {
                    try await onSkeletonBatch(batch)
                    pendingBatch.removeFirst(batch.count)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw TVScanPipelineError.skeletonDelivery(
                        error.localizedDescription
                    )
                }
            }
        }

        do {
            if source.type == .fnMusic {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanFnMusic(
                        source: routedSource,
                        credential: credential,
                        onSong: accept
                    )
                }
            } else if source.type == .songloft {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanSongloft(source: routedSource, credential: credential, onSong: accept)
                }
            } else if source.type == .audiobookshelf {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanAudiobookshelf(source: routedSource, credential: credential, onSong: accept)
                }
            } else if source.type == .tingReader {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanTingReader(source: routedSource, credential: credential, onSong: accept)
                }
            } else if source.type == .synologyAudioStation {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanSynologyAudioStation(
                        source: routedSource,
                        credential: credential,
                        onSong: accept
                    )
                }
            } else if source.type == .jellyfin || source.type == .emby || source.type == .plex {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanMediaServer(
                        source: routedSource,
                        credential: credential,
                        onSong: accept
                    )
                }
            } else if source.type.isSubsonicFamily {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanSubsonic(
                        source: routedSource,
                        credential: credential,
                        onSong: accept
                    )
                }
            } else {
                _ = try await withRoutedSource(source) { routedSource in
                    try await self.scanDaoLiYu(
                        source: routedSource,
                        credential: credential,
                        onSong: accept
                    )
                }
            }
            try Task.checkCancellation()
            try await flush(
                &pendingBatch,
                to: onSkeletonBatch,
                ignoringCancellation: false
            )
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: true,
                metadataCompleted: true,
                metadataFailureCount: 0,
                completion: .completed,
                resumeState: SourceScanResumeState(pendingDirectories: []),
                catalogDriftObserved: catalogDriftObserved
            )
        } catch is CancellationError {
            try? await flush(
                &pendingBatch,
                to: onSkeletonBatch,
                ignoringCancellation: true
            )
            phase = .idle
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: 0,
                completion: .cancelled,
                resumeState: SourceScanResumeState(pendingDirectories: [])
            )
        } catch let error as TVScanPipelineError {
            try? await flush(
                &pendingBatch,
                to: onSkeletonBatch,
                ignoringCancellation: true
            )
            let message = error.message
            phase = .failed(message)
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: 0,
                completion: .skeletonDeliveryFailed(message),
                resumeState: SourceScanResumeState(pendingDirectories: [])
            )
        } catch {
            try? await flush(
                &pendingBatch,
                to: onSkeletonBatch,
                ignoringCancellation: true
            )
            if let resolveError = error as? StreamResolveError, case .needs2FA = resolveError {
                needsTwoFactor = true
            }
            let message = scanErrorMessage(error)
            phase = .failed(message)
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: 0,
                completion: .enumerationFailed(message),
                resumeState: SourceScanResumeState(pendingDirectories: [])
            )
        }
    }

    static func rereadServerSong(existing: Song?, incoming: Song) -> Song {
        var song = incoming
        if let existing {
            if !ServerSongCatalogMergePolicy.contentChanged(existing: existing, incoming: incoming) {
                song.coverArtFileName = song.coverArtFileName ?? existing.coverArtFileName
                song.artistArtworkFileName = song.artistArtworkFileName ?? existing.artistArtworkFileName
                song.lyricsFileName = song.lyricsFileName ?? existing.lyricsFileName
                song.lyricsText = song.lyricsText ?? existing.lyricsText
                song.mvPath = song.referencedMusicVideoPath ?? existing.referencedMusicVideoPath
                song.bitRate = song.bitRate ?? existing.bitRate
                song.sampleRate = song.sampleRate ?? existing.sampleRate
                song.bitDepth = song.bitDepth ?? existing.bitDepth
                song.contentMetadata = SongContentMetadata.merging(previous: existing.contentMetadata, incoming: incoming.contentMetadata)
                song.audioCodec = song.audioCodec ?? existing.audioCodec
                song.replayGainTrackGain = song.replayGainTrackGain ?? existing.replayGainTrackGain
                song.replayGainTrackPeak = song.replayGainTrackPeak ?? existing.replayGainTrackPeak
                song.replayGainAlbumGain = song.replayGainAlbumGain ?? existing.replayGainAlbumGain
                song.replayGainAlbumPeak = song.replayGainAlbumPeak ?? existing.replayGainAlbumPeak
                if song.duration <= 0 { song.duration = existing.duration }
            }
            song = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: song)
            song = ServerSongCatalogMergePolicy.mergingAddedDates(
                existing: existing, incoming: incoming, into: song
            )
        }
        MusicLibrary.fillDerivedIDs(&song)
        return song
    }

    private func scanDirectories(
        source: MusicSource,
        lister: TVDirectoryLister,
        dirs: [String],
        credential: SourceCredential?,
        existingSongs: [Song],
        rereadMetadata: Bool,
        defersMetadata: Bool,
        localImportDate: Date?,
        resumeState suppliedResumeState: SourceScanResumeState?,
        onCheckpoint: TVScanCheckpointHandler?,
        onSkeletonBatch: @escaping TVScanBatchHandler,
        onMetadataBatch: @escaping TVScanBatchHandler
    ) async -> TVScanResult {
        let existingByID = Self.existingSongsByCanonicalID(existingSongs)
        let existingByLocation = Self.existingSongsByLocation(existingSongs)
        let existingCueSongsByPath = Dictionary(
            grouping: existingSongs.filter {
                $0.sourceID == source.id && $0.isCueTrack
            },
            by: \.filePath
        )
        var state: SourceScanResumeState
        let isResuming = suppliedResumeState?.isUsable == true
            && suppliedResumeState?.pendingDirectories.isEmpty == false
        if isResuming, let suppliedResumeState {
            state = Self.reconciledResumeState(suppliedResumeState)
        } else {
            state = SourceScanResumeState(pendingDirectories: TVScanPipelinePolicy.normalizedScanRoots(dirs))
        }

        var queue = state.pendingDirectories.map { DirectoryWork(path: $0, depth: 0) }
        var scheduledDirectories = Set(queue.map(\.path))
        let completedDirectories = Set(
            state.index.values.lazy.compactMap { item in
                item.isDirectory && item.seenEpoch > 0 ? item.path : nil
            }
        )
        queue.removeAll { completedDirectories.contains($0.path) }
        state.pendingDirectories = queue.map(\.path)
        var items: [ScanItem] = []
        var songsByID: [String: Song] = [:]
        var songOrder: [String] = []
        var discoveredIDs = state.encounteredSongIDs
        var pendingSkeletonBatch: [Song] = []
        var skippedMissingDirectory = false
        // 以前扫进来、落在系统文件夹(@eaDir、#recycle……)里的歌按文件夹分好:不进那些文件夹,走到时照旧留着(记在它的索引项上)。
        let systemFolderSongs = ScanSystemFolderPolicy.songsBySystemFolder(existingSongs, folders: TVNFSPathPolicy.systemFolders(enclosing:))
        let selectedRoots = Set(TVScanPipelinePolicy.normalizedScanRoots(dirs))
        var songsSinceCheckpoint = 0
        var lastCheckpointAt = Date()
        let readerPool = TVMetadataReaderPool(source: source, credential: credential, rereadMetadata: rereadMetadata)
        let cueSheetCache = CueSheetScanCache(directory: CueSheetScanCache.directory(sourceID: source.id))
        var coverRevisions = CoverRevisionPass(sourceID: source.id)
        // 分碟子文件夹 → 上一层专辑文件夹的封面图(没有封面也记下)。
        var discFolderParentCovers: [String: TVDirEntry?] = [:]
        // 读标签也在这次扫描里做完,在屏封面等新图存好再重读。
        defer { Self.finishCoverRevisions(coverRevisions) }

        // A resumed walk already published completed directories. Seed the
        // final authoritative result without emitting the same skeletons again.
        if isResuming {
            for id in discoveredIDs.sorted() {
                guard var song = existingByID[id] else { continue }
                song.id = TVScanPipelinePolicy.canonicalSongID(song.id)
                songsByID[song.id] = song
                songOrder.append(song.id)
                if !defersMetadata {
                    items.append(ScanItem(
                    song: song,
                    candidate: song,
                    existing: song,
                    sidecars: SidecarDirectoryIndex<TVDirEntry>([])
                    ))
                }
            }
        }

        do {
            if localImportDate != nil { try await emitCheckpoint(state, to: onCheckpoint) }
            while let work = queue.first {
                try Task.checkCancellation()
                guard work.depth <= Self.maximumScanDepth else {
                    throw TVScanError.maximumDepthExceeded
                }
                state.pendingDirectories = TVScanPipelinePolicy.normalizedScanRoots(
                    queue.map(\.path)
                )
                currentFile = work.path
                let entries: [TVDirEntry]
                do {
                    entries = try await lister.list(work.path)
                } catch {
                    // 断点里还记着、网盘上已经删掉或挪走的子文件夹,账号没有读权限的子文件夹(和 iPhone、Mac 同一规则):
                    // 跳过它接着走完,不再整次扫描失败、下次从断点续扫又卡在同一处。它底下的歌
                    // 这次没列到也不当作删了 —— 这次不清理,下次完整扫描列到上级目录时再对上。
                    guard !(error is CancellationError), ScanUnreadableDirectoryPolicy.skips(
                            isUnreadable: ScanDirectoryFailureKind.isUnreadable(error), isSelectedRoot: selectedRoots.contains(work.path))
                          || ScanDirectoryFailurePolicy.disposition(
                            isMissingPath: ScanDirectoryFailureKind.isMissingPath(error),
                            isSelectedRoot: selectedRoots.contains(work.path)
                          ) == .discardMissingChild else { throw error }
                    plog("↷ TV scan skipped \(ScanDirectoryFailureKind.isUnreadable(error) ? "unreadable" : "missing") directory depth=\(work.depth)")
                    skippedMissingDirectory = true
                    queue.removeFirst()
                    state.pendingDirectories = TVScanPipelinePolicy.normalizedScanRoots(
                        queue.map(\.path)
                    )
                    continue
                }
                try Task.checkCancellation()
                // 分碟子文件夹(CD1、Disc 2)自己没有封面图时用上一层专辑文件夹的;上一层这次
                // 已经列过就直接用,续扫时按路径列一次。「音乐」这类曲库根目录里的图不算。
                var directorySidecars = SidecarDirectoryIndex(entries)
                let ownCover = directorySidecars.folderCover()
                if !FolderCoverNamePolicy.isGenericDirectory(named: (work.path as NSString).lastPathComponent) {
                    for entry in entries where entry.isDir && DiscFolderPolicy.isDiscFolderName(entry.name) {
                        discFolderParentCovers[entry.path] = .some(ownCover)
                    }
                }
                if ownCover == nil {
                    if let known = discFolderParentCovers[work.path] {
                        directorySidecars = directorySidecars.inheriting(folderCover: known)
                    } else if let parent = DiscFolderPolicy.parentDirectory(ofDiscFolder: work.path),
                              !FolderCoverNamePolicy.isGenericDirectory(named: (parent as NSString).lastPathComponent) {
                        let parentCover = (try? await lister.list(parent))
                            .flatMap { SidecarDirectoryIndex($0).folderCover() }
                        discFolderParentCovers[work.path] = .some(parentCover)
                        directorySidecars = directorySidecars.inheriting(folderCover: parentCover)
                    }
                }
                let sidecars = directorySidecars
                let cueLoad = try await loadCueTracks(
                    from: entries,
                    using: readerPool,
                    cache: cueSheetCache
                )
                if let message = cueLoad.failureMessage {
                    // 读不出或解析不了的 CUE 只影响这个文件夹怎么分轨(整首入库,或沿用上次的
                    // 分轨),和 iPhone、Mac 一样跳过它。以前整次扫描因此记成失败,最后一步的
                    // 清理也跟着跳过,网盘上删掉的歌就一直留在曲库里。
                    plog("⚠️ TV scan skipped unreadable CUE: \(message)")
                }

                for entry in entries where entry.isDir {
                    if ScanSystemFolderPolicy.skips(folderName: entry.name) {
                        let kept = ScanSystemFolderPolicy.songsToKeep(
                            systemFolderSongs[entry.path] ?? [], seen: &discoveredIDs, canonicalID: TVScanPipelinePolicy.canonicalSongID)
                        for song in kept { songsByID[song.id] = song }
                        songOrder += kept.map(\.id)
                        Self.recordIndexedItem(entry, parentPath: work.path, songIDs: kept.map(\.id), sidecarFingerprint: nil, seenEpoch: 1, in: &state.index)
                        continue
                    }
                    Self.recordIndexedItem(
                        entry,
                        parentPath: work.path,
                        songIDs: [],
                        sidecarFingerprint: nil,
                        seenEpoch: completedDirectories.contains(entry.path) ? 1 : 0,
                        in: &state.index
                    )
                    if !completedDirectories.contains(entry.path),
                       scheduledDirectories.insert(entry.path).inserted {
                        queue.append(
                            DirectoryWork(path: entry.path, depth: work.depth + 1)
                        )
                    }
                }

                let files = entries.filter { !$0.isDir }
                for entry in files {
                    try Task.checkCancellation()
                    if SourceArtistArtworkCatalog.isSupportedCandidateFileName(entry.name) {
                        Self.recordIndexedItem(entry, parentPath: work.path, songIDs: [], sidecarFingerprint: nil,
                                               seenEpoch: 1, in: &state.index)
                        continue
                    }
                    let ext = (entry.name as NSString).pathExtension.lowercased()
                    var candidates: [Song] = []
                    if ext == "iso" {
                        let parsed = cueLoad.tracksByAudioPath[entry.path].map { descriptors in
                            Self.makeCueSongs(
                                entry: entry,
                                descriptors: descriptors,
                                source: source,
                                usesStableProviderIdentity: lister.usesStableProviderSongIdentity,
                                sidecars: sidecars,
                                cueImageCount: cueLoad.tracksByAudioPath.count
                            )
                        } ?? []
                        candidates = TVScanPipelinePolicy.sacdScanCandidates(
                            parsedTracks: parsed,
                            previousTracks: existingCueSongsByPath[entry.path] ?? [],
                            readFailed: cueLoad.failedISOPaths.contains(entry.path)
                        )
                    } else if PrimuseConstants.supportedAudioExtensions.contains(ext)
                        || EmbeddedMediaTrackInventory.isStemFileName(entry.name)
                        || PrimuseConstants.supportedStreamDescriptorExtensions.contains(ext) {
                        if let descriptors = cueLoad.tracksByAudioPath[entry.path],
                           !descriptors.isEmpty {
                            candidates = Self.makeCueSongs(
                                entry: entry,
                                descriptors: descriptors,
                                source: source,
                                usesStableProviderIdentity:
                                    lister.usesStableProviderSongIdentity,
                                sidecars: sidecars,
                                cueImageCount: cueLoad.tracksByAudioPath.count
                            )
                        } else if cueLoad.failureMessage != nil {
                            let priorCueSongs = existingCueSongsByPath[entry.path] ?? []
                            candidates = priorCueSongs.isEmpty
                                ? [Self.makeSong(
                                    entry: entry,
                                    source: source,
                                    usesStableProviderIdentity:
                                        lister.usesStableProviderSongIdentity,
                                    sidecars: sidecars
                                )]
                                : priorCueSongs.map { prior in
                                    var retained = prior
                                    retained.id = TVScanPipelinePolicy.canonicalSongID(prior.id)
                                    retained.fileSize = entry.size
                                    retained.lastModified = entry.modifiedDate
                                    retained.revision = Self.revision(for: entry, source: source)
                                    return retained
                                }
                        } else {
                            candidates = [Self.makeSong(
                                entry: entry,
                                source: source,
                                usesStableProviderIdentity:
                                    lister.usesStableProviderSongIdentity,
                                sidecars: sidecars
                            )]
                        }
                    } else if PrimuseConstants.supportedMusicVideoExtensions.contains(ext) {
                        let stem = (entry.name as NSString)
                            .deletingPathExtension.lowercased()
                        guard !sidecars.containsAudioOrStream(basename: stem) else {
                            continue
                        }
                        var video = Self.makeSong(
                            entry: entry,
                            source: source,
                            usesStableProviderIdentity:
                                lister.usesStableProviderSongIdentity,
                            sidecars: sidecars
                        )
                        video.mvPath = entry.path
                        candidates = [video]
                    } else {
                        continue
                    }

                    var indexedSongIDs: [String] = []
                    for candidate in candidates {
                        guard discoveredIDs.insert(candidate.id).inserted else {
                            indexedSongIDs.append(candidate.id)
                            continue
                        }
                        let existing = existingByID[candidate.id]
                            ?? existingByLocation[Self.locationKey(candidate)]
                        // 手动改过封面的歌读标签时不会重读封面,缓存丢了就补不回来。
                        if let existing,
                           existing.userMetadataEditedAt == nil,
                           let coverPath = candidate.coverArtFileName,
                           let cover = sidecars.item(atPath: coverPath) {
                            Self.dropCachedCoversIfReplaced(
                                existing: existing,
                                candidate: candidate,
                                cover: cover,
                                pass: &coverRevisions
                            )
                        }
                        var song = TVScanPipelinePolicy.reconciledSkeleton(existing: existing, candidate: candidate)
                        if existing == nil, let localImportDate { song.dateAdded = localImportDate }
                        if !defersMetadata {
                            items.append(ScanItem(
                            song: song,
                            candidate: candidate,
                            existing: existing,
                            sidecars: sidecars
                            ))
                        }
                        songsByID[song.id] = song
                        songOrder.append(song.id)
                        state.encounteredSongIDs.insert(song.id)
                        indexedSongIDs.append(song.id)
                        pendingSkeletonBatch.append(song)
                        indexed = discoveredIDs.count
                        currentFile = entry.path
                        if pendingSkeletonBatch.count
                            >= TVScanPipelinePolicy.publicationBatchSize {
                            let batch = Array(
                                pendingSkeletonBatch.prefix(
                                    TVScanPipelinePolicy.publicationBatchSize
                                )
                            )
                            do {
                                try await onSkeletonBatch(batch)
                                pendingSkeletonBatch.removeFirst(batch.count)
                                songsSinceCheckpoint += batch.count
                                if songsSinceCheckpoint >= 200
                                    || Date().timeIntervalSince(lastCheckpointAt) >= 1.5 {
                                    try await emitCheckpoint(
                                        state,
                                        to: onCheckpoint
                                    )
                                    songsSinceCheckpoint = 0
                                    lastCheckpointAt = Date()
                                }
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                throw TVScanPipelineError.skeletonDelivery(
                                    error.localizedDescription
                                )
                            }
                        }
                    }
                    let basename = (entry.name as NSString).deletingPathExtension
                    Self.recordIndexedItem(
                        entry,
                        parentPath: work.path,
                        songIDs: indexedSongIDs,
                        sidecarFingerprint: sidecars.snapshotFingerprint(
                            selectedPaths: [
                                sidecars.sameNameCover(basename: basename)?.path
                                    ?? sidecars.folderCover()?.path,
                                sidecars.sameNameLyrics(basename: basename)?.path,
                                sidecars.sameNameMusicVideo(basename: basename)?.path,
                            ],
                            // 整轨镜像的分轨歌词不和它同名,增删改都要让它重读。
                            includingCueTrackLyrics:
                                cueLoad.tracksByAudioPath[entry.path]?.isEmpty == false
                        ),
                        seenEpoch: 1,
                        in: &state.index
                    )
                }

                let directoryTailCount = pendingSkeletonBatch.count
                try await flush(
                    &pendingSkeletonBatch,
                    to: onSkeletonBatch,
                    ignoringCancellation: false
                )
                songsSinceCheckpoint += directoryTailCount
                if cueLoad.failureMessage == nil {
                    Self.recordCompletedDirectory(
                        path: work.path,
                        in: &state.index
                    )
                } else {
                    Self.recordPendingDirectory(
                        path: work.path,
                        in: &state.index
                    )
                }
                queue.removeFirst()
                state.pendingDirectories = TVScanPipelinePolicy.normalizedScanRoots(
                    queue.map(\.path)
                )
                try await emitCheckpoint(state, to: onCheckpoint)
                songsSinceCheckpoint = 0
                lastCheckpointAt = Date()
            }
            try await flush(
                &pendingSkeletonBatch,
                to: onSkeletonBatch,
                ignoringCancellation: false
            )
            try await emitCheckpoint(state, to: onCheckpoint)
        } catch is CancellationError {
            try? await flush(
                &pendingSkeletonBatch,
                to: onSkeletonBatch,
                ignoringCancellation: true
            )
            await readerPool.closeAll()
            phase = .idle
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: 0,
                completion: .cancelled,
                resumeState: state
            )
        } catch let error as TVScanPipelineError {
            try? await flush(
                &pendingSkeletonBatch,
                to: onSkeletonBatch,
                ignoringCancellation: true
            )
            await readerPool.closeAll()
            phase = .failed(error.message)
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: 0,
                completion: .skeletonDeliveryFailed(error.message),
                resumeState: state
            )
        } catch {
            try? await flush(
                &pendingSkeletonBatch,
                to: onSkeletonBatch,
                ignoringCancellation: true
            )
            await readerPool.closeAll()
            if let resolveError = error as? StreamResolveError, case .needs2FA = resolveError {
                needsTwoFactor = true
            }
            let message = scanErrorMessage(error)
            phase = .failed(message)
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: 0,
                completion: .enumerationFailed(message),
                resumeState: state
            )
        }

        if defersMetadata {
            await readerPool.closeAll()
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: true,
                metadataCompleted: false, metadataFailureCount: 0, completion: .completed,
                resumeState: state, listingGapObserved: skippedMissingDirectory
            )
        }

        var pendingMetadataBatch: [Song] = []
        var metadataFailureCount = 0
        let metadataItems = items
        let scheduler = MetadataReadScheduler<Int, TVMetadataEnrichmentResult>()
        metadataScheduler = scheduler
        // Read thermalState before observing it, as required by ProcessInfo.
        _ = readingEnvironment(source.type == .local)
        let observers = [ProcessInfo.thermalStateDidChangeNotification,
                         UserDefaults.didChangeNotification,
                         UIApplication.didEnterBackgroundNotification,
                         UIApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in scheduler.configurationChanged() }
            }
        }
        defer {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            if metadataScheduler === scheduler { metadataScheduler = nil }
        }
        var deliveryError: (any Error)?
        var recentProcessingDuration: TimeInterval?
        let metadataLimits: @MainActor () -> MetadataBackfillExecutionLimits = { [self] in
            MetadataBackfillExecutionPolicy.limits(
                for: UIApplication.shared.applicationState == .background ? .background : .standard,
                // 扫描的标签富集是用户刚点下的工作, 不能被"暂停自动读取"停在零并发上。
                preference: readingMode().resolvedForExplicitWork,
                environment: readingEnvironment(source.type == .local),
                recentProcessingDuration: recentProcessingDuration
            )
        }
        // 列目录阶段读 CUE 的请求不算进读标签的窗口。
        _ = await readerPool.takeReadStatistics()
        scanReadWindow = TVScanReadStatistics()
        scanReadWindowStartedAt = ProcessInfo.processInfo.systemUptime
        do {
            let cancelled = await scheduler.run(
                items: Array(metadataItems.indices),
                limits: metadataLimits,
                shouldContinue: { deliveryError == nil },
                fastPath: { [self] position in
                    let item = metadataItems[position]
                    guard !rereadMetadata, TVScanPipelinePolicy.canReuseMetadata(
                        existing: item.existing, candidate: item.candidate
                    ), let existing = item.existing,
                       await metadataInspections.isCurrent(
                        existing, or: item.song, sidecars: item.sidecars
                       ) else { return nil }
                    var reused = item.song
                    reused.coverArtFileName = existing.coverArtFileName
                    reused.lyricsFileName = existing.lyricsFileName
                    scanReadWindow.recordSong(seconds: 0, reused: true)
                    return TVMetadataEnrichmentResult(song: reused, status: .enriched,
                                                      errorDescription: nil, inspectionComplete: true)
                },
                read: { [self] position in
                    let item = metadataItems[position]
                    let startedAt = ProcessInfo.processInfo.systemUptime
                    let cpuBefore = Self.processCPUTime()
                    // 骨架沿用库里已缓存的歌词引用;CUE 分轨按曲目挑中的歌词文件只在这次列目录的候选里,读的时候要交给富集。
                    var readSong = item.song
                    if item.candidate.isCueTrack, let hinted = item.candidate.lyricsFileName {
                        readSong.lyricsFileName = hinted
                    }
                    let result = await readMetadata(readSong, item.sidecars, readerPool)
                    let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                    let cost = MetadataBackfillExecutionPolicy.processingDuration(
                        cpuTimeBefore: cpuBefore, cpuTimeAfter: Self.processCPUTime(),
                        fallback: elapsed, concurrentReads: max(1, scheduler.inFlightCount)
                    )
                    recentProcessingDuration = recentProcessingDuration.map { max(cost, $0 * 0.8 + cost * 0.2) } ?? cost
                    scanReadWindow.recordSong(seconds: elapsed, reused: false)
                    return result
                }
            ) { [self] position, result in
                switch result.status {
                case .enriched:
                    if !result.inspectionComplete { metadataFailureCount += 1 }
                    await metadataInspections.record(
                        result.song, sidecars: metadataItems[position].sidecars, complete: result.inspectionComplete
                    )
                    songsByID[result.song.id] = result.song
                    pendingMetadataBatch.append(result.song)
                case .failed, .timedOut:
                    metadataFailureCount += 1
                case .cancelled:
                    deliveryError = CancellationError()
                    return
                }
                metadataIssueCount = metadataFailureCount
                currentFile = result.song.filePath
                if scanReadWindow.songs >= 100 {
                    await logScanReadWindow(readerPool, limits: metadataLimits(), final: false)
                }
                if pendingMetadataBatch.count >= TVScanPipelinePolicy.publicationBatchSize {
                    let batch = Array(pendingMetadataBatch.prefix(TVScanPipelinePolicy.publicationBatchSize))
                    do {
                        try await onMetadataBatch(batch)
                        pendingMetadataBatch.removeFirst(batch.count)
                    } catch is CancellationError {
                        deliveryError = CancellationError()
                    } catch {
                        deliveryError = TVScanPipelineError.metadataDelivery(error.localizedDescription)
                    }
                }
            }
            // 读完(或被取消)先把检查记录落盘:电视切走后进程很快被挂起,等不到 10 秒的定时器。
            await metadataInspections.flush()
            await logScanReadWindow(readerPool, limits: metadataLimits(), final: true)
            if let deliveryError { throw deliveryError }
            if cancelled { throw CancellationError() }
            try Task.checkCancellation()
            try await flush(
                &pendingMetadataBatch,
                to: onMetadataBatch,
                ignoringCancellation: false,
                kind: .metadata
            )
        } catch is CancellationError {
            try? await flush(
                &pendingMetadataBatch,
                to: onMetadataBatch,
                ignoringCancellation: true,
                kind: .metadata
            )
            await readerPool.closeAll()
            phase = .idle
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: metadataFailureCount,
                completion: .cancelled,
                resumeState: state
            )
        } catch let error as TVScanPipelineError {
            try? await flush(
                &pendingMetadataBatch,
                to: onMetadataBatch,
                ignoringCancellation: true,
                kind: .metadata
            )
            await readerPool.closeAll()
            phase = .failed(error.message)
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: metadataFailureCount,
                completion: .metadataDeliveryFailed(error.message),
                resumeState: state
            )
        } catch {
            try? await flush(
                &pendingMetadataBatch,
                to: onMetadataBatch,
                ignoringCancellation: true,
                kind: .metadata
            )
            await readerPool.closeAll()
            let message = error.localizedDescription
            phase = .failed(message)
            currentFile = ""
            return TVScanResult(
                songs: songOrder.compactMap { songsByID[$0] },
                enumerationCompleted: false,
                metadataCompleted: false,
                metadataFailureCount: metadataFailureCount,
                completion: .metadataDeliveryFailed(message),
                resumeState: state
            )
        }

        await readerPool.closeAll()
        currentFile = ""
        let completion: TVScanCompletion
        if metadataFailureCount > 0 {
            completion = .completedWithMetadataFailures(metadataFailureCount)
        } else {
            completion = .completed
        }
        return TVScanResult(
            songs: songOrder.compactMap { songsByID[$0] },
            enumerationCompleted: true,
            metadataCompleted: metadataFailureCount == 0,
            metadataFailureCount: metadataFailureCount,
            completion: completion,
            resumeState: state,
            listingGapObserved: skippedMissingDirectory
        )
    }

    /// 连接测试直接验证飞牛音乐曲库接口，不依赖本地是否已有该源歌曲。
    func validateFnMusicConnection(
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> Int? {
        guard source.type == .fnMusic else { throw TVScanError.unsupported }
        return try await withRoutedSource(source) { routedSource in
            try await self.fnMusicClient(
                source: routedSource,
                credential: credential
            ).validateConnection()
        }
    }

    func fetchFnMusicPlaylists(
        source: MusicSource,
        credential: SourceCredential?,
        onPlaylist: (@Sendable (FnMusicPlaylist) async -> Void)? = nil
    ) async throws -> FnMusicPlaylistSnapshot {
        let sourceTag = LogRedactionPolicy.digest(source.id)
        return try await withRoutedSource(source) { routedSource in
            try await self.fnMusicClient(source: routedSource, credential: credential)
                .library.playlists(
                    diagnosticLogger: { plog("source=\(sourceTag) \($0)") },
                    onPlaylist: onPlaylist
                )
        }
    }

    /// 媒体服务器 / Subsonic 系 / Songloft / 群晖 Audio Station / 道理鱼的服务端歌单。
    func updatePlaylistDescription(
        source: MusicSource, credential: SourceCredential?, id: String, description: String
    ) async throws -> ServerPlaylist {
        let connector: any ServerPlaylistDescriptionConnector = try await withRoutedSource(source) { routed in
            guard let connector = TVServerCatalogConnectorFactory.make(source: routed, credential: credential)
                as? any ServerPlaylistDescriptionConnector else { throw ServerPlaylistAppendError.readOnly }
            try await connector.connect()
            return connector
        }
        defer { Task { await connector.disconnect() } }
        // 路由选择只重试连接；已经发出的简介写入不在另一地址重放。
        return try await connector.updateServerPlaylistDescription(id: id, description: description)
    }

    /// 连接器与 iPhone、Mac 是同一份;Audio Station 与道理鱼电视端直接用 Kit 客户端,
    /// 镜像规则同样是三端共用的那一份。
    /// 返回 nil 表示该类型没有歌单能力,调用方不要动本地任何歌单。
    func fetchServerPlaylists(
        source: MusicSource,
        credential: SourceCredential?,
        progress: @escaping ServerPlaylistProgress = { _ in }
    ) async throws -> ServerPlaylistSnapshot? {
        guard Self.serverPlaylistTypes.contains(source.type) else { return nil }
        if source.type == .synologyAudioStation {
            let mirrors = try await withRoutedSource(source) { routedSource in
                try await Self.audioStationPlaylistMirrors(
                    source: routedSource, credential: credential, progress: progress
                )
            }
            return ServerPlaylistSnapshot(mirrors)
        }
        if source.type == .daoliyu {
            let snapshot = try await withRoutedSource(source) { routedSource in
                try await DaoLiYuServiceClient(source: routedSource, credential: credential)
                    .playlistSnapshot { await progress(ServerPlaylist($0)) }
            }
            return ServerPlaylistSnapshot(snapshot)
        }
        return try await withRoutedSource(source) { routedSource in
            guard let connector = TVServerCatalogConnectorFactory.make(
                source: routedSource,
                credential: credential
            ) as? any ServerPlaylistConnector else { return nil }
            defer { Task { await connector.disconnect() } }
            try await connector.connect()
            return try await connector.fetchServerPlaylists(progress: progress)
        }
    }

    private static func audioStationPlaylistMirrors(
        source: MusicSource,
        credential: SourceCredential?,
        progress: @escaping ServerPlaylistProgress
    ) async throws -> SynologyAudioStationPlaylistMirrorSnapshot {
        do {
            return try await SynologyAudioStationClient(
                source: source, credential: credential,
                deviceName: source.deviceId?.isEmpty == false ? SynologyAudioStationStreamResolver.trustedDeviceName : nil
            )
                .playlistMirrorSnapshot { await progress(ServerPlaylist($0)) }
        } catch {
            throw SynologyAudioStationStreamResolver.streamError(from: error)
        }
    }

    /// 电视端能取到服务端歌单的类型。飞牛走自己那条更早接通的路径,不在此列。
    /// 道理鱼与群晖一样直接用 Kit 客户端,镜像规则和 iPhone、Mac 是同一份。
    static let serverPlaylistTypes: Set<MusicSourceType> = [
        .jellyfin, .emby, .plex,
        .subsonic, .navidrome, .airsonic, .gonic, .zspace,
        .songloft, .synologyAudioStation, .daoliyu,
    ]

    /// 服务端的「喜欢」标记。能取的类型由 `ServerFavoriteWritebackPolicy` 决定 ——
    /// 它同时定义了 item ID 与本地 `filePath` 的换算,两边必须用同一份规则。
    func fetchServerFavorites(
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> ServerFavoriteSnapshot? {
        guard Self.serverPlaylistTypes.contains(source.type),
              ServerFavoriteWritebackPolicy.supports(source.type) else { return nil }
        return try await withRoutedSource(source) { routedSource in
            guard let connector = TVServerCatalogConnectorFactory.make(
                source: routedSource,
                credential: credential
            ) as? any ServerFavoriteConnector else { return nil }
            defer { Task { await connector.disconnect() } }
            try await connector.connect()
            return try await connector.fetchServerFavorites()
        }
    }

    func fetchFnMusicFavorites(source: MusicSource, credential: SourceCredential?) async throws -> ServerFavoriteSnapshot {
        let sourceTag = LogRedactionPolicy.digest(source.id)
        let snapshot = try await withRoutedSource(source) { routedSource in
            try await self.fnMusicClient(source: routedSource, credential: credential).library.favoriteSnapshot(
                diagnosticLogger: { plog("source=\(sourceTag) \($0)") }
            )
        }
        return ServerFavoriteSnapshot(itemIDs: snapshot.trackIDs, isComplete: snapshot.isComplete,
                                      playableSongs: snapshot.playableSongs(sourceID: source.id))
    }

    func validateDaoLiYuConnection(
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> Int {
        guard source.type == .daoliyu else { throw TVScanError.unsupported }
        return try await withRoutedSource(source) { routedSource in
            try await DaoLiYuServiceClient(
                source: routedSource,
                credential: credential
            ).validateConnection()
        }
    }

    func validateAudiobookshelfConnection(
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> Int {
        guard source.type == .audiobookshelf else { throw TVScanError.unsupported }
        return try await withRoutedSource(source) { routedSource in
            try await AudiobookshelfServiceClient(
                source: routedSource,
                credential: credential
            ).validateConnection().count
        }
    }

    func validateTingReaderConnection(
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> Int {
        guard source.type == .tingReader else { throw TVScanError.unsupported }
        return try await withRoutedSource(source) { routedSource in
            try await TingReaderServiceClient(
                source: routedSource,
                credential: credential
            ).validateConnection().count
        }
    }

    func validateSongloftConnection(
        source: MusicSource,
        credential: SourceCredential?
    ) async throws -> Int {
        guard source.type == .songloft else { throw TVScanError.unsupported }
        return try await withRoutedSource(source) { routedSource in
            try await SongloftServiceClient(
                source: routedSource,
                credential: credential
            ).validateConnection()
        }
    }

    /// 调用已添加媒体服务器的标准曲库搜索接口（含多线路自动切换）。
    func searchServerSongs(
        source: MusicSource,
        credential: SourceCredential?,
        query: String,
        limit: Int
    ) async throws -> [Song] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, 500))
        return try await withRoutedSource(source) { routedSource in
            switch routedSource.type {
            case .jellyfin, .emby, .plex,
                 .subsonic, .navidrome, .airsonic, .gonic, .zspace,
                 .songloft:
                guard let connector = TVServerCatalogConnectorFactory.make(
                    source: routedSource,
                    credential: credential
                ) as? any ServerSongSearchingConnector else {
                    return []
                }
                return try await connector.searchServerSongs(query: trimmed, limit: capped)

            case .fnMusic:
                let client = fnMusicClient(source: routedSource, credential: credential)
                var seen = Set<String>()
                let tracks = try await client.searchTracks(query: trimmed, limit: capped).filter { seen.insert($0.guid).inserted }
                // 和手机同一口径：CUE 分轨按专辑补上起点，不然点开每首都从整轨开头放。
                let located = (try? await FnMusicCueTrackGroups.resolveSubset(tracks, using: client.library)) ?? tracks
                return located.compactMap { $0.makeSong(sourceID: source.id, albumArtistName: nil) }

            case .daoliyu:
                guard let baseURL = DaoLiYuAPIProtocol.serverBaseURL(
                    host: routedSource.host ?? "",
                    port: routedSource.port,
                    useSSL: routedSource.useSsl,
                    basePath: routedSource.basePath
                ) else {
                    throw DaoLiYuServiceError.invalidURL
                }
                let client = DaoLiYuServiceClient(source: routedSource, credential: credential)
                let tracks = try await client.searchTracks(query: trimmed, limit: capped)
                var seen = Set<String>()
                return tracks.compactMap { track -> Song? in
                    guard seen.insert(track.id).inserted else { return nil }
                    return track.makeSong(sourceID: source.id, serverBaseURL: baseURL)
                }

            case .synologyAudioStation:
                let deviceName = routedSource.deviceId?.isEmpty == false
                    ? SynologyAudioStationStreamResolver.trustedDeviceName
                    : nil
                let client = SynologyAudioStationClient(
                    source: routedSource,
                    credential: credential,
                    deviceName: deviceName
                )
                let tracks = try await client.searchSongs(keyword: trimmed, limit: capped)
                var seen = Set<String>()
                return tracks.compactMap { track -> Song? in
                    guard seen.insert(track.id).inserted else { return nil }
                    return track.makeSong(sourceID: source.id)
                }

            default:
                return []
            }
        }
    }

    private func withRoutedSource<T: Sendable>(
        _ source: MusicSource,
        operation: (MusicSource) async throws -> T
    ) async throws -> T {
        guard source.usesConnectionRoutes else {
            return try await operation(source)
        }
        let candidates = await SourceConnectionRuntime.shared.connectionAttemptCandidates(for: source)
        guard candidates.isEmpty == false else { throw TVScanError.connectFailed }

        var lastError: Error = TVScanError.connectFailed
        for candidate in candidates {
            guard let routedSource = await source.reachableConnectionSource(for: candidate) else { continue }
            do {
                let value = try await operation(routedSource)
                await SourceConnectionRuntime.shared.record(candidate.kind, for: source.id)
                return value
            } catch {
                lastError = error
                if error is TVScanPipelineError { throw error }
                let lanProven = await SourceConnectionRuntime.shared.activeKind(for: source.id) == .localAddress
                if TVSourceConnectionFailoverPolicy.abandonsStalledPrivateRoute(
                    after: error,
                    kind: candidate.kind,
                    hasAlternative: candidates.count > 1,
                    routeEstablished: lanProven
                ) {
                    invalidateFnMusicClient(sourceID: source.id)
                    await SourceConnectionRuntime.shared.recordLocalHandshakeFailure(for: source.id)
                    continue
                }
                guard await TVSourceConnectionFailoverPolicy.confirmsUnreachableEndpoint(
                    after: error, endpoint: candidate.endpoint
                ) else {
                    throw error
                }
                invalidateFnMusicClient(sourceID: source.id)
                await SourceConnectionRuntime.shared.recordFailure(of: candidate.kind, for: source.id)
            }
        }
        throw lastError
    }

    /// 源地址或凭据变化后丢弃已登录客户端，避免旧 token 被后续测试或扫描复用。
    func invalidateFnMusicClient(sourceID: String) {
        guard let entry = fnMusicClients.removeValue(forKey: sourceID) else { return }
        Task { await entry.client.invalidateSession() }
    }

    func invalidateFnMusicClients() {
        let entries = Array(fnMusicClients.values)
        fnMusicClients.removeAll()
        for entry in entries {
            Task { await entry.client.invalidateSession() }
        }
    }

    /// 分页读取整库。格式不对的页或无法构造 Song 的项目让整次扫描失败；NAS 还在
    /// 建索引导致总数变化、重复项、提前结束时走完并记成漂移，这一轮只增改不删。
    private func scanFnMusic(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        let client = fnMusicClient(source: source, credential: credential)
        var page = 1
        var pageSize = FnMusicPagingPolicy.pageSize
        var received = 0
        var walk = CatalogWalkDriftTracker()
        var songs: [Song] = []
        var cueGroups = FnMusicCueTrackGroups()
        defer { if walk.driftObserved { catalogDriftObserved = true } }

        func append(_ track: FnMusicCatalogTrack) async throws {
            guard let song = track.makeSong(sourceID: source.id) else {
                throw FnMusicServiceError.invalidResponse(PMString("error.catalog.trackMissingFormat", track.title))
            }
            songs.append(song)
            try await onSong(song)
            indexed = songs.count
            currentFile = track.title
        }

        while true {
            try Task.checkCancellation()
            let result = try await client.trackPage(page: page, size: pageSize)
            try Task.checkCancellation()

            guard let pageTotal = result.total else {
                throw FnMusicServiceError.invalidResponse(PMString("error.catalog.missingTotal"))
            }
            walk.observeTotal(pageTotal)

            guard result.rawCount == result.tracks.count,
                  result.rawCount <= pageSize else {
                throw FnMusicServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
            }
            if page == 1 {
                pageSize = FnMusicPagingPolicy.pageSize(firstPageCount: result.rawCount, total: pageTotal)
            }
            if result.rawCount == 0 {
                _ = walk.isFinished(offset: received, rawCount: 0, pageSize: pageSize)
                break
            }

            for track in result.tracks {
                try Task.checkCancellation()
                guard walk.admit(track.guid) else { continue }
                if !cueGroups.buffer(track) { try await append(track) }
            }

            received += result.rawCount
            if walk.isFinished(offset: received, rawCount: result.rawCount, pageSize: pageSize) {
                break
            }
            guard page < Int.max, SubsonicCatalogPagingPolicy.isWithinSongLimit(received) else {
                throw FnMusicServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
            }
            page += 1
        }

        let cueCatalog = try await cueGroups.resolvedCatalog(using: client.library)
        if !cueCatalog.complete { catalogDriftObserved = true }
        if let unlocated = FnMusicCueTrackGroups.unlocatedSummary(cueCatalog.tracks) { plog("TV FN cue tracks without start \(unlocated)") }
        for track in cueCatalog.tracks {
            try Task.checkCancellation()
            try await append(track)
        }
        return songs
    }

/// Jellyfin / Emby / Plex:直接复用 iOS 那份 `MediaServerSource`(它本来就编进了
    /// tvOS target),按它的曲库流逐首收下。
    private func scanMediaServer(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        guard let connector = TVServerCatalogConnectorFactory.make(
            source: source,
            credential: credential
        ) else {
            throw TVScanError.unsupported
        }
        let songs = try await collectCatalog(from: connector, onSong: onSong)
        await registerDefaultSpokenWordLibraries(observedBy: connector, sourceID: source.id)
        return songs
    }

    /// 服务端标成有声书的库第一次见到就归到有声(手机上也是扫描收尾时做的);标签经
    /// iCloud 同步,两边谁先扫到都一样。
    private func registerDefaultSpokenWordLibraries(
        observedBy connector: any SongScanningConnector,
        sourceID: String
    ) async {
        guard let lister = connector as? any ServerLibraryListingConnector,
              let libraries = await lister.takeObservedServerLibraries() else { return }
        let defaults = libraries.filter(\.defaultsToSpokenWord).map(\.id)
        await MainActor.run {
            SpokenWordStore.shared.registerDefaultSpokenWordLibraries(sourceID: sourceID, libraryIDs: defaults)
        }
    }

    /// Subsonic / Navidrome / Airsonic / Gonic:同一份 `SubsonicSource`。
    private func scanSubsonic(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        guard let connector = TVServerCatalogConnectorFactory.make(
            source: source,
            credential: credential
        ) else {
            throw TVScanError.unsupported
        }
        let songs = try await collectCatalog(from: connector, onSong: onSong)
        // Navidrome 的多库:库名是「有声书」之类的第一次见到默认归有声。
        await registerDefaultSpokenWordLibraries(observedBy: connector, sourceID: source.id)
        return songs
    }

    func collectCatalog(
        from connector: any SongScanningConnector,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        try await connector.connect()
        defer { Task { await connector.disconnect() } }
        let enrichmentProvider = connector as? any ServerCatalogEnrichingConnector
        let enrichmentScanID = UUID()
        let revision = enrichmentProvider == nil ? nil : try? await (connector as? any ResumablePagedSongCatalogConnector)?.stableSongCatalogRevision()
        try await enrichmentProvider?.beginCatalogEnrichment(scanID: enrichmentScanID, revision: revision)
        defer { Task { await enrichmentProvider?.endCatalogEnrichment(scanID: enrichmentScanID) } }
        var songs: [Song] = []
        for try await scanned in try await connector.scanSongs(from: "/") {
            try Task.checkCancellation()
            songs.append(scanned.song)
            try await onSong(scanned.song)
        }
        if let enrichment = try await enrichmentProvider?.finishCatalogEnrichment(scanID: enrichmentScanID, progress: nil) {
            for index in songs.indices {
                try Task.checkCancellation()
                let enriched = enrichment.applying(to: songs[index])
                if enriched != songs[index] {
                    songs[index] = enriched
                    try await onSong(enriched)
                }
            }
        }
        if let driftReporter = connector as? any CatalogDriftReportingConnector,
           await driftReporter.takeCatalogDriftObservation() {
            catalogDriftObserved = true
        }
        return songs
    }

    private func scanSongloft(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        let client = SongloftServiceClient(source: source, credential: credential)
        var songs: [Song] = []
        for try await track in await client.catalog() {
            try Task.checkCancellation()
            guard !track.isRadio, track.isVideo != true else { continue }
            guard let song = track.makeSong(sourceID: source.id) else { throw SongloftServiceError.invalidResponse }
            songs.append(song)
            try await onSong(song)
        }
        if await client.takeCatalogDriftObservation() { catalogDriftObserved = true }
        return songs
    }

    /// 群晖 Audio Station:客户端逐页校验,格式不对的页以错误结束;走查期间曲库在变
    /// 则走完并记成漂移,这一轮只增改、不拿来删歌。映射与 iPhone 端连接器同一份
    /// (`makeSong` + `ConnectorScannedSong` 的标题清理),两端扫出来的是同一首歌。
    private func scanSynologyAudioStation(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        let client = SynologyAudioStationClient(
            source: source, credential: credential,
            deviceName: source.deviceId?.isEmpty == false ? SynologyAudioStationStreamResolver.trustedDeviceName : nil
        )
        let catalog = await client.songs()
        var songs: [Song] = []
        do {
            for try await track in catalog {
                try Task.checkCancellation()
                // 认不出格式的条目没法播放,跳过而不是让整轮扫描失败(与 iPhone 端一致)。
                guard let song = track.makeSong(sourceID: source.id) else { continue }
                let scanned = ConnectorScannedSong(
                    song: song,
                    displayName: song.title,
                    titleMetadataInspected: track.hasUsableTitle
                )
                songs.append(scanned.song)
                try await onSong(scanned.song)
            }
        } catch {
            throw SynologyAudioStationStreamResolver.streamError(from: error)
        }
        if await client.takeCatalogDriftObservation() { catalogDriftObserved = true }
        return songs
    }

    private func scanDaoLiYu(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        let client = DaoLiYuServiceClient(source: source, credential: credential)
        guard let baseURL = DaoLiYuAPIProtocol.serverBaseURL(
            host: source.host ?? "",
            port: source.port,
            useSSL: source.useSsl,
            basePath: source.basePath
        ) else {
            throw DaoLiYuServiceError.invalidURL
        }
        var skip = 0
        var walk = CatalogWalkDriftTracker()
        var songs: [Song] = []
        defer { if walk.driftObserved { catalogDriftObserved = true } }

        while true {
            try Task.checkCancellation()
            let page = try await client.trackPage(skip: skip, take: Self.daoLiYuPageSize)
            try Task.checkCancellation()
            walk.observeTotal(page.total)
            guard page.skip == skip,
                  page.rawCount == page.tracks.count,
                  page.rawCount <= Self.daoLiYuPageSize else {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.invalidPagePositionOrCount"))
            }
            if page.rawCount == 0 {
                _ = walk.isFinished(offset: skip, rawCount: 0, pageSize: Self.daoLiYuPageSize)
                break
            }
            for track in page.tracks {
                try Task.checkCancellation()
                guard walk.admit(track.id) else { continue }
                guard let song = track.makeSong(sourceID: source.id, serverBaseURL: baseURL) else {
                    throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.trackMissingFormat", track.title))
                }
                songs.append(song)
                try await onSong(song)
                indexed = songs.count
                currentFile = track.title
            }
            skip += page.rawCount
            guard SubsonicCatalogPagingPolicy.isWithinSongLimit(skip) else {
                throw DaoLiYuServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
            }
            if walk.isFinished(offset: skip, rawCount: page.rawCount, pageSize: Self.daoLiYuPageSize) {
                break
            }
        }
        return songs
    }

    /// Audiobookshelf:按资料库翻页,每本书的每个文件、每个播客的每一集各是一首歌。
    private func scanAudiobookshelf(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        let client = AudiobookshelfServiceClient(source: source, credential: credential)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraries = try await client.libraries().filter { $0.mediaType != .other && !excluded.contains($0.id) }
        let pageSize = AudiobookshelfServiceClient.pageSize
        var songs: [Song] = []
        var items: [String: AudiobookshelfCatalogItem] = [:]
        var songIDsByPath: [String: String] = [:]
        for library in libraries {
            var page = 0
            var received = 0
            var walk = CatalogWalkDriftTracker()
            defer { if walk.driftObserved { catalogDriftObserved = true } }
            while true {
                try Task.checkCancellation()
                let result = try await client.libraryItemsPage(libraryID: library.id, page: page, limit: pageSize)
                try Task.checkCancellation()
                walk.observeTotal(result.total)
                // 有书的详情没取回来:这一轮不完整,只加不删。
                if result.unexpandedItemCount > 0 { catalogDriftObserved = true }
                guard result.rawCount <= pageSize else {
                    throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.invalidPageCount"))
                }
                if result.rawCount == 0 {
                    _ = walk.isFinished(offset: received, rawCount: 0, pageSize: pageSize)
                    break
                }
                for item in result.items {
                    try Task.checkCancellation()
                    guard walk.admit(item.id) else { continue }
                    items[item.id] = item
                    for song in item.makeSongs(sourceID: source.id) {
                        songs.append(song)
                        songIDsByPath[song.filePath] = song.id
                        try await onSong(song)
                        indexed = songs.count
                        currentFile = song.title
                    }
                }
                received += result.rawCount
                guard SubsonicCatalogPagingPolicy.isWithinSongLimit(received) else {
                    throw AudiobookshelfServiceError.invalidResponse(PMString("error.catalog.pageOverflow"))
                }
                if walk.isFinished(offset: received, rawCount: result.rawCount, pageSize: pageSize) { break }
                page += 1
            }
        }
        await adoptAudiobookshelfProgress(client: client, items: items, songIDsByPath: songIDsByPath)
        return songs
    }

    /// 服务端记的进度(别的客户端听到的位置)带回本机;读不到就算了,不影响扫描。
    private func adoptAudiobookshelfProgress(
        client: AudiobookshelfServiceClient,
        items: [String: AudiobookshelfCatalogItem],
        songIDsByPath: [String: String]
    ) async {
        guard !items.isEmpty, let progress = try? await client.mediaProgress(), !progress.isEmpty else { return }
        var entries: [(songID: String, position: TimeInterval, duration: TimeInterval, isFinished: Bool, updatedAt: Date)] = []
        for record in progress {
            guard let stamp = record.lastUpdate,
                  let item = items[record.libraryItemID] else { continue }
            for track in item.trackProgress(from: record) {
                let path = AudiobookshelfAPIProtocol.trackPath(itemID: item.id, kind: track.kind, fileExtension: track.fileExtension)
                guard let songID = songIDsByPath[path] else { continue }
                entries.append((songID, track.position, track.duration, track.isFinished, stamp))
            }
        }
        guard !entries.isEmpty else { return }
        let adopted = await MainActor.run {
            var count = 0
            for entry in entries where SpokenWordStore.shared.adoptServerProgress(
                songID: entry.songID,
                position: entry.position,
                duration: entry.duration,
                isFinished: entry.isFinished,
                updatedAt: entry.updatedAt
            ) { count += 1 }
            return count
        }
        if adopted > 0 { plog("🎧 TV adopted \(adopted) Audiobookshelf listening position(s)") }
    }

    /// Ting Reader:书目一次取全,再逐本取章节;一章是一首歌。章节列表里带着当前账号每章的位置,
    /// 顺手带回本机。
    private func scanTingReader(
        source: MusicSource,
        credential: SourceCredential?,
        onSong: (Song) async throws -> Void
    ) async throws -> [Song] {
        let client = TingReaderServiceClient(source: source, credential: credential)
        let excluded = Set(source.excludedServerLibraryIDs)
        let libraryIDs = Set(try await client.libraries().map(\.id).filter { !excluded.contains($0) })
        let books = try await client.books().filter { libraryIDs.contains($0.libraryID) }
        SpokenWordServerIntroOutroCache.replace(
            sourceID: source.id,
            with: Dictionary(books.map { ($0.id, $0.skip) }, uniquingKeysWith: { first, _ in first })
        )
        var songs: [Song] = []
        var progress: [(songID: String, progress: TingReaderChapterProgress)] = []
        try await TingReaderCatalogWalk.forEachBook(books, client: client) { catalogBook in
            try Task.checkCancellation()
            let bookSongs = catalogBook.makeSongs(sourceID: source.id)
            for (chapter, song) in zip(catalogBook.chapters, bookSongs) {
                songs.append(song)
                if let chapterProgress = TingReaderProgressPolicy.progress(for: chapter) {
                    progress.append((song.id, chapterProgress))
                }
                try await onSong(song)
                indexed = songs.count
                currentFile = song.title
            }
        }
        await adoptTingReaderProgress(progress)
        return songs
    }

    /// 服务端记的进度(别的客户端听到的位置)带回本机;按最后写入者获胜,本机更新的不动。
    private func adoptTingReaderProgress(_ entries: [(songID: String, progress: TingReaderChapterProgress)]) async {
        guard !entries.isEmpty else { return }
        let adopted = await MainActor.run {
            var count = 0
            for entry in entries where SpokenWordStore.shared.adoptServerProgress(
                songID: entry.songID,
                position: entry.progress.position,
                duration: entry.progress.duration,
                isFinished: entry.progress.isFinished,
                updatedAt: entry.progress.updatedAt
            ) { count += 1 }
            return count
        }
        if adopted > 0 { plog("🎧 TV adopted \(adopted) Ting Reader listening position(s)") }
    }

    /// 返回与连接测试和扫描共用的客户端；配置未变化时复用登录会话。
    func fnMusicClient(
        source: MusicSource,
        credential: SourceCredential?
    ) -> FnMusicServiceClient {
        let configuration = FnMusicClientConfiguration(
            host: source.host,
            port: source.port,
            useSSL: source.useSsl,
            basePath: source.basePath,
            connectionMode: source.effectiveFnMusicConnectionMode,
            sourceUsername: source.username,
            credential: credential
        )
        if let cached = fnMusicClients[source.id], cached.configuration == configuration {
            return cached.client
        }
        if let stale = fnMusicClients.removeValue(forKey: source.id) {
            Task { await stale.client.invalidateSession() }
        }
        let client = FnMusicServiceClient(source: source, credential: credential)
        fnMusicClients[source.id] = FnMusicClientCacheEntry(
            configuration: configuration,
            client: client
        )
        return client
    }

    func cachedFnMusicClient(sourceID: String) -> FnMusicServiceClient? {
        fnMusicClients[sourceID]?.client
    }

    /// 路径式建 Song(Phase A):标题=文件名,专辑=父文件夹,艺术家=祖父文件夹。
    /// ID 使用共享 identity-material policy 和 16-byte SHA-256 前缀，与通用扫描器一致。
    static func makeSong(
        entry e: TVDirEntry,
        source: MusicSource,
        usesStableProviderIdentity: Bool = false,
        sidecars: SidecarDirectoryIndex<TVDirEntry>? = nil
    ) -> Song {
        let comps = e.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let rawName = (e.name as NSString).deletingPathExtension
        var title = Self.stripTrackNumber(rawName)
        let album = comps.count >= 2 ? comps[comps.count - 2] : nil
        var artist = comps.count >= 3 ? comps[comps.count - 3] : nil
        // 扁平文件夹(没有 艺术家/专辑 层级)时,尝试从文件名 "艺术家 - 标题" 解析。
        if artist == nil || artist == album, let dash = rawName.range(of: " - ") {
            let a = String(rawName[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
            let t = String(rawName[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !a.isEmpty, !t.isEmpty { artist = a; title = Self.stripTrackNumber(t) }
        }
        let format = AudioFormat.from(fileExtension: (e.name as NSString).pathExtension) ?? .mp3
        let artistID = artist.map {
            TVScanPipelinePolicy.hash32(
                $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        let albumID: String? = (album != nil && artist != nil)
            ? TVScanPipelinePolicy.hash32(
                "\(artist!.lowercased()):\(album!.lowercased())"
            ) : nil
        let cover = sidecars?.sameNameCover(basename: rawName)?.path
            ?? sidecars?.folderCover()?.path
        let lyrics = sidecars?.sameNameLyrics(basename: rawName)?.path
        let video = sidecars?.sameNameMusicVideo(basename: rawName)?.path
        return Song(
            id: TVScanPipelinePolicy.songID(
                sourceID: source.id,
                path: e.path,
                providerID: e.providerID,
                usesStableProviderIdentity: usesStableProviderIdentity
            ),
            title: title.isEmpty ? e.name : title,
            albumID: albumID,
            artistID: artistID,
            albumTitle: album,
            artistName: artist,
            albumArtistName: artist,
            fileFormat: format,
            filePath: e.path,
            sourceID: source.id,
            fileSize: e.size,
            lastModified: e.modifiedDate,
            coverArtFileName: cover,
            lyricsFileName: lyrics,
            mvPath: video,
            revision: Self.revision(for: e, source: source)
        )
    }

    /// 文件夹里的封面图原地换了内容(路径不变)时,丢掉这首歌和它专辑缓存的封面:后面读标签
    /// 那一步看到缓存没了会重读这张图,专辑封面也重新存成新图。不丢的话封面先读缓存,
    /// 重扫、重读标签都一直是旧图。
    private static func dropCachedCoversIfReplaced(
        existing: Song,
        candidate: Song,
        cover: TVDirEntry,
        pass: inout CoverRevisionPass
    ) {
        let store = MetadataAssetStore.shared
        var tracker = pass.tracker
            ?? SidecarCoverRevisionTracker(signatures: store.sidecarCoverRevisions(sourceID: pass.sourceID))
        let observation = tracker.observe(coverPath: cover.path, signature: cover.sidecarRevisionSignature)
        pass.tracker = tracker
        guard observation != .unchanged else { return }
        // 服务端不给修改时间时只能凭签名变了来判断。
        func isStale(_ cachedAt: Date?) -> Bool {
            guard cachedAt != nil else { return false }
            guard cover.modifiedDate != nil else { return observation == .changed }
            return SidecarCoverRevisionTracker.cacheIsStale(
                cachedAt: cachedAt,
                fileModifiedAt: cover.modifiedDate
            )
        }
        let songCachedAt = store.coverCacheDate(forSongID: existing.id)
        if songCachedAt != nil, observation == .changed || isStale(songCachedAt) {
            store.invalidateCoverCacheSync(forSongID: existing.id)
            pass.refreshedIDs.insert(existing.id)
        }
        for albumID in Set([existing.albumID, candidate.albumID].compactMap { $0 })
        where !albumID.isEmpty && pass.checkedAlbumIDs.insert(albumID).inserted {
            guard isStale(store.albumCoverCacheDate(forAlbumID: albumID)) else { continue }
            store.removeAlbumCoverSync(forAlbumID: albumID)
            pass.refreshedIDs.insert(albumID)
        }
    }

    private static func finishCoverRevisions(_ pass: CoverRevisionPass) {
        if let tracker = pass.tracker, tracker.hasChanges {
            MetadataAssetStore.shared.storeSidecarCoverRevisions(tracker.signatures, sourceID: pass.sourceID)
        }
        guard !pass.refreshedIDs.isEmpty else { return }
        plog("🖼️ TV folder cover replaced, dropped cached covers items=\(pass.refreshedIDs.count)")
        TVArtworkRefresh.shared.refresh(pass.refreshedIDs)
    }

    private static func makeCueSongs(
        entry: TVDirEntry,
        descriptors: [CueTrackDescriptor],
        source: MusicSource,
        usesStableProviderIdentity: Bool,
        sidecars: SidecarDirectoryIndex<TVDirEntry>,
        cueImageCount: Int
    ) -> [Song] {
        let basename = (entry.name as NSString).deletingPathExtension
        let cover = sidecars.sameNameCover(basename: basename)?.path
            ?? sidecars.folderCover()?.path
        // 整轨同名的歌词是整张专辑的,只在某一轨没有自己的歌词文件时兜底。
        let albumLyrics = sidecars.sameNameLyrics(basename: basename)?.path
        let video = sidecars.sameNameMusicVideo(basename: basename)?.path
        var trackLyricsBySheet: [String: [Int: TVDirEntry]] = [:]
        for (cuePath, sheetDescriptors) in Dictionary(grouping: descriptors, by: \.cuePath) {
            trackLyricsBySheet[cuePath] = sidecars.cueTrackLyrics(
                tracks: sheetDescriptors.map { descriptor in
                    CueTrackLyricsSidecarPolicy.Track(
                        number: descriptor.track.number,
                        title: descriptor.track.title,
                        performer: descriptor.track.performer ?? descriptor.albumPerformer
                    )
                },
                audioBasename: basename,
                cueBasename: (sheetDescriptors[0].cueName as NSString).deletingPathExtension,
                cueImageCount: cueImageCount
            )
        }
        return descriptors.compactMap { descriptor in
            guard let start = descriptor.track.startTime else { return nil }
            let end = descriptor.track.endTime
            let artist = descriptor.track.performer ?? descriptor.albumPerformer
            let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
                albumArtistName: descriptor.albumPerformer,
                trackArtistName: artist
            )
            let artistID = artist.map {
                TVScanPipelinePolicy.hash32($0.lowercased())
            }
            let albumID: String? = if let albumArtist,
                                      let album = descriptor.albumTitle {
                TVScanPipelinePolicy.hash32(
                    "\(albumArtist.lowercased()):\(album.lowercased())"
                )
            } else {
                nil
            }
            var song = Song(
                id: TVScanPipelinePolicy.cueSongID(
                    sourceID: source.id,
                    path: entry.path,
                    providerID: entry.providerID,
                    usesStableProviderIdentity: usesStableProviderIdentity,
                    cuePath: descriptor.cuePath,
                    trackNumber: descriptor.track.number,
                    imageTrackKey: descriptor.track.isoAudioTrack?.key
                ),
                title: descriptor.track.title
                    ?? PMString("cue_track_title_format", descriptor.track.number),
                albumID: albumID,
                artistID: artistID,
                albumTitle: descriptor.track.isoAudioTrack?.albumTitle ?? descriptor.albumTitle,
                artistName: artist,
                albumArtistName: albumArtist,
                trackNumber: descriptor.track.number,
                duration: end.map { max(0, $0 - start) } ?? 0,
                fileFormat: descriptor.format,
                filePath: entry.path,
                sourceID: source.id,
                fileSize: entry.size,
                sampleRate: descriptor.track.isoAudioTrack?.sampleRate ?? (descriptor.format == .sacdISO ? 2_822_400 : nil),
                bitDepth: descriptor.track.isoAudioTrack?.bitDepth ?? (descriptor.format == .sacdISO ? 1 : nil),
                genre: descriptor.genre,
                year: descriptor.year,
                lastModified: entry.modifiedDate,
                coverArtFileName: cover,
                lyricsFileName: trackLyricsBySheet[descriptor.cuePath]?[descriptor.track.number]?.path
                    ?? albumLyrics,
                mvPath: video,
                cueSheetPath: descriptor.cuePath,
                cueStartTime: start,
                cueEndTime: end,
                sacdTrackNumber: descriptor.format == .sacdISO ? descriptor.track.number : nil,
                isoAudioTrack: descriptor.track.isoAudioTrack,
                revision: Self.revision(for: entry, source: source)
            )
            song.applySACDMetadata(from: descriptor.track)
            song.applyReplayGain(from: descriptor.track)
            return song
        }
    }

    private static func revision(for entry: TVDirEntry, source: MusicSource) -> String? {
        entry.revision ?? (source.type == .synology
            ? SynologyFileRevisionPolicy.revision(size: entry.size, modifiedDate: entry.modifiedDate)
            : nil)
    }

    private func loadCueTracks(
        from siblings: [TVDirEntry],
        using readerPool: TVMetadataReaderPool,
        cache: CueSheetScanCache
    ) async throws -> (
        tracksByAudioPath: [String: [CueTrackDescriptor]],
        failureMessage: String?,
        failedISOPaths: Set<String>
    ) {
        var result: [String: [CueTrackDescriptor]] = [:]
        var failureMessage: String?
        var failedISOPaths: Set<String> = []
        let regularSiblings = siblings.filter { !$0.isDir }
        let siblingNames = regularSiblings.map(\.name)
        var externalSheets: [ISOAlbumMetadataPolicy.Sidecar] = []
        let ordered = regularSiblings.filter {
            PrimuseConstants.supportedVirtualTrackExtensions.contains(($0.name as NSString).pathExtension.lowercased())
        }.sorted {
            ($0.name as NSString).pathExtension.lowercased() < ($1.name as NSString).pathExtension.lowercased()
        }
        for cueItem in ordered {
            do {
                try Task.checkCancellation()
                let cue: CueSheet
                if (cueItem.name as NSString).pathExtension.lowercased() == "iso" {
                    guard let parsed = try await ISOAudioReader.sheet(fileName: cueItem.name, size: cueItem.size, read: { offset, length in
                        try await readerPool.read(path: cueItem.path, size: cueItem.size, offset: offset, length: length)
                    }) else { continue }
                    let tagged = try await SACDMetadataXML.loading(
                        into: parsed, imageFileName: cueItem.name,
                        files: regularSiblings.map { .init(name: $0.name, path: $0.path, size: $0.size) }
                    ) { file, offset, length in
                        try await readerPool.read(path: file.path, size: file.size, offset: offset, length: length)
                    }
                    cue = ISOAlbumMetadataPolicy.merging(tagged, imageFileName: cueItem.name, sidecars: externalSheets)
                } else {
                    guard cueItem.size <= 0 || cueItem.size <= 1024 * 1024 else {
                        throw CocoaError(.fileReadTooLarge)
                    }
                    let version = CueSheetScanCache.FileVersion(
                        size: cueItem.size, modifiedDate: cueItem.modifiedDate, revision: cueItem.revision
                    )
                    let data: Data
                    if let cached = await cache.sheet(path: cueItem.path, version: version) {
                        data = cached
                    } else {
                        let requestedLength = min(
                            max(cueItem.size, 64 * 1024),
                            Int64(CueSheetScanCache.maximumSheetBytes)
                        )
                        data = try await readerPool.read(
                            path: cueItem.path,
                            size: cueItem.size,
                            offset: 0,
                            length: requestedLength
                        )
                        await cache.storeSheet(
                            data,
                            path: cueItem.path,
                            version: version,
                            requestedLength: requestedLength
                        )
                    }
                    try Task.checkCancellation()
                    guard let parsed = CueSheetParser.parse(data: data) else {
                        throw URLError(.cannotDecodeContentData)
                    }
                    cue = parsed
                    externalSheets.append(.init(name: cueItem.name, sheet: parsed))
                }
                for cueFile in cue.filesForScanning(sheetFileName: cueItem.name) {
                    guard let match = cue.resolveAudioFileName(
                        for: cueFile, sheetFileName: cueItem.name, siblingFileNames: siblingNames
                    ), let audioItem = regularSiblings.first(where: {
                        $0.name.caseInsensitiveCompare(match.fileName) == .orderedSame
                    }), let format = AudioFormat.from(
                        fileExtension: (audioItem.name as NSString).pathExtension.lowercased()
                    ) else {
                        plog("⚠️ TV CUE: '\(cueItem.name)' references missing file '\(cueFile.name)'")
                        continue
                    }
                    if match.usedFallback {
                        plog("💿 TV CUE: '\(cueItem.name)' matched '\(audioItem.name)' (declared '\(cueFile.name)')")
                    }
                    for track in cueFile.tracks
                        where track.type == "AUDIO" && track.startTime != nil {
                        let identity = CueTrackIdentity(sheet: cue, track: track)
                        result[audioItem.path, default: []].append(
                            CueTrackDescriptor(
                                cuePath: cueItem.path,
                                cueName: cueItem.name,
                                albumTitle: identity.albumTitle,
                                albumPerformer: identity.albumArtist,
                                genre: identity.genre,
                                year: identity.year,
                                format: track.isoAudioTrack?.format ?? format,
                                track: track
                            )
                        )
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (cueItem.name as NSString).pathExtension.lowercased() == "iso" {
                    failedISOPaths.insert(cueItem.path)
                }
                failureMessage = failureMessage
                    ?? "\(cueItem.name): \(error.localizedDescription)"
            }
        }
        return (result, failureMessage, failedISOPaths)
    }

    private func flush(
        _ buffer: inout [Song],
        to handler: @escaping TVScanBatchHandler,
        ignoringCancellation: Bool,
        kind: TVScanBatchKind = .skeleton
    ) async throws {
        guard !buffer.isEmpty else { return }
        let batch = buffer
        do {
            if ignoringCancellation {
                try await Task { @MainActor in
                    try await handler(batch)
                }.value
            } else {
                try await handler(batch)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            switch kind {
            case .skeleton:
                throw TVScanPipelineError.skeletonDelivery(
                    error.localizedDescription
                )
            case .metadata:
                throw TVScanPipelineError.metadataDelivery(
                    error.localizedDescription
                )
            }
        }
        buffer.removeAll(keepingCapacity: true)
    }

    private func emitCheckpoint(
        _ state: SourceScanResumeState,
        to handler: TVScanCheckpointHandler?
    ) async throws {
        guard let handler else { return }
        do {
            try await handler(state)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TVScanPipelineError.skeletonDelivery(
                error.localizedDescription
            )
        }
    }

    private func scanErrorMessage(_ error: Error) -> String {
        switch error as? TVScanError {
        case .connectFailed:
            return PMString("ext.tv.scan.connectFailed")
        case .maximumDepthExceeded:
            return PMString("ext.tv.scan.depthExceeded", Self.maximumScanDepth)
        default:
            break
        }
        // 其余一律走统一归类:证书、连不上、两步验证都有各自能指导下一步的文案,
        // 只有归不进任何一类时才回落到系统错误描述。
        return TVSourceErrorText.message(error: error)
    }

    private static func existingSongsByCanonicalID(_ songs: [Song]) -> [String: Song] {
        Dictionary(songs.map { (TVScanPipelinePolicy.canonicalSongID($0.id), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private nonisolated static func processCPUTime() -> TimeInterval? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    static func reconciledResumeState(_ checkpoint: SourceScanResumeState) -> SourceScanResumeState {
        var state = checkpoint
        let completed = Set(state.index.values.compactMap {
            $0.isDirectory && $0.seenEpoch > 0 ? $0.path : nil
        })
        let pending = Set(state.pendingDirectories)
        state.index = state.index.filter { _, item in
            if item.isDirectory {
                return item.seenEpoch > 0 || pending.contains(item.path)
                    || item.parentPath.map(completed.contains) == true
            }
            return item.parentPath.map(completed.contains) == true
        }
        state.encounteredSongIDs = Set(state.index.values.flatMap { $0.songIDs })
        return state
    }

    private static func existingSongsByLocation(_ songs: [Song]) -> [String: Song] {
        Dictionary(songs.map { (locationKey($0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func locationKey(_ song: Song) -> String {
        [song.sourceID, song.filePath, song.cueSheetPath ?? "",
         song.isCueTrack ? song.trackNumber.map(String.init) ?? "" : ""].joined(separator: "\u{1F}")
    }

    private static func recordIndexedItem(
        _ item: TVDirEntry,
        parentPath: String,
        songIDs: [String],
        sidecarFingerprint: String?,
        seenEpoch: Int64,
        in index: inout [String: SourceSyncIndexedItem]
    ) {
        let stableKey = item.providerID ?? "path:\(item.path.lowercased())"
        index[stableKey] = SourceSyncIndexedItem(
            stableKey: stableKey,
            path: item.path,
            displayName: item.name,
            parentPath: item.parentPath ?? parentPath,
            isDirectory: item.isDir,
            songIDs: songIDs,
            size: item.size,
            modifiedDate: item.modifiedDate,
            revision: item.revision,
            sidecarFingerprint: sidecarFingerprint,
            seenEpoch: seenEpoch
        )
    }

    private static func recordCompletedDirectory(
        path: String,
        in index: inout [String: SourceSyncIndexedItem]
    ) {
        if let key = index.first(where: {
            $0.value.isDirectory && $0.value.path == path
        })?.key, var item = index[key] {
            item.seenEpoch = 1
            index[key] = item
            return
        }
        let stableKey = "path:\(path.lowercased())"
        index[stableKey] = SourceSyncIndexedItem(
            stableKey: stableKey,
            path: path,
            displayName: nil,
            parentPath: nil,
            isDirectory: true,
            size: 0,
            modifiedDate: nil,
            revision: nil,
            seenEpoch: 1
        )
    }

    private static func recordPendingDirectory(
        path: String,
        in index: inout [String: SourceSyncIndexedItem]
    ) {
        if let key = index.first(where: {
            $0.value.isDirectory && $0.value.path == path
        })?.key, var item = index[key] {
            item.seenEpoch = 0
            index[key] = item
            return
        }
        let stableKey = "path:\(path.lowercased())"
        index[stableKey] = SourceSyncIndexedItem(
            stableKey: stableKey,
            path: path,
            displayName: nil,
            parentPath: nil,
            isDirectory: true,
            size: 0,
            modifiedDate: nil,
            revision: nil,
            seenEpoch: 0
        )
    }

    /// 去掉文件名开头的音轨号(1-3 位数字 + 可选分隔符):"03 七里香" → "七里香"。
    /// 4 位以上数字(如年份 1989)不当音轨号。
    static func stripTrackNumber(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let r = trimmed.range(of: #"^\d{1,3}\s*[.\-_]?\s*"#, options: .regularExpression) {
            let rest = String(trimmed[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { return rest }
        }
        return trimmed
    }
}
#endif
