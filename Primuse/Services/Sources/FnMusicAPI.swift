import Foundation
import PrimuseKit

/// Authenticated client for the Feiniu Music app's catalogue and media API.
actor FnMusicAPI {
    private static let maximumArtworkBytes = 8 * 1_024 * 1_024

    private let sourceID: String
    private var requestAccount = ""
    private let endpointProvider: FnMusicEndpointProvider
    private let accessCode: String?
    private let usesFNConnect: Bool
    private let session: URLSession
    private(set) var token: String?
    private(set) var sessionGeneration: UInt64 = 0 // 登录、作废、注销都会变；走查前后不同就是中途换过会话。
    /// 同一个源的播放、写回、诊断、各条线路各有一个实例，都和这里共用同一个登录会话，
    /// 见 `SourceLoginSessionStore`。
    private let sessionStore: SourceLoginSessionStore
    private let sessionRoute: SourceLoginSessionStore.Route
    private let sessionHolder = UUID()
    private var sessionAccount: SourceLoginSessionStore.Account?
    /// 被服务端拒绝过的 token：下次取 token 前先让会话仓库作废它。
    private var rejectedToken: String?
    /// 删曲目的两个前提（服务端有这功能、账号是管理员）上次确认通过的时刻。只记通过的，
    /// 一批重复歌曲不必每首都再问两遍；被拒的下次照样重问，升级服务端或换了账号就能接着删。
    private var trackDeletionConfirmedAt: Date?

    var isLoggedIn: Bool { token?.isEmpty == false }

    init(
        sourceID: String,
        host: String,
        port: Int?,
        useSSL: Bool,
        basePath: String?,
        connectionMode: FnMusicConnectionMode,
        accessCode: String?,
        alternateTLSValidationHostname: String? = nil,
        session: URLSession? = nil,
        sessionStore: SourceLoginSessionStore = .shared
    ) {
        self.sourceID = sourceID
        self.accessCode = accessCode
        self.usesFNConnect = connectionMode == .fnConnect
        self.sessionStore = sessionStore
        self.sessionRoute = SourceLoginSessionStore.Route(
            host: host,
            port: port,
            useSSL: useSSL,
            basePath: basePath,
            variant: connectionMode.rawValue
        )

        let configuration = URLSessionConfiguration.default
        // Catalogue pages over the public internet outrun a LAN-sized
        // per-request budget; matches the other server sources.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
        let session = session ?? URLSession(
            configuration: configuration,
            delegate: SmartSSLDelegate(
                fnMusicRedirects: true,
                alternateServerTrustHostname: alternateTLSValidationHostname,
                alternateServerTrustEndpoint: NetworkEndpointIdentity(
                    scheme: useSSL ? "https" : "http",
                    host: host,
                    port: port
                )
            ),
            delegateQueue: nil
        )
        self.session = session
        let source = MusicSource(
            id: sourceID,
            name: MusicSourceType.fnMusic.displayName,
            type: .fnMusic,
            host: host,
            port: port,
            useSsl: useSSL,
            fnMusicConnectionMode: connectionMode,
            basePath: basePath
        )
        self.endpointProvider = FnMusicEndpointProvider(
            source: source,
            accessCode: accessCode,
            session: session,
            dataLoader: { request in
                try await TrustedHTTPTransport.data(for: request, session: session)
            },
            diagnosticLogger: { message in
                plog("\(message) source=\(sourceID.prefix(8))")
            }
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

    func prepareConnection() async throws {
        _ = try await endpointProvider.endpoint()
    }

    /// 取这个源共用的登录会话：别的实例已经登录过就直接用，同时要登录的只登录一次。
    func login(username: String, password: String) async throws {
        requestAccount = username
        guard !username.isEmpty, !password.isEmpty else {
            throw SourceError.authenticationFailed
        }
        sessionGeneration &+= 1
        let generation = sessionGeneration
        token = nil
        trackDeletionConfirmedAt = nil
        let account = SourceLoginSessionStore.Account(
            sourceID: sourceID, username: username, secret: password, qualifiers: [accessCode ?? ""]
        )
        if let previous = sessionAccount, previous != account {
            await sessionStore.release(previous, holder: sessionHolder, token: nil)
        }
        sessionAccount = account
        if let rejected = rejectedToken {
            rejectedToken = nil
            await sessionStore.invalidate(account, ifCurrent: rejected)
        }
        let userToken = try await sessionStore.token(
            for: account, route: sessionRoute, holder: sessionHolder,
            login: { [self] in try await passwordLogin(username: username, password: password) },
            verify: { [self] in try await accepts(savedToken: $0) }
        )
        try Task.checkCancellation()
        guard sessionGeneration == generation else { throw CancellationError() }
        token = userToken
    }

    private func passwordLogin(username: String, password: String) async throws -> String {
        let body: [String: Any] = [
            "username": username,
            "password": FnMusicAPIProtocol.passwordHash(password),
            "deviceId": FnMusicAPIProtocol.deviceID(),
        ]
        let data = try await requestJSON(
            method: "POST",
            path: "/user/password-login",
            body: body,
            includeCookie: false
        )
        try Task.checkCancellation()
        guard let object = data as? [String: Any],
              let userToken = stringValue(object["userToken"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !userToken.isEmpty else {
            throw SourceError.connectionFailed(PMString("error.catalog.loginMissingUserToken"))
        }
        return userToken
    }

    func cancelPendingLogin() async {
        // A cancelled waiter may arrive just after login committed its token.
        // Keep that established session available to subsequent callers.
        guard token == nil else { return }
        sessionGeneration &+= 1
        await endpointProvider.releaseSession()
    }

    /// 断开这个实例。只有没有别的实例还用着同一个 token 时才去服务端注销：写回、诊断、
    /// 某条线路的实例退役时，不能把正在播放的那个会话一起注销掉。
    func logout() async {
        let requestToken = token
        sessionGeneration &+= 1
        let generation = sessionGeneration
        token = nil
        rejectedToken = nil
        var isLastHolder = requestToken != nil
        if let sessionAccount {
            isLastHolder = await sessionStore.release(sessionAccount, holder: sessionHolder, token: requestToken)
        }
        if let requestToken, isLastHolder {
            _ = try? await requestJSON(
                method: "POST",
                path: "/user/logout",
                body: nil,
                includeCookie: false,
                cookieToken: requestToken
            )
        }
        if sessionGeneration == generation { await endpointProvider.releaseSession() }
    }

    func invalidateSession() {
        sessionGeneration &+= 1
        if let token { rejectedToken = token }
        token = nil
        Task { await endpointProvider.invalidate() }
    }

    func trackPage(page: Int, size: Int) async throws -> FnMusicTrackPage {
        let payload = try await requestJSON(
            method: "GET",
            path: "/track/list",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "size", value: String(size)),
                URLQueryItem(name: "sort", value: "createdAt,asc"),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let rows = FnMusicTrack.rows(inList: dictionary["list"]) else {
            throw SourceError.connectionFailed(PMString("error.catalog.missingList"))
        }
        let tracks = rows.compactMap { $0 }
        guard tracks.count == rows.count else {
            throw SourceError.connectionFailed(PMString("error.catalog.unrecognizedItem"))
        }
        let total = intValue(dictionary["total"])
        if let total, total < 0 {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
        }
        return FnMusicTrackPage(tracks: tracks, total: total, rawCount: rows.count)
    }

    func searchTracks(query: String, limit: Int) async throws -> [FnMusicTrack] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, FnMusicPagingPolicy.pageSize))
        let payload = try await requestJSON(
            method: "GET",
            path: "/search/track",
            queryItems: [
                URLQueryItem(name: "q", value: trimmed),
                URLQueryItem(name: "page", value: "1"),
                URLQueryItem(name: "size", value: String(capped)),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let rawList = dictionary["list"] as? [[String: Any]] else {
            throw SourceError.connectionFailed(PMString("error.catalog.missingList"))
        }
        return Array(rawList.compactMap(FnMusicTrack.init(json:)).prefix(capped))
    }

    /// `/album/list` 一页就带回一批专辑的 `artists`, 比一张张问详情省得多。
    /// 服务端不认这个端点时由调用方退回 `albumArtistName(albumGUID:)`。
    func albumPage(page: Int, size: Int) async throws -> FnMusicAlbumPage {
        let payload = try await requestJSON(
            method: "GET",
            path: "/album/list",
            queryItems: [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "size", value: String(size)),
                URLQueryItem(name: "sort", value: "newTrackAddedAt,desc"),
            ]
        )
        guard let dictionary = payload as? [String: Any],
              let rawList = dictionary["list"] as? [[String: Any]] else {
            throw SourceError.connectionFailed(PMString("error.catalog.missingList"))
        }
        let albums = rawList.compactMap { item -> FnMusicAlbumSummary? in
            guard let guid = stringValue(item["guid"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), !guid.isEmpty else { return nil }
            return FnMusicAlbumSummary(guid: guid, artistName: Self.artistName(in: item))
        }
        return FnMusicAlbumPage(albums: albums, total: intValue(dictionary["total"]), rawCount: rawList.count)
    }

    /// `/track/list` 的 album 对象只有 guid/name/coverId —— 专辑艺术家只在专辑
    /// 列表和详情的 `artists` 里。少了它, 一张专辑会按每首歌各自的艺术家散成
    /// 多张同名专辑。一张专辑问一次就够, 缓存由调用方持有。
    func albumArtistName(albumGUID: String) async throws -> String? {
        let payload = try await requestJSON(
            method: "GET",
            path: "/album/detail",
            queryItems: [URLQueryItem(name: "guid", value: albumGUID)]
        )
        guard let dictionary = payload as? [String: Any] else { return nil }
        return Self.artistName(in: dictionary)
    }

    /// 专辑对象的 `artists[].name`, 多位时按曲目艺术家同样的写法连接。
    private static func artistName(in album: [String: Any]) -> String? {
        let names = (album["artists"] as? [[String: Any]] ?? [])
            .compactMap { stringValue($0["name"])?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    func preferredLyrics(trackGUID: String) async throws -> String? {
        let payload = try await requestJSON(
            method: "GET",
            path: "/lyric/list",
            queryItems: [URLQueryItem(name: "trackGUID", value: trackGUID)]
        )
        // 候选选择与 Apple TV 共用一份规则，服务端校准过的偏移并进 `[offset:]` 标签。
        return FnMusicLyricSelection.select(payload: payload)?.text
    }

    /// 往歌单里加歌(网页端 `/playlist/add-track`,歌单与曲目 GUID 都原样传)。加歌不是幂等的:
    /// 回复丢了不能换一条 FN Connect 线路再发一次。
    func addTracks(_ trackGUIDs: [String], toPlaylist playlistGUID: String) async throws {
        _ = try await requestJSONOnce(method: "POST", path: "/playlist/add-track", queryItems: [],
            body: ["guid": playlistGUID, "trackGUIDs": trackGUIDs], includeCookie: true, cookieToken: nil)
    }

    func libraryPayload(_ request: FnMusicLibraryRequest) async throws -> Data {
        // 歌单明细一页可有数千首。调度器已经拿到了去掉外层状态的 JSON，直接交给曲库解析。
        if request.method == "GET" {
            return try await scheduledRead(path: request.path, queryItems: request.queryItems, includeCookie: true, cookieToken: nil)
        }
        let payload = try await requestJSON(
            method: request.method, path: request.path, queryItems: request.queryItems,
            body: request.body?.mapValues { $0 as Any }
        )
        return try SafeJSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed])
    }

    func reportPlayback(trackGUID: String, occurredAt: Date = Date()) async throws {
        _ = try await requestJSON(
            method: "POST",
            path: "/event/report",
            body: [
                "events": [[
                    "eventType": "track_play",
                    "occurredAt": ServerPlaybackReportTime.millisecondsSince1970(occurredAt),
                    "payload": ["trackGUID": trackGUID],
                ]],
            ]
        )
    }

    func streamURL(trackGUID: String) async throws -> URL {
        do {
            return try await streamURLOnce(trackGUID: trackGUID)
        } catch {
            try Task.checkCancellation()
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await streamURLOnce(trackGUID: trackGUID)
        }
    }

    private func streamURLOnce(trackGUID: String) async throws -> URL {
        let endpoint = try await endpointProvider.endpoint()
        guard let url = FnMusicAPIProtocol.endpointURL(
            serverBaseURL: endpoint.baseURL,
            path: "/track/stream",
            queryItems: [URLQueryItem(name: "guid", value: trackGUID)]
        ) else {
            throw SourceError.fileNotFound(trackGUID)
        }
        return url
    }

    func fetchRange(trackGUID: String, offset: Int64, length: Int64) async throws -> FnMusicRangeResponse {
        do {
            return try await fetchRangeOnce(trackGUID: trackGUID, offset: offset, length: length)
        } catch {
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await fetchRangeOnce(trackGUID: trackGUID, offset: offset, length: length)
        }
    }

    private func fetchRangeOnce(
        trackGUID: String,
        offset: Int64,
        length: Int64
    ) async throws -> FnMusicRangeResponse {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return FnMusicRangeResponse(data: Data(), statusCode: 206)
        }
        let media = try await mediaRequest(path: "/track/stream", queryItems: [
            URLQueryItem(name: "guid", value: trackGUID),
        ])
        var request = media.request
        let requestToken = media.token
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        let requestedBytes = Int(clamping: max(length, 0))
        let responseLimit = requestedBytes > Int.max - 64 * 1_024
            ? Int.max
            : requestedBytes + 64 * 1_024
        let (data, response) = try await TrustedHTTPTransport.data(
            for: request,
            session: session,
            maxBytes: max(PlainHTTPClient.defaultMaxBytes, responseLimit)
        )
        let http = try validateMediaResponse(response, requestToken: requestToken)
        switch http.statusCode {
        case 206:
            let expectedLength = try validatedRangeLength(
                response: http,
                requestedOffset: offset,
                requestedLength: length
            )
            guard expectedLength <= Int64(Int.max) else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
            }
            guard Int64(data.count) == expectedLength else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
            }
            return FnMusicRangeResponse(data: data, statusCode: http.statusCode)
        case 200:
            try validateMediaPayload(http, data: data, requestToken: requestToken, resourceID: trackGUID)
            throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
        default:
            throw SourceError.connectionFailed(PMString("error.fnMusic.http", String(http.statusCode)))
        }
    }

    func downloadTrack(trackGUID: String) async throws -> URL {
        do {
            return try await downloadTrackOnce(trackGUID: trackGUID)
        } catch {
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await downloadTrackOnce(trackGUID: trackGUID)
        }
    }

    private func downloadTrackOnce(trackGUID: String) async throws -> URL {
        let (request, requestToken) = try await mediaRequest(path: "/track/stream", queryItems: [
            URLQueryItem(name: "guid", value: trackGUID),
        ])
        let (temporaryURL, response) = try await TrustedHTTPTransport.download(
            for: request,
            session: session
        )
        do {
            let http = try validateMediaResponse(response, requestToken: requestToken)
            guard http.statusCode == 200 else {
                throw SourceError.connectionFailed(PMString("error.fnMusic.http", String(http.statusCode)))
            }
            let prefix = try readPrefix(from: temporaryURL, maximumLength: 512)
            guard !prefix.isEmpty else {
                throw SourceError.connectionFailed(PMString("error.catalog.mediaEndpointNonMedia"))
            }
            try validateMediaPayload(http, data: prefix, requestToken: requestToken, resourceID: trackGUID)
            return temporaryURL
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    func coverData(coverID: String, size: Int = 640, revision: Int? = nil) async throws -> Data {
        do {
            return try await coverDataOnce(coverID: coverID, size: size, revision: revision)
        } catch {
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await coverDataOnce(coverID: coverID, size: size, revision: revision)
        }
    }

    private func coverDataOnce(coverID: String, size: Int, revision: Int?) async throws -> Data {
        var queryItems = [
            URLQueryItem(name: "coverId", value: coverID),
            URLQueryItem(name: "size", value: String(max(64, min(size, 2_048)))),
        ]
        if let revision, revision > 0 {
            queryItems.append(URLQueryItem(name: "t", value: String(revision)))
        }
        var (request, requestToken) = try await mediaRequest(path: "/static/cover", queryItems: queryItems)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await TrustedHTTPTransport.data(
            for: request,
            session: session,
            maxBytes: Self.maximumArtworkBytes + 64 * 1_024
        )
        let http = try validateMediaResponse(response, requestToken: requestToken)
        if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
           length > Self.maximumArtworkBytes {
            throw SourceError.connectionFailed(PMString("error.catalog.coverTooLarge"))
        }
        guard data.count <= Self.maximumArtworkBytes else {
            throw SourceError.connectionFailed(PMString("error.catalog.coverTooLarge"))
        }
        guard !data.isEmpty else {
            throw SourceError.connectionFailed(PMString("error.catalog.emptyOrOversizedCover"))
        }
        try validateMediaPayload(http, data: data, requestToken: requestToken)
        return data
    }

    func requestJSON(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: [String: Any]? = nil,
        includeCookie: Bool = true,
        cookieToken: String? = nil
    ) async throws -> Any {
        if method == "GET" {
            let data = try await scheduledRead(path: path, queryItems: queryItems, includeCookie: includeCookie, cookieToken: cookieToken)
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
        do {
            return try await requestJSONOnce(method: method, path: path, queryItems: queryItems, body: body,
                                             includeCookie: includeCookie, cookieToken: cookieToken)
        } catch {
            try Task.checkCancellation()
            guard usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error) else { throw error }
            await endpointProvider.invalidate()
            return try await requestJSONOnce(method: method, path: path, queryItems: queryItems, body: body,
                                             includeCookie: includeCookie, cookieToken: cookieToken)
        }
    }

    private func scheduledRead(path: String, queryItems: [URLQueryItem], includeCookie: Bool, cookieToken: String?) async throws -> Data {
        let endpoint = try await endpointProvider.endpoint()
        let executor = ServerRequestScheduler.shared.executor(baseURL: endpoint.baseURL, account: "fnmusic:" + requestAccount)
        let recovery = FnRequestRecovery()
        return try await executor.execute(replay: .idempotent, recover: { error in
            guard await self.usesFNConnect, FnMusicAPIProtocol.isRouteFailure(error),
                  await recovery.claim() else { return false }
            await self.endpointProvider.invalidate()
            return true
        }, operation: {
            try await self.readJSONData(path: path, queryItems: queryItems, includeCookie: includeCookie, cookieToken: cookieToken)
        })
    }

    private func readJSONData(path: String, queryItems: [URLQueryItem], includeCookie: Bool, cookieToken: String?) async throws -> Data {
        let payload = try await requestJSONOnce(method: "GET", path: path, queryItems: queryItems,
            body: nil, includeCookie: includeCookie, cookieToken: cookieToken)
        return try SafeJSONSerialization.data(withJSONObject: payload, options: [.fragmentsAllowed])
    }

    private func requestJSONOnce(
        method: String,
        path: String,
        queryItems: [URLQueryItem],
        body: [String: Any]?,
        rawBody: FnMusicRawRequestBody? = nil,
        includeCookie: Bool,
        cookieToken: String?
    ) async throws -> Any {
        let endpoint = try await endpointProvider.endpoint()
        try Task.checkCancellation()
        guard let url = FnMusicAPIProtocol.endpointURL(
            serverBaseURL: endpoint.baseURL,
            path: path,
            queryItems: queryItems
        ) else {
            throw SourceError.connectionFailed(PMString("error.fnMusic.invalidURL"))
        }
        let bodyData = try body.map {
            try SafeJSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        if let rawBody {
            request.httpBody = rawBody.data
            request.setValue(rawBody.contentType, forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 120
        } else if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let requestToken = cookieToken ?? (includeCookie ? token : nil)
        if let cookie = FnMusicAPIProtocol.authenticationCookie(
            token: requestToken,
            usesRelay: endpoint.usesRelay
        ) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in FnMusicAPIProtocol.accessCodeHeaders(accessCode) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        FnMusicAPIProtocol.applyAuthx(to: &request, bodyData: rawBody?.signedPayload ?? bodyData)

        let requestID = UUID().uuidString.prefix(8)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let context = "FN Music request=\(requestID) path=\(path) route=\(endpoint.route.rawValue) source=\(sourceID.prefix(8))"
        plog("\(context) event=start")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await TrustedHTTPTransport.data(for: request, session: session)
        } catch {
            let failure = error as NSError
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
            plog("\(context) event=failed error=\(failure.domain)/\(failure.code) cancelled=\(Task.isCancelled || OperationCancellationPolicy.isCancellation(error)) elapsed_ms=\(elapsed)")
            throw error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let parsed = Result { try JSONSerialization.jsonObject(with: data) as? [String: Any] }
        let code = intValue((try? parsed.get())?["code"]).map(String.init) ?? "none"
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        plog("\(context) event=response status=\(status) code=\(code) elapsed_ms=\(elapsed)")
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed(PMString("error.catalog.missingHTTPResponse"))
        }
        if method == "GET", !(200...299).contains(http.statusCode), (http.statusCode != 401 && http.statusCode != 403 || HTTPResponseFailure.retryDelay(from: http) != nil) {
            throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                                      retryAfter: HTTPResponseFailure.retryDelay(from: http))
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            invalidateToken(ifMatching: requestToken)
            throw SourceError.authenticationFailed
        }
        if http.statusCode == 429 {
            throw SourceError.connectionFailed(PMString("error.fnMusic.http", "429"))
        }
        guard (200...299).contains(http.statusCode) else {
            throw SourceError.connectionFailed(PMString("error.fnMusic.http", String(http.statusCode)))
        }
        guard let envelope = try parsed.get(),
              let code = intValue(envelope["code"]) else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidFnMusicJSON"))
        }
        guard code == 0 || code == 200 else {
            // 99999 与 120001 都表示会话已失效, 只认后者会让 token 过期后
            // 一直重试却不重新登录。120002 是账号被停用, 重登也没有用。
            if code == 99999 || code == 120001 || code == 401 || code == 403 {
                invalidateToken(ifMatching: requestToken)
                throw SourceError.authenticationFailed
            }
            let message = stringValue(envelope["msg"])
                ?? stringValue(envelope["message"])
                ?? PMString("error.catalog.businessError", String(code))
            throw SourceError.connectionFailed(PMString("error.catalog.mediaEndpointMessage", message))
        }
        guard let payload = envelope["data"], !(payload is NSNull) else {
            return [String: Any]()
        }
        return payload
    }

    private func mediaRequest(
        path: String,
        queryItems: [URLQueryItem]
    ) async throws -> (request: URLRequest, token: String) {
        guard let requestToken = token else { throw SourceError.authenticationFailed }
        let endpoint = try await endpointProvider.endpoint()
        guard let url = FnMusicAPIProtocol.endpointURL(
            serverBaseURL: endpoint.baseURL,
            path: path,
            queryItems: queryItems
        ) else {
            throw SourceError.connectionFailed(PMString("error.fnMusic.invalidURL"))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 600
        if let cookie = FnMusicAPIProtocol.authenticationCookie(
            token: requestToken,
            usesRelay: endpoint.usesRelay
        ) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in FnMusicAPIProtocol.accessCodeHeaders(accessCode) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        FnMusicAPIProtocol.applyAuthx(to: &request)
        return (request, requestToken)
    }

    private func validatedRangeLength(
        response: HTTPURLResponse,
        requestedOffset: Int64,
        requestedLength: Int64
    ) throws -> Int64 {
        guard requestedLength > 0,
              let header = response.value(forHTTPHeaderField: "Content-Range") else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
        }
        let unitAndValue = header.split(
            separator: " ",
            maxSplits: 1,
            omittingEmptySubsequences: true
        )
        guard unitAndValue.count == 2,
              unitAndValue[0].lowercased() == "bytes" else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
        }
        let rangeAndTotal = unitAndValue[1].split(
            separator: "/",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard rangeAndTotal.count == 2,
              let total = Int64(rangeAndTotal[1]),
              total > 0 else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
        }
        let bounds = rangeAndTotal[0].split(
            separator: "-",
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0,
              end >= start,
              end < total else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
        }

        let expectedStart: Int64
        let expectedEnd: Int64
        if requestedOffset >= 0 {
            guard requestedOffset < total,
                  let requestedEnd = SafeByteRange.exclusiveEnd(
                    offset: requestedOffset,
                    length: requestedLength
                  ) else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
            }
            expectedStart = requestedOffset
            expectedEnd = min(requestedEnd - 1, total - 1)
        } else {
            let suffixLength = requestedOffset == .min ? Int64.max : -requestedOffset
            expectedStart = max(0, total - suffixLength)
            expectedEnd = total - 1
        }
        guard start == expectedStart, end == expectedEnd else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
        }

        let responseLength = end - start + 1
        if let contentLengthValue = response.value(forHTTPHeaderField: "Content-Length") {
            guard let contentLength = Int64(
                contentLengthValue.trimmingCharacters(in: .whitespacesAndNewlines)
            ), contentLength == responseLength else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidRangeResponse"))
            }
        }
        return requestedOffset < 0 ? min(responseLength, requestedLength) : responseLength
    }

    private func readPrefix(from url: URL, maximumLength: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: maximumLength) ?? Data()
    }

    private func validateMediaResponse(
        _ response: URLResponse,
        requestToken: String
    ) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed(PMString("error.catalog.mediaEndpointNonMedia"))
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            invalidateToken(ifMatching: requestToken)
            throw SourceError.authenticationFailed
        }
        if http.statusCode == 429 {
            throw SourceError.connectionFailed(PMString("error.fnMusic.http", "429"))
        }
        guard (200...299).contains(http.statusCode) else {
            throw SourceError.connectionFailed(PMString("error.fnMusic.http", String(http.statusCode)))
        }
        return http
    }

    private func validateMediaPayload(
        _ response: HTTPURLResponse,
        data: Data,
        requestToken: String,
        resourceID: String? = nil
    ) throws {
        guard httpMediaResponseLooksLikeErrorBody(response, data: data) else { return }
        if let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = intValue(envelope["code"]) {
            plog("FN Music media response source=\(sourceID.prefix(8)) status=\(response.statusCode) code=\(code)")
            if code == 99999 || code == 120001 || code == 401 || code == 403 {
                invalidateToken(ifMatching: requestToken)
                throw SourceError.authenticationFailed
            }
            if code == 100005, let resourceID {
                throw SourceError.fileNotFound(resourceID)
            }
            let message = stringValue(envelope["msg"])
                ?? stringValue(envelope["message"])
                ?? PMString("error.catalog.businessError", String(code))
            throw SourceError.connectionFailed(PMString("error.catalog.mediaEndpointMessage", message))
        }
        throw SourceError.connectionFailed(PMString("error.catalog.mediaEndpointNonMedia"))
    }

    private func invalidateToken(ifMatching requestToken: String?) {
        guard let requestToken, token == requestToken else { return }
        sessionGeneration &+= 1
        token = nil
        rejectedToken = requestToken
    }
}

