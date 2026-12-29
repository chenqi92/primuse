import Foundation
import PrimuseKit

/// OpenList(AList v3 的社区分支)原生接口的连接器。一个 OpenList 登录后面挂着百度、阿里、115、夸克、
/// 123、Google Drive、OneDrive 等多家网盘,用户只填服务器地址和 OpenList 的账号(留空即游客)。
///
/// - 列目录走 `/api/fs/list` 分页 JSON(会话、令牌失效重登、文件夹密码都在 `OpenListServiceClient`)。
/// - 播放与读标签走 `/d` 链接:服务端要么 302 到网盘直链、要么自己中转,两种都认 Range。跳转后的直链
///   记十分钟,之后的分块直接打网盘 CDN,不再每块都绕一趟 OpenList;直链被拒(401/403/404/410)就重新取。
///   百度的直链要 `pan.baidu.com` 这个 User-Agent,按目录的存储驱动名或跳转到的主机补上。
/// - 服务器地址、自签证书、公网明文 HTTP 都走和 WebDAV 一样的信任询问(`TrustedHTTPTransport`)。
/// 电视端按 project.yml 复用本目录,列目录也用这个连接器。
actor OpenListSource: MusicSourceConnector {
    private struct MediaLink: Sendable {
        let url: URL
        let headers: [String: String]
        /// 跳转后的网盘直链才会过期;还停在 `/d` 上的(服务端中转)一直有效,签名变了靠失败重取。
        let expiresAt: Date?
    }

    let sourceID: String
    nonisolated let directoryListingConcurrency = 4
    private let client: OpenListServiceClient
    private let apiSession: URLSession
    private let mediaSession: URLSession
    private let helper: CloudDriveHelper
    private var connected = false
    private var verifiedRouteGeneration: UInt64?
    /// 最近播过的几首的直链（有界 LRU 淘汰）。上限 `maximumMediaLinks` 首,只给播放和读标签用。
    private var mediaLinks = BoundedExpiringCache<String, MediaLink>(capacity: maximumMediaLinks)
    private let mediaLinkCoalescer = InFlightTaskCoalescer<String, MediaLink>()
    private var loggedFirstRange = false

    private static let maximumMediaLinks = 32
    private static let redirectedLinkLifetime: TimeInterval = 10 * 60

    init(
        sourceID: String,
        host: String,
        port: Int?,
        useSsl: Bool,
        basePath: String?,
        username: String,
        password: String,
        alternateTLSValidationHostname: String? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        isDraft: Bool = false
    ) {
        self.sourceID = sourceID
        let endpoint = NetworkEndpointIdentity(scheme: useSsl ? "https" : "http", host: host, port: port)
        func trust() -> SmartSSLDelegate {
            SmartSSLDelegate(
                redirectPolicy: .sameEndpoint,
                alternateServerTrustHostname: alternateTLSValidationHostname,
                alternateServerTrustEndpoint: endpoint
            )
        }
        let apiConfiguration = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        apiConfiguration.timeoutIntervalForRequest = 30
        apiConfiguration.timeoutIntervalForResource = 300
        apiConfiguration.httpMaximumConnectionsPerHost = 4
        apiConfiguration.httpCookieStorage = nil
        apiConfiguration.urlCredentialStorage = nil
        apiConfiguration.urlCache = nil
        let apiSession = URLSession(configuration: apiConfiguration, delegate: trust(), delegateQueue: nil)
        self.apiSession = apiSession

        let mediaConfiguration = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
        mediaConfiguration.timeoutIntervalForRequest = 60
        mediaConfiguration.timeoutIntervalForResource = 3_600
        mediaConfiguration.httpMaximumConnectionsPerHost = 6
        mediaConfiguration.urlCache = nil
        mediaConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
        mediaSession = TrustedHTTPTransport.makeMediaSession(configuration: mediaConfiguration, trust: trust())

        client = OpenListServiceClient(
            baseURL: OpenListAPIProtocol.serverBaseURL(host: host, port: port, useSSL: useSsl, basePath: basePath),
            username: username,
            password: password,
            hooks: isDraft ? OpenListSessionHooks() : OpenListSessionStore.hooks(sourceID: sourceID, username: username),
            transport: OpenListRequestTransport(data: { request in
                try await TrustedHTTPTransport.data(
                    for: request, session: apiSession, maxBytes: OpenListAPIProtocol.maximumResponseBytes
                )
            })
        )
        helper = CloudDriveHelper(sourceID: sourceID)
    }

    /// 由已保存的源与钥匙串里的密码构造(地址、反代前缀、证书主机名都取当前线路投影后的值)。
    /// 电视端的账号可能来自凭据包,由 `username` 覆盖源记录里的。
    init(source: MusicSource, password: String, username: String? = nil, isDraft: Bool = false) {
        self.init(
            sourceID: source.id,
            host: source.host ?? "",
            port: source.port,
            useSsl: source.useSsl,
            basePath: source.basePath,
            username: username.flatMap { $0.isEmpty ? nil : $0 } ?? source.username ?? "",
            password: password,
            alternateTLSValidationHostname: source.alternateTLSValidationHostname, isDraft: isDraft
        )
    }

    deinit {
        apiSession.invalidateAndCancel()
        mediaSession.invalidateAndCancel()
    }

    // MARK: - 连接

    /// 「测试连接」也走这里:确认对面是 OpenList,登录(游客不登录),读一次当前用户。
    func connect() async throws {
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        guard !connected || SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: verifiedRouteGeneration,
            currentGeneration: routeGeneration
        ) else { return }
        do {
            let user = try await client.validateConnection()
            connected = true
            verifiedRouteGeneration = routeGeneration
            OpenListSessionStore.noteNeedsOneTimeCode(sourceID: sourceID, needed: false)
            plog("🗂️ OpenList connected source=\(sourceID.prefix(8)) guest=\(user.isGuest) scopedRoot=\(user.basePath != "/")")
            #if !os(tvOS)
            await MainActor.run { SourceAuthAlert.clear(sourceID: sourceID) }
            #endif
        } catch {
            let mapped = await connectorError(error, path: nil)
            throw mapped
        }
    }

    func disconnect() async {
        connected = false
        verifiedRouteGeneration = nil
        mediaLinks.removeAll()
        await mediaLinkCoalescer.invalidateAll()
        await client.invalidateSession()
    }

    // MARK: - 目录

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await connect()
        guard let directory = OpenListAPIProtocol.normalizedPath(path) else { throw SourceError.pathNotFound(path) }
        let listing: OpenListListing
        do {
            listing = try await client.listDirectory(directory)
        } catch {
            let mapped = await connectorError(error, path: directory)
            throw mapped
        }
        return listing.objects.map { object in
            RemoteFileItem(
                name: object.name,
                path: OpenListAPIProtocol.join(directory, object.name),
                isDirectory: object.isDirectory,
                size: object.size,
                modifiedDate: object.modifiedAt,
                // 有哈希就用哈希,同尺寸覆盖也认得出;多数网盘驱动不给,扫描退回按尺寸与时间比。
                revision: object.isDirectory ? nil : object.hashInfo,
                parentPath: directory
            )
        }
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        try await connect()
        return helper.scanAudioFiles(from: path) { [self] directory in
            try await listFiles(at: directory)
        }
    }

    // MARK: - 播放与下载

    func streamingURL(for path: String) async throws -> URL? {
        // 直链可能要 User-Agent(百度),交给播放器的通用会话会丢掉它;一律走连接器的分块读取。
        nil
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else { return Data() }
        try await connect()
        let link = try await mediaLink(for: path)
        let requestPriority = priority.executorPriority
        do {
            return try await rangeData(
                link: link, path: path, rangeHeader: rangeHeader, offset: offset, length: length, priority: requestPriority
            )
        } catch where Self.isStaleLinkFailure(error) {
            // 直链过期、签名换了、换了网络出口被网盘拒绝:丢掉记着的,从服务端重新取一次再试。
            plog("🗂️ OpenList link refresh source=\(sourceID.prefix(8)) reason=\(Self.failureTag(error))")
            mediaLinks.removeValue(forKey: path)
            await mediaLinkCoalescer.invalidate(forKey: path)
            await client.forgetCachedLink(for: path)
            let fresh = try await mediaLink(for: path)
            return try await rangeData(
                link: fresh, path: path, rangeHeader: rangeHeader, offset: offset, length: length, priority: requestPriority
            )
        }
    }

    func fetchMetadataRange(
        path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else { return Data() }
        try await connect()
        let link = try await mediaLink(for: path)
        do {
            return try await metadataRangeData(
                link: link, path: path, rangeHeader: rangeHeader, offset: offset, length: length, intent: intent
            )
        } catch where Self.isStaleLinkFailure(error) {
            mediaLinks.removeValue(forKey: path)
            await client.forgetCachedLink(for: path)
            let fresh = try await mediaLink(for: path)
            return try await metadataRangeData(
                link: fresh, path: path, rangeHeader: rangeHeader, offset: offset, length: length, intent: intent
            )
        }
    }

    func localURL(for path: String) async throws -> URL {
        if helper.hasCached(path: path) { return helper.cachedURL(for: path) }
        try await connect()
        let link = try await mediaLink(for: path)
        let temporary: URL
        do {
            temporary = try await download(link: link, path: path)
        } catch where Self.isStaleLinkFailure(error) {
            mediaLinks.removeValue(forKey: path)
            await mediaLinkCoalescer.invalidate(forKey: path)
            await client.forgetCachedLink(for: path)
            temporary = try await download(link: try await mediaLink(for: path), path: path)
        }
        let destination = helper.cachedURL(for: path)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if !FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return destination
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        _ = try await localURL(for: path)
        return helper.streamFromCache(path: path)
    }

    /// 删除源文件。账号要有 OpenList 的删除权限、目录要可写。
    func deleteFile(at path: String) async throws {
        try await connect()
        do {
            try await client.removeFile(path)
        } catch {
            let mapped = await connectorError(error, path: path)
            throw mapped
        }
        mediaLinks.removeValue(forKey: path)
        await mediaLinkCoalescer.invalidate(forKey: path)
        helper.invalidateCachedFile(path: path)
        plog("🗑️ OpenList file removed source=\(sourceID.prefix(8))")
    }

    // MARK: - 直链

    private func mediaLink(for path: String) async throws -> MediaLink {
        if let cached = mediaLinks.value(forKey: path) { return cached }
        return try await mediaLinkCoalescer.run(forKey: path) { [self] in
            try await self.requestMediaLink(for: path)
        }
    }

    private func requestMediaLink(for path: String) async throws -> MediaLink {
        if let cached = mediaLinks.value(forKey: path) { return cached }
        let link: OpenListPlaybackLink
        do {
            link = try await client.playbackLink(for: path)
        } catch {
            let mapped = await connectorError(error, path: path)
            throw mapped
        }
        let media = MediaLink(url: link.url, headers: link.headers, expiresAt: nil)
        remember(media, for: path)
        return media
    }

    private func remember(_ link: MediaLink, for path: String) {
        mediaLinks.insert(link, forKey: path, expiresAt: link.expiresAt)
    }

    private func request(for link: MediaLink, rangeHeader: String?) -> URLRequest {
        var request = URLRequest(url: link.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 60
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let rangeHeader { request.setValue(rangeHeader, forHTTPHeaderField: "Range") }
        for (field, value) in link.headers { request.setValue(value, forHTTPHeaderField: field) }
        return request
    }

    /// 每一跳都按 `HTTPMediaRedirectRequestPolicy` 摘掉凭据头;跳到百度的下载节点时补上它要的 User-Agent。
    private static func redirected(_ original: URLRequest, _ response: HTTPURLResponse, headers: [String: String]) -> URLRequest? {
        guard var next = HTTPMediaRedirectRequestPolicy.redirectedRequest(from: original, response: response) else {
            return nil
        }
        if let agent = headers["User-Agent"] ?? OpenListAPIProtocol.userAgent(forMediaHost: next.url?.host) {
            next.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        return next
    }

    private func rangeData(
        link: MediaLink,
        path: String,
        rangeHeader: String,
        offset: Int64,
        length: Int64,
        priority: RequestExecutor.Priority
    ) async throws -> Data {
        let headers = link.headers
        let limit = Int(clamping: max(0, length)) + 64 * 1_024
        let initialRequest = request(for: link, rangeHeader: rangeHeader)
        let session = mediaSession
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await helper.scheduledOperation(
                url: link.url, timeoutSeconds: 60, priority: priority
            ) {
                try await TrustedHTTPTransport.mediaResponseFollowingRedirects(
                    for: initialRequest,
                    session: session,
                    redirectRequest: { Self.redirected($0, $1, headers: headers) },
                    load: { request, session in
                        try await TrustedHTTPTransport.dataWithoutRedirects(
                            for: request, session: session, maxBytes: limit, priority: priority
                        )
                    },
                    discard: { _ in }
                )
            }
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            // 回了整个文件而不是这一段:交给播放层改走整首下载。
            throw CloudDriveError.apiError(200, "Server ignored byte-range request")
        }
        guard let http = response as? HTTPURLResponse else { throw CloudDriveError.invalidResponse }
        noteResolvedLink(from: link, response: http, path: path)
        switch http.statusCode {
        case 206:
            try Self.rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            if !loggedFirstRange {
                loggedFirstRange = true
                plog("🗂️ OpenList first range source=\(sourceID.prefix(8)) host=\(http.url?.host ?? "?") redirected=\(http.url?.host != link.url.host)")
            }
            return Int64(data.count) > length ? data.prefix(Int(length)) : data
        case 200:
            try Self.rejectNonMediaResponseIfNeeded(http, data: data, path: path)
            if HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) {
                if offset < 0, Int64(data.count) > length {
                    return Data(data.suffix(Int(clamping: length)))
                }
                return data
            }
            throw CloudDriveError.apiError(200, "Server ignored byte-range request")
        case 416:
            return Data()
        case 429, 500...599:
            throw RemoteMediaHTTPError(service: "OpenList", statusCode: http.statusCode,
                                       retryAfter: RemoteMediaHTTPError.retryDelay(from: http))
        default:
            plog("⚠️ OpenList range HTTP \(http.statusCode) host=\(http.url?.host ?? "?")")
            throw CloudDriveError.apiError(http.statusCode, "Range request failed")
        }
    }

    private func metadataRangeData(
        link: MediaLink,
        path: String,
        rangeHeader: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        let headers = link.headers
        let requestedBytes = Int(clamping: max(0, length))
        let maxRanged = requestedBytes > Int.max - 64 * 1_024 ? Int.max : requestedBytes + 64 * 1_024
        let prefixLimit = WholeResourceMetadataRangePolicy.wholeResponsePrefixLimit(
            requestedOffset: offset,
            requestedLength: length
        )
        let (temporary, response) = try await TrustedHTTPTransport.mediaResponseFollowingRedirects(
            for: request(for: link, rangeHeader: rangeHeader),
            session: mediaSession,
            redirectRequest: { Self.redirected($0, $1, headers: headers) },
            load: { request, session in
                try await TrustedHTTPTransport.downloadWithoutRedirects(
                    for: request,
                    session: session,
                    maximumRangedBodyBytes: maxRanged,
                    wholeResponsePrefixLimit: prefixLimit
                )
            },
            discard: { try? FileManager.default.removeItem(at: $0) }
        )
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw CloudDriveError.invalidResponse }
        noteResolvedLink(from: link, response: http, path: path)
        switch http.statusCode {
        case 206:
            let total = Int64((try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let prefix = try Self.fileSlice(at: temporary, offset: 0, length: min(total, 4 * 1_024), total: total)
            try Self.rejectNonMediaResponseIfNeeded(http, data: prefix, path: path)
            return try Self.fileSlice(at: temporary, offset: 0, length: min(total, max(0, length)), total: total)
        case 200:
            switch WholeResourceMetadataRangePolicy.responseDisposition(
                requestedOffset: offset,
                requestedLength: length,
                intent: intent
            ) {
            case .consumeBoundedPrefix:
                let total = Int64((try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let prefix = try Self.fileSlice(at: temporary, offset: 0, length: min(total, 4 * 1_024), total: total)
                try Self.rejectNonMediaResponseIfNeeded(http, data: prefix, path: path)
                guard let sliceRange = WholeResourceMetadataRangePolicy.sliceRange(
                    bodyLength: Int(clamping: total),
                    requestedOffset: offset,
                    requestedLength: length
                ) else {
                    throw SourceError.connectionFailed("OpenList metadata response was empty")
                }
                return try Self.fileSlice(
                    at: temporary,
                    offset: Int64(sliceRange.lowerBound),
                    length: Int64(sliceRange.count),
                    total: total
                )
            case .rejectSuffixWithoutConsuming:
                throw MetadataRangeReadError.suffixRangeUnsupported
            case .useCompleteFileFallback:
                let complete = try await localURL(for: path)
                let total = Int64((try? complete.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard let sliceRange = WholeResourceMetadataRangePolicy.sliceRange(
                    bodyLength: Int(clamping: total),
                    requestedOffset: offset,
                    requestedLength: length
                ) else {
                    throw SourceError.connectionFailed("OpenList metadata response was empty")
                }
                return try Self.fileSlice(
                    at: complete,
                    offset: Int64(sliceRange.lowerBound),
                    length: Int64(sliceRange.count),
                    total: total
                )
            }
        case 416:
            return Data()
        case 429, 500...599:
            throw RemoteMediaHTTPError(service: "OpenList", statusCode: http.statusCode,
                                       retryAfter: RemoteMediaHTTPError.retryDelay(from: http))
        default:
            throw CloudDriveError.apiError(http.statusCode, "Range request failed")
        }
    }

    private static func rejectNonMediaResponseIfNeeded(_ http: HTTPURLResponse, data: Data, path: String) throws {
        let ext = (path as NSString).pathExtension.lowercased()
        let expectsMedia = PrimuseConstants.supportedAudioExtensions.contains(ext)
            || PrimuseConstants.supportedMusicVideoExtensions.contains(ext)
        if expectsMedia, httpMediaResponseLooksLikeErrorBody(http, data: data) {
            throw SourceError.connectionFailed("OpenList returned a non-media response")
        }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("application/json") || contentType.contains("text/html") {
            throw SourceError.connectionFailed("OpenList returned a non-media response")
        }
    }

    private static func fileSlice(at fileURL: URL, offset: Int64, length: Int64, total: Int64) throws -> Data {
        guard length > 0, offset >= 0, offset < total else { return Data() }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: Int(clamping: min(length, total - offset))) ?? Data()
    }

    /// `/d` 跳到了网盘直链:记下最后那一跳,之后的分块直接打它,十分钟后再从 `/d` 走一遍。
    private func noteResolvedLink(from link: MediaLink, response: HTTPURLResponse, path: String) {
        guard (200...299).contains(response.statusCode), let final = response.url,
              final != link.url, link.expiresAt == nil else { return }
        var headers = link.headers
        if headers["User-Agent"] == nil, let agent = OpenListAPIProtocol.userAgent(forMediaHost: final.host) {
            headers["User-Agent"] = agent
        }
        remember(MediaLink(url: final, headers: headers, expiresAt: Date().addingTimeInterval(Self.redirectedLinkLifetime)),
                 for: path)
    }

    private func download(link: MediaLink, path: String) async throws -> URL {
        let headers = link.headers
        let (temporary, response) = try await TrustedHTTPTransport.mediaResponseFollowingRedirects(
            for: request(for: link, rangeHeader: nil),
            session: mediaSession,
            redirectRequest: { Self.redirected($0, $1, headers: headers) },
            load: { request, session in
                try await TrustedHTTPTransport.downloadWithoutRedirects(for: request, session: session)
            },
            discard: { try? FileManager.default.removeItem(at: $0) }
        )
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temporary)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw CloudDriveError.apiError(status, "Download failed")
        }
        do {
            try Self.rejectNonMediaDownloadIfNeeded(http, fileURL: temporary, path: path)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        return temporary
    }

    private static func rejectNonMediaDownloadIfNeeded(
        _ http: HTTPURLResponse,
        fileURL: URL,
        path: String
    ) throws {
        let ext = (path as NSString).pathExtension.lowercased()
        let expectsMedia = PrimuseConstants.supportedAudioExtensions.contains(ext)
            || PrimuseConstants.supportedMusicVideoExtensions.contains(ext)
        guard expectsMedia else { return }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 4 * 1_024) ?? Data()
        guard !prefix.isEmpty, !httpMediaResponseLooksLikeErrorBody(http, data: prefix) else {
            throw CloudDriveError.apiError(http.statusCode, "OpenList returned a non-media response")
        }
    }

    private static func isStaleLinkFailure(_ error: Error) -> Bool {
        if case CloudDriveError.apiError(let status, _) = error { return [401, 403, 404, 410].contains(status) }
        return false
    }

    private static func failureTag(_ error: Error) -> String {
        if case CloudDriveError.apiError(let status, _) = error { return "http\(status)" }
        return String(describing: type(of: error))
    }

    // MARK: - 错误

    /// 服务端的业务错误换成扫描、播放、界面都认得的那几种:文件夹密码 = 这个文件夹读不了(扫描跳过它,
    /// 选目录页弹密码框);登录失败 = 要用户动手的终止错误(不在多条线路上重复登录);路径没了 = 路径不存在。
    private func connectorError(_ error: Error, path: String?) async -> Error {
        guard let failure = error as? OpenListServiceError else { return error }
        switch failure {
        case .passwordRequired(let locked):
            return RemoteLocationUnreadableError(path: locked, operation: "list", reason: .passwordRequired)
        case .permissionDenied:
            return SourceFileMutationError.permissionDenied
        case .notFound(let missing):
            return SourceError.pathNotFound(missing)
        case .twoFactorRequired, .twoFactorRejected:
            OpenListSessionStore.noteNeedsOneTimeCode(sourceID: sourceID, needed: true)
            await reportAuthFailure(failure)
            return SourceConnectionTerminalError(message: failure.localizedDescription)
        case .authenticationFailed, .guestAccessDisabled, .tooManyAttempts:
            await reportAuthFailure(failure)
            return SourceConnectionTerminalError(message: failure.localizedDescription)
        case .invalidURL, .notOpenList, .server, .badHTTPStatus, .invalidResponse:
            return SourceError.connectionFailed(failure.localizedDescription)
        }
    }

    private func reportAuthFailure(_ failure: OpenListServiceError) async {
        connected = false
        #if !os(tvOS)
        let id = sourceID
        let message = failure.localizedDescription
        await MainActor.run { SourceAuthAlert.report(sourceID: id, message: message) }
        #endif
    }
}
