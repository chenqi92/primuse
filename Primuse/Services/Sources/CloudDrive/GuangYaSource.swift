import Foundation
import PrimuseKit

/// 光鸭云盘 Source —— 光鸭盘开放平台(openapi.guangyapan.com)。
///
/// 授权有两条路,拿到的 token 完全一样,之后走同一套业务接口:
///   · iPhone / iPad / Mac:Web OAuth 2.0 + PKCE(`www.guangyapan.com/oauth/`),
///     ASWebAuthenticationSession 打开授权页,授权后回调
///     `primuse://oauth/guangya/callback`,再用 code + code_verifier 换 token;
///   · Apple TV(以及手机上「用另一台设备授权」):Device Code —— 电视画二维码
///     或拉起光鸭盘 App(`gyp://auth?url=…`),轮询 `/v1/auth/token` 拿 token。
///
/// 业务接口除 `Authorization: Bearer` 外还要 `client_id` / `timestamp` / `sign`
/// 三个头(见 `GuangYaAPIProtocol.businessHeaders`),应答统一
/// `{code, msg, data}`;`code == 117` 表示 access_token 失效,刷新后重试。
///
/// 光鸭用「文件 ID」而非层级路径标识文件 —— `RemoteFileItem.path` / `Song.filePath`
/// 存的是 fileId 字符串,根目录在服务端没有 ID(列表接口不传 `parentId` 即为根),
/// 请求侧用空串代表它。文件夹层级只能靠 `RemoteFileItem.parentPath` 重建,那里
/// 填的是调用方用来定位本目录的标识,不是请求参数。
///
/// 当前连接器使用开放平台的读取接口。OpenAPI v1.3 增加了需单独开通的上传能力,
/// 但尚无已落盘文件的覆盖 / 删除契约，不能据此替换原音频或更新已有 sidecar。
/// 封面、歌词和标签编辑因此仍保存在 Primuse 本地。
actor GuangYaSource: MusicSourceConnector, OAuthCloudSource, LyricsSidecarTargetResolving {
    let sourceID: String
    private let helper: CloudDriveHelper
    private let session: URLSession
    private let rangeSession: URLSession
    private let downloadSession: URLSession
    private let tokenProvider: (@Sendable () async throws -> String)?
    private let configuration: GuangYaAPIProtocol.AppConfig?

    static let redirectURI = "\(CloudOAuthConfig.callbackScheme)://oauth/guangya/callback"

    /// fileId → 直链（有界 LRU + 过期）。直链自带有效期(`urlDuration`,实测 6 小时),
    /// 官方明确要求不要长期缓存,这里按服务端给的时长打折缓存。
    private var downloadURLCache = BoundedExpiringCache<String, URL>(capacity: 256)
    private let downloadURLCoalescer = InFlightTaskCoalescer<String, URL>()
    private static let maximumDownloadURLTTL: TimeInterval = 20 * 60
    /// 直链到期前这么久就当它已经过期,避免正在播的一段 Range 打到刚失效的链接。
    private static let downloadURLSafetyMargin: TimeInterval = 60
    /// 用户自带的 client_id 存在钥匙串里，每次请求都要用：十秒内共用一次读取，列几百个文件夹不必读几百次。
    private var recentAppConfig: (config: GuangYaAPIProtocol.AppConfig, readAt: ContinuousClock.Instant)?

    init(sourceID: String, session: URLSession = .shared,
         rangeSession: URLSession = CloudDriveHelper.rangeSession,
         downloadSession: URLSession = CloudDriveHelper.downloadSession,
         tokenProvider: (@Sendable () async throws -> String)? = nil,
         configuration: GuangYaAPIProtocol.AppConfig? = nil,
         requests: CloudRequestScheduler = .shared) {
        self.sourceID = sourceID
        self.helper = CloudDriveHelper(sourceID: sourceID, requests: requests)
        self.session = session
        self.rangeSession = rangeSession
        self.downloadSession = downloadSession
        self.tokenProvider = tokenProvider
        self.configuration = configuration
    }

    func connect() async throws {
        _ = try await appConfig()
        _ = try await getToken()
    }

    func disconnect() async {}

    /// `/openapi/v1/user/get_user_info` 的 `userId` —— 跨 token 刷新、跨设备稳定,
    /// 用来把同一个光鸭账号下的多个挂载归并到一个 CloudAccount。
    func accountIdentifier() async throws -> String {
        guard let url = GuangYaAPIProtocol.userInfoURL else {
            throw CloudDriveError.invalidResponse
        }
        let data = try await authedGET(url)
        guard let info = GuangYaAPIProtocol.parseUserInfo(data) else {
            throw CloudDriveError.invalidResponse
        }
        return info.userID
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        let parentID = GuangYaAPIProtocol.isRootIdentifier(path) ? "" : path
        var items: [RemoteFileItem] = []
        var seenFileIDs = Set<String>()
        var page = 0
        var reportedTotal: Int?
        while true {
            guard let url = GuangYaAPIProtocol.fileListURL(
                parentID: parentID.isEmpty ? nil : parentID,
                page: page
            ) else {
                throw CloudDriveError.invalidResponse
            }
            let data = try await authedGET(url, notFoundPath: path)
            guard let listPage = GuangYaAPIProtocol.parseFileList(data, requireComplete: true) else {
                plog("⚠️ GuangYa file list unreadable page=\(page) \(GuangYaAPIProtocol.describeFileListShape(data))")
                throw CloudDriveError.invalidResponse
            }
            let countBeforePage = items.count
            for entry in listPage.entries {
                guard seenFileIDs.insert(entry.fileID).inserted else { throw CloudDriveError.invalidResponse }
                items.append(RemoteFileItem(
                    name: entry.fileName,
                    path: entry.fileID,
                    isDirectory: entry.isDirectory,
                    size: entry.size,
                    modifiedDate: entry.updatedAt,
                    // 开放平台不返回内容哈希 / etag,没有可信的版本标识。
                    revision: nil,
                    providerID: entry.fileID,
                    // 文件夹层级只能靠这个字段重建,填的必须是调用方用来定位
                    // 本目录的那个标识。根目录在光鸭侧没有 ID,若填成空串就和
                    // 扫描根记下的值("/" 或具体 fileId)对不上,整棵树会散成
                    // 一张平铺列表。
                    parentPath: path
                ))
            }
            if reportedTotal == nil, listPage.total > 0 { reportedTotal = listPage.total }
            guard items.count > countBeforePage else { break }
            page += 1
            guard GuangYaAPIProtocol.shouldRequestNextPage(
                receivedCount: listPage.entries.count,
                accumulatedCount: items.count,
                reportedTotal: reportedTotal,
                requestedPageSize: GuangYaAPIProtocol.defaultPageSize,
                nextPage: page
            ) else { break }
        }
        if let reportedTotal, items.count != reportedTotal { throw CloudDriveError.invalidResponse }
        return items
    }

    func localURL(for path: String) async throws -> URL {
        if helper.hasCached(path: path) { return helper.cachedURL(for: path) }
        let url = try await getDownloadURL(for: path)
        do {
            return try await helper.downloadToCache(request: URLRequest(url: url), for: path, session: downloadSession)
        } catch where CloudDriveHelper.isExpiredDownloadLinkError(error) {
            await invalidateDownloadURL(for: path)
            let refreshed = try await getDownloadURL(for: path)
            return try await helper.downloadToCache(request: URLRequest(url: refreshed), for: path, session: downloadSession)
        }
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        _ = try await localURL(for: path)
        return helper.streamFromCache(path: path)
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        helper.scanAudioFiles(from: path) { [self] directory in
            try await listFiles(at: directory)
        }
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
        let url = try await getDownloadURL(for: path)
        do {
            return try await helper.rangeRequest(url: url, offset: offset, length: length, priority: priority, session: rangeSession)
        } catch where CloudDriveHelper.isExpiredDownloadLinkError(error) {
            // 直链在有效期内也可能被服务端提前作废(换 IP / 会话失效)。
            // 丢掉缓存重新换一条再试一次,而不是把这次播放判死。
            await invalidateDownloadURL(for: path)
            let refreshed = try await getDownloadURL(for: path)
            return try await helper.rangeRequest(url: refreshed, offset: offset, length: length, priority: priority, session: rangeSession)
        }
    }

    func lyricsSidecarTarget(
        for song: Song,
        request: LyricsDocumentRequest
    ) async throws -> LyricsSidecarTarget {
        guard let detailURL = GuangYaAPIProtocol.fileDetailURL(fileID: song.filePath) else {
            throw CloudDriveError.invalidResponse
        }
        let data = try await authedGET(detailURL, notFoundPath: song.filePath)
        guard let entry = GuangYaAPIProtocol.parseFileDetail(data) else {
            throw CloudDriveError.fileNotFound(song.filePath)
        }
        let baseName = (entry.fileName as NSString).deletingPathExtension
        let containerPath = entry.parentID.flatMap {
            GuangYaAPIProtocol.isRootIdentifier($0) ? nil : $0
        } ?? "/"
        let siblings = try await listFiles(at: containerPath)
        return try await LyricsSidecarTargetPolicy.resolveListing(
            for: song,
            songBase: baseName,
            containerPath: containerPath,
            items: siblings,
            using: self,
            request: request,
            address: { song.filePath + "." + ($0 as NSString).pathExtension.lowercased() }
        )
    }

    // MARK: - 直链

    private func getDownloadURL(for fileID: String) async throws -> URL {
        if let cached = downloadURLCache.value(forKey: fileID) { return cached }
        let resolved = try await downloadURLCoalescer.run(forKey: fileID) { [self] in
            try await self.requestDownloadURL(for: fileID)
        }
        return resolved
    }

    private func requestDownloadURL(for fileID: String) async throws -> URL {
        if let cached = downloadURLCache.value(forKey: fileID) { return cached }
        guard let endpoint = GuangYaAPIProtocol.downloadURL(fileID: fileID) else {
            throw CloudDriveError.invalidResponse
        }
        let data = try await authedGET(endpoint, notFoundPath: fileID)
        guard let ticket = GuangYaAPIProtocol.parseDownloadTicket(data) else {
            throw CloudDriveError.fileNotFound(fileID)
        }
        let serverTTL = ticket.duration - Self.downloadURLSafetyMargin
        let ttl = serverTTL > 0
            ? min(serverTTL, Self.maximumDownloadURLTTL)
            : Self.maximumDownloadURLTTL
        downloadURLCache.insert(ticket.url, forKey: fileID, ttl: ttl)
        return ticket.url
    }

    private func invalidateDownloadURL(for fileID: String) async {
        downloadURLCache.removeValue(forKey: fileID)
        await downloadURLCoalescer.invalidate(forKey: fileID)
    }

    // MARK: - 鉴权请求

    /// 发一个带签名头的业务 GET,校验 `{code}` 为 0,并把业务错误码翻成
    /// `CloudDriveError`。HTTP 401 或业务码 117 → withTokenRetry 刷新 token 重试一次。
    private func authedGET(
        _ url: URL,
        notFoundPath: String? = nil
    ) async throws -> Data {
        let config = try await appConfig()
        let token = try await getToken()
        return try await helper.withTokenRetry(
            initialToken: token,
            refresh: refreshToken,
            isTokenRejection: Self.isAuthError
        ) { @Sendable accessToken in
            try await self.performGET(
                url,
                config: config,
                accessToken: accessToken,
                notFoundPath: notFoundPath
            )
        }
    }

    private func performGET(
        _ url: URL,
        config: GuangYaAPIProtocol.AppConfig,
        accessToken: String,
        notFoundPath: String?
    ) async throws -> Data {
        let (data, http) = try await helper.dataRequest(
            url: url, replay: .idempotent, session: session,
            validate: { data, http in
                guard (200...299).contains(http.statusCode) else { return }
                guard let envelope = GuangYaAPIProtocol.parseEnvelope(data) else { throw CloudDriveError.invalidResponse }
                guard !envelope.isSuccess else { return }
                if GuangYaAPIProtocol.indicatesRateLimited(code: envelope.code) {
                    throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                        retryAfter: HTTPResponseFailure.retryDelay(from: http), isRateLimited: true)
                }
                if envelope.code == GuangYaAPIProtocol.ResultCode.internalError {
                    throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                        retryAfter: HTTPResponseFailure.retryDelay(from: http), isRetryable: true)
                }
                throw Self.connectorError(for: envelope, notFoundPath: notFoundPath)
            }, request: { refreshed in
                // timestamp/sign must be rebuilt after every rate or recovery wait.
                var request = URLRequest(url: url)
                for (field, value) in GuangYaAPIProtocol.businessHeaders(accessToken: refreshed ?? accessToken, config: config) {
                    request.setValue(value, forHTTPHeaderField: field)
                }
                request.timeoutInterval = 60
                return request
            }
        )
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 403 { throw CloudDriveError.permissionDenied(.fileRead) }
            throw CloudDriveError.apiError(http.statusCode, String(data: data.prefix(512), encoding: .utf8) ?? "")
        }
        return data
    }

    /// 业务错误码 → 连接器错误。签名无效(116)与 clientId 错误(120)是接入配置
    /// 问题,原样透出错误码,便于在日志里一眼认出是构建期凭据没注入。
    private static func connectorError(
        for envelope: GuangYaAPIProtocol.Envelope,
        notFoundPath: String?
    ) -> CloudDriveError {
        switch envelope.code {
        case GuangYaAPIProtocol.ResultCode.invalidAccessToken:
            return .tokenExpired
        case GuangYaAPIProtocol.ResultCode.accessDenied:
            return .permissionDenied(.fileRead)
        case GuangYaAPIProtocol.ResultCode.fileNotFound,
             GuangYaAPIProtocol.ResultCode.fileDeleted:
            return .fileNotFound(notFoundPath ?? "")
        default:
            return .apiError(envelope.code, envelope.message)
        }
    }

    private static func isAuthError(_ error: Error) -> Bool {
        if case CloudDriveError.tokenExpired = error { return true }
        if case CloudDriveError.apiError(let code, _) = error {
            return GuangYaAPIProtocol.indicatesInvalidToken(code: code)
        }
        return false
    }

    // MARK: - 接入方信息与 Token

    /// 平台分配的 client_id / project_id / sign_secret。project_id 与 sign_secret
    /// 只在构建期注入,用户即使自带 client_id 也沿用内置的那两项。
    private func appConfig() async throws -> GuangYaAPIProtocol.AppConfig {
        if let configuration { return configuration }
        guard let bundled = GuangYaAPIProtocol.bundledAppConfig() else {
            throw CloudDriveError.apiError(
                GuangYaAPIProtocol.ResultCode.invalidSign,
                String(localized: "guangya_err_missing_app_config")
            )
        }
        if let recentAppConfig, ContinuousClock.now - recentAppConfig.readAt < .seconds(10) { return recentAppConfig.config }
        let stored = await helper.tokenManager.getAppCredentials()?.clientId.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let config = stored.isEmpty || stored == bundled.clientID ? bundled : GuangYaAPIProtocol.AppConfig(
            clientID: stored,
            projectID: bundled.projectID,
            signSecret: bundled.signSecret
        )
        recentAppConfig = (config, ContinuousClock.now)
        return config
    }

    private func getToken() async throws -> String {
        if let tokenProvider { return try await tokenProvider() }
        // proactive:本地标记过期才刷新,与 reactive(401 / 117)共享 CloudTokenManager
        // 的去重刷新,避免并发把同一个 refresh_token 刷两次。
        return try await helper.tokenManager.refreshDeduped(.ifExpired, refresh: refreshToken).accessToken
    }

    /// `POST /v1/auth/token`,JSON body,`grant_type=refresh_token`。
    /// nonisolated:只用 helper(Sendable)/静态常量/URLSession,不碰 actor 可变状态。
    private nonisolated func refreshToken(
        _ tokens: CloudTokenManager.Tokens
    ) async throws -> CloudTokenManager.Tokens {
        guard let refreshTokenValue = tokens.refreshToken, !refreshTokenValue.isEmpty else {
            throw CloudDriveError.tokenRefreshFailed("No refresh token")
        }
        let bundled = GuangYaAPIProtocol.bundledAppConfig()
        let stored = try? await helper.tokenManager.requireAppCredentials()
        let clientID = [stored?.clientId, bundled?.clientID]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let clientID else { throw CloudDriveError.tokenRefreshFailed("No client ID") }

        var request = URLRequest(url: GuangYaAPIProtocol.tokenURL)
        request.httpMethod = "POST"
        for (field, value) in GuangYaAPIProtocol.tokenHeaders(
            clientID: clientID,
            projectID: bundled?.projectID
        ) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = try SafeJSONSerialization.data(
            withJSONObject: GuangYaAPIProtocol.refreshTokenBody(
                clientID: clientID,
                refreshToken: refreshTokenValue
            )
        )
        request.timeoutInterval = 30

        let (data, response) = try await helper.tokenRequest(request, clientID: clientID, session: URLSession.shared)
        let json = try CloudDriveHelper.tokenRefreshJSON(data: data, response: response)
        guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            throw CloudDriveHelper.tokenRefreshFailure(
                statusCode: (response as? HTTPURLResponse)?.statusCode,
                providerErrorCode: json["error"] as? String
            )
        }
        let expiresIn = (json["expires_in"] as? TimeInterval) ?? 1_800
        let rotated = (json["refresh_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(
            accessToken: accessToken,
            refreshToken: (rotated?.isEmpty == false) ? rotated : refreshTokenValue,
            expiresAt: Date().addingTimeInterval(expiresIn),
            tokenType: json["token_type"] as? String,
            extra: tokens.extra
        )
    }

    /// Web OAuth 2.0 + PKCE。授权页固定 `scope=user offline`(`offline` 决定能否
    /// 拿到 refresh_token),`code_challenge_method=S256`,回调收 `code` + `state`。
    ///
    /// 官方示例把 `state` 写成「就填 code_verifier」。这里仍用独立的一次性随机
    /// `state`:state 会随回调走一遍 URL,把 code_verifier 放进去等于让能截到
    /// 回调的一方同时拿到 code 和 verifier,PKCE 就白做了。state 的作用(关联
    /// 请求与回调、挡非法回调)用随机值同样成立。
    static func oauthConfig(clientId: String) -> CloudOAuthConfig {
        CloudOAuthConfig(
            provider: .guangya,
            authURL: GuangYaAPIProtocol.webAuthorizeURL,
            tokenURL: GuangYaAPIProtocol.tokenURL.absoluteString,
            clientId: clientId,
            clientSecret: nil,
            scopes: GuangYaAPIProtocol.scopes,
            redirectURI: redirectURI,
            usesPKCE: true
        )
    }
}