struct FnMusicAlbumSummary: Sendable {
    let guid: String
    let artistName: String?
}

struct FnMusicAlbumPage: Sendable {
    let albums: [FnMusicAlbumSummary]
    let total: Int?
    let rawCount: Int
}

typealias FnMusicTrackPage = FnMusicCatalogPage
typealias FnMusicTrack = FnMusicCatalogTrack

struct FnMusicRangeResponse: Sendable {
    let data: Data
    let statusCode: Int
}

/// 非 JSON 正文（封面 multipart）的请求：签名串和实际正文分开给。浏览器对 FormData
/// 做 `JSON.stringify` 得到 `{}`，网页端就拿它签名，服务端也照这个校验。
private struct FnMusicRawRequestBody: Sendable {
    let data: Data
    let contentType: String
    let signedPayload: Data
}

private func stringValue(_ value: Any?) -> String? {
    if let value = value as? String { return value }
    return nil
}

private func intValue(_ value: Any?) -> Int? {
    if let value = value as? Int { return value }
    if let value = value as? NSNumber { return value.intValue }
    if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
    return nil
}

extension FnMusicAPI {
    /// The native editor accepts a complete metadata object, including entity
    /// IDs. Always obtain those IDs from fresh server data before changing it.
    func updateTrackMetadata(original: Song, updated: Song, fields: Set<TagMetadataWritebackField>, coverData: Data? = nil) async throws -> MediaServerWritebackResult {
        guard let guid = FnMusicAPIProtocol.trackGUID(from: original.filePath),
              original.sourceID == sourceID, updated.sourceID == sourceID,
              original.filePath == updated.filePath else { throw SourceError.fileNotFound(original.filePath) }
        let current = try await editableTrack(guid: guid)
        var writable = fields
        var result = MediaServerWritebackResult()
        let originalArtists = try entityIDs(current["artists"])
        let originalGenres = try entityIDs(current["genres"])
        let album = current["album"] as? [String: Any]
        let currentAlbumName = stringValue(album?["name"]).flatMap { $0.isEmpty ? nil : $0 }
        var body: [String: Any] = [
            "guid": guid, "title": stringValue(current["title"]) ?? "",
            "album": currentAlbumName.map { $0 as Any } ?? NSNull(),
            "artistGUIDs": originalArtists, "genreGUIDs": originalGenres,
            "year": intValue(current["year"]).map { $0 as Any } ?? NSNull(),
            "trackNo": intValue(current["trackNo"]).map { $0 as Any } ?? NSNull(),
            "discNo": intValue(current["discNo"]).map { $0 as Any } ?? NSNull(),
        ]
        // 网页端的保存请求没有 albumGUID：专辑只按名字提交，服务端自己找或建专辑。
        // 以前先查 /album/list-all 拿 GUID，那个端点在真服务器上返回的是网页，改专辑名一律失败。
        if let cover = stringValue(current["coverId"]), !cover.isEmpty {
            body["coverId"] = cover
            body["coverGUID"] = Self.coverGUID(from: cover)
        }
        var uploadedCoverID: String?
        if let coverData, !coverData.isEmpty {
            do {
                let coverID = try await uploadTrackCover(coverData)
                body["coverId"] = coverID
                body["coverGUID"] = Self.coverGUID(from: coverID)
                uploadedCoverID = coverID
            } catch {
                if OperationCancellationPolicy.isCancellation(error) { throw error }
                let detail = error.localizedDescription
                result.errors.append(detail)
                result.fieldResults.append(TagMetadataFieldWritebackResult(field: .cover, disposition: .failed(detail)))
            }
        }
        if fields.contains(.title) { body["title"] = updated.title }
        if fields.contains(.year) { body["year"] = updated.year.map { $0 as Any } ?? NSNull() }
        if fields.contains(.trackNumber) { body["trackNo"] = updated.trackNumber.map { $0 as Any } ?? NSNull() }
        if fields.contains(.discNumber) { body["discNo"] = updated.discNumber.map { $0 as Any } ?? NSNull() }
        if fields.contains(.album) {
            let name = (updated.albumTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            body["album"] = name.isEmpty ? NSNull() as Any : name as Any
        }
        if fields.contains(.genre) {
            // 一首歌可以挂几个流派条目；多个流派按分号存，逐个找，没有的再建。
            let names = GenreTagValues.names(in: updated.genre)
            var genreIDs: [String] = []
            var genres: [[String: Any]] = []
            if !names.isEmpty { genres = try await metadataGenres() }
            for name in names {
                if let genreID = try uniqueEntity(named: name, in: genres) {
                    genreIDs.append(genreID)
                    continue
                }
                // 网页端填了新流派就 POST /genre/create {name}；和艺术家创建一样不可重放。
                let created = try await requestJSONOnce(method: "POST", path: "/genre/create", queryItems: [],
                    body: ["name": name], includeCookie: true, cookieToken: nil)
                guard let entity = created as? [String: Any], let id = stringValue(entity["guid"]), !id.isEmpty else {
                    throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
                }
                genreIDs.append(id)
            }
            body["genreGUIDs"] = genreIDs
        }
        let updatedArtistNames = (updated.sourceArtistNames
            ?? updated.artistName.map { [$0] } ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if fields.contains(.artist) {
            let artists = updatedArtistNames.isEmpty ? [] : try await metadataEntities(path: "/artist/list-all")
            var artistIDs: [String] = []
            for name in updatedArtistNames {
                if let existing = try uniqueEntity(named: name, in: current["artists"] as? [[String: Any]] ?? [])
                    ?? uniqueEntity(named: name, in: artists) {
                    artistIDs.append(existing)
                } else {
                    let created = try await requestJSONOnce(method: "POST", path: "/artist/create", queryItems: [],
                        body: ["name": name, "coverId": NSNull()], includeCookie: true, cookieToken: nil)
                    guard let entity = created as? [String: Any], let id = stringValue(entity["guid"]), !id.isEmpty else {
                        throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
                    }
                    artistIDs.append(id)
                }
            }
            body["artistGUIDs"] = artistIDs
        }
        if uploadedCoverID != nil { writable.insert(.cover) }
        guard !writable.isEmpty else { return result }
        try Task.checkCancellation()
        _ = try await requestJSONOnce(method: "POST", path: "/track/metadata", queryItems: [], body: body, includeCookie: true, cookieToken: nil)
        let readback = try await editableTrack(guid: guid)
        let readbackAlbum = readback["album"] as? [String: Any]
        for field in writable {
            let matches: Bool
            switch field {
            case .albumArtist: matches = false
            case .title: matches = stringValue(readback["title"]) == body["title"] as? String
            case .artist:
                matches = Set(try entityIDs(readback["artists"])) == Set(body["artistGUIDs"] as? [String] ?? [])
                    && entityNames(readback["artists"]) == updatedArtistNames
            case .album:
                matches = (stringValue(readbackAlbum?["name"]) ?? "") == (body["album"] as? String ?? "")
            case .genre:
                matches = Set(try entityIDs(readback["genres"])) == Set(body["genreGUIDs"] as? [String] ?? [])
                    && Set(entityNames(readback["genres"])) == Set(GenreTagValues.names(in: updated.genre))
            case .year: matches = intValue(readback["year"]) == intValue(body["year"])
            case .trackNumber: matches = intValue(readback["trackNo"]) == intValue(body["trackNo"])
            case .discNumber: matches = intValue(readback["discNo"]) == intValue(body["discNo"])
            case .cover: matches = uploadedCoverID != nil && stringValue(readback["coverId"]) == uploadedCoverID
            }
            let detail = String(localized: "metadata_writeback_media_readback_mismatch")
            result.fieldResults.append(TagMetadataFieldWritebackResult(field: field, disposition: matches ? .written : .failed(detail)))
            if matches {
                if field == .cover { result.coverWritten = true } else { result.metadataWritten = true }
            } else if !result.errors.contains(detail) { result.errors.append(detail) }
        }
        return result
    }

    private func editableTrack(guid: String) async throws -> [String: Any] {
        let payload = try await requestJSON(method: "GET", path: "/track/metadata", queryItems: [URLQueryItem(name: "guid", value: guid)])
        guard let data = payload as? [String: Any], let track = data["track"] as? [String: Any],
              stringValue(track["guid"]) == guid, track["title"] is String else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
        }
        return track
    }

    func trackServerFilePath(guid: String) async throws -> String? {
        let payload = try await requestJSON(
            method: "GET",
            path: "/track/metadata",
            queryItems: [URLQueryItem(name: "guid", value: guid)]
        )
        return Self.extractTrackServerFilePath(from: payload, expectedGUID: guid)
    }

    static func extractTrackServerFilePath(from payload: Any, expectedGUID: String) -> String? {
        guard let data = payload as? [String: Any] else { return nil }
        let track = data["track"] as? [String: Any]
        if let trackGUID = stringValue(track?["guid"]), trackGUID != expectedGUID {
            return nil
        }
        if isOnlineTrackFlag(track?["is_online"]) || isOnlineTrackFlag(data["is_online"]) {
            return nil
        }
        let topAudioSpec = data["audioSpec"] as? [String: Any]
        let trackAudioSpec = track?["audioSpec"] as? [String: Any]
        let candidates: [String?] = [
            stringValue(topAudioSpec?["path"]),
            stringValue(trackAudioSpec?["path"]),
            stringValue(track?["path"]),
            stringValue(data["path"]),
            stringValue(track?["filename"]),
            stringValue(data["filename"]),
        ]
        for candidate in candidates {
            if let cleaned = SongPathPresentationPolicy.providerPath(candidate) {
                return cleaned
            }
        }
        return nil
    }

    private static func isOnlineTrackFlag(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String {
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true": return true
            default: return false
            }
        }
        return false
    }

