import Foundation

/// Typed failures from the Feiniu Music catalogue service.
public enum FnMusicServiceError: Error, LocalizedError, Sendable, Equatable {
    case missingCredential
    case invalidURL
    case authenticationFailed
    case badServerResponse(Int)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredential:
            return PMString("error.fnMusic.missingCredential")
        case .invalidURL:
            return PMString("error.fnMusic.invalidURL")
        case .authenticationFailed:
            return PMString("error.fnMusic.authenticationFailed")
        case .badServerResponse(let status):
            return PMString("error.fnMusic.http", String(status))
        case .invalidResponse(let detail):
            return PMString("error.fnMusic.invalidResponse", detail)
        }
    }
}

public struct FnMusicCatalogPage: Sendable {
    public let tracks: [FnMusicCatalogTrack]
    public let total: Int?
    public let rawCount: Int

    public init(tracks: [FnMusicCatalogTrack], total: Int?, rawCount: Int) {
        self.tracks = tracks
        self.total = total
        self.rawCount = rawCount
    }
}

/// Reusable Feiniu Music catalogue/resource client. It is intentionally
/// separate from NAS/file connectors and only calls `/music/api/v1`.
public actor FnMusicServiceClient {
    private static let maximumAnimatedArtworkBytes =
        ArtworkAnimationLimits.default.maximumCompressedBytes

    private let sourceID: String
    private let endpointProvider: FnMusicEndpointProvider
    private let username: String
    private let password: String?
    private let accessCode: String?
    private let usesFNConnect: Bool
    private let session: URLSession
    private var token: String?
    private var sessionGeneration: UInt64 = 0
    /// 播放解析器、封面歌词等都和这里共用同一个登录会话，见 `SourceLoginSessionStore`。
    private let sessionStore: SourceLoginSessionStore
    private let sessionAccount: SourceLoginSessionStore.Account?
    private let sessionRoute: SourceLoginSessionStore.Route
    private let sessionHolder = UUID()
    /// 被服务端拒绝过的 token：下次取 token 前先让会话仓库作废它。
    private var rejectedToken: String?

    public init(source: MusicSource, credential: SourceCredential?, sessionStore: SourceLoginSessionStore = .shared) {
        let credential = credential ?? SourceCredential()
        self.sourceID = source.id
        self.username = credential.username ?? source.username ?? ""
        self.password = credential.password
        self.accessCode = credential.extra[FnMusicAPIProtocol.fnConnectAccessCodeCredentialKey]
        self.usesFNConnect = source.effectiveFnMusicConnectionMode == .fnConnect
        self.sessionStore = sessionStore
        self.sessionAccount = Self.sessionAccount(
            sourceID: source.id, username: username, password: password, accessCode: accessCode
        )
        self.sessionRoute = SourceLoginSessionStore.Route(source: source)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = StreamResolverSessionFactory.make(
            configuration: configuration,
            fnMusicRedirects: true
        )
        self.session = session
        self.endpointProvider = FnMusicEndpointProvider(
            source: source,
            accessCode: accessCode,
            session: session
        )
    }

    /// Module-internal injection point for deterministic URLProtocol tests.
    init(
        source: MusicSource,
        credential: SourceCredential?,
        session: URLSession,
        sessionStore: SourceLoginSessionStore = SourceLoginSessionStore()
    ) {
        let credential = credential ?? SourceCredential()
        self.sourceID = source.id
        self.username = credential.username ?? source.username ?? ""
        self.password = credential.password
        self.accessCode = credential.extra[FnMusicAPIProtocol.fnConnectAccessCodeCredentialKey]
        self.usesFNConnect = source.effectiveFnMusicConnectionMode == .fnConnect
        self.sessionStore = sessionStore
        self.sessionAccount = Self.sessionAccount(
            sourceID: source.id, username: username, password: password, accessCode: accessCode
        )
        self.sessionRoute = SourceLoginSessionStore.Route(source: source)
        self.session = session
        self.endpointProvider = FnMusicEndpointProvider(
            source: source,
            accessCode: accessCode,
            session: session
        )
    }

    deinit {
        session.invalidateAndCancel()
        if let sessionAccount {
            Task { [sessionStore, sessionHolder] in
                await sessionStore.release(sessionAccount, holder: sessionHolder, token: nil)
            }
        }
    }

    private static func sessionAccount(
        sourceID: String,
        username: String,
        password: String?,
        accessCode: String?
    ) -> SourceLoginSessionStore.Account? {
        guard !username.isEmpty, let password, !password.isEmpty else { return nil }
        return SourceLoginSessionStore.Account(
            sourceID: sourceID, username: username, secret: password, qualifiers: [accessCode ?? ""]
        )
    }

    /// 配置变了、这个实例要被替换：只放下自己手里的，共用的会话别的实例还在用。
    public func invalidateSession() async {
        sessionGeneration &+= 1
        token = nil
        rejectedToken = nil
        if let sessionAccount {
            await sessionStore.release(sessionAccount, holder: sessionHolder, token: nil)
        }
        await endpointProvider.invalidate()
    }

    /// Logs in and validates the real music catalogue route. A generic fnOS
    /// management service without the Music app cannot pass this probe.
    public func validateConnection() async throws -> Int? {
        let page = try await trackPage(page: 1, size: 1)
        return page.total
    }

    public nonisolated var library: FnMusicLibraryClient {
        FnMusicLibraryClient { [self] request in
            try await libraryPayload(request)
        }
    }

    private func libraryPayload(_ request: FnMusicLibraryRequest) async throws -> Data {
        let payload = try await authenticatedJSON(
            method: request.method, path: request.path, queryItems: request.queryItems,
            body: request.body?.mapValues { $0 as Any }
        )
        return try SafeJSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed])
    }

    public func trackPage(page: Int, size: Int) async throws -> FnMusicCatalogPage {
        guard page > 0, size > 0, size <= FnMusicPagingPolicy.pageSize else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.invalidPagination"))
        }
        let payload = try await authenticatedJSON(
            method: "GET",
            path: "/track/list",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "size", value: String(size)),
                URLQueryItem(name: "sort", value: "createdAt,asc"),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let rows = FnMusicCatalogTrack.rows(inList: dictionary["list"]) else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.missingList"))
        }
        let tracks = rows.compactMap { $0 }
        guard tracks.count == rows.count else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.unrecognizedItem"))
        }
        let total = fnMusicInt(dictionary["total"])
        if let total, total < 0 {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.invalidTotal"))
        }
        return FnMusicCatalogPage(tracks: tracks, total: total, rawCount: rows.count)
    }

    public func searchTracks(
        query: String,
        limit: Int = ServerSearchAvailabilityPolicy.perSourceLimit
    ) async throws -> [FnMusicCatalogTrack] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, FnMusicPagingPolicy.pageSize))
        let payload = try await authenticatedJSON(
            method: "GET",
            path: "/search/track",
            queryItems: [
                URLQueryItem(name: "q", value: trimmed),
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "size", value: String(capped)),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let rawTracks = dictionary["list"] as? [[String: Any]] else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.missingList"))
        }
        return Array(rawTracks.compactMap(FnMusicCatalogTrack.init(json:)).prefix(capped))
    }

    public func coverData(
        reference: String,
        size: Int = 640,
        maximumBytes: Int = 8 * 1_024 * 1_024
    ) async throws -> Data {
        guard let coverID = FnMusicAPIProtocol.coverID(from: reference) else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.invalidCoverReference"))
        }
        guard maximumBytes > 0,
              maximumBytes <= Self.maximumAnimatedArtworkBytes else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.coverTooLarge"))
        }
        var queryItems = [
            URLQueryItem(name: "coverId", value: coverID),
            URLQueryItem(name: "size", value: String(max(64, min(size, 2_048)))),
        ]
        if let revision = FnMusicAPIProtocol.coverRevision(from: reference) {
            queryItems.append(URLQueryItem(name: "t", value: String(revision)))
        }
        try await ensureLoggedIn()
        guard let requestToken = token else { throw FnMusicServiceError.authenticationFailed }
        do {
            return try await fetchCoverData(
                queryItems: queryItems,
                token: requestToken,
                maximumBytes: maximumBytes
            )
        } catch FnMusicServiceError.authenticationFailed {
            try await ensureLoggedIn()
            guard let refreshedToken = token else { throw FnMusicServiceError.authenticationFailed }
            return try await fetchCoverData(
                queryItems: queryItems,
                token: refreshedToken,
                maximumBytes: maximumBytes
            )
        } catch {
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await fetchCoverData(
                queryItems: queryItems,
                token: requestToken,
                maximumBytes: maximumBytes
            )
        }
    }

    private func fetchCoverData(
        queryItems: [URLQueryItem],
        token requestToken: String,
        maximumBytes: Int
    ) async throws -> Data {
        var request = try await authenticatedRequest(
            path: "/static/cover",
            queryItems: queryItems,
            token: requestToken
        )
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await StreamResolverHTTPTransport.data(
                for: request,
                session: session,
                maximumBytes: maximumBytes + 1,
                redirectMode: .fnMusic
            )
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.coverTooLarge"))
        }
        let http = try validateHTTP(response, requestToken: requestToken)
        if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
           length > maximumBytes {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.coverTooLarge"))
        }
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.emptyOrOversizedCover"))
        }
        try validateMediaPayload(http, data: data, requestToken: requestToken)
        return data
    }

    public func preferredLyrics(trackPath: String) async throws -> String? {
        guard let trackGUID = FnMusicAPIProtocol.trackGUID(from: trackPath) else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.invalidTrackReference"))
        }
        let payload = try await authenticatedJSON(
            method: "GET",
            path: "/lyric/list",
            queryItems: [URLQueryItem(name: "trackGUID", value: trackGUID)]
        )
        // 候选选择与 iPhone/Mac 共用一份规则，服务端校准过的偏移并进 `[offset:]` 标签。
        return FnMusicLyricSelection.select(payload: payload)?.text
    }

    /// Retry one authenticated API request after the exact 401/403/session
    /// business codes used by Feiniu Music. Rate limits and server failures do
    /// not clear the token and are never turned into misleading login errors.
    private func authenticatedJSON(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: [String: Any]? = nil
    ) async throws -> Any {
        try await ensureLoggedIn()
        if method == "GET" {
            let endpoint = try await endpointProvider.endpoint()
            let executor = ServerRequestScheduler.shared.executor(baseURL: endpoint.baseURL, account: "fnmusic:" + username)
            let recovery = FnServiceReadRecovery()
            let data = try await executor.execute(replay: .idempotent, recover: { error in
                if error as? FnMusicServiceError == .authenticationFailed, await recovery.claimAuth() {
                    try await self.ensureLoggedIn()
                    return true
                }
                guard await self.usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error),
                      await recovery.claimRoute() else { return false }
                await self.endpointProvider.invalidate()
                return true
            }, operation: { try await self.readJSONData(path: path, queryItems: queryItems) })
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
        do {
            return try await requestJSON(
                method: method,
                path: path,
                queryItems: queryItems,
                body: body
            )
        } catch FnMusicServiceError.authenticationFailed {
            try await ensureLoggedIn()
            return try await requestJSON(
                method: method,
                path: path,
                queryItems: queryItems,
                body: body
            )
        }
    }

    private func readJSONData(path: String, queryItems: [URLQueryItem]) async throws -> Data {
        let payload = try await requestJSONOnce(method: "GET", path: path, queryItems: queryItems, body: nil, includeCookie: true)
        return try SafeJSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed])
    }

    private func ensureLoggedIn() async throws {
        if token?.isEmpty == false { return }
        guard let password, let sessionAccount else {
            throw FnMusicServiceError.missingCredential
        }
        if let rejected = rejectedToken {
            rejectedToken = nil
            await sessionStore.invalidate(sessionAccount, ifCurrent: rejected)
        }
        let generation = sessionGeneration
        let userToken = try await sessionStore.token(
            for: sessionAccount,
            route: sessionRoute,
            holder: sessionHolder
        ) { [self] in
            try await performLogin(password: password)
        }
        guard sessionGeneration == generation else { throw CancellationError() }
        token = userToken
    }

    private func performLogin(password: String) async throws -> String {
        try Task.checkCancellation()
        let payload = try await requestJSON(
            method: "POST",
            path: "/user/password-login",
            body: [
                "username": username,
                "password": FnMusicAPIProtocol.passwordHash(password),
                "deviceId": FnMusicAPIProtocol.deviceID(),
            ],
            includeCookie: false
        )
        try Task.checkCancellation()
        guard let dictionary = payload as? [String: Any],
              let userToken = fnMusicNonemptyString(dictionary["userToken"]) else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.loginMissingUserToken"))
        }
        return userToken
    }

    private func requestJSON(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        includeCookie: Bool = true
    ) async throws -> Any {
        do {
            return try await requestJSONOnce(
                method: method,
                path: path,
                queryItems: queryItems,
                body: body,
                includeCookie: includeCookie
            )
        } catch {
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await requestJSONOnce(
                method: method,
                path: path,
                queryItems: queryItems,
                body: body,
                includeCookie: includeCookie
            )
        }
    }

    private func requestJSONOnce(
        method: String,
        path: String,
        queryItems: [URLQueryItem],
        body: [String: Any]?,
        includeCookie: Bool
    ) async throws -> Any {
        let endpoint = try await endpointProvider.endpoint()
        guard let url = FnMusicAPIProtocol.endpointURL(
                serverBaseURL: endpoint.baseURL,
                path: path,
                queryItems: queryItems
              ) else {
            throw FnMusicServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        let bodyData: Data?
        if let body {
            bodyData = try SafeJSONSerialization.data(
                withJSONObject: body,
                options: [.sortedKeys]
            )
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else {
            bodyData = nil
        }
        let requestToken = includeCookie ? token : nil
        if let cookie = FnMusicAPIProtocol.authenticationCookie(
            token: requestToken,
            usesRelay: endpoint.usesRelay
        ) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in FnMusicAPIProtocol.accessCodeHeaders(accessCode) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        FnMusicAPIProtocol.applyAuthx(to: &request, bodyData: bodyData)
        let (data, response) = try await StreamResolverHTTPTransport.data(
            for: request,
            session: session,
            redirectMode: .fnMusic
        )
        if method == "GET", let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode), (http.statusCode != 401 && http.statusCode != 403 || HTTPResponseFailure.retryDelay(from: http) != nil) {
            throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                                      retryAfter: HTTPResponseFailure.retryDelay(from: http))
        }
        _ = try validateHTTP(response, requestToken: requestToken)
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = fnMusicInt(envelope["code"]) else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.invalidFnMusicJSON"))
        }
        guard code == 0 || code == 200 else {
            // 99999 与 120001 都表示会话已失效，iPhone/Mac 侧早已两个都认。
            if code == 99999 || code == 120001 || code == 401 || code == 403 {
                if includeCookie { invalidateToken(ifMatching: requestToken) }
                throw FnMusicServiceError.authenticationFailed
            }
            let message = fnMusicString(envelope["msg"])
                ?? fnMusicString(envelope["message"])
                ?? PMString("error.catalog.businessError", String(code))
            throw FnMusicServiceError.invalidResponse(message)
        }
        guard let payload = envelope["data"], !(payload is NSNull) else {
            return [String: Any]()
        }
        return payload
    }

    private func authenticatedRequest(
        path: String,
        queryItems: [URLQueryItem],
        token: String
    ) async throws -> URLRequest {
        let endpoint = try await endpointProvider.endpoint()
        guard let url = FnMusicAPIProtocol.endpointURL(
                serverBaseURL: endpoint.baseURL,
                path: path,
                queryItems: queryItems
              ) else {
            throw FnMusicServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        if let cookie = FnMusicAPIProtocol.authenticationCookie(
            token: token,
            usesRelay: endpoint.usesRelay
        ) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in FnMusicAPIProtocol.accessCodeHeaders(accessCode) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        FnMusicAPIProtocol.applyAuthx(to: &request)
        return request
    }

    private func validateHTTP(
        _ response: URLResponse,
        requestToken: String? = nil
    ) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.missingHTTPResponse"))
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            invalidateToken(ifMatching: requestToken)
            throw FnMusicServiceError.authenticationFailed
        }
        guard (200...299).contains(http.statusCode) else {
            throw FnMusicServiceError.badServerResponse(http.statusCode)
        }
        return http
    }

    private func validateMediaPayload(
        _ response: HTTPURLResponse,
        data: Data,
        requestToken: String
    ) throws {
        let mime = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let prefix = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard mime.contains("json") || mime.contains("html")
                || mime.hasPrefix("text/") || prefix.hasPrefix("{") || prefix.hasPrefix("<") else {
            return
        }
        if let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = fnMusicInt(envelope["code"]) {
            // 99999 与 120001 都表示会话已失效，iPhone/Mac 侧早已两个都认。
            if code == 99999 || code == 120001 || code == 401 || code == 403 {
                invalidateToken(ifMatching: requestToken)
                throw FnMusicServiceError.authenticationFailed
            }
            let message = fnMusicString(envelope["msg"])
                ?? fnMusicString(envelope["message"])
                ?? PMString("error.catalog.businessError", String(code))
            throw FnMusicServiceError.invalidResponse(PMString("error.catalog.mediaEndpointMessage", message))
        }
        throw FnMusicServiceError.invalidResponse(PMString("error.catalog.mediaEndpointNonMedia"))
    }

    private func invalidateToken(ifMatching requestToken: String?) {
        guard let requestToken, token == requestToken else { return }
        token = nil
        rejectedToken = requestToken
    }
}

private actor FnServiceReadRecovery {
    private var authUsed = false
    private var routeUsed = false
    func claimAuth() -> Bool { guard !authUsed else { return false }; authUsed = true; return true }
    func claimRoute() -> Bool { guard !routeUsed else { return false }; routeUsed = true; return true }
}