    /// 网页端的封面上传：multipart 只有一个 `file` 字段，响应给 `coverId`（或 `guid`），
    /// 拿到的 id 随同一次 /track/metadata 保存写进 coverId/coverGUID。
    func uploadTrackCover(_ data: Data) async throws -> String {
        let boundary = "----primuse-\(UUID().uuidString)"
        let image = Self.imageType(of: data)
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"cover.\(image.fileExtension)\"\r\n".utf8))
        body.append(Data("Content-Type: \(image.mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let payload = try await requestJSONOnce(
            method: "POST", path: "/static/cover/track", queryItems: [], body: nil,
            rawBody: FnMusicRawRequestBody(
                data: body,
                contentType: "multipart/form-data; boundary=\(boundary)",
                signedPayload: Data("{}".utf8)
            ),
            includeCookie: true, cookieToken: nil
        )
        guard let entity = payload as? [String: Any],
              let id = (stringValue(entity["coverId"]) ?? stringValue(entity["guid"]))?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
        }
        return id
    }

    /// 网页端同时传 coverId 与去掉类型前缀的 coverGUID。
    static func coverGUID(from coverID: String) -> String {
        let prefixes = ["track_", "album_", "artist_", "playlist_"]
        return prefixes.first(where: { coverID.hasPrefix($0) }).map { String(coverID.dropFirst($0.count)) } ?? coverID
    }

    private static func imageType(of data: Data) -> (mimeType: String, fileExtension: String) {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return ("image/png", "png") }
        if data.count >= 12, data.prefix(4).elementsEqual(Data("RIFF".utf8)),
           data.dropFirst(8).prefix(4).elementsEqual(Data("WEBP".utf8)) { return ("image/webp", "webp") }
        if data.starts(with: [0x47, 0x49, 0x46]) { return ("image/gif", "gif") }
        return ("image/jpeg", "jpg")
    }

    private func metadataEntities(path: String) async throws -> [[String: Any]] {
        let payload = try await requestJSON(method: "GET", path: path)
        guard let data = payload as? [String: Any], let list = data["list"] as? [[String: Any]] else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
        }
        return list
    }

    private func entityIDs(_ value: Any?) throws -> [String] {
        guard let entities = value as? [[String: Any]] else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
        }
        return try entities.map {
            guard let id = stringValue($0["guid"]), !id.isEmpty else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
            }
            return id
        }
    }

    private func entityNames(_ value: Any?) -> [String] {
        (value as? [[String: Any]] ?? []).compactMap { stringValue($0["name"]) }
    }

    private func uniqueEntity(named name: String, in entities: [[String: Any]]) throws -> String? {
        let matches = entities.filter { stringValue($0["name"]) == name }
        guard matches.count <= 1 else { throw EmbeddedMetadataWritebackSourceError.conflict }
        guard let match = matches.first else { return nil }
        guard let guid = stringValue(match["guid"]), !guid.isEmpty else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
        }
        return guid
    }

    private func metadataGenres() async throws -> [[String: Any]] {
        var genres: [[String: Any]] = []
        for page in 1...100 {
            let payload = try await requestJSON(method: "GET", path: "/genre/list", queryItems: [
                URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "size", value: "200"),
            ])
            guard let data = payload as? [String: Any], let list = data["list"] as? [[String: Any]] else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
            }
            genres.append(contentsOf: list)
            if list.count < 200 || intValue(data["total"]).map({ genres.count >= $0 }) == true {
                return genres
            }
        }
        throw SourceError.connectionFailed(String(localized: "metadata_writeback_error_invalid_state"))
    }
}

extension FnMusicAPI {
    /// 删一首曲目，连同 NAS 上的音频文件（`FnMusicAPIProtocol.trackDeletionPath`）。
    /// 先确认服务端有这功能、账号是管理员；删除不随线路故障换一条线路重发。
    func deleteTrack(trackGUID: String) async throws {
        // 空 GUID 不能当成「已经不在了」：那样库里的行会被当成删掉了。
        guard let body = FnMusicAPIProtocol.trackDeletionBody(trackGUID: trackGUID) else {
            throw SourceError.connectionFailed(PMString("error.fnMusic.invalidURL"))
        }
        try await confirmTrackDeletionAllowed()
        _ = try await requestJSONOnce(
            method: "POST",
            path: FnMusicAPIProtocol.trackDeletionPath,
            queryItems: [],
            body: body,
            includeCookie: true,
            cookieToken: nil
        )
    }

    private func confirmTrackDeletionAllowed() async throws {
        if let confirmedAt = trackDeletionConfirmedAt,
           Date().timeIntervalSince(confirmedAt) < 600 {
            return
        }
        let config = try await requestJSON(method: "GET", path: "/sys/config")
        guard FnMusicAPIProtocol.supportsTrackDeletion(systemConfig: config) else {
            throw MusicServerDeletionError.unsupportedServer(.fnMusic)
        }
        let user = try await requestJSON(method: "GET", path: "/user/me")
        guard FnMusicAPIProtocol.isAdministrator(currentUser: user) else {
            throw MusicServerDeletionError.notPermitted(.fnMusic)
        }
        trackDeletionConfirmedAt = Date()
    }
}

private actor FnRequestRecovery {
    private var used = false
    func claim() -> Bool { guard !used else { return false }; used = true; return true }
}
