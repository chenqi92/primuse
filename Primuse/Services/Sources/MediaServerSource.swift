import CryptoKit
import Foundation
import PrimuseKit

actor MediaServerSource: RefreshingMetadataSongConnector, MediaServerWritebackConnector,
    ServerLyricsConnector, ServerPlaylistConnector, ServerPlaylistCreatingConnector,
    ServerFavoriteConnector, ServerRadioConnector, ServerSimilarSongsConnector, ServerCollectionFavoriteConnector,
    ServerRadioStreamResolvingConnector, ServerListeningStatsConnector,
    NetworkAdaptiveTranscodingConnector,
    IncrementalSongCatalogConnector, ServerLibraryListingConnector {
    typealias RequestDataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let maximumCatalogTracks = 10_000_000
    private static let maximumPlaylistCount = 100_000
    private static let playlistPageSize = 200
    private static let maximumLyricsResponseBytes = 2 * 1024 * 1024

    enum Kind: Sendable {
        case jellyfin
        case emby
        case plex
    }

    let sourceID: String
    nonisolated let serverLyricsCapabilities: ServerLyricsCapabilities

    private let kind: Kind
    private let baseURL: URL
    private let username: String
    private let secret: String
    private let authType: SourceAuthType
    private let sessionConfiguration: URLSessionConfiguration
    private let alternateTLSValidationHostname: String?
    private var session: URLSession?
    private var mediaSession: URLSession?
    private var transportGeneration: UInt64 = 0
    private let requestDataLoader: RequestDataLoader?
    private let deviceID: String
    private let cacheDirectory: URL
    /// 用户名密码登录的 Jellyfin/Emby：同一个源的播放、扫描、写回、诊断、各条线路实例（以及
    /// 电视上的播放解析器）共用一个会话，见 `SourceLoginSessionStore`。
    private let sessionStore: SourceLoginSessionStore
    private let sessionAccount: SourceLoginSessionStore.Account?
    private let sessionRoute: SourceLoginSessionStore.Route
    private let sessionHolder = UUID()
    /// 被服务端拒绝过的 token：下次登录前先让共用会话作废它。
    private var rejectedToken: String?

    private var accessToken: String?
    /// Route generation on which the session was last proven.
    private var verifiedRouteGeneration: UInt64?
    private var userID: String?
    private var loginTask: Task<Void, Error>?
    private var plexItems: [String: PlexAudioItem] = [:]
    private var plexAPIVersion: String?
    private var plexSigninState: String?
    private var plexMachineIdentifier: String?
    private var embyLyricsStreams: [String: EmbyLyricsStreamDescriptor] = [:]
    private var embyLyricsProbedItemIDs: Set<String> = []
    /// Flattened offset space for the resumable paged catalogue. Jellyfin and
    /// Emby page per library, so the walk needs one deterministic order and the
    /// per-library counts to translate a global offset into a request.
    private var catalogLayout: CatalogLayout?
    /// Set by `scanSongs` when a library moved while it was being paged.
    private var catalogDriftInLastWalk = false
    /// 用户在源设置里选了「不同步」的库。
    private let excludedLibraryIDs: Set<String>
    /// 上一次整库走查读过的库,扫描收尾时取走(`ServerLibraryListingConnector`)。
    private var observedLibraries: [ServerLibraryDescriptor]?
    /// 各库的内容类型,按 `fetchLibraries` 最近一次的结果。有声书库的条目是 `AudioBook`
    /// 类型,只问 `Audio` 会一首都拿不到。
    private var libraryKindsByID: [String: ServerLibraryContentKind] = [:]
    /// 某个库报的总数被证明不可信：总数之后还列得出条目，或者总数之内提前没了。按偏移
    /// 切的分页目录与增量同步都建在这个总数上，所以这台服务器之后只走一路翻到底的整库
    /// 走查（`scanSongs`）。只活在这个连接器上：重启后再撞见一次再退回去。
    private var catalogTotalsUnreliable = false
    /// 上次写进日志的目录修订；同一份布局一次扫描里会量好几遍，只在变了时记。
    private var lastLoggedCatalogRevision: String?
    /// Raw `Date` header of the most recent response. The change check reads
    /// it to measure its "saved since" window on the server's clock.
    private var lastServerDateHeader: String?

    init(
        sourceID: String,
        kind: Kind,
        host: String,
        port: Int?,
        useSsl: Bool,
        basePath: String?,
        username: String,
        secret: String,
        authType: SourceAuthType,
        alternateTLSValidationHostname: String? = nil,
        excludedLibraryIDs: Set<String> = [],
        requestDataLoader: RequestDataLoader? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        sessionStore: SourceLoginSessionStore = .shared
    ) {
        self.sourceID = sourceID
        self.kind = kind
        self.excludedLibraryIDs = excludedLibraryIDs
        self.sessionStore = sessionStore
        switch kind {
        case .jellyfin:
            self.serverLyricsCapabilities = ServerLyricsCapabilities(
                canRead: true,
                canWrite: true,
                canDelete: true,
                supportsSiblingSidecarLookup: false
            )
        case .emby:
            self.serverLyricsCapabilities = .readOnlyDocument
        case .plex:
            self.serverLyricsCapabilities = .unavailable
        }
        let baseURL = Self.makeBaseURL(
            host: host,
            port: port,
            useSsl: useSsl,
            basePath: basePath
        )
        self.baseURL = baseURL
        self.username = username
        self.secret = secret
        self.authType = authType
        self.requestDataLoader = requestDataLoader
        self.alternateTLSValidationHostname = alternateTLSValidationHostname
        self.deviceID = MediaServerDeviceIdentity.deviceID(sourceID: sourceID)
        self.sessionRoute = SourceLoginSessionStore.Route(endpoint: baseURL)
        if kind != .plex, authType != .apiKey, !username.isEmpty {
            self.sessionAccount = SourceLoginSessionStore.Account(
                sourceID: sourceID,
                username: username,
                secret: secret,
                qualifiers: [kind == .emby ? "emby" : "jellyfin"]
            )
        } else {
            self.sessionAccount = nil
        }

        let configuration = (sessionConfiguration?.copy() as? URLSessionConfiguration) ?? .default
        // Matches WebDAV / Subsonic / Synology: a catalogue request over the
        // public internet needs more than a LAN-sized budget.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
        self.sessionConfiguration = configuration
        self.session = Self.makeSession(
            configuration: configuration,
            media: false,
            endpoint: baseURL,
            alternateTLSValidationHostname: alternateTLSValidationHostname
        )
        self.mediaSession = Self.makeSession(
            configuration: configuration,
            media: true,
            endpoint: baseURL,
            alternateTLSValidationHostname: alternateTLSValidationHostname
        )

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_media_server_cache_\(sourceID)")
            .appendingPathComponent(
                MusicSourceSecurityRevision.cacheNamespace(for: sourceID)
            )
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDirectory
    }

    deinit {
        session?.invalidateAndCancel()
        mediaSession?.invalidateAndCancel()
        if let sessionAccount {
            Task { [sessionStore, sessionHolder] in
                await sessionStore.release(sessionAccount, holder: sessionHolder, token: nil)
            }
        }
    }

    private static func makeSession(
        configuration: URLSessionConfiguration,
        media: Bool,
        endpoint: URL,
        alternateTLSValidationHostname: String?
    ) -> URLSession {
        let configuration = (configuration.copy() as? URLSessionConfiguration) ?? .default
        let trustDelegate = SmartSSLDelegate(
            redirectPolicy: .sameEndpoint,
            alternateServerTrustHostname: alternateTLSValidationHostname,
            alternateServerTrustEndpoint: NetworkEndpointIdentity(url: endpoint)
        )
        if media {
            // Media authentication is in the source URL. A redirected CDN must
            // not acquire an API session's cookies or saved HTTP credentials.
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
        }
        let delegate: any URLSessionDelegate = media
            ? MediaServerMediaSessionDelegate(trustDelegate: trustDelegate)
            : trustDelegate
        return URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    private func checkTransportGeneration(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard transportGeneration == generation else { throw CancellationError() }
    }

    private func requireSession(_ session: URLSession?) throws -> URLSession {
        try Task.checkCancellation()
        guard let session else { throw CancellationError() }
        return session
    }

    func connect() async throws {
        try Task.checkCancellation()
        let routeGeneration = await SourceConnectionRuntime.shared.routeGeneration()
        if session == nil {
            session = Self.makeSession(
                configuration: sessionConfiguration,
                media: false,
                endpoint: baseURL,
                alternateTLSValidationHostname: alternateTLSValidationHostname
            )
        }
        if mediaSession == nil {
            mediaSession = Self.makeSession(
                configuration: sessionConfiguration,
                media: true,
                endpoint: baseURL,
                alternateTLSValidationHostname: alternateTLSValidationHostname
            )
        }
        let generation = transportGeneration
        if accessToken != nil, userID != nil {
            guard SourceSessionRouteValidation.needsRevalidation(
                verifiedGeneration: verifiedRouteGeneration,
                currentGeneration: routeGeneration
            ) else { return }
            // The network changed under a live session: prove this route with
            // one small request before the router trusts it again.
            try await Self.verifyServerIdentity(sourceID: sourceID, kind: kind, baseURL: baseURL, loader: requestDataLoader)
            try await verifyRoute()
            try checkTransportGeneration(generation)
            verifiedRouteGeneration = routeGeneration
            await Self.noteServerIdentityAuthenticated(sourceID: sourceID, kind: kind, baseURL: baseURL)
            return
        }
        if let loginTask {
            try await loginTask.value
            try checkTransportGeneration(generation)
            verifiedRouteGeneration = routeGeneration
            return
        }
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.establishConnection()
        }
        loginTask = task
        defer {
            if transportGeneration == generation { loginTask = nil }
        }
        try await task.value
        try checkTransportGeneration(generation)
        verifiedRouteGeneration = routeGeneration
        await Self.noteServerIdentityAuthenticated(sourceID: sourceID, kind: kind, baseURL: baseURL)
    }

    private func verifyRoute() async throws {
        if kind == .plex {
            _ = try await fetchPlexServerInfo()
        } else if let userID {
            _ = try await performRequest(path: "/Users/\(userID)/Views")
        }
    }

    private func establishConnection() async throws {
        try Task.checkCancellation()
        try await Self.verifyServerIdentity(sourceID: sourceID, kind: kind, baseURL: baseURL, loader: requestDataLoader)

        if kind == .plex {
            guard secret.isEmpty == false else {
                throw SourceError.authenticationFailed
            }

            accessToken = secret
            let serverInfo = try await fetchPlexServerInfo()
            plexAPIVersion = serverInfo.apiVersion
            plexSigninState = serverInfo.myPlexSigninState
            plexMachineIdentifier = serverInfo.machineIdentifier
            userID = "plex"
            return
        }

        switch authType {
        case .apiKey:
            guard secret.isEmpty == false else {
                throw SourceError.authenticationFailed
            }
            accessToken = secret
            userID = try await fetchCurrentUserID()
        default:
            // Jellyfin/Emby allow a named account with no password. The empty
            // string must still be sent as `Pw` to AuthenticateByName.
            guard let sessionAccount else {
                throw SourceError.authenticationFailed
            }
            if let rejected = rejectedToken {
                rejectedToken = nil
                await sessionStore.invalidate(sessionAccount, ifCurrent: rejected)
            }
            let generation = transportGeneration
            var shared = try await sharedSession(for: sessionAccount)
            try checkTransportGeneration(generation)
            accessToken = shared.token
            if let sharedUserID = shared.userID {
                userID = sharedUserID
                return
            }
            // 别处登录的会话没带用户 ID 时补查一次；这个 token 已经失效就作废它，自己登录一次。
            do {
                let data = try await performRequest(path: "/Users/Me", allowPasswordReauthentication: false)
                userID = try decoder.decode(User.self, from: data).id
            } catch SourceError.authenticationFailed {
                try checkTransportGeneration(generation)
                await sessionStore.invalidate(sessionAccount, ifCurrent: shared.token)
                shared = try await sharedSession(for: sessionAccount)
                try checkTransportGeneration(generation)
                accessToken = shared.token
                guard let sharedUserID = shared.userID else { throw SourceError.authenticationFailed }
                userID = sharedUserID
            }
        }
    }

    private func sharedSession(
        for account: SourceLoginSessionStore.Account
    ) async throws -> SourceLoginSessionStore.Session {
        try await sessionStore.session(for: account, route: sessionRoute, holder: sessionHolder) { [self] in
            try await authenticateByName()
        }
    }

    private func authenticateByName() async throws -> SourceLoginSessionStore.Session {
        let payload = [
            "Username": username,
            "Pw": secret
        ]
        let data = try SafeJSONSerialization.data(withJSONObject: payload)
        let response = try await performRequest(
            path: "/Users/AuthenticateByName",
            method: "POST",
            body: data,
            requiresAuth: false
        )
        let auth = try decoder.decode(LoginResponse.self, from: response)
        return SourceLoginSessionStore.Session(token: auth.accessToken, userID: auth.user.id)
    }

    /// 这个 token 被服务端拒绝了：丢掉它，下次登录时连同共用会话一起作废。
    private func discardRejectedSession() {
        if let accessToken { rejectedToken = accessToken }
        accessToken = nil
        userID = nil
    }

    func disconnect() async {
        transportGeneration &+= 1
        loginTask?.cancel()
        loginTask = nil
        session?.invalidateAndCancel()
        session = nil
        mediaSession?.invalidateAndCancel()
        mediaSession = nil
        accessToken = nil
        userID = nil
        rejectedToken = nil
        if let sessionAccount {
            // 只放下这个实例手里的；同一个源的其它实例还在用这个会话。
            await sessionStore.release(sessionAccount, holder: sessionHolder, token: nil)
        }
        plexItems.removeAll()
        plexAPIVersion = nil
        plexSigninState = nil
        plexMachineIdentifier = nil
        embyLyricsStreams.removeAll()
        embyLyricsProbedItemIDs.removeAll()
        catalogLayout = nil
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        try await connect()

        guard normalize(path) == "/" else {
            return []
        }

        let libraries = try await fetchLibraries()
        let filteredLibraries = preferredLibraries(from: libraries)

        return filteredLibraries.map { library in
            RemoteFileItem(
                name: library.name,
                path: libraryPath(for: library.id, name: library.name),
                isDirectory: true,
                size: Int64(library.childCount ?? 0),
                modifiedDate: nil
            )
        }
    }

    // MARK: - Server Libraries

    /// 给源设置列的是账号能看到的全部音频库(含用户已排除的),电影、剧集这类不装音频的不列。
    func fetchServerLibraries() async throws -> [ServerLibraryDescriptor] {
        try await connect()
        return try await fetchLibraries()
            .map(\.descriptor)
            .filter { $0.kind != .other }
    }

    func takeObservedServerLibraries() async -> [ServerLibraryDescriptor]? {
        defer { observedLibraries = nil }
        return observedLibraries
    }

    func localURL(for path: String) async throws -> URL {
        try await connect()

        guard let itemID = itemID(from: path) else {
            throw SourceError.fileNotFound(path)
        }

        let generation = transportGeneration
        let fileExtension = try await localAudioFileExtension(for: path, itemID: itemID)
        try checkTransportGeneration(generation)
        let fileURL = cacheDirectory.appendingPathComponent("\(itemID).\(fileExtension)")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }

        var request = URLRequest(url: try await playbackURL(for: itemID))
        try checkTransportGeneration(generation)
        request.timeoutInterval = 60
        request.httpShouldHandleCookies = false
        let (temporaryURL, response) = try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in
                try await TrustedHTTPTransport.download(for: request, session: session)
            },
            discard: { try? FileManager.default.removeItem(at: $0) }
        )
        do {
            try checkTransportGeneration(generation)
            guard let http = response as? HTTPURLResponse else {
                throw SourceError.connectionFailed("Invalid media-server download response")
            }
            guard http.statusCode == 200 else { throw mediaHTTPError(http) }
            let prefix: Data
            do {
                let handle = try FileHandle(forReadingFrom: temporaryURL)
                defer { try? handle.close() }
                prefix = try handle.read(upToCount: 4 * 1_024) ?? Data()
            }
            guard !prefix.isEmpty, !httpMediaResponseLooksLikeErrorBody(http, data: prefix) else {
                throw SourceError.connectionFailed("Media server returned a non-audio response")
            }
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: temporaryURL)
            } else {
                try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: temporaryURL, to: fileURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        return fileURL
    }

    private func localAudioFileExtension(for path: String, itemID: String) async throws -> String {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        guard fileExtension == "strm", kind != .plex else {
            return fileExtension.isEmpty ? "mp3" : fileExtension
        }
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(
            path: "/Users/\(userID)/Items/\(itemID)",
            queryItems: [URLQueryItem(name: "Fields", value: "Path,MediaSources,MediaStreams")]
        )
        return audioFileExtension(for: try decoder.decode(AudioItem.self, from: data))
    }

    /// 按网络选择传输音质时用的取流地址。`plan` 为 `.original` 时逐字转发给
    /// 既有实现 —— 默认设置下这条重载与原方法完全等价。
    func streamingURL(for path: String, transcode plan: SourceTranscodePlan) async throws -> URL? {
        guard let bitRateKbps = plan.transcodedBitRateKbps, let format = plan.transcodedFormat else {
            return try await streamingURL(for: path)
        }
        try await connect()
        guard let itemID = itemID(from: path) else {
            throw SourceError.fileNotFound(path)
        }
        let url = try adaptiveTranscodePlaybackURL(for: itemID, bitRateKbps: bitRateKbps, format: format)
        // 需要连接器自己接管传输(明文 / 自签证书)时拿不到可直连的转码地址,
        // 退回原始音质而不是硬转 —— 播放层会从 URL 反推出 `.original`,
        // 计划与现实因此始终一致。
        guard !requiresConnectorBackedTransport(for: url) else {
            return try await streamingURL(for: path)
        }
        return url
    }

    func streamingURL(for path: String) async throws -> URL? {
        try await connect()

        guard let itemID = itemID(from: path) else {
            throw SourceError.fileNotFound(path)
        }

        let url = try await playbackURL(for: itemID)
        return requiresConnectorBackedTransport(for: url) ? nil : url
    }

    /// Catalogue rows persist an absolute artwork URL produced by whichever
    /// route performed the scan. Rebuild that service-owned path on this
    /// connector's current endpoint so a LAN scan remains usable on the
    /// Internet (and vice versa), while refreshing the route's auth token.
    func imageURL(for reference: String) async throws -> URL? {
        guard let original = URL(string: reference), original.scheme != nil else {
            return nil
        }
        try await connect()
        guard let accessToken else { throw SourceError.authenticationFailed }

        switch kind {
        case .jellyfin, .emby:
            return SourceConnectionURLRewriter.rebasedURL(
                for: original,
                onto: baseURL,
                pathMarkers: ["/Items/"],
                removingQueryItemsNamed: ["api_key", "ApiKey", "X-Emby-Token"],
                addingQueryItems: tokenQueryItems
            )
        case .plex:
            return SourceConnectionURLRewriter.rebasedURL(
                for: original,
                onto: baseURL,
                pathMarkers: ["/library/", "/playlists/", "/photo/"],
                removingQueryItemsNamed: ["X-Plex-Token"],
                addingQueryItems: [URLQueryItem(name: "X-Plex-Token", value: accessToken)]
            )
        }
    }

    func fetchArtworkData(for reference: String, maximumBytes: Int, purpose: ArtworkFetchPurpose) async throws -> Data? {
        let url = try await imageURL(for: reference)
        let preferred = url.map { SourceArtworkPolicy.resizedMediaServerURL(
            $0, maximumPixels: purpose == .thumbnail ? 480 : 1536
        ) }
        return try await defaultArtworkData(for: reference, maximumBytes: maximumBytes,
                                            purpose: purpose, preferredURL: preferred)
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, allowReauthentication: true)
    }

    private func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        allowReauthentication: Bool
    ) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        try await connect()
        let generation = transportGeneration
        guard let itemID = itemID(from: path) else {
            throw SourceError.fileNotFound(path)
        }
        var request = URLRequest(url: try await playbackURL(for: itemID))
        try checkTransportGeneration(generation)
        request.httpMethod = "GET"
        request.timeoutInterval = 60
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.httpShouldHandleCookies = false

        let requestedBytes = Int(clamping: max(length, 0))
        let responseLimit = requestedBytes > Int.max - 64 * 1024
            ? Int.max
            : requestedBytes + 64 * 1024
        let (data, response) = try await mediaResponseFollowingRedirects(
            for: request,
            load: { request, session in
                try await TrustedHTTPTransport.data(
                    for: request,
                    session: session,
                    maxBytes: max(PlainHTTPClient.defaultMaxBytes, responseLimit)
                )
            },
            discard: { _ in }
        )
        try checkTransportGeneration(generation)
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid media-server range response")
        }
        if (http.statusCode == 401 || http.statusCode == 403),
           HTTPRedirectSecurityPolicy.allows(from: baseURL, to: http.url),
           allowReauthentication,
           kind != .plex,
           authType != .apiKey {
            discardRejectedSession()
            return try await fetchRange(
                path: path,
                offset: offset,
                length: length,
                allowReauthentication: false
            )
        }
        guard (200...299).contains(http.statusCode) else { throw mediaHTTPError(http) }
        if httpMediaResponseLooksLikeErrorBody(http, data: data) {
            throw SourceError.connectionFailed("Media server returned a non-audio response")
        }
        switch http.statusCode {
        case 206:
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw SourceError.connectionFailed("Invalid media-server Content-Range response")
            }
            return data
        case 200:
            guard HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) else {
                throw SourceError.connectionFailed("Media server ignored the byte Range request")
            }
            return data
        default:
            throw mediaHTTPError(http)
        }
    }

    private func mediaResponseFollowingRedirects<Payload: Sendable>(
        for request: URLRequest,
        load: @Sendable (URLRequest, URLSession) async throws -> (Payload, URLResponse),
        discard: @Sendable (Payload) -> Void
    ) async throws -> (Payload, URLResponse) {
        let generation = transportGeneration
        let session = try requireSession(mediaSession)
        attempts: for attempt in 0..<HTTPMediaRedirectRetryPolicy.maximumAttempts {
            var currentRequest = request
            var hasRedirected = false
            for redirectCount in 0...HTTPMediaRedirectRequestPolicy.maximumRedirects {
                try checkTransportGeneration(generation)
                let result: (Payload, URLResponse)
                do {
                    result = try await load(currentRequest, session)
                } catch {
                    try checkTransportGeneration(generation)
                    if hasRedirected,
                       attempt + 1 < HTTPMediaRedirectRetryPolicy.maximumAttempts,
                       HTTPMediaRedirectRetryPolicy.isRetryable(error: error) {
                        continue attempts
                    }
                    throw error
                }
                do {
                    try checkTransportGeneration(generation)
                } catch {
                    discard(result.0)
                    throw error
                }
                guard let http = result.1 as? HTTPURLResponse else { return result }
                if let redirected = Self.redirectedMediaRequest(from: currentRequest, response: http) {
                    discard(result.0)
                    guard redirectCount < HTTPMediaRedirectRequestPolicy.maximumRedirects else {
                        throw URLError(.httpTooManyRedirects)
                    }
                    currentRequest = redirected
                    hasRedirected = true
                    continue
                }
                if hasRedirected,
                   attempt + 1 < HTTPMediaRedirectRetryPolicy.maximumAttempts,
                   http.statusCode != 429,
                   RemoteMediaHTTPError.retryDelay(from: http) == nil,
                   HTTPMediaRedirectRetryPolicy.isRetryable(statusCode: http.statusCode) {
                    discard(result.0)
                    continue attempts
                }
                return result
            }
        }
        throw URLError(.httpTooManyRedirects)
    }

    static func redirectedMediaRequest(
        from request: URLRequest,
        response: HTTPURLResponse
    ) -> URLRequest? {
        guard let sourceURL = response.url ?? request.url,
              var redirected = HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: response
        ) else { return nil }
        if !HTTPRedirectSecurityPolicy.allows(from: sourceURL, to: redirected.url) {
            for header in ["X-Emby-Token", "X-Emby-Authorization", "X-MediaBrowser-Token", "X-Plex-Token", "Cookie2"] {
                redirected.setValue(nil, forHTTPHeaderField: header)
            }
        }
        redirected.httpShouldHandleCookies = false
        return redirected
    }

    private func mediaHTTPError(_ response: HTTPURLResponse) -> RemoteMediaHTTPError {
        RemoteMediaHTTPError(
            service: serviceIdentifier,
            statusCode: response.statusCode,
            retryAfter: RemoteMediaHTTPError.retryDelay(from: response)
        )
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let localURL = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let handle = try FileHandle(forReadingFrom: localURL)
                    defer { try? handle.close() }
                    let chunkSize = 64 * 1024
                    while true {
                        let data = try handle.read(upToCount: chunkSize) ?? Data()
                        if data.isEmpty { break }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Delete through the media server instead of only removing Primuse's
    /// local row. Jellyfin/Emby expose Items/{id}; Plex uses the ratingKey
    /// metadata endpoint and deletes the underlying media as well.
    func deleteFile(at path: String) async throws {
        // 删歌后按名字猜的歌词、封面 sidecar（`<itemID>.lrc`、`<itemID>-cover.jpg`）不是服务器上的文件：
        // 当作不存在，不再拿同一个条目 ID（或拼坏的 ID）去发一次删除。
        guard !PrimuseConstants.sidecarFileExtensions.contains((path as NSString).pathExtension.lowercased()) else {
            throw SourceError.fileNotFound(path)
        }
        try await connect()
        guard let itemID = itemID(from: path) else {
            throw SourceError.fileNotFound(path)
        }
        let deletionPath = kind == .plex ? "/library/metadata/\(itemID)" : "/Items/\(itemID)"
        do {
            _ = try await performRequest(path: deletionPath, method: "DELETE")
        } catch SourceError.authenticationFailed {
            // 不许删时服务器也回 401/403（Jellyfin 对没有「允许删除媒体」的账号回 401，Plex 没开
            // 「允许删除媒体」同样被拒）。先用一次读请求确认会话还有效（过期的话读请求会重新登录），
            // 再删一次；仍被拒才是服务器不许这个账号删，换 token 没用。
            guard await sessionStillAuthorized() else { throw SourceError.authenticationFailed }
            do {
                _ = try await performRequest(path: deletionPath, method: "DELETE")
            } catch SourceError.authenticationFailed {
                throw MusicServerDeletionError.notPermitted(deletionSourceType)
            }
        }
        if kind == .plex {
            plexItems.removeValue(forKey: itemID)
        }
        let ext = (path as NSString).pathExtension.isEmpty ? "mp3" : (path as NSString).pathExtension
        try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent("\(itemID).\(ext)"))
        plog("🗑️ Media server item deleted: \(itemID)")
    }

    private var deletionSourceType: MusicSourceType {
        switch kind {
        case .jellyfin: .jellyfin
        case .emby: .emby
        case .plex: .plex
        }
    }

    /// 一次最便宜的鉴权读请求（Plex 的资料库列表、Jellyfin / Emby 的服务器信息）。
    /// 读请求被拒时会自己重新登录一次；读不通（断网、超时）也当作说不准，交回「重新登录」那条路。
    private func sessionStillAuthorized() async -> Bool {
        do {
            _ = try await performRequest(path: kind == .plex ? "/library/sections" : "/System/Info")
            return true
        } catch {
            return false
        }
    }

    /// 取流、转码与封面地址里带的令牌:Jellyfin 新旧版本认的参数名不同,两个都带;Emby 只带 `api_key`。
    private var tokenQueryItems: [URLQueryItem] {
        MediaServerStreamResolver.tokenQueryNames(emby: kind == .emby)
            .map { URLQueryItem(name: $0, value: accessToken) }
    }

    private func playbackURL(for itemID: String) async throws -> URL {
        switch kind {
        case .plex:
            return try await plexPlaybackURL(for: itemID)
        case .jellyfin, .emby:
            guard let accessToken else {
                throw SourceError.authenticationFailed
            }
            return buildURL(
                path: "/Audio/\(itemID)/stream",
                queryItems: [
                    URLQueryItem(name: "Static", value: "true"),
                ] + tokenQueryItems
            )
        }
    }

    /// 按网络策略转码的取流地址。
    ///
    private func adaptiveTranscodePlaybackURL(
        for itemID: String,
        bitRateKbps: Int,
        format: StreamTranscodeFormat
    ) throws -> URL {
        guard let accessToken else { throw SourceError.authenticationFailed }
        let markers = [
            URLQueryItem(name: SourceStreamQuery.transcoded, value: "1"),
            URLQueryItem(name: SourceStreamQuery.adaptive, value: "1"),
            URLQueryItem(name: "maxBitRate", value: String(bitRateKbps)),
            URLQueryItem(name: "format", value: format.rawValue),
        ]
        if kind == .plex {
            let container = format == .opus ? "ogg" : format.rawValue
            let profile = "add-transcode-target(type=musicProfile&context=streaming&protocol=http"
                + "&container=\(container)&audioCodec=\(format.rawValue)&replace=true)"
            return buildURL(
                path: "/music/:/transcode/universal/start.\(container)",
                queryItems: [
                    URLQueryItem(name: "path", value: "/library/metadata/\(itemID)"),
                    URLQueryItem(name: "mediaIndex", value: "0"),
                    URLQueryItem(name: "partIndex", value: "0"),
                    URLQueryItem(name: "protocol", value: "http"),
                    URLQueryItem(name: "directPlay", value: "0"),
                    URLQueryItem(name: "directStream", value: "0"),
                    URLQueryItem(name: "directStreamAudio", value: "0"),
                    URLQueryItem(name: "musicBitrate", value: String(bitRateKbps)),
                    URLQueryItem(name: "X-Plex-Token", value: accessToken),
                    URLQueryItem(name: "X-Plex-Client-Identifier", value: deviceID),
                    URLQueryItem(name: "X-Plex-Product", value: "Primuse"),
                    URLQueryItem(name: "X-Plex-Client-Profile-Name", value: "Generic"),
                    URLQueryItem(name: "X-Plex-Client-Profile-Extra", value: profile),
                ] + markers
            )
        }
        return buildURL(
            path: "/Audio/\(itemID)/stream.\(format.rawValue)",
            queryItems: [
                URLQueryItem(name: "Static", value: "false"),
                URLQueryItem(name: "AudioCodec", value: format.rawValue),
                URLQueryItem(name: "Container", value: format.rawValue),
                URLQueryItem(name: "AudioBitrate", value: String(bitRateKbps * 1000)),
                URLQueryItem(name: "EnableAutoStreamCopy", value: "false"),
                URLQueryItem(name: "DeviceId", value: deviceID),
            ] + tokenQueryItems + markers
        )
    }

    private func radioPlaybackURL(for itemID: String) throws -> URL {
        guard kind != .plex, let accessToken else {
            throw SourceError.authenticationFailed
        }
        return buildURL(
            path: "/Audio/\(itemID)/stream.mp3",
            queryItems: [
                URLQueryItem(name: "Static", value: "false"),
                URLQueryItem(name: "AudioCodec", value: "mp3"),
                URLQueryItem(name: "Container", value: "mp3"),
            ] + tokenQueryItems
        )
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let stream = try await scanSongs(from: path)

        return AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await scannedSong in stream {
                        continuation.yield(
                            RemoteFileItem(
                                name: scannedSong.displayName,
                                path: scannedSong.song.filePath,
                                isDirectory: false,
                                size: scannedSong.song.fileSize,
                                modifiedDate: scannedSong.song.lastModified
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()

        let normalizedPath = normalize(path)
        let libraries: [Library]
        if normalizedPath == "/" {
            // Media-server sources are whole-library sources. ScanService uses
            // "/" as the shared sentinel for that contract, so resolve it to
            // every visible music library before enumerating tracks.
            libraries = preferredLibraries(from: try await fetchLibraries())
        } else if let libraryID = libraryID(from: normalizedPath) {
            let available = try await fetchLibraries()
            libraries = available.filter { $0.id == libraryID }
            guard !libraries.isEmpty else { throw SourceError.pathNotFound(path) }
        } else {
            throw SourceError.pathNotFound(path)
        }
        if normalizedPath == "/" {
            observedLibraries = libraries.map(\.descriptor)
        }

        let scanStartedAt = Date()
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // 一次 200 条时 7 万首的曲库要串行发 350 个请求, 每个都带
                    // MediaSources/MediaStreams。Subsonic 系同样的整库分页用
                    // 500, 媒体服务器对齐过来, 往返次数降到原来的四成。
                    let pageSize = 500
                    var seenTrackIDs: Set<String> = []

                    for library in libraries {
                        let libraryID = library.id
                        var startIndex = 0
                        var walk = CatalogWalkDriftTracker()
                        var seenPages: Set<String> = []
                        // 按报告的总数停在一个满页上时，再要一页确认真到头了。
                        var confirmingEnd = false
                        defer {
                            if walk.driftObserved {
                                catalogDriftInLastWalk = true
                                plog("↻ \(kind) library \(libraryID): catalogue moved during the walk")
                            }
                            plog("📚 \(kind) library \(libraryID): walked \(walk.admittedCount) row(s), server reported \(walk.reportedTotal.map(String.init) ?? "no total")\(walk.ignoresReportedTotal ? " (rows continued past it)" : "")")
                        }

                        switch kind {
                        case .plex:
                            while true {
                                try Task.checkCancellation()
                                let result = try await fetchPlexTracks(
                                    sectionID: libraryID,
                                    startIndex: startIndex,
                                    limit: pageSize
                                )
                                logCatalogPage(
                                    libraryID: libraryID,
                                    startIndex: startIndex,
                                    limit: pageSize,
                                    received: result.items.count,
                                    total: result.totalCount,
                                    firstID: result.items.first?.ratingKey
                                )

                                if let total = result.totalCount {
                                    guard total >= 0, total <= Self.maximumCatalogTracks else {
                                        throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
                                    }
                                }
                                if confirmingEnd {
                                    confirmingEnd = false
                                    // Empty, or the last page again from a server
                                    // that clamps the offset: the total was right.
                                    guard result.items.contains(where: { !walk.hasAdmitted($0.ratingKey) }) else { break }
                                    walk.continuePastReportedTotal()
                                    plog("↻ \(kind) library \(libraryID): rows continue past the reported total at index \(startIndex); walking to the end")
                                }
                                walk.observeTotal(result.totalCount)
                                if result.items.isEmpty {
                                    // Records an early end as drift.
                                    _ = walk.isFinished(offset: startIndex, rawCount: 0, pageSize: pageSize)
                                    break
                                }
                                guard result.items.count <= pageSize else {
                                    throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
                                }
                                let pageIDs = result.items.map(\.ratingKey)
                                guard seenPages.insert(Self.catalogPageSignature(pageIDs)).inserted else {
                                    // The same page again: the offset is not moving.
                                    walk.markStalled()
                                    break
                                }

                                for item in result.items {
                                    guard walk.admit(item.ratingKey),
                                          seenTrackIDs.insert(item.ratingKey).inserted else { continue }
                                    guard seenTrackIDs.count <= Self.maximumCatalogTracks else {
                                        throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                                    }
                                    plexItems[item.ratingKey] = item
                                    let song = buildSong(from: item, library: library)
                                    continuation.yield(
                                        ConnectorScannedSong(
                                            song: song,
                                            displayName: item.title,
                                            titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                                                item.title
                                            ),
                                            folderLocation: libraryFolderLocation(
                                                for: item,
                                                library: library
                                            )
                                        )
                                    )
                                }

                                startIndex += result.items.count
                                if walk.isFinished(offset: startIndex, rawCount: result.items.count, pageSize: pageSize) {
                                    guard walk.shouldConfirmEnd(
                                        offset: startIndex,
                                        rawCount: result.items.count,
                                        pageSize: pageSize
                                    ) else { break }
                                    confirmingEnd = true
                                }
                            }
                        case .jellyfin, .emby:
                            while true {
                                try Task.checkCancellation()
                                let result = try await fetchAudioItems(
                                    parentID: libraryID,
                                    startIndex: startIndex,
                                    limit: pageSize
                                )
                                logCatalogPage(
                                    libraryID: libraryID,
                                    startIndex: startIndex,
                                    limit: pageSize,
                                    received: result.items.count,
                                    total: result.totalRecordCount,
                                    firstID: result.items.first?.id
                                )

                                if let total = result.totalRecordCount {
                                    guard total >= 0, total <= Self.maximumCatalogTracks else {
                                        throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
                                    }
                                }
                                if confirmingEnd {
                                    confirmingEnd = false
                                    // Empty, or the last page again from a server
                                    // that clamps the offset: the total was right.
                                    guard result.items.contains(where: { !walk.hasAdmitted($0.id) }) else { break }
                                    walk.continuePastReportedTotal()
                                    plog("↻ \(kind) library \(libraryID): rows continue past the reported total at index \(startIndex); walking to the end")
                                }
                                walk.observeTotal(result.totalRecordCount)
                                if result.items.isEmpty {
                                    // Records an early end as drift.
                                    _ = walk.isFinished(offset: startIndex, rawCount: 0, pageSize: pageSize)
                                    break
                                }
                                guard result.items.count <= pageSize else {
                                    throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
                                }
                                let pageIDs = result.items.map(\.id)
                                guard seenPages.insert(Self.catalogPageSignature(pageIDs)).inserted else {
                                    // The same page again: the offset is not moving.
                                    walk.markStalled()
                                    break
                                }

                                for item in result.items {
                                    guard walk.admit(item.id),
                                          seenTrackIDs.insert(item.id).inserted else { continue }
                                    guard seenTrackIDs.count <= Self.maximumCatalogTracks else {
                                        throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                                    }
                                    if kind == .emby {
                                        embyLyricsProbedItemIDs.insert(item.id)
                                        embyLyricsStreams[item.id] = item.embyLyricsStream
                                    }
                                    let song = buildSong(
                                        from: item,
                                        dateAddedFallback: scanStartedAt,
                                        library: library
                                    )
                                    continuation.yield(
                                        ConnectorScannedSong(
                                            song: song,
                                            displayName: item.name,
                                            titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                                                item.name
                                            ),
                                            folderLocation: libraryFolderLocation(
                                                for: item,
                                                library: library
                                            )
                                        )
                                    )
                                }

                                startIndex += result.items.count
                                if walk.isFinished(offset: startIndex, rawCount: result.items.count, pageSize: pageSize) {
                                    guard walk.shouldConfirmEnd(
                                        offset: startIndex,
                                        rawCount: result.items.count,
                                        pageSize: pageSize
                                    ) else { break }
                                    confirmingEnd = true
                                }
                            }
                        }
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Resumable Paged Catalog

    /// One music library's slice of the flattened catalogue offset space.
    /// `MediaServerCatalogPagingPolicy` owns the offset arithmetic.
    private struct CatalogSegment {
        let library: Library
        let count: Int
    }

    private struct CatalogLayout {
        let revision: String
        let segments: [CatalogSegment]
        let startedAt: Date
    }

    /// Item count plus the newest `DateCreated` for one library. Both come from
    /// a single one-item request, so probing the whole server costs one cheap
    /// round trip per library.
    private func fetchAudioCatalogProbe(
        parentID: String
    ) async throws -> (totalCount: Int, newestCreatedMarker: String) {
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(
            path: "/Users/\(userID)/Items",
            queryItems: [
                URLQueryItem(name: "ParentId", value: parentID),
                URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes(forParentID: parentID)),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "SortBy", value: "DateCreated"),
                URLQueryItem(name: "SortOrder", value: "Descending"),
                URLQueryItem(name: "Fields", value: "DateCreated"),
                URLQueryItem(name: "EnableImages", value: "false"),
                URLQueryItem(name: "EnableUserData", value: "false"),
                URLQueryItem(name: "StartIndex", value: "0"),
                URLQueryItem(name: "Limit", value: "1")
            ]
        )
        let response = try decoder.decode(ItemResponse.self, from: data)
        // Without a server-reported total there is no offset space to page
        // over. The compatibility walk still works, so hand the scan back to it.
        guard let total = response.totalRecordCount else {
            throw PagedSongCatalogError.unavailable
        }
        guard total >= 0, total <= Self.maximumCatalogTracks else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
        }
        let newest = response.items.first?.dateCreated
        let marker = newest.map { String(Int64($0.timeIntervalSince1970)) } ?? "-"
        return (total, marker)
    }

    /// The same probe against a Plex section: one track sorted newest-first
    /// gives both the section's total and its most recent addition.
    private func fetchPlexCatalogProbe(
        sectionID: String
    ) async throws -> (totalCount: Int, newestCreatedMarker: String) {
        let response = try await fetchPlexTracks(
            sectionID: sectionID,
            startIndex: 0,
            limit: 1,
            sort: "addedAt:desc"
        )
        guard let total = response.totalCount else {
            throw PagedSongCatalogError.unavailable
        }
        guard total >= 0, total <= Self.maximumCatalogTracks else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
        }
        let marker = response.items.first?.addedAt.map(String.init) ?? "-"
        return (total, marker)
    }

    private func catalogProbe(
        for library: Library
    ) async throws -> (totalCount: Int, newestCreatedMarker: String) {
        switch kind {
        case .jellyfin, .emby:
            return try await fetchAudioCatalogProbe(parentID: library.id)
        case .plex:
            return try await fetchPlexCatalogProbe(sectionID: library.id)
        }
    }

    /// Rebuilds the offset space and the revision marker together: the marker
    /// is derived from exactly the counts the offsets are based on, so a
    /// catalogue that moved under the walk cannot pass verification.
    private func rebuildCatalogLayout() async throws -> CatalogLayout {
        let layout = try await measureCatalogLayout()
        catalogLayout = layout
        return layout
    }

    /// The layout as the server reports it right now, without adopting it. A
    /// change check must not replace the offset space a paged walk on this
    /// same connector may still be reading from.
    private func measureCatalogLayout() async throws -> CatalogLayout {
        // Sorted by id rather than by the server's presentation order: the
        // offset space has to mean the same thing after an app relaunch for a
        // staged page to still line up.
        let available = try await fetchLibraries()
        let libraries = preferredLibraries(from: available)
            .sorted { $0.id < $1.id }
        var segments: [CatalogSegment] = []
        // v2: v1 markers could come from walks that believed an understated
        // total without asking past it. A changed marker makes the next
        // incremental sync list every id once, which runs the end check.
        var marker = "\(serviceIdentifier):catalog:v2"
        for library in libraries {
            let probe = try await catalogProbe(for: library)
            segments.append(CatalogSegment(library: library, count: probe.totalCount))
            marker += "|\(library.id)=\(probe.totalCount)@\(probe.newestCreatedMarker)"
        }
        if marker != lastLoggedCatalogRevision {
            lastLoggedCatalogRevision = marker
            logCatalogLayout(available: available, segments: segments)
        }
        let catalogCount = MediaServerCatalogPagingPolicy.totalCount(
            segmentCounts: segments.map(\.count)
        )
        guard catalogCount <= Self.maximumCatalogTracks else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
        }
        return CatalogLayout(revision: marker, segments: segments, startedAt: Date())
    }

    /// 报「只扫出一部分」时要看的：服务端有哪些库、各是什么类型、读了哪些、各报多少首。
    private func logCatalogLayout(available: [Library], segments: [CatalogSegment]) {
        let counts = Dictionary(
            segments.map { ($0.library.id, $0.count) },
            uniquingKeysWith: { first, _ in first }
        )
        let summary = available.map { library in
            let type = library.collectionType ?? "mixed"
            let folders = library.locations?.count ?? 0
            if let count = counts[library.id] {
                return "\(library.id)[\(type), \(folders) folder(s)]=\(count)"
            }
            return "\(library.id)[\(type), \(folders) folder(s)] skipped"
        }
        plog("📚 \(kind) catalogue layout: \(summary.joined(separator: "; "))")
    }

    /// 每页一行：同一个首条 id 出现在不同起点 = 服务端没理会 StartIndex；起点之后拿不到
    /// 条目而总数还更大 = 服务端只让翻到某个深度。两种都会表现成「只扫出前 N 首」。
    private func logCatalogPage(
        libraryID: String,
        startIndex: Int,
        limit: Int,
        received: Int,
        total: Int?,
        firstID: String?
    ) {
        plog("📚 \(kind) page \(libraryID) start=\(startIndex) limit=\(limit) got=\(received) total=\(total.map(String.init) ?? "-") first=\(firstID ?? "-")")
    }

    private func firstCatalogItemID(in library: Library, at startIndex: Int) async throws -> String? {
        switch kind {
        case .jellyfin, .emby:
            return try await fetchAudioItems(parentID: library.id, startIndex: startIndex, limit: 1)
                .items.first?.id
        case .plex:
            return try await fetchPlexTracks(sectionID: library.id, startIndex: startIndex, limit: 1)
                .items.first?.ratingKey
        }
    }

    /// 报告的总数之后还列得出条目 = 这个库的总数偏小（服务端或中间的代理把它钉在了
    /// 某个上限上）。服务端把越界的偏移夹回末尾时会把最后一条再给一遍，那不算。
    private func listsRowsPastReportedEnd(_ segment: CatalogSegment) async throws -> Bool {
        guard let pastEnd = try await firstCatalogItemID(in: segment.library, at: segment.count) else {
            return false
        }
        guard segment.count > 0 else { return true }
        return try await firstCatalogItemID(in: segment.library, at: segment.count - 1) != pastEnd
    }

    /// 末尾之后列出了条目时，先排除「走查途中刚好有歌入库」：总数跟着涨了就是普通的
    /// 目录漂移，照旧按漂移续走；总数没变才说明它本身不可信。
    private func throwForRowsPastEnd(of segment: CatalogSegment) async throws -> Never {
        let current = try await catalogProbe(for: segment.library).totalCount
        guard current == segment.count else {
            plog("↻ \(kind) library \(segment.library.id): total \(segment.count) → \(current) at the end check")
            throw PagedSongCatalogError.snapshotChangedDuringPagination
        }
        markCatalogTotalsUnreliable(
            segment.library,
            reportedCount: segment.count,
            evidence: "lists rows past it"
        )
        throw PagedSongCatalogError.unavailable
    }

    private func markCatalogTotalsUnreliable(_ library: Library, reportedCount: Int, evidence: String) {
        catalogTotalsUnreliable = true
        plog("↻ \(kind) library \(library.id) reports \(reportedCount) row(s) but \(evidence); walking the whole catalogue instead of paging by its total")
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await connect()
        return try await rebuildCatalogLayout().revision
    }

    func expectedSongCatalogCount() async throws -> Int? {
        try await connect()
        let layout: CatalogLayout
        if let cached = catalogLayout {
            layout = cached
        } else {
            layout = try await rebuildCatalogLayout()
        }
        return MediaServerCatalogPagingPolicy.totalCount(
            segmentCounts: layout.segments.map(\.count)
        )
    }

    /// One library's slice of a page, in whichever shape the server answers.
    private struct CatalogPageSlice {
        let itemIDs: [String]
        let songs: [ConnectorScannedSong]
    }

    private func catalogPageSlice(
        segment: CatalogSegment,
        startIndex: Int,
        limit: Int,
        dateAddedFallback: Date
    ) async throws -> CatalogPageSlice {
        var itemIDs: [String] = []
        var songs: [ConnectorScannedSong] = []
        switch kind {
        case .jellyfin, .emby:
            let result = try await fetchAudioItems(
                parentID: segment.library.id,
                startIndex: startIndex,
                limit: limit
            )
            logCatalogPage(
                libraryID: segment.library.id,
                startIndex: startIndex,
                limit: limit,
                received: result.items.count,
                total: result.totalRecordCount,
                firstID: result.items.first?.id
            )
            if let total = result.totalRecordCount, total != segment.count {
                plog("↻ \(kind) library \(segment.library.id): total \(segment.count) → \(total) at index \(startIndex)")
                throw PagedSongCatalogError.snapshotChangedDuringPagination
            }
            guard result.items.count <= limit else {
                throw PagedSongCatalogError.snapshotChangedDuringPagination
            }
            if result.totalRecordCount != nil, result.items.count < limit {
                // The same answer says the rows exist and doesn't list them.
                markCatalogTotalsUnreliable(
                    segment.library,
                    reportedCount: segment.count,
                    evidence: "lists only \(result.items.count) of \(limit) at index \(startIndex)"
                )
                throw PagedSongCatalogError.unavailable
            }
            for item in result.items {
                if kind == .emby {
                    embyLyricsProbedItemIDs.insert(item.id)
                    embyLyricsStreams[item.id] = item.embyLyricsStream
                }
                itemIDs.append(item.id)
                songs.append(
                    ConnectorScannedSong(
                        song: buildSong(from: item, dateAddedFallback: dateAddedFallback, library: segment.library),
                        displayName: item.name,
                        titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                            item.name
                        ),
                        folderLocation: libraryFolderLocation(
                            for: item,
                            library: segment.library
                        )
                    )
                )
            }
        case .plex:
            let result = try await fetchPlexTracks(
                sectionID: segment.library.id,
                startIndex: startIndex,
                limit: limit
            )
            logCatalogPage(
                libraryID: segment.library.id,
                startIndex: startIndex,
                limit: limit,
                received: result.items.count,
                total: result.totalCount,
                firstID: result.items.first?.ratingKey
            )
            if let total = result.totalCount, total != segment.count {
                plog("↻ \(kind) library \(segment.library.id): total \(segment.count) → \(total) at index \(startIndex)")
                throw PagedSongCatalogError.snapshotChangedDuringPagination
            }
            guard result.items.count <= limit else {
                throw PagedSongCatalogError.snapshotChangedDuringPagination
            }
            if result.totalCount != nil, result.items.count < limit {
                markCatalogTotalsUnreliable(
                    segment.library,
                    reportedCount: segment.count,
                    evidence: "lists only \(result.items.count) of \(limit) at index \(startIndex)"
                )
                throw PagedSongCatalogError.unavailable
            }
            for item in result.items {
                // Keeps playback and write-back off an extra per-track request.
                // Every reader of this cache already falls back to fetching the
                // track, so a resumed walk that never filled it still works.
                plexItems[item.ratingKey] = item
                itemIDs.append(item.ratingKey)
                songs.append(
                    ConnectorScannedSong(
                        song: buildSong(from: item, library: segment.library),
                        displayName: item.title,
                        titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                            item.title
                        ),
                        folderLocation: libraryFolderLocation(
                            for: item,
                            library: segment.library
                        )
                    )
                )
            }
        }
        return CatalogPageSlice(itemIDs: itemIDs, songs: songs)
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        guard offset >= 0 else {
            throw PagedSongCatalogError.snapshotChangedDuringPagination
        }
        guard !catalogTotalsUnreliable else { throw PagedSongCatalogError.unavailable }
        try await connect()
        let layout: CatalogLayout
        if let cached = catalogLayout {
            layout = cached
        } else {
            layout = try await rebuildCatalogLayout()
        }

        let pageSize = SubsonicCatalogPagingPolicy.pageSize
        let requests = MediaServerCatalogPagingPolicy.pageRequests(
            offset: offset,
            pageSize: pageSize,
            segmentCounts: layout.segments.map(\.count)
        )
        if requests.isEmpty, !layout.segments.isEmpty {
            // Past the end of every library. Answering "empty" from the layout
            // alone would let a server that caps its reported total end every
            // walk at that cap, so ask each library for the row after its end.
            for segment in layout.segments {
                guard try await listsRowsPastReportedEnd(segment) else { continue }
                try await throwForRowsPastEnd(of: segment)
            }
            return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil)
        }

        var songs: [ConnectorScannedSong] = []
        var itemIDs: [String] = []
        // A short slice that came with a total is rejected in
        // `catalogPageSlice`; this is a server that left the total out. Stop
        // the page there: a short page can only be terminal.
        var endedEarly = false

        for request in requests {
            let segment = layout.segments[request.segmentIndex]
            let slice = try await catalogPageSlice(
                segment: segment,
                startIndex: request.startIndex,
                limit: request.limit,
                dateAddedFallback: layout.startedAt
            )
            itemIDs.append(contentsOf: slice.itemIDs)
            songs.append(contentsOf: slice.songs)
            if slice.itemIDs.count < request.limit {
                endedEarly = true
                break
            }
        }

        return PagedSongCatalogPage(
            songs: songs,
            itemIDs: itemIDs,
            nextOffset: endedEarly
                ? nil
                : SubsonicCatalogPagingPolicy.nextOffset(
                    currentOffset: offset,
                    receivedCount: itemIDs.count
                )
        )
    }

    // MARK: - Incremental Catalog Sync

    private static let incrementalPageSize = 500

    /// `DateLastSaved` of the rows changed since `since`, counted only.
    private func fetchModifiedAudioItemCount(
        parentID: String,
        since: Date
    ) async throws -> Int {
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(
            path: "/Users/\(userID)/Items",
            queryItems: modifiedItemQueryItems(
                parentID: parentID,
                since: since,
                startIndex: 0,
                limit: 1,
                fields: nil
            )
        )
        let response = try decoder.decode(ItemResponse.self, from: data)
        // No reported total means no way to tell a filtered answer from an
        // unfiltered one. The complete walk can.
        guard let total = response.totalRecordCount else {
            throw PagedSongCatalogError.unavailable
        }
        guard total >= 0, total <= Self.maximumCatalogTracks else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
        }
        return total
    }

    private func modifiedItemQueryItems(
        parentID: String,
        since: Date,
        startIndex: Int,
        limit: Int,
        fields: String?
    ) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "ParentId", value: parentID),
            URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes(forParentID: parentID)),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "MinDateLastSaved", value: Self.serverTimestamp(since)),
            URLQueryItem(name: "StartIndex", value: String(startIndex)),
            URLQueryItem(name: "Limit", value: String(limit))
        ]
        if let fields {
            items.append(URLQueryItem(name: "Fields", value: fields))
            items.append(URLQueryItem(name: "EnableUserData", value: "true"))
        } else {
            items.append(URLQueryItem(name: "EnableImages", value: "false"))
            items.append(URLQueryItem(name: "EnableUserData", value: "false"))
        }
        return items
    }

    /// Every audio item id the catalogue currently lists. This is the only way
    /// to find a deletion: a row that stopped existing is absent from every
    /// change feed, so it can only be found by what the catalogue no longer
    /// names. The rows come back without images, user data or media details,
    /// which keeps the listing far lighter than a metadata walk.
    private func enumerateCatalogItemIDs(
        layout: CatalogLayout,
        totalCount: Int,
        progress: SongCatalogChangeProgress?
    ) async throws -> Set<String> {
        guard let userID else { throw SourceError.authenticationFailed }
        var result: Set<String> = []
        for segment in layout.segments where segment.count > 0 {
            var startIndex = 0
            while startIndex < segment.count {
                try Task.checkCancellation()
                let limit = min(Self.incrementalPageSize, segment.count - startIndex)
                let data = try await performRequest(
                    path: "/Users/\(userID)/Items",
                    queryItems: [
                        URLQueryItem(name: "ParentId", value: segment.library.id),
                        URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes(forParentID: segment.library.id)),
                        URLQueryItem(name: "Recursive", value: "true"),
                        URLQueryItem(name: "SortBy", value: "SortName"),
                        URLQueryItem(name: "SortOrder", value: "Ascending"),
                        URLQueryItem(name: "EnableImages", value: "false"),
                        URLQueryItem(name: "EnableUserData", value: "false"),
                        URLQueryItem(name: "StartIndex", value: String(startIndex)),
                        URLQueryItem(name: "Limit", value: String(limit))
                    ]
                )
                let response = try decoder.decode(ItemResponse.self, from: data)
                if let total = response.totalRecordCount, total != segment.count {
                    throw PagedSongCatalogError.snapshotChangedDuringPagination
                }
                guard !response.items.isEmpty else {
                    throw PagedSongCatalogError.snapshotChangedDuringPagination
                }
                guard response.items.count <= limit else {
                    throw PagedSongCatalogError.snapshotChangedDuringPagination
                }
                for item in response.items { result.insert(item.id) }
                startIndex += response.items.count
                guard result.count <= Self.maximumCatalogTracks else {
                    throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
                }
                progress?(result.count, totalCount)
            }
        }
        // A listing cut at an understated total would read every row past it
        // as deleted.
        for segment in layout.segments {
            if let pastEnd = try await firstCatalogItemID(in: segment.library, at: segment.count),
               !result.contains(pastEnd) {
                try await throwForRowsPastEnd(of: segment)
            }
        }
        return result
    }

    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        try await songCatalogChanges(since: marker, knownEntries: knownSongs.map { ($0.id, $0.filePath) }, progress: progress)
    }

    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        // Plex has no ordinary query-item filter equivalent of MinDateLastSaved; its scans stay complete walks.
        guard kind != .plex, !catalogTotalsUnreliable else { throw PagedSongCatalogError.unavailable }
        try await connect()
        let layout = try await rebuildCatalogLayout()
        let totalCount = MediaServerCatalogPagingPolicy.totalCount(segmentCounts: layout.segments.map(\.count))

        var knownSongIDsByItemID: [String: String] = [:]
        knownSongIDsByItemID.reserveCapacity(knownEntries.count)
        for entry in knownEntries {
            guard let itemID = itemID(from: entry.filePath), !itemID.isEmpty else { continue }
            knownSongIDsByItemID[itemID] = entry.id
        }
        guard knownSongIDsByItemID.count == knownEntries.count else { throw PagedSongCatalogError.unavailable }
        let knownItemIDs = Set(knownSongIDsByItemID.keys)

        var modifiedCount = 0
        for segment in layout.segments {
            modifiedCount += try await fetchModifiedAudioItemCount(
                parentID: segment.library.id,
                since: marker.modifiedSince
            )
        }
        guard !ServerCatalogIncrementalSyncPolicy.modifiedFilterLooksIgnored(
            modifiedCount: modifiedCount,
            totalCount: totalCount
        ) else {
            throw PagedSongCatalogError.unavailable
        }

        guard let userID else { throw SourceError.authenticationFailed }
        var fetched: [(item: AudioItem, library: Library)] = []
        if modifiedCount > 0 {
            for segment in layout.segments {
                var startIndex = 0
                while startIndex < segment.count {
                    try Task.checkCancellation()
                    let data = try await performRequest(
                        path: "/Users/\(userID)/Items",
                        queryItems: modifiedItemQueryItems(
                            parentID: segment.library.id,
                            since: marker.modifiedSince,
                            startIndex: startIndex,
                            limit: Self.incrementalPageSize,
                            fields: Self.catalogItemFields
                        )
                    )
                    let response = try decoder.decode(ItemResponse.self, from: data)
                    if response.items.isEmpty { break }
                    guard response.items.count <= Self.incrementalPageSize else {
                        throw PagedSongCatalogError.snapshotChangedDuringPagination
                    }
                    for item in response.items {
                        fetched.append((item, segment.library))
                    }
                    startIndex += response.items.count
                    guard fetched.count <= Self.maximumCatalogTracks else {
                        throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
                    }
                    if let total = response.totalRecordCount, startIndex >= total { break }
                    if response.items.count < Self.incrementalPageSize { break }
                }
            }
        }
        let changedItemIDs = Set(fetched.map(\.item.id))

        let remoteItemIDs: Set<String>?
        if ServerCatalogIncrementalSyncPolicy.requiresCatalogEnumeration(
            previousRevision: marker.catalogRevision,
            currentRevision: layout.revision,
            previousItemCount: marker.itemCount,
            currentItemCount: totalCount,
            changedItemIDs: changedItemIDs,
            knownItemIDs: knownItemIDs
        ) {
            remoteItemIDs = try await enumerateCatalogItemIDs(
                layout: layout,
                totalCount: totalCount,
                progress: progress
            )
        } else {
            remoteItemIDs = nil
        }

        // Rows the listing revealed that the change feed never named. Normally
        // empty — a server that reports a creation as a change covers them.
        let needed = ServerCatalogIncrementalSyncPolicy.itemIDsNeedingFetch(
            changedItemIDs: changedItemIDs,
            remoteItemIDs: remoteItemIDs,
            knownItemIDs: knownItemIDs
        )
        let stragglers = needed.subtracting(changedItemIDs)
        if !stragglers.isEmpty {
            let ordered = Array(stragglers)
            for segment in layout.segments {
                for start in stride(from: 0, to: ordered.count, by: 200) {
                    try Task.checkCancellation()
                    let batch = Array(ordered[start..<min(start + 200, ordered.count)])
                    let items = try await fetchAudioItems(
                        parentID: segment.library.id,
                        itemIDs: batch
                    )
                    for item in items {
                        fetched.append((item, segment.library))
                    }
                }
            }
        }

        var upserts: [ConnectorScannedSong] = []
        var hierarchyItems: [SourceSyncIndexedItem] = []
        var fetchedSongIDs: Set<String> = []
        var newestSaved: Date?
        var seenItemIDs: Set<String> = []
        let fallbackDateAdded = layout.startedAt
        for entry in fetched {
            guard needed.contains(entry.item.id) else { continue }
            guard seenItemIDs.insert(entry.item.id).inserted else { continue }
            if kind == .emby {
                embyLyricsProbedItemIDs.insert(entry.item.id)
                embyLyricsStreams[entry.item.id] = entry.item.embyLyricsStream
            }
            if let saved = entry.item.dateLastSaved,
               saved > (newestSaved ?? Date.distantPast) {
                newestSaved = saved
            }
            let scanned = ConnectorScannedSong(
                song: buildSong(from: entry.item, dateAddedFallback: fallbackDateAdded, library: entry.library),
                displayName: entry.item.name,
                titleMetadataInspected: ServerCatalogMetadataInspectionPolicy.hasUsableTitle(
                    entry.item.name
                ),
                folderLocation: libraryFolderLocation(for: entry.item, library: entry.library)
            )
            fetchedSongIDs.insert(scanned.song.id)
            hierarchyItems.append(contentsOf: scanned.providerHierarchyItems)
            upserts.append(scanned)
        }

        return SongCatalogChanges(
            upserts: upserts,
            authoritativeSongIDs: ServerCatalogIncrementalSyncPolicy.authoritativeSongIDs(
                knownSongIDsByItemID: knownSongIDsByItemID,
                remoteItemIDs: remoteItemIDs,
                fetchedSongIDs: fetchedSongIDs
            ),
            hierarchyItems: hierarchyItems,
            marker: ServerCatalogSyncMarker(
                catalogRevision: layout.revision,
                // Only the server's own clock may move the watermark, and only
                // forward. With no observation the previous value stands:
                // asking for the same window again costs a little, while
                // missing an edit would not surface until the next complete
                // walk.
                modifiedSince: max(newestSaved ?? .distantPast, marker.modifiedSince),
                itemCount: totalCount
            )
        )
    }

    func fetchServerListeningStats() async throws -> ServerListeningStatsPayload {
        try await connect()
        let libraryIDs = preferredLibraries(from: try await fetchLibraries()).map(\.id)
        switch kind {
        case .jellyfin, .emby:
            return try await fetchUserDataListeningStats(libraryIDs: libraryIDs)
        case .plex:
            if let history = try await fetchStablePlexHistory(libraryIDs: libraryIDs) {
                return try await plexHistoryPayload(history, libraryIDs: libraryIDs)
            }
            return try await fetchPlexAggregateListeningStats(libraryIDs: libraryIDs)
        }
    }

    private func fetchUserDataListeningStats(
        libraryIDs: [String]
    ) async throws -> ServerListeningStatsPayload {
        guard let userID else { throw SourceError.authenticationFailed }
        let items = try await collectAudioItems(libraryIDs: libraryIDs)
        let payload = ServerListeningStatsPayload(
            accountFingerprint: ServerListeningStatsFingerprint.account(
                service: serviceIdentifier,
                endpoint: baseURL.absoluteString,
                accountIdentifier: userID
            ),
            temporalDetail: .aggregate,
            tracks: items.map { item in
                ServerListeningTrackAggregate(
                    remoteTrackID: item.id,
                    title: item.name,
                    artist: item.artists?.first ?? item.albumArtist,
                    album: item.album,
                    playCount: item.userData?.playCount ?? 0,
                    lastPlayedAt: item.userData?.lastPlayedDate,
                    content: ServerListeningContent(
                        songID: hash("\(sourceID):/items/\(item.id).\(legacyAudioFileExtension(for: item))"),
                        filePath: "/items/\(item.id).\(audioFileExtension(for: item))",
                        genre: item.type?.lowercased() == "audiobook" ? "Audiobook" : item.genres.flatMap { GenreTagValues.joined($0) },
                        serverLibraryID: item.statisticsLibraryID
                    )
                )
            }
        )
        guard payload.isStructurallyValid else {
            throw ServerListeningStatsConnectorError.invalidSnapshot
        }
        return payload
    }

    private func fetchPlexAggregateListeningStats(
        libraryIDs: [String]
    ) async throws -> ServerListeningStatsPayload {
        let items = try await collectPlexTracks(libraryIDs: libraryIDs)
        let payload = ServerListeningStatsPayload(
            accountFingerprint: ServerListeningStatsFingerprint.account(
                service: serviceIdentifier,
                endpoint: plexMachineIdentifier ?? baseURL.absoluteString,
                accountIdentifier: username.isEmpty ? sourceID : username
            ),
            temporalDetail: .aggregate,
            tracks: items.map { item in
                ServerListeningTrackAggregate(
                    remoteTrackID: item.ratingKey,
                    title: item.title,
                    artist: item.originalTitle ?? item.grandparentTitle,
                    album: item.parentTitle,
                    playCount: item.viewCount ?? 0,
                    lastPlayedAt: item.lastViewedAt.map {
                        Date(timeIntervalSince1970: TimeInterval($0))
                    },
                    content: ServerListeningContent(
                        songID: hash("\(sourceID):/items/\(item.ratingKey).\(plexAudioFileExtension(for: item))"),
                        filePath: "/items/\(item.ratingKey).\(plexAudioFileExtension(for: item))",
                        genre: item.genres.flatMap { GenreTagValues.joined($0) },
                        serverLibraryID: item.statisticsLibraryID
                    )
                )
            }
        )
        guard payload.isStructurallyValid else {
            throw ServerListeningStatsConnectorError.invalidSnapshot
        }
        return payload
    }

    private func plexHistoryPayload(
        _ history: [PlexHistoryItem], libraryIDs: [String]
    ) async throws -> ServerListeningStatsPayload {
        let tracks = history.filter {
            $0.type.caseInsensitiveCompare("track") == .orderedSame
        }
        let accountIDs = Set(tracks.compactMap(\.accountID))
        if !tracks.isEmpty {
            guard accountIDs.count == 1,
                  tracks.allSatisfy({ $0.accountID != nil }) else {
                throw ServerListeningStatsConnectorError.accountAmbiguous
            }
        }
        let catalog = try await collectPlexTracks(libraryIDs: libraryIDs)
        let contentByID = Dictionary(catalog.map { item in
            let path = "/items/\(item.ratingKey).\(plexAudioFileExtension(for: item))"
            return (item.ratingKey, ServerListeningContent(songID: hash("\(sourceID):\(path)"), filePath: path,
                                                          genre: item.genres.flatMap { GenreTagValues.joined($0) },
                                                          serverLibraryID: item.statisticsLibraryID))
        }, uniquingKeysWith: { first, _ in first })
        let accountScope = accountIDs.first.map { "account:\($0)" }
            ?? "empty:\(username.isEmpty ? sourceID : username)"
        let payload = ServerListeningStatsPayload(
            accountFingerprint: ServerListeningStatsFingerprint.account(
                service: serviceIdentifier,
                endpoint: plexMachineIdentifier ?? baseURL.absoluteString,
                accountIdentifier: accountScope
            ),
            temporalDetail: .events,
            events: tracks.map { item in
                ServerListeningEvent(
                    id: item.historyKey,
                    remoteTrackID: item.ratingKey,
                    title: item.title,
                    artist: item.grandparentTitle,
                    album: item.parentTitle,
                    playedAt: Date(timeIntervalSince1970: TimeInterval(item.viewedAt)),
                    content: contentByID[item.ratingKey]
                )
            }
        )
        guard payload.isStructurallyValid else {
            throw ServerListeningStatsConnectorError.invalidSnapshot
        }
        return payload
    }

    /// A new play can shift a descending offset window while it is being read.
    /// Retry the complete snapshot once; never publish the partial first attempt.
    private func fetchStablePlexHistory(
        libraryIDs: [String]
    ) async throws -> [PlexHistoryItem]? {
        for attempt in 0..<2 {
            do {
                return try await collectPlexHistory(libraryIDs: libraryIDs)
            } catch ServerListeningStatsConnectorError.historyChangedDuringPagination {
                guard attempt == 0 else { throw ServerListeningStatsConnectorError.historyChangedDuringPagination }
                try Task.checkCancellation()
            }
        }
        throw ServerListeningStatsConnectorError.historyChangedDuringPagination
    }

    private func collectPlexHistory(
        libraryIDs: [String]
    ) async throws -> [PlexHistoryItem]? {
        var history: [PlexHistoryItem] = []
        var seenHistoryKeys = Set<String>()
        for libraryID in libraryIDs {
            var startIndex = 0
            var expectedTotal: Int?
            var seenPages = Set<String>()
            while true {
                try Task.checkCancellation()
                guard let page = try await fetchPlexHistoryPage(
                    librarySectionID: libraryID,
                    startIndex: startIndex,
                    limit: Self.playlistPageSize
                ) else { return nil }
                if let offset = page.offset, offset != startIndex {
                    throw ServerListeningStatsConnectorError.historyChangedDuringPagination
                }

                if let total = page.totalCount {
                    guard total >= 0, total <= Self.maximumCatalogTracks else {
                        throw ServerListeningStatsConnectorError.invalidSnapshot
                    }
                    if let expectedTotal, total != expectedTotal {
                        throw ServerListeningStatsConnectorError.historyChangedDuringPagination
                    }
                    expectedTotal = total
                }
                if page.items.isEmpty {
                    if let expectedTotal, startIndex < expectedTotal {
                        throw ServerListeningStatsConnectorError.historyChangedDuringPagination
                    }
                    break
                }
                guard page.items.count <= Self.playlistPageSize else {
                    throw ServerListeningStatsConnectorError.invalidSnapshot
                }
                let signature = Self.catalogPageSignature(page.items.map(\.historyKey))
                guard seenPages.insert(signature).inserted else {
                    throw ServerListeningStatsConnectorError.historyChangedDuringPagination
                }
                for item in page.items {
                    guard seenHistoryKeys.insert(item.historyKey).inserted else {
                        throw ServerListeningStatsConnectorError.historyChangedDuringPagination
                    }
                    history.append(item)
                    guard history.count <= Self.maximumCatalogTracks else {
                        throw ServerListeningStatsConnectorError.invalidSnapshot
                    }
                }
                startIndex += page.items.count
                if let expectedTotal {
                    guard startIndex <= expectedTotal else {
                        throw ServerListeningStatsConnectorError.historyChangedDuringPagination
                    }
                    if startIndex == expectedTotal { break }
                }
            }
        }
        return history
    }

    private func collectAudioItems(libraryIDs: [String]) async throws -> [AudioItem] {
        var catalog: [AudioItem] = []
        var seenTrackIDs = Set<String>()
        for libraryID in libraryIDs {
            var startIndex = 0
            var expectedTotal: Int?
            var seenPages = Set<String>()
            while true {
                try Task.checkCancellation()
                let page = try await fetchAudioItems(
                    parentID: libraryID,
                    startIndex: startIndex,
                    limit: Self.playlistPageSize
                )
                try validateCatalogPage(
                    ids: page.items.map(\.id),
                    itemCount: page.items.count,
                    total: page.totalRecordCount,
                    startIndex: startIndex,
                    expectedTotal: &expectedTotal,
                    seenPages: &seenPages
                )
                if page.items.isEmpty { break }
                for var item in page.items where seenTrackIDs.insert(item.id).inserted {
                    item.statisticsLibraryID = libraryID
                    catalog.append(item)
                }
                startIndex += page.items.count
                if let expectedTotal, startIndex == expectedTotal { break }
            }
        }
        return catalog
    }

    private func collectPlexTracks(libraryIDs: [String]) async throws -> [PlexAudioItem] {
        var catalog: [PlexAudioItem] = []
        var seenTrackIDs = Set<String>()
        for libraryID in libraryIDs {
            var startIndex = 0
            var expectedTotal: Int?
            var seenPages = Set<String>()
            while true {
                try Task.checkCancellation()
                let page = try await fetchPlexTracks(
                    sectionID: libraryID,
                    startIndex: startIndex,
                    limit: Self.playlistPageSize
                )
                try validateCatalogPage(
                    ids: page.items.map(\.ratingKey),
                    itemCount: page.items.count,
                    total: page.totalCount,
                    startIndex: startIndex,
                    expectedTotal: &expectedTotal,
                    seenPages: &seenPages
                )
                if page.items.isEmpty { break }
                for var item in page.items where seenTrackIDs.insert(item.ratingKey).inserted {
                    item.statisticsLibraryID = libraryID
                    catalog.append(item)
                }
                startIndex += page.items.count
                if let expectedTotal, startIndex == expectedTotal { break }
            }
        }
        return catalog
    }

    private func validateCatalogPage(
        ids: [String],
        itemCount: Int,
        total: Int?,
        startIndex: Int,
        expectedTotal: inout Int?,
        seenPages: inout Set<String>
    ) throws {
        if let total {
            guard total >= 0, total <= Self.maximumCatalogTracks else {
                throw ServerListeningStatsConnectorError.invalidSnapshot
            }
            if let expectedTotal, expectedTotal != total {
                throw ServerListeningStatsConnectorError.historyChangedDuringPagination
            }
            expectedTotal = total
        }
        if itemCount == 0 {
            if let expectedTotal, startIndex < expectedTotal {
                throw ServerListeningStatsConnectorError.historyChangedDuringPagination
            }
            return
        }
        guard itemCount <= Self.playlistPageSize,
              startIndex + itemCount <= (expectedTotal ?? Self.maximumCatalogTracks),
              seenPages.insert(Self.catalogPageSignature(ids)).inserted else {
            throw ServerListeningStatsConnectorError.historyChangedDuringPagination
        }
    }

    private var serviceIdentifier: String {
        switch kind {
        case .jellyfin: return "jellyfin"
        case .emby: return "emby"
        case .plex: return "plex"
        }
    }

    func writeScrapedMetadata(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String?
    ) async -> MediaServerWritebackResult {
        var result = MediaServerWritebackResult()
        let requestedFields = TagMetadataWritebackField.changedFields(
            from: original,
            to: updated,
            includesCover: coverData?.isEmpty == false
        )
        let requestedMetadataFields = requestedFields.intersection(
            TagMetadataWritebackField.metadataFields.union([.albumArtist])
        )

        do {
            try await connect()
        } catch {
            result.errors.append("Connection: \(error.localizedDescription)")
            result.fieldResults = requestedFields.map {
                TagMetadataFieldWritebackResult(
                    field: $0,
                    disposition: .failed(error.localizedDescription)
                )
            }
            return result
        }

        guard let itemID = itemID(from: updated.filePath) else {
            let detail = String(localized: "metadata_writeback_media_invalid_item")
            result.errors.append(detail)
            result.fieldResults = requestedFields.map {
                TagMetadataFieldWritebackResult(field: $0, disposition: .failed(detail))
            }
            return result
        }

        if !requestedMetadataFields.isEmpty {
            switch kind {
            case .jellyfin, .emby:
                do {
                    try await updateJellyfinOrEmbyItem(itemID: itemID, song: updated, fields: requestedMetadataFields)
                    let mismatched = try await jellyfinOrEmbyReadbackMismatches(
                        itemID: itemID,
                        expected: updated,
                        fields: requestedMetadataFields
                    )
                    result.fieldResults.append(contentsOf: requestedMetadataFields.map { field in
                        TagMetadataFieldWritebackResult(
                            field: field,
                            disposition: mismatched.contains(field)
                                ? .failed(String(localized: "metadata_writeback_media_readback_mismatch"))
                                : .written
                        )
                    })
                    result.metadataWritten = mismatched.count < requestedMetadataFields.count
                    if !mismatched.isEmpty {
                        result.errors.append(
                            String(localized: "metadata_writeback_media_readback_mismatch")
                        )
                    }
                } catch {
                    result.errors.append("Metadata: \(error.localizedDescription)")
                    result.fieldResults.append(contentsOf: requestedMetadataFields.map {
                        TagMetadataFieldWritebackResult(
                            field: $0,
                            disposition: .failed(error.localizedDescription)
                        )
                    })
                }
            case .plex:
                let plexResults = await updatePlexMetadata(
                    ratingKey: itemID,
                    original: original,
                    updated: updated
                )
                let verifiedPlexResults = await verifyPlexMetadataReadback(
                    ratingKey: itemID,
                    expected: updated,
                    results: plexResults
                )
                result.fieldResults.append(contentsOf: verifiedPlexResults)
                result.metadataWritten = verifiedPlexResults.contains {
                    if case .written = $0.disposition { return true }
                    return false
                }
                for fieldResult in verifiedPlexResults {
                    switch fieldResult.disposition {
                    case .failed(let detail):
                        result.errors.append(
                            "\(fieldResult.field.localizedName): \(detail)"
                        )
                    case .unsupported(let detail):
                        result.unsupported.append(
                            "\(fieldResult.field.localizedName): \(detail)"
                        )
                    case .unchanged, .written, .localOnly:
                        break
                    }
                }
            }
        }

        if let coverData, !coverData.isEmpty {
            do {
                try await uploadCover(itemID: itemID, data: coverData)
                result.coverWritten = true
                result.fieldResults.append(
                    TagMetadataFieldWritebackResult(field: .cover, disposition: .written)
                )
            } catch {
                result.errors.append("Cover: \(error.localizedDescription)")
                result.fieldResults.append(
                    TagMetadataFieldWritebackResult(
                        field: .cover,
                        disposition: .failed(error.localizedDescription)
                    )
                )
            }
        }

        if let lyricsLines, !lyricsLines.isEmpty {
            switch kind {
            case .jellyfin:
                do {
                    try await uploadJellyfinLyrics(
                        itemID: itemID,
                        title: updated.title,
                        lines: lyricsLines,
                        content: lyricsContent
                    )
                    result.lyricsWritten = true
                } catch {
                    result.errors.append("Lyrics: \(error.localizedDescription)")
                }
            case .emby:
                result.unsupported.append("Emby does not expose a lyrics upload API")
            case .plex:
                result.unsupported.append("Plex requires a same-name .lrc file in the media directory")
            }
        }

        return result
    }

    func removeLyrics(for song: Song) async -> MediaServerWritebackResult {
        var result = MediaServerWritebackResult()
        do {
            try await connect()
            guard let itemID = itemID(from: song.filePath) else {
                result.errors.append("Invalid media-server item path: \(song.filePath)")
                return result
            }
            switch kind {
            case .jellyfin:
                _ = try await performRequest(
                    path: "/Audio/\(itemID)/Lyrics",
                    method: "DELETE"
                )
                result.lyricsRemoved = true
            case .emby:
                result.unsupported.append("Emby does not expose a lyrics deletion API")
            case .plex:
                result.unsupported.append("Plex requires deleting the same-name .lrc file in the media directory")
            }
        } catch {
            result.errors.append("Lyrics: \(error.localizedDescription)")
        }
        return result
    }

    func fetchServerLyrics(for path: String) async -> String? {
        guard case .content(let content) = await readServerLyrics(for: path) else {
            return nil
        }
        return content
    }

    func readServerLyrics(for path: String) async -> ServerLyricsReadResult {
        guard let itemID = itemID(from: path) else { return .unavailable }
        do {
            try await connect()
            switch kind {
            case .jellyfin:
                let data = try await performRequest(
                    path: "/Audio/\(itemID)/Lyrics",
                    maximumResponseBytes: Self.maximumLyricsResponseBytes
                )
                let response = try decoder.decode(JellyfinLyricResponse.self, from: data)
                return response.editableContent.map(ServerLyricsReadResult.content) ?? .absent
            case .emby:
                guard let stream = try await embyLyricsStream(for: itemID) else { return .absent }
                let data = try await performRequest(
                    path: "/Items/\(itemID)/\(stream.mediaSourceID)/Subtitles/\(stream.streamIndex)/Stream.js",
                    maximumResponseBytes: Self.maximumLyricsResponseBytes
                )
                let content = try EmbyLyricsTrackEventParser.editableText(from: data)
                return content.map(ServerLyricsReadResult.content) ?? .absent
            case .plex:
                return .unavailable
            }
        } catch let failure as HTTPResponseFailure where failure.statusCode == 404 &&
            failure.retryAfter == nil && !failure.isRateLimited {
            return .absent
        } catch SourceError.connectionFailed(let message) where message == "HTTP 404" {
            return .absent
        } catch {
            return .unavailable
        }
    }

    private func embyLyricsStream(for itemID: String) async throws -> EmbyLyricsStreamDescriptor? {
        if let cached = embyLyricsStreams[itemID] {
            return cached
        }
        if embyLyricsProbedItemIDs.contains(itemID) {
            return nil
        }
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(
            path: "/Users/\(userID)/Items/\(itemID)",
            queryItems: [URLQueryItem(name: "Fields", value: "MediaSources,MediaStreams")],
            maximumResponseBytes: Self.maximumLyricsResponseBytes
        )
        let item = try decoder.decode(AudioItem.self, from: data)
        let descriptor = item.embyLyricsStream
        embyLyricsProbedItemIDs.insert(itemID)
        embyLyricsStreams[itemID] = descriptor
        return descriptor
    }

    func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
        try await fetchServerPlaylists(progress: { _ in })
    }

    func fetchServerPlaylists(
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await connect()

        if kind == .plex {
            return try await fetchPlexPlaylists(progress: progress)
        } else {
            return try await fetchJellyfinOrEmbyPlaylists(progress: progress)
        }
    }

    /// Jellyfin 是从 Emby 分叉出来的,收藏用的是同一组端点
    /// (`/Users/{id}/Items?Filters=IsFavorite` 与 `/Users/{id}/FavoriteItems/{id}`),
    /// 取数也复用同一个 `fetchAllJellyfinOrEmbyItems`。
    private var supportsUserFavorites: Bool { kind == .emby || kind == .jellyfin }

    func fetchServerFavorites() async throws -> ServerFavoriteSnapshot {
        if kind == .plex {
            try await connect()
            return try await fetchPlexFavoriteSnapshot()
        }
        guard supportsUserFavorites else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_unsupported"))
        }
        try await connect()
        return try await fetchEmbyFavoriteSnapshot()
    }

    func setServerFavorite(
        itemID: String,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot {
        if kind == .plex {
            try await connect()
            return try await setPlexFavorite(itemID: itemID, isFavorite: isFavorite)
        }
        guard supportsUserFavorites else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_unsupported"))
        }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }

        _ = try await performRequest(
            path: "/Users/\(userID)/FavoriteItems/\(itemID)",
            method: isFavorite ? "POST" : "DELETE",
            retriesIdempotentMutationAfterAuthentication: true
        )

        let refreshed = try await fetchEmbyFavoriteSnapshot()
        guard refreshed.itemIDs.contains(itemID) == isFavorite else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_refresh_mismatch"))
        }
        return refreshed
    }

    // MARK: - Album / artist favorites

    func fetchServerCollectionFavorites() async throws -> [ServerCollectionFavorite] {
        guard supportsUserFavorites else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_unsupported"))
        }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }
        let albums = try await fetchAllJellyfinOrEmbyItems(
            path: "/Users/\(userID)/Items",
            baseQueryItems: [
                URLQueryItem(name: "Filters", value: "IsFavorite"),
                URLQueryItem(name: "IncludeItemTypes", value: "MusicAlbum"),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "EnableUserData", value: "true"),
                URLQueryItem(name: "EnableImages", value: "false")
            ],
            maximumCount: Self.maximumPlaylistCount,
            deduplicatesItems: true
        )
        // 艺人不挂在资料库目录下，走 /Artists；Emby 认 Filters，Jellyfin 认 IsFavorite，两个都带。
        let artists = try await fetchAllJellyfinOrEmbyItems(
            path: "/Artists",
            baseQueryItems: [
                URLQueryItem(name: "UserId", value: userID),
                URLQueryItem(name: "Filters", value: "IsFavorite"),
                URLQueryItem(name: "IsFavorite", value: "true"),
                URLQueryItem(name: "EnableUserData", value: "true"),
                URLQueryItem(name: "EnableImages", value: "false")
            ],
            maximumCount: Self.maximumPlaylistCount,
            deduplicatesItems: true
        )
        // 只认条目自己标着收藏的：服务端不认这个过滤时会把整库艺人都回来，那不能当成全都喜欢。
        let favoriteAlbums = albums.items.compactMap { item -> ServerCollectionFavorite? in
            let title = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard item.userData?.isFavorite == true, !title.isEmpty else { return nil }
            let artist = item.albumArtist ?? item.albumArtists?.first?.name ?? ""
            return ServerCollectionFavorite(
                kind: .album,
                itemID: item.id,
                albumTitle: title,
                artistName: artist.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        let favoriteArtists = artists.items.compactMap { item -> ServerCollectionFavorite? in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard item.userData?.isFavorite == true, !name.isEmpty else { return nil }
            return ServerCollectionFavorite(kind: .artist, itemID: item.id, albumTitle: "", artistName: name)
        }
        let ignored = albums.items.count + artists.items.count - favoriteAlbums.count - favoriteArtists.count
        if ignored > 0 {
            plog("💗 \(kind) collection favorites ignored \(ignored) item(s) not marked favourite")
        }
        return favoriteAlbums + favoriteArtists
    }

    func serverCollectionMembership(songItemID: String) async throws -> ServerCollectionMembership {
        guard supportsUserFavorites else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_unsupported"))
        }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(path: "/Users/\(userID)/Items/\(songItemID)")
        let item = try decoder.decode(AudioItem.self, from: data)
        var artists: [ServerArtistReference] = []
        var seen = Set<String>()
        for pair in (item.albumArtists ?? []) + (item.artistItems ?? []) {
            guard let id = pair.id, !id.isEmpty, seen.insert(id).inserted else { continue }
            artists.append(ServerArtistReference(id: id, name: pair.name))
        }
        return ServerCollectionMembership(albumID: item.albumId, artists: artists)
    }

    func setServerCollectionFavorite(kind: LibraryFavoriteKind, itemID: String, isFavorite: Bool) async throws {
        guard supportsUserFavorites else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_unsupported"))
        }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }
        _ = try await performRequest(
            path: "/Users/\(userID)/FavoriteItems/\(itemID)",
            method: isFavorite ? "POST" : "DELETE",
            retriesIdempotentMutationAfterAuthentication: true
        )
    }

    func fetchServerRadioStations() async throws -> ServerRadioStationSnapshot? {
        guard kind != .plex else { return nil }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }

        let response = try await fetchAllJellyfinOrEmbyItems(
            path: "/LiveTv/Channels",
            baseQueryItems: [
                URLQueryItem(name: "UserId", value: userID),
                URLQueryItem(name: "Type", value: "Radio"),
                URLQueryItem(name: "EnableImages", value: "true")
            ],
            maximumCount: Self.maximumPlaylistCount,
            deduplicatesItems: true
        )
        let stations = response.items.compactMap { item -> ServerRadioStation? in
            if let channelType = item.channelType,
               channelType.caseInsensitiveCompare("Radio") != .orderedSame {
                return nil
            }
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return ServerRadioStation(
                id: item.id,
                name: name.isEmpty ? item.id : name,
                coverArtReference: playlistCoverArtReference(for: item),
                sourcePlaybackPath: ServerRadioStationIdentity.mediaServerPlaybackPath(
                    serverStationID: item.id
                ),
                streamFormat: .mp3
            )
        }
        return ServerRadioStationSnapshot(stations: stations)
    }

    func resolveServerRadioStream(stationID: String, forceRefresh: Bool) async throws -> URL {
        guard kind != .plex else {
            throw SourceError.connectionFailed("Plex server radio is unavailable")
        }
        if forceRefresh {
            loginTask?.cancel()
            loginTask = nil
            discardRejectedSession()
        }
        try await connect()
        return try radioPlaybackURL(for: stationID)
    }

    nonisolated func serverSongID(for path: String) -> String? {
        let lastComponent = (path as NSString).lastPathComponent
        guard !lastComponent.isEmpty else { return nil }
        return (lastComponent as NSString).deletingPathExtension
    }

    /// Jellyfin / Emby 原生即时混音 (`/Items/{id}/InstantMix`)。
    func fetchSimilarSongIDs(for path: String, limit: Int) async throws -> [String] {
        guard kind != .plex,
              let seedID = itemID(from: path), !seedID.isEmpty,
              limit > 0 else { return [] }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }
        let clampedLimit = max(1, min(limit, 100))
        let data = try await performRequest(
            path: "/Items/\(seedID)/InstantMix",
            queryItems: [
                URLQueryItem(name: "UserId", value: userID),
                URLQueryItem(name: "Limit", value: String(clampedLimit)),
            ]
        )
        let page = try decoder.decode(MediaServerItemPage<AudioItem>.self, from: data)
        var seen: Set<String> = [seedID]
        return page.items.map(\.id).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func fetchJellyfinOrEmbyPlaylists(
        progress: ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        guard let userID else { throw SourceError.authenticationFailed }

        // 歌单列表与明细只读镜像要用的几个字段, 每条只要求有 Id: 一条缺名字、
        // 字段写法不同的记录不能让整个账户的歌单都同步不过来。
        let summaryResponse = try await fetchAllJellyfinOrEmbyPages(
            path: "/Users/\(userID)/Items",
            baseQueryItems: [
                URLQueryItem(name: "IncludeItemTypes", value: "Playlist"),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "Fields", value: "ImageTags,Overview")
            ],
            maximumCount: Self.maximumPlaylistCount,
            deduplicatesItems: true,
            as: MediaServerPlaylistEntry.self
        )
        guard summaryResponse.items.isEmpty == false else {
            return ServerPlaylistSnapshot(playlists: [])
        }
        let summaries = summaryResponse.items.compactMap { entry in entry.id.map { (id: $0, entry: entry) } }
        let unreadableSummaryCount = summaryResponse.items.count - summaries.count

        var result: [ServerPlaylist] = []
        var failedPlaylistIDs = Set<String>()
        result.reserveCapacity(summaries.count)

        for summary in summaries {
            try Task.checkCancellation()
            let name = summary.entry.displayName ?? summary.id
            do {
                let itemsResponse = try await fetchAllJellyfinOrEmbyPages(
                    path: "/Playlists/\(summary.id)/Items",
                    baseQueryItems: [URLQueryItem(name: "UserId", value: userID)],
                    maximumCount: Self.maximumCatalogTracks,
                    deduplicatesItems: false,
                    as: MediaServerPlaylistEntry.self
                )
                let trackIDs = itemsResponse.items.compactMap(\.id)
                if trackIDs.count < itemsResponse.items.count {
                    plog("⚠️ \(kind == .jellyfin ? "Jellyfin" : "Emby") playlist '\(name)' skipped \(itemsResponse.items.count - trackIDs.count) unreadable item(s)")
                }
                let playlist = ServerPlaylist(
                    id: summary.id,
                    name: name,
                    coverArtReference: playlistCoverArtReference(for: summary.entry, id: summary.id),
                    trackIDs: trackIDs,
                    tracks: itemsResponse.items.compactMap(\.playlistTrack),
                    reportedTrackCount: itemsResponse.totalCount,
                    descriptionText: summary.entry.overview ?? ""
                )
                result.append(playlist)
                await progress(playlist)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                plog("⚠️ \(kind == .jellyfin ? "Jellyfin" : "Emby") playlist '\(name)' items fetch failed: \(error.localizedDescription)")
                failedPlaylistIDs.insert(summary.id)
            }
        }
        if unreadableSummaryCount > 0 {
            plog("⚠️ \(kind == .jellyfin ? "Jellyfin" : "Emby") playlist list has \(unreadableSummaryCount) unreadable entr(ies); keeping mirrors not seen this round")
        }
        return ServerPlaylistSnapshot(
            playlists: result,
            failedPlaylistIDs: failedPlaylistIDs,
            isIndexComplete: unreadableSummaryCount == 0
        )
    }

    /// 往 Emby / Jellyfin 歌单里追加(`POST /Playlists/{id}/Items`), Plex 见 `appendToPlexPlaylist`。
    /// 服务端不保证去重, 所以先读一次明细只追加还不在里面的; 追加完再读一次, 每首都在才算成功。
    func appendToServerPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        try await connect()
        guard !id.isEmpty, !id.contains("/") else { throw ServerPlaylistAppendError.readOnly }
        if kind == .plex {
            return try await appendToPlexPlaylist(id: id, itemIDs: itemIDs)
        }
        guard let userID else { throw SourceError.authenticationFailed }
        let current = try await jellyfinOrEmbyPlaylistDetail(id: id, userID: userID)
        var seen = Set(current.trackIDs)
        let missing = itemIDs.filter { seen.insert($0).inserted }
        guard !missing.isEmpty else { return current }

        // Ids 逗号分隔放在查询串里, 一次一百首, 免得 URL 超出服务器 / 反代的长度上限。
        var offset = 0
        while offset < missing.count {
            try Task.checkCancellation()
            let chunk = missing[offset..<min(offset + 100, missing.count)]
            do {
                _ = try await performRequest(
                    path: "/Playlists/\(id)/Items",
                    method: "POST",
                    queryItems: [
                        URLQueryItem(name: "Ids", value: chunk.joined(separator: ",")),
                        URLQueryItem(name: "UserId", value: userID)
                    ]
                )
            } catch SourceError.authenticationFailed {
                // 同一个会话刚读过这张歌单, 这时的 401/403 是当前账户不能改它(别人的歌单)。
                throw ServerPlaylistAppendError.readOnly
            }
            offset += chunk.count
        }

        let refreshed = try await jellyfinOrEmbyPlaylistDetail(id: id, userID: userID)
        let refreshedIDs = Set(refreshed.trackIDs)
        guard missing.allSatisfy(refreshedIDs.contains) else {
            throw ServerPlaylistAppendError.notConfirmed
        }
        return refreshed
    }

    /// Emby / Jellyfin 新建空歌单: `POST /Playlists?Name=&UserId=&MediaType=Audio`, 回 `{"Id": …}`。
    /// Jellyfin 10.9 起更推荐 JSON 请求体, 但查询串仍然收; Emby 只认查询串。Plex 新建必须
    /// 带上至少一首歌的 uri, 不走这里。
    func createServerPlaylist(named name: String) async throws -> ServerPlaylist {
        guard kind != .plex else { throw ServerPlaylistAppendError.creationUnsupported }
        try await connect()
        guard let userID else { throw SourceError.authenticationFailed }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SourceError.connectionFailed("Playlist name is empty") }
        let data: Data
        do {
            data = try await performRequest(
                path: "/Playlists",
                method: "POST",
                queryItems: [
                    URLQueryItem(name: "Name", value: trimmed),
                    URLQueryItem(name: "UserId", value: userID),
                    URLQueryItem(name: "MediaType", value: "Audio")
                ]
            )
        } catch SourceError.authenticationFailed {
            // 刚连上的会话被拒, 是当前账户没有建歌单的权限。
            throw ServerPlaylistAppendError.readOnly
        }
        let created = try decoder.decode(MediaServerPlaylistEntry.self, from: data)
        guard let id = created.id, !id.isEmpty, !id.contains("/") else {
            throw ServerPlaylistAppendError.notConfirmed
        }
        return try await jellyfinOrEmbyPlaylistDetail(id: id, userID: userID)
    }

    /// 一张 Emby / Jellyfin 歌单的名字、封面与曲目, 加歌前后各读一次; 刷新镜像时名字和封面
    /// 跟着一起写回, 不能留空。
    private func jellyfinOrEmbyPlaylistDetail(id: String, userID: String) async throws -> ServerPlaylist {
        let summaryData = try await performRequest(path: "/Users/\(userID)/Items/\(id)")
        let summary = try decoder.decode(MediaServerPlaylistEntry.self, from: summaryData)
        let response = try await fetchAllJellyfinOrEmbyPages(
            path: "/Playlists/\(id)/Items",
            baseQueryItems: [URLQueryItem(name: "UserId", value: userID)],
            maximumCount: Self.maximumCatalogTracks,
            deduplicatesItems: false,
            as: MediaServerPlaylistEntry.self
        )
        return ServerPlaylist(
            id: id,
            name: summary.displayName ?? "",
            coverArtReference: playlistCoverArtReference(for: summary, id: id),
            trackIDs: response.items.compactMap(\.id),
            tracks: response.items.compactMap(\.playlistTrack),
            reportedTrackCount: response.totalCount,
            descriptionText: summary.overview ?? ""
        )
    }

    /// Plex 加歌是 `PUT /playlists/{id}/items?uri=server://<机器 id>/com.plexapp.plugins.library/library/metadata/<ratingKey,…>`;
    /// 智能歌单不能加。
    private func appendToPlexPlaylist(id: String, itemIDs: [String]) async throws -> ServerPlaylist {
        guard let machineIdentifier = plexMachineIdentifier, !machineIdentifier.isEmpty else {
            throw SourceError.connectionFailed("Plex server identity unavailable")
        }
        let current = try await plexPlaylistDetail(id: id)
        guard !current.isSmartPlaylist else { throw ServerPlaylistAppendError.readOnly }
        var seen = Set(current.trackIDs)
        let missing = itemIDs.filter { !$0.contains(",") && seen.insert($0).inserted }
        guard !missing.isEmpty else { return current }

        var offset = 0
        while offset < missing.count {
            try Task.checkCancellation()
            let chunk = missing[offset..<min(offset + 100, missing.count)]
            let uri = "server://\(machineIdentifier)/com.plexapp.plugins.library/library/metadata/"
                + chunk.joined(separator: ",")
            do {
                _ = try await performRequest(
                    path: "/playlists/\(id)/items",
                    method: "PUT",
                    queryItems: [URLQueryItem(name: "uri", value: uri)]
                )
            } catch SourceError.authenticationFailed {
                throw ServerPlaylistAppendError.readOnly
            }
            offset += chunk.count
        }

        let refreshed = try await plexPlaylistDetail(id: id)
        let refreshedIDs = Set(refreshed.trackIDs)
        guard missing.allSatisfy(refreshedIDs.contains) else {
            throw ServerPlaylistAppendError.notConfirmed
        }
        return refreshed
    }

    private func plexPlaylistDetail(id: String) async throws -> ServerPlaylist {
        let summaryData = try await performRequest(path: "/playlists/\(id)")
        guard let summary = try decoder.decode(PlexPlaylistResponse.self, from: summaryData)
            .mediaContainer.playlists.first else {
            throw SourceError.connectionFailed("Plex playlist not found")
        }
        let items = try await fetchAllPlexPlaylistItems(playlistID: id)
        return ServerPlaylist(
            id: id,
            name: summary.displayTitle ?? "",
            coverArtReference: playlistCoverArtReference(for: summary),
            trackIDs: items.items.compactMap(\.ratingKey),
            tracks: items.items.compactMap(\.playlistTrack),
            reportedTrackCount: items.totalCount,
            isReadOnly: summary.isSmart,
            isSmartPlaylist: summary.isSmart,
            descriptionText: summary.summary ?? ""
        )
    }

    private func fetchEmbyFavoriteSnapshot() async throws -> ServerFavoriteSnapshot {
        guard let userID else { throw SourceError.authenticationFailed }
        // 只要 Id，逐条读：一首收藏的别的字段写怪了不该让整份收藏读不出来。不记收藏时间，按入库先后、早的在前（`ServerFavoriteOrderPolicy`）。
        let response = try await fetchAllJellyfinOrEmbyPages(
            path: "/Users/\(userID)/Items",
            baseQueryItems: [
                URLQueryItem(name: "Filters", value: "IsFavorite"),
                URLQueryItem(name: "IncludeItemTypes", value: "Audio"),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "EnableUserData", value: "true"),
                URLQueryItem(name: "SortBy", value: "DateCreated,SortName"),
                URLQueryItem(name: "SortOrder", value: "Ascending")
            ],
            maximumCount: Self.maximumCatalogTracks,
            deduplicatesItems: false,
            as: MediaServerPlaylistEntry.self
        )
        var seen = Set<String>()
        let itemIDs = response.items.compactMap(\.id).filter { seen.insert($0).inserted }
        let unreadable = response.items.filter { $0.id == nil }.count
        if unreadable > 0 {
            plog("⚠️ \(kind == .jellyfin ? "Jellyfin" : "Emby") favorites skipped \(unreadable) unreadable item(s)")
        }
        return ServerFavoriteSnapshot(itemIDs: itemIDs, isComplete: unreadable == 0)
    }

    /// Plex 没有布尔型的「收藏」,曲目上只有 0–10 的 `userRating`;Plex 自家客户端
    /// 的「喜欢」就是把它设成 10,取消则写 -1。这里沿用同一约定,读取时把评分
    /// 达到 `plexFavoriteRatingThreshold` 的曲目当作已收藏,于是在 Plex 网页端
    /// 点的赞在 Primuse 里也认。
    private static let plexFavoriteRating = 10
    private static let plexFavoriteClearedRating = -1
    private static let plexFavoriteRatingThreshold = 8

    private func plexMusicSectionIDs() async throws -> [String] {
        try await fetchLibraries()
            .filter { ($0.collectionType ?? "").lowercased() == "artist" }
            .map(\.id)
    }

    private func fetchPlexFavoriteSnapshot() async throws -> ServerFavoriteSnapshot {
        var entries: [ServerFavoriteOrderPolicy.Entry] = []
        var seen = Set<String>()
        var unreadable = 0
        for sectionID in try await plexMusicSectionIDs() {
            var startIndex = 0
            var expectedTotal: Int?
            while true {
                try Task.checkCancellation()
                let data = try await performRequest(
                    path: "/library/sections/\(sectionID)/all",
                    queryItems: [
                        URLQueryItem(name: "type", value: "10"),
                        // Plex 的过滤运算符写在参数名里:`userRating>>=8` 即「不小于 8」。
                        URLQueryItem(
                            name: "userRating>>",
                            value: String(Self.plexFavoriteRatingThreshold)
                        ),
                        URLQueryItem(name: "X-Plex-Container-Start", value: String(startIndex)),
                        URLQueryItem(
                            name: "X-Plex-Container-Size",
                            value: String(Self.playlistPageSize)
                        ),
                    ]
                )
                let page = try decoder.decode(PlexFavoriteTrackResponse.self, from: data)
                try Self.validatePlaylistPageTotal(
                    page.totalCount,
                    expectedTotal: &expectedTotal,
                    maximumCount: Self.maximumCatalogTracks
                )
                let items = page.items
                if items.isEmpty {
                    if let expectedTotal, startIndex < expectedTotal {
                        throw SourceError.connectionFailed(PMString("error.catalog.pageEndedEarly"))
                    }
                    break
                }
                for item in items {
                    guard let ratingKey = item.ratingKey else {
                        unreadable += 1
                        continue
                    }
                    if seen.insert(ratingKey).inserted { entries.append(item.entry(id: ratingKey)) }
                }
                startIndex += items.count
                if let expectedTotal, startIndex >= expectedTotal { break }
                if items.count < Self.playlistPageSize { break }
            }
        }
        if unreadable > 0 { plog("⚠️ Plex favorites skipped \(unreadable) unreadable item(s)") }
        return ServerFavoriteSnapshot(itemIDs: ServerFavoriteOrderPolicy.oldestFirst(entries), isComplete: unreadable == 0)
    }

    private func setPlexFavorite(
        itemID: String,
        isFavorite: Bool
    ) async throws -> ServerFavoriteSnapshot {
        _ = try await performRequest(
            path: "/:/rate",
            method: "PUT",
            queryItems: [
                URLQueryItem(name: "key", value: itemID),
                URLQueryItem(name: "identifier", value: "com.plexapp.plugins.library"),
                URLQueryItem(
                    name: "rating",
                    value: String(isFavorite ? Self.plexFavoriteRating : Self.plexFavoriteClearedRating)
                ),
            ],
            retriesIdempotentMutationAfterAuthentication: true
        )
        let refreshed = try await fetchPlexFavoriteSnapshot()
        guard refreshed.itemIDs.contains(itemID) == isFavorite else {
            throw SourceError.connectionFailed(String(localized: "server_favorite_refresh_mismatch"))
        }
        return refreshed
    }

    private func fetchPlexPlaylists(
        progress: ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        let summaries = try await fetchAllPlexPlaylistSummaries()
        // 读不出 ratingKey 或类型的那条不知道是不是音乐歌单, 不能据此删任何镜像。
        let unreadableSummaryCount = summaries.filter { $0.ratingKey == nil || $0.playlistType == nil }.count
        let audioPlaylists = summaries.compactMap { summary -> (id: String, summary: PlexPlaylistSummary)? in
            guard summary.playlistType == "audio", let id = summary.ratingKey else { return nil }
            return (id, summary)
        }
        guard audioPlaylists.isEmpty == false else {
            return ServerPlaylistSnapshot(playlists: [], isIndexComplete: unreadableSummaryCount == 0)
        }

        var result: [ServerPlaylist] = []
        var failedPlaylistIDs = Set<String>()
        result.reserveCapacity(audioPlaylists.count)

        for (id, summary) in audioPlaylists {
            try Task.checkCancellation()
            let name = summary.displayTitle ?? id
            do {
                let itemsResponse = try await fetchAllPlexPlaylistItems(playlistID: id)
                let trackIDs = itemsResponse.items.compactMap(\.ratingKey)
                if trackIDs.count < itemsResponse.items.count {
                    plog("⚠️ Plex playlist '\(name)' skipped \(itemsResponse.items.count - trackIDs.count) unreadable item(s)")
                }
                // 自报数量只认翻页时核对过的 totalSize; 列表里的 leafCount 会把这个
                // 用户看不到的条目也算进去, 不代表明细该有多少条。
                let playlist = ServerPlaylist(
                    id: id,
                    name: name,
                    coverArtReference: playlistCoverArtReference(for: summary),
                    trackIDs: trackIDs,
                    tracks: itemsResponse.items.compactMap(\.playlistTrack),
                    reportedTrackCount: itemsResponse.totalCount,
                    isReadOnly: summary.isSmart,
                    isSmartPlaylist: summary.isSmart,
                    descriptionText: summary.summary ?? ""
                )
                result.append(playlist)
                await progress(playlist)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                plog("⚠️ Plex playlist '\(name)' items fetch failed: \(error.localizedDescription)")
                failedPlaylistIDs.insert(id)
            }
        }
        if unreadableSummaryCount > 0 {
            plog("⚠️ Plex playlist list has \(unreadableSummaryCount) unreadable entr(ies); keeping mirrors not seen this round")
        }
        return ServerPlaylistSnapshot(
            playlists: result,
            failedPlaylistIDs: failedPlaylistIDs,
            isIndexComplete: unreadableSummaryCount == 0
        )
    }

    /// Jellyfin / Emby 的 Items API 会按服务器默认上限截断；歌单列表和每份歌单
    /// 明细都必须显式翻页。列表级失败向上抛出，明细级失败由调用方记录失败 ID。
    private func fetchAllJellyfinOrEmbyItems(
        path: String,
        baseQueryItems: [URLQueryItem],
        maximumCount: Int,
        deduplicatesItems: Bool
    ) async throws -> (items: [AudioItem], totalCount: Int?) {
        try await fetchAllJellyfinOrEmbyPages(
            path: path,
            baseQueryItems: baseQueryItems,
            maximumCount: maximumCount,
            deduplicatesItems: deduplicatesItems,
            as: AudioItem.self
        )
    }

    private func fetchAllJellyfinOrEmbyPages<Item: MediaServerPagedItem>(
        path: String,
        baseQueryItems: [URLQueryItem],
        maximumCount: Int,
        deduplicatesItems: Bool,
        as itemType: Item.Type
    ) async throws -> (items: [Item], totalCount: Int?) {
        var startIndex = 0
        var expectedTotal: Int?
        var seenPages = Set<String>()
        var seenItemIDs = Set<String>()
        var result: [Item] = []

        while true {
            try Task.checkCancellation()
            let data = try await performRequest(
                path: path,
                queryItems: baseQueryItems + [
                    URLQueryItem(name: "StartIndex", value: String(startIndex)),
                    URLQueryItem(name: "Limit", value: String(Self.playlistPageSize))
                ]
            )
            let page = try decoder.decode(MediaServerItemPage<Item>.self, from: data)
            if let total = page.totalRecordCount {
                guard total >= 0, total <= maximumCount else {
                    throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
                }
                if let expectedTotal, expectedTotal != total {
                    throw SourceError.connectionFailed(PMString("error.catalog.totalChanged"))
                }
                expectedTotal = total
            }
            if page.items.isEmpty {
                if let expectedTotal, startIndex < expectedTotal {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageEndedEarly"))
                }
                break
            }
            guard page.items.count <= Self.playlistPageSize else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
            }
            let pageIDs = page.items.map(\.pagingID)
            guard seenPages.insert(Self.catalogPageSignature(pageIDs)).inserted else {
                throw SourceError.connectionFailed(PMString("error.catalog.duplicateItem"))
            }
            if deduplicatesItems {
                for item in page.items where seenItemIDs.insert(item.pagingID).inserted {
                    guard seenItemIDs.count <= maximumCount else {
                        throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                    }
                    result.append(item)
                }
            } else {
                guard result.count + page.items.count <= maximumCount else {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                }
                result.append(contentsOf: page.items)
            }

            startIndex += page.items.count
            guard startIndex <= maximumCount else {
                throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
            }
            if let expectedTotal {
                guard startIndex <= expectedTotal else {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageExceedsTotal"))
                }
                if startIndex == expectedTotal { break }
            }
        }

        return (result, expectedTotal)
    }

    private func fetchAllPlexPlaylistSummaries() async throws -> [PlexPlaylistSummary] {
        var startIndex = 0
        var expectedTotal: Int?
        var seenPages = Set<String>()
        var seenItemIDs = Set<String>()
        var result: [PlexPlaylistSummary] = []

        while true {
            try Task.checkCancellation()
            let data = try await performRequest(
                path: "/playlists",
                queryItems: [
                    URLQueryItem(name: "X-Plex-Container-Start", value: String(startIndex)),
                    URLQueryItem(name: "X-Plex-Container-Size", value: String(Self.playlistPageSize))
                ]
            )
            let page = try decoder.decode(PlexPlaylistResponse.self, from: data).mediaContainer
            try Self.validatePlaylistPageTotal(
                page.totalSize,
                expectedTotal: &expectedTotal,
                maximumCount: Self.maximumPlaylistCount
            )
            if let size = page.size, size != page.playlists.count {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
            }
            if page.playlists.isEmpty {
                if let expectedTotal, startIndex < expectedTotal {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageEndedEarly"))
                }
                break
            }
            guard page.playlists.count <= Self.playlistPageSize else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
            }
            let pageIDs = page.playlists.map { $0.ratingKey ?? "" }
            guard seenPages.insert(Self.catalogPageSignature(pageIDs)).inserted else {
                throw SourceError.connectionFailed(PMString("error.catalog.duplicateItem"))
            }
            for item in page.playlists where seenItemIDs.insert(item.ratingKey ?? "").inserted {
                guard seenItemIDs.count <= Self.maximumPlaylistCount else {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                }
                result.append(item)
            }

            startIndex += page.playlists.count
            guard startIndex <= Self.maximumPlaylistCount else {
                throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
            }
            if let expectedTotal {
                guard startIndex <= expectedTotal else {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageExceedsTotal"))
                }
                if startIndex == expectedTotal { break }
            }
        }
        return result
    }

    private func fetchAllPlexPlaylistItems(
        playlistID: String
    ) async throws -> (items: [PlexPlaylistTrack], totalCount: Int?) {
        var startIndex = 0
        var expectedTotal: Int?
        var seenPages = Set<String>()
        var result: [PlexPlaylistTrack] = []

        while true {
            try Task.checkCancellation()
            let data = try await performRequest(
                path: "/playlists/\(playlistID)/items",
                queryItems: [
                    URLQueryItem(name: "X-Plex-Container-Start", value: String(startIndex)),
                    URLQueryItem(name: "X-Plex-Container-Size", value: String(Self.playlistPageSize))
                ]
            )
            let page = try decoder.decode(PlexPlaylistItemsResponse.self, from: data).mediaContainer
            try Self.validatePlaylistPageTotal(
                page.totalSize,
                expectedTotal: &expectedTotal,
                maximumCount: Self.maximumCatalogTracks
            )
            if let size = page.size, size != page.tracks.count {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
            }
            if page.tracks.isEmpty {
                if let expectedTotal, startIndex < expectedTotal {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageEndedEarly"))
                }
                break
            }
            guard page.tracks.count <= Self.playlistPageSize else {
                throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
            }
            let pageIDs = page.tracks.map { $0.ratingKey ?? "" }
            guard seenPages.insert(Self.catalogPageSignature(pageIDs)).inserted else {
                throw SourceError.connectionFailed(PMString("error.catalog.duplicateItem"))
            }
            guard result.count + page.tracks.count <= Self.maximumCatalogTracks else {
                throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
            }
            result.append(contentsOf: page.tracks)

            startIndex += page.tracks.count
            guard startIndex <= Self.maximumCatalogTracks else {
                throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
            }
            if let expectedTotal {
                guard startIndex <= expectedTotal else {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageExceedsTotal"))
                }
                if startIndex == expectedTotal { break }
            }
        }
        return (result, expectedTotal)
    }

    private static func validatePlaylistPageTotal(
        _ total: Int?,
        expectedTotal: inout Int?,
        maximumCount: Int
    ) throws {
        guard let total else { return }
        guard total >= 0, total <= maximumCount else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidTotal"))
        }
        if let expectedTotal, expectedTotal != total {
            throw SourceError.connectionFailed(PMString("error.catalog.totalChanged"))
        }
        expectedTotal = total
    }

    private func fetchLibraries() async throws -> [Library] {
        let libraries = try await loadLibraries()
        for library in libraries {
            libraryKindsByID[library.id] = library.contentKind
        }
        return libraries
    }

    /// Jellyfin 书籍库 / Emby 有声书库里的有声书是 `AudioBook` 类型,要连 `Audio` 一起问。
    private func includeItemTypes(forParentID parentID: String) -> String {
        libraryKindsByID[parentID] == .audiobooks ? "Audio,AudioBook" : "Audio"
    }

    private func loadLibraries() async throws -> [Library] {
        if kind == .plex {
            let data = try await performRequest(path: "/library/sections")
            let response = try decoder.decode(PlexLibraryResponse.self, from: data)
            return response.mediaContainer.directories.map {
                Library(
                    id: $0.key,
                    name: $0.title,
                    collectionType: $0.type,
                    childCount: nil,
                    locations: $0.locations.map(\.path)
                )
            }
        }

        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(path: "/Users/\(userID)/Views")
        let response = try decoder.decode(LibraryResponse.self, from: data)
        let declaredLocations = (try? await fetchDeclaredLibraryLocations()) ?? [:]
        return response.items.map { library in
            Library(
                id: library.id,
                name: library.name,
                collectionType: library.collectionType,
                childCount: library.childCount,
                locations: declaredLocations[library.id] ?? library.locations
            )
        }
    }

    private func fetchDeclaredLibraryLocations() async throws -> [String: [String]] {
        let path = kind == .emby
            ? "/Library/VirtualFolders/Query"
            : "/Library/VirtualFolders"
        let data = try await performRequest(path: path)
        let response = try decoder.decode(MediaServerVirtualFolderResponse.self, from: data)
        return Dictionary(
            response.items.compactMap { folder in
                guard let itemID = folder.itemID, !itemID.isEmpty else { return nil }
                let locations = folder.locations.filter {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return locations.isEmpty ? nil : (itemID, locations)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    static let catalogItemFields = [
        "Album",
        "AlbumArtist",
        "AlbumArtists",
        "AlbumId",
        "AlbumPrimaryImageTag",
        "ArtistItems",
        "Artists",
        "DateCreated",
        "DateLastSaved",
        "Genres",
        "IndexNumber",
        "MediaSources",
        "MediaStreams",
        "ParentIndexNumber",
        "ParentId",
        "Path",
        "ProductionYear",
        "UserData"
    ].joined(separator: ",")

    /// Jellyfin and Emby read date filters as ISO-8601. Fractional seconds are
    /// left out: every build accepts the plain internet date-time form.
    private static func serverTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// Full rows for a bounded set of ids, used only for the stragglers an
    /// incremental pass found in the id listing but not in the change feed.
    private func fetchAudioItems(
        parentID: String,
        itemIDs: [String]
    ) async throws -> [AudioItem] {
        guard !itemIDs.isEmpty else { return [] }
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(
            path: "/Users/\(userID)/Items",
            queryItems: [
                URLQueryItem(name: "ParentId", value: parentID),
                URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes(forParentID: parentID)),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "Ids", value: itemIDs.joined(separator: ",")),
                URLQueryItem(name: "Fields", value: Self.catalogItemFields),
                URLQueryItem(name: "EnableUserData", value: "true"),
                URLQueryItem(name: "Limit", value: String(itemIDs.count))
            ]
        )
        return try decoder.decode(ItemResponse.self, from: data).items
    }

    private func fetchAudioItems(
        parentID: String,
        startIndex: Int,
        limit: Int
    ) async throws -> ItemResponse {
        guard let userID else { throw SourceError.authenticationFailed }

        let fields = Self.catalogItemFields

        let data = try await performRequest(
            path: "/Users/\(userID)/Items",
            queryItems: [
                URLQueryItem(name: "ParentId", value: parentID),
                URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes(forParentID: parentID)),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "SortBy", value: "SortName"),
                URLQueryItem(name: "SortOrder", value: "Ascending"),
                URLQueryItem(name: "Fields", value: fields),
                URLQueryItem(name: "EnableUserData", value: "true"),
                URLQueryItem(name: "StartIndex", value: String(startIndex)),
                URLQueryItem(name: "Limit", value: String(limit))
            ]
        )

        return try decoder.decode(ItemResponse.self, from: data)
    }

    private func fetchCurrentUserID() async throws -> String {
        let generation = transportGeneration
        if let userID {
            return userID
        }

        do {
            let data = try await performRequest(path: "/Users/Me")
            let user = try decoder.decode(User.self, from: data)
            userID = user.id
            return user.id
        } catch {
            try checkTransportGeneration(generation)
            let data = try await performRequest(path: "/Users")
            let users = try decoder.decode([User].self, from: data)
            guard let firstUser = users.first else {
                throw SourceError.authenticationFailed
            }
            userID = firstUser.id
            return firstUser.id
        }
    }

    private func performRequest(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String = "application/json",
        accept: String = "application/json",
        requiresAuth: Bool = true,
        allowPasswordReauthentication: Bool = true,
        retriesIdempotentMutationAfterAuthentication: Bool = false,
        maximumResponseBytes: Int = PlainHTTPClient.defaultMaxBytes
    ) async throws -> Data {
        // Plex mutations also use GET (/:/rate, /:/scrobble). Only known read
        // requests excluding that mutation namespace opt into replay.
        let isRead = method == "GET" && !path.hasPrefix("/:")
        guard isRead else {
            return try await performUnscheduledRequest(path: path, method: method, queryItems: queryItems,
                body: body, contentType: contentType, accept: accept, requiresAuth: requiresAuth,
                allowPasswordReauthentication: allowPasswordReauthentication,
                retriesIdempotentMutationAfterAuthentication: retriesIdempotentMutationAfterAuthentication,
                maximumResponseBytes: maximumResponseBytes)
        }
        let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "media:" + username + ":" + authType.rawValue)
        let recovery = MediaRequestRecovery()
        do {
            return try await executor.execute(replay: .idempotent, recover: { error in
                guard requiresAuth, allowPasswordReauthentication,
                      let failure = error as? HTTPResponseFailure, [401, 403].contains(failure.statusCode),
                      failure.retryAfter == nil, !failure.isRateLimited,
                      await recovery.claim() else { return false }
                return try await self.recoverReadAuthentication()
            }, operation: {
                try await self.performUnscheduledRequest(path: path, method: method, queryItems: queryItems,
                    body: body, contentType: contentType, accept: accept, requiresAuth: requiresAuth,
                    allowPasswordReauthentication: false,
                    maximumResponseBytes: maximumResponseBytes, preservesHTTPFailure: true)
            })
        } catch let failure as HTTPResponseFailure where [401, 403].contains(failure.statusCode)
            && failure.retryAfter == nil && !failure.isRateLimited {
            throw SourceError.authenticationFailed
        }
    }

    private func recoverReadAuthentication() async throws -> Bool {
        guard kind != .plex, authType != .apiKey else { return false }
        discardRejectedSession()
        let race = CancellableResultRace<Void>()
        Task {
            do { try await self.connect(); race.resolve(.success(())) }
            catch { race.resolve(.failure(error)) }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { race.install($0) }
        } onCancel: { race.cancel() }
        return true
    }

    private func performUnscheduledRequest(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String = "application/json",
        accept: String = "application/json",
        requiresAuth: Bool = true,
        allowPasswordReauthentication: Bool = true,
        retriesIdempotentMutationAfterAuthentication: Bool = false,
        maximumResponseBytes: Int = PlainHTTPClient.defaultMaxBytes,
        preservesHTTPFailure: Bool = false
    ) async throws -> Data {
        let generation = transportGeneration
        let session = try requireSession(session)
        var request = URLRequest(url: buildURL(path: path, queryItems: queryItems))
        request.httpMethod = method
        request.httpBody = body
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")

        for (header, value) in headers(requiresAuth: requiresAuth) {
            request.setValue(value, forHTTPHeaderField: header)
        }

        let (data, response): (Data, URLResponse)
        if let requestDataLoader {
            (data, response) = try await requestDataLoader(request)
        } else {
            (data, response) = try await TrustedHTTPTransport.data(
                for: request,
                session: session,
                maxBytes: maximumResponseBytes
            )
        }
        try checkTransportGeneration(generation)
        if preservesHTTPFailure, let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                                      retryAfter: HTTPResponseFailure.retryDelay(from: http))
        }
        if requiresAuth,
           (method == "GET" || retriesIdempotentMutationAfterAuthentication),
           allowPasswordReauthentication,
           kind != .plex,
           authType != .apiKey,
           let http = response as? HTTPURLResponse,
           http.statusCode == 401 || http.statusCode == 403 {
            discardRejectedSession()
            try await connect()
            return try await performRequest(
                path: path,
                method: method,
                queryItems: queryItems,
                body: body,
                contentType: contentType,
                accept: accept,
                requiresAuth: requiresAuth,
                allowPasswordReauthentication: false,
                retriesIdempotentMutationAfterAuthentication: false,
                maximumResponseBytes: maximumResponseBytes
            )
        }
        try validate(response)
        guard data.count <= maximumResponseBytes else {
            throw SourceError.connectionFailed("Response exceeds \(maximumResponseBytes) bytes")
        }
        if let http = response as? HTTPURLResponse,
           let dateHeader = http.value(forHTTPHeaderField: "Date") {
            lastServerDateHeader = dateHeader
        }
        return data
    }

    private func requiresConnectorBackedTransport(for url: URL) -> Bool {
        if TrustedHTTPTransport.requiresPlainSocket(for: url) {
            return true
        }
        guard url.scheme?.lowercased() == "https",
              let endpoint = NetworkEndpointIdentity(url: url) else {
            return false
        }
        return SSLTrustStore.isTrustedSync(domain: endpoint.key)
    }

    private func updateJellyfinOrEmbyItem(itemID: String, song: Song, fields: Set<TagMetadataWritebackField>) async throws {
        let itemPath: String
        switch kind {
        case .jellyfin:
            itemPath = "/Items/\(itemID)"
        case .emby:
            guard let userID else { throw SourceError.authenticationFailed }
            itemPath = "/Users/\(userID)/Items/\(itemID)"
        case .plex:
            throw SourceError.connectionFailed("Invalid media-server update route")
        }
        let existingData = try await performRequest(path: itemPath)
        guard var item = try JSONSerialization.jsonObject(with: existingData) as? [String: Any] else {
            throw SourceError.connectionFailed("Invalid item metadata response")
        }

        let artist = normalizedMetadataText(song.artistName)
        let artists = (song.sourceArtistNames ?? artist.map { [$0] } ?? [])
            .compactMap(normalizedMetadataText)
        if fields.contains(.title) { item["Name"] = song.title }
        if fields.contains(.albumArtist) {
            let names = normalizedMetadataText(song.albumArtistName).map { [$0] } ?? []
            item["AlbumArtist"] = names.first ?? ""
            item["AlbumArtists"] = names.map { ["Name": $0] }
        }
        if fields.contains(.artist) {
            item["Artists"] = artists
            item["ArtistItems"] = artists.map { ["Name": $0] }
        }
        if fields.contains(.album) { item["Album"] = normalizedMetadataText(song.albumTitle) ?? "" }
        if fields.contains(.trackNumber) { item["IndexNumber"] = song.trackNumber.map { $0 as Any } ?? NSNull() }
        if fields.contains(.discNumber) { item["ParentIndexNumber"] = song.discNumber.map { $0 as Any } ?? NSNull() }
        if fields.contains(.year) { item["ProductionYear"] = song.year.map { $0 as Any } ?? NSNull() }
        if fields.contains(.genre) { item["Genres"] = Self.serverGenreNames(song.genre) }

        let body = try SafeJSONSerialization.data(withJSONObject: item)
        _ = try await performRequest(path: "/Items/\(itemID)", method: "POST", body: body)
    }

    private func jellyfinOrEmbyReadbackMismatches(
        itemID: String,
        expected: Song,
        fields: Set<TagMetadataWritebackField>
    ) async throws -> Set<TagMetadataWritebackField> {
        var lastMismatch = fields
        for attempt in 0..<2 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(300)) }
            let path: String
            switch kind {
            case .jellyfin:
                path = "/Items/\(itemID)"
            case .emby:
                guard let userID else { throw SourceError.authenticationFailed }
                path = "/Users/\(userID)/Items/\(itemID)"
            case .plex:
                throw SourceError.connectionFailed("Invalid media-server readback route")
            }
            let data = try await performRequest(path: path)
            let item = try decoder.decode(AudioItem.self, from: data)
            lastMismatch = Set(fields.filter {
                !jellyfinOrEmbyItem(item, matches: $0, expected: expected)
            })
            if lastMismatch.isEmpty { return [] }
        }
        return lastMismatch
    }

    private func jellyfinOrEmbyItem(
        _ item: AudioItem,
        matches field: TagMetadataWritebackField,
        expected: Song
    ) -> Bool {
        switch field {
        case .albumArtist:
            let actual = item.albumArtists?.compactMap { normalizedMetadataText($0.name) }
                ?? normalizedMetadataText(item.albumArtist).map { [$0] } ?? []
            return actual == (normalizedMetadataText(expected.albumArtistName).map { [$0] } ?? [])
        case .title:
            return normalizedMetadataText(item.name) == normalizedMetadataText(expected.title)
        case .artist:
            let actualArtists = item.artistItems?.compactMap { normalizedMetadataText($0.name) }
                ?? (item.artists ?? []).compactMap(normalizedMetadataText)
            let expectedArtists = (expected.sourceArtistNames
                ?? normalizedMetadataText(expected.artistName).map { [$0] }
                ?? []).compactMap(normalizedMetadataText)
            return actualArtists == expectedArtists
        case .album:
            return normalizedMetadataText(item.album) == normalizedMetadataText(expected.albumTitle)
        case .genre:
            return normalizedGenreSet(item.genres?.joined(separator: ";"))
                == normalizedGenreSet(expected.genre)
        case .year:
            return item.productionYear == expected.year
        case .trackNumber:
            return item.indexNumber == expected.trackNumber
        case .discNumber:
            return item.parentIndexNumber == expected.discNumber
        case .cover:
            return true
        }
    }

    private func updatePlexMetadata(
        ratingKey: String,
        original: Song,
        updated: Song
    ) async -> [TagMetadataFieldWritebackResult] {
        let changed = TagMetadataWritebackField.changedFields(
            from: original,
            to: updated,
            includesCover: false
        )
        var results: [TagMetadataFieldWritebackResult] = []
        let item: PlexAudioItem
        do {
            if let cached = plexItems[ratingKey] {
                item = cached
            } else {
                item = try await fetchPlexTrack(ratingKey: ratingKey)
            }
        } catch {
            return changed.map {
                TagMetadataFieldWritebackResult(
                    field: $0,
                    disposition: .failed(error.localizedDescription)
                )
            }
        }

        var trackFields: [URLQueryItem] = []
        var trackResultFields: Set<TagMetadataWritebackField> = []
        if original.title != updated.title {
            trackFields += [
                URLQueryItem(name: "title", value: updated.title),
                URLQueryItem(name: "title.locked", value: "1")
            ]
            trackResultFields.insert(.title)
        }
        if original.trackNumber != updated.trackNumber {
            trackFields += [
                URLQueryItem(name: "index", value: updated.trackNumber.map(String.init) ?? ""),
                URLQueryItem(name: "index.locked", value: "1")
            ]
            trackResultFields.insert(.trackNumber)
        }
        if original.discNumber != updated.discNumber {
            trackFields += [
                URLQueryItem(name: "parentIndex", value: updated.discNumber.map(String.init) ?? ""),
                URLQueryItem(name: "parentIndex.locked", value: "1")
            ]
            trackResultFields.insert(.discNumber)
        }
        if !trackFields.isEmpty {
            do {
                _ = try await performRequest(
                    path: "/library/metadata/\(ratingKey)",
                    method: "PUT",
                    queryItems: trackFields,
                    contentType: "application/octet-stream",
                    accept: "*/*"
                )
                results.append(contentsOf: trackResultFields.map {
                    TagMetadataFieldWritebackResult(field: $0, disposition: .written)
                })
            } catch {
                results.append(contentsOf: trackResultFields.map {
                    TagMetadataFieldWritebackResult(
                        field: $0,
                        disposition: .failed(Self.plexWritebackFailureMessage(error))
                    )
                })
            }
        }

        var albumFields: [URLQueryItem] = []
        var albumResultFields: Set<TagMetadataWritebackField> = []
        if original.albumTitle != updated.albumTitle {
            albumFields += [
                URLQueryItem(name: "title", value: normalizedMetadataText(updated.albumTitle) ?? ""),
                URLQueryItem(name: "title.locked", value: "1")
            ]
            albumResultFields.insert(.album)
        }
        if original.year != updated.year {
            albumFields += [
                URLQueryItem(name: "year", value: updated.year.map(String.init) ?? ""),
                URLQueryItem(name: "year.locked", value: "1")
            ]
            albumResultFields.insert(.year)
        }
        if !albumFields.isEmpty {
            if let albumID = item.parentRatingKey {
                do {
                    _ = try await performRequest(
                        path: "/library/metadata/\(albumID)",
                        method: "PUT",
                        queryItems: albumFields,
                        contentType: "application/octet-stream",
                        accept: "*/*"
                    )
                    results.append(contentsOf: albumResultFields.map {
                        TagMetadataFieldWritebackResult(field: $0, disposition: .written)
                    })
                } catch {
                    results.append(contentsOf: albumResultFields.map {
                        TagMetadataFieldWritebackResult(
                            field: $0,
                            disposition: .failed(Self.plexWritebackFailureMessage(error))
                        )
                    })
                }
            } else {
                let reason = String(localized: "metadata_writeback_plex_missing_album")
                results.append(contentsOf: albumResultFields.map {
                    TagMetadataFieldWritebackResult(field: $0, disposition: .unsupported(reason))
                })
            }
        }

        if original.artistName != updated.artistName {
            if let artistID = item.grandparentRatingKey {
                do {
                    _ = try await performRequest(
                        path: "/library/metadata/\(artistID)",
                        method: "PUT",
                        queryItems: [
                            URLQueryItem(
                                name: "title",
                                value: normalizedMetadataText(updated.artistName) ?? ""
                            ),
                            URLQueryItem(name: "title.locked", value: "1")
                        ],
                        contentType: "application/octet-stream",
                        accept: "*/*"
                    )
                    results.append(
                        TagMetadataFieldWritebackResult(field: .artist, disposition: .written)
                    )
                } catch {
                    results.append(
                        TagMetadataFieldWritebackResult(
                            field: .artist,
                            disposition: .failed(Self.plexWritebackFailureMessage(error))
                        )
                    )
                }
            } else {
                results.append(
                    TagMetadataFieldWritebackResult(
                        field: .artist,
                        disposition: .unsupported(
                            String(localized: "metadata_writeback_plex_missing_artist")
                        )
                    )
                )
            }
        }

        if original.genre != updated.genre {
            results.append(
                TagMetadataFieldWritebackResult(
                    field: .genre,
                    disposition: .unsupported(
                        String(localized: "metadata_writeback_plex_genre_unsupported")
                    )
                )
            )
        }

        return results
    }

    /// 好友分享来的 Plex 服务器只给播放权限：连接时 token 已经验过，改资料时的 401/403 是「没有修改权限」，
    /// 照「认证失败」报会让人以为要重新登录。
    private static func plexWritebackFailureMessage(_ error: any Error) -> String {
        if let sourceError = error as? SourceError, case .authenticationFailed = sourceError {
            return String(localized: "metadata_writeback_plex_forbidden")
        }
        return error.localizedDescription
    }

    private func normalizedMetadataText(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    private func normalizedGenreSet(_ value: String?) -> Set<String> {
        Set(Self.serverGenreNames(value).map { $0.lowercased() })
    }

    /// 媒体服务器的流派是一个个独立条目。现在按分号拼着存，之前存下的是逗号拼的，写回时两种都拆。
    private static func serverGenreNames(_ value: String?) -> [String] {
        (value ?? "").components(separatedBy: CharacterSet(charactersIn: ",;\0"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func verifyPlexMetadataReadback(
        ratingKey: String,
        expected: Song,
        results: [TagMetadataFieldWritebackResult]
    ) async -> [TagMetadataFieldWritebackResult] {
        let writtenFields = Set(results.compactMap { result -> TagMetadataWritebackField? in
            if case .written = result.disposition { return result.field }
            return nil
        })
        guard !writtenFields.isEmpty else { return results }

        var readback: PlexAudioItem?
        var readbackError: Error?
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
            do {
                let item = try await fetchPlexTrack(ratingKey: ratingKey)
                readbackError = nil
                readback = item
                if writtenFields.allSatisfy({ plexItem(item, matches: $0, expected: expected) }) {
                    break
                }
            } catch {
                readbackError = error
            }
        }

        return results.map { result in
            guard case .written = result.disposition else { return result }
            let detail: String?
            if let readbackError {
                detail = readbackError.localizedDescription
            } else if let readback,
                      !plexItem(readback, matches: result.field, expected: expected) {
                detail = String(localized: "metadata_writeback_media_readback_mismatch")
            } else if readback == nil {
                detail = String(localized: "metadata_writeback_media_readback_mismatch")
            } else {
                detail = nil
            }
            guard let detail else { return result }
            return TagMetadataFieldWritebackResult(
                field: result.field,
                disposition: .failed(detail)
            )
        }
    }

    private func plexItem(
        _ item: PlexAudioItem,
        matches field: TagMetadataWritebackField,
        expected: Song
    ) -> Bool {
        switch field {
        case .albumArtist: return false
        case .title:
            return normalizedMetadataText(item.title) == normalizedMetadataText(expected.title)
        case .artist:
            return normalizedMetadataText(item.grandparentTitle)
                == normalizedMetadataText(expected.artistName)
        case .album:
            return normalizedMetadataText(item.parentTitle)
                == normalizedMetadataText(expected.albumTitle)
        case .year:
            return item.year == expected.year
        case .trackNumber:
            return item.index == expected.trackNumber
        case .discNumber:
            return item.parentIndex == expected.discNumber
        case .genre:
            return normalizedGenreSet(item.genres?.joined(separator: ";"))
                == normalizedGenreSet(expected.genre)
        case .cover:
            return true
        }
    }

    private func uploadCover(itemID: String, data: Data) async throws {
        let contentType = Self.imageContentType(for: data)
        let encodedData = Data(data.base64EncodedString().utf8)
        switch kind {
        case .jellyfin:
            _ = try await performRequest(
                path: "/Items/\(itemID)/Images/Primary",
                method: "POST",
                body: encodedData,
                contentType: contentType
            )
        case .emby:
            _ = try await performRequest(
                path: "/Items/\(itemID)/Images/Primary",
                method: "POST",
                body: encodedData,
                contentType: contentType
            )
        case .plex:
            if plexSigninState?.lowercased() == "invalid" {
                throw SourceError.connectionFailed(
                    "Plex artwork upload requires a claimed server and an owner/admin token"
                )
            }
            let item: PlexAudioItem
            if let cached = plexItems[itemID] {
                item = cached
            } else {
                item = try await fetchPlexTrack(ratingKey: itemID)
            }
            let artworkID = item.parentRatingKey ?? itemID
            _ = try await performRequest(
                path: "/library/metadata/\(artworkID)/thumb",
                method: "POST",
                body: data,
                contentType: contentType,
                accept: "*/*"
            )
        }
    }

    private static func imageContentType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 8,
           bytes[0...7].elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "image/png"
        }
        if bytes.count >= 12,
           String(bytes: bytes[0...3], encoding: .ascii) == "RIFF",
           String(bytes: bytes[8...11], encoding: .ascii) == "WEBP" {
            return "image/webp"
        }
        return "image/jpeg"
    }

    private func uploadJellyfinLyrics(
        itemID: String,
        title: String,
        lines: [LyricLine],
        content: String?
    ) async throws {
        let safeTitle = title
            .replacingOccurrences(of: "/", with: " - ")
            .replacingOccurrences(of: ":", with: " - ")
        let uploadContent = content?.trimmingCharacters(in: .newlines)
            ?? LyricsContentParser.serialize(lines)
        guard let data = uploadContent.data(using: .utf8) else {
            throw SourceError.connectionFailed("Unable to encode lyrics")
        }
        _ = try await performRequest(
            path: "/Audio/\(itemID)/Lyrics",
            method: "POST",
            queryItems: [URLQueryItem(name: "fileName", value: "\(safeTitle).lrc")],
            body: data,
            contentType: "text/plain; charset=utf-8"
        )
    }

    private func headers(requiresAuth: Bool) -> [String: String] {
        switch kind {
        case .jellyfin:
            var headers: [String: String] = [
                "Authorization": jellyfinAuthorizationHeader(includeToken: requiresAuth)
            ]
            if requiresAuth, let accessToken {
                headers["X-Emby-Token"] = accessToken
            }
            return headers
        case .emby:
            var headers: [String: String] = [
                "X-Emby-Authorization": embyAuthorizationHeader(includeToken: requiresAuth)
            ]
            if requiresAuth, let accessToken {
                headers["X-Emby-Token"] = accessToken
            }
            return headers
        case .plex:
            var headers: [String: String] = [
                "X-Plex-Client-Identifier": deviceID,
                "X-Plex-Product": "Primuse",
                "X-Plex-Version": "1.0.0",
                "X-Plex-Platform": "iOS",
                "X-Plex-Device": "iPhone",
                "X-Plex-Pms-Api-Version": plexAPIVersion ?? "1.0.0"
            ]
            if requiresAuth, let accessToken {
                headers["X-Plex-Token"] = accessToken
            }
            return headers
        }
    }

    private func jellyfinAuthorizationHeader(includeToken: Bool) -> String {
        var parts = [
            "Client=\"Primuse\"",
            "Device=\"\(MediaServerDeviceIdentity.deviceName)\"",
            "DeviceId=\"\(deviceID)\"",
            "Version=\"1.0.0\""
        ]
        if includeToken, let accessToken {
            parts.append("Token=\"\(accessToken)\"")
        }
        return "MediaBrowser \(parts.joined(separator: ", "))"
    }

    private func embyAuthorizationHeader(includeToken: Bool) -> String {
        var parts = [
            "MediaBrowser Client=\"Primuse\"",
            "Device=\"\(MediaServerDeviceIdentity.deviceName)\"",
            "DeviceId=\"\(deviceID)\"",
            "Version=\"1.0.0\""
        ]
        if includeToken, let accessToken {
            parts.append("Token=\"\(accessToken)\"")
        }
        return parts.joined(separator: ", ")
    }

    private func buildURL(path: String, queryItems: [URLQueryItem] = []) -> URL {
        let url = ProxyPrefixedBasePathPolicy.appending(path, to: baseURL)

        guard queryItems.isEmpty == false,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        components.queryItems = queryItems
        return FormSafeQueryURLBuilder.url(from: components) ?? url
    }

    private func validate(_ response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid server response")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                throw SourceError.authenticationFailed
            }
            throw SourceError.connectionFailed("HTTP \(httpResponse.statusCode)")
        }
    }

    private func preferredLibraries(from libraries: [Library]) -> [Library] {
        // 先按类型挑,再去掉用户不同步的:要是先去掉,用户排除了唯一的音乐库之后,
        // 「没有音乐库就什么都读」的兜底会把电影库也读进来。
        MediaServerLibrarySelectionPolicy.select(
            libraries,
            collectionType: \.collectionType,
            locations: \.locations,
            // Plex sections always carry a type; there is no mixed kind.
            includesMixedLibraries: kind != .plex
        )
        .filter { !excludedLibraryIDs.contains($0.id) }
    }

    private func libraryPath(for libraryID: String, name: String) -> String {
        let safeName = name.replacingOccurrences(of: "/", with: " - ")
        return "/libraries/\(libraryID)/\(safeName)"
    }

    private func libraryID(from path: String) -> String? {
        let components = path.split(separator: "/")
        guard components.count >= 2, components.first == "libraries" else {
            return nil
        }
        return String(components[1])
    }

    private func itemID(from path: String) -> String? {
        let lastComponent = (path as NSString).lastPathComponent
        guard lastComponent.isEmpty == false else { return nil }
        return (lastComponent as NSString).deletingPathExtension
    }

    private func normalize(_ path: String) -> String {
        var normalized = path.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("/") == false {
            normalized = "/" + normalized
        }
        while normalized.count > 1, normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private func buildSong(
        from item: AudioItem,
        dateAddedFallback: Date,
        library: Library
    ) -> Song {
        let fileExtension = audioFileExtension(for: item)
        let format = AudioFormat.from(fileExtension: fileExtension) ?? .mp3
        let repairedServerTitle = MediaMetadataTextRepair.repaired(item.name)
        let title = repairedServerTitle
            ?? MediaMetadataTextRepair.fileNameTitle(from: item.path)
            ?? item.name.replacingOccurrences(of: "\u{FFFD}", with: "")
        let sourceCredits = item.artistItems?.compactMap {
            TrackArtistCredit(sourceArtistID: $0.id, name: MediaMetadataTextRepair.repaired($0.name))
        } ?? []
        let taggedNames = item.artists ?? []
        let linkedNames = item.artistItems?.compactMap { MediaMetadataTextRepair.repaired($0.name) } ?? []
        var sourceArtistNames: [String] = []
        let artistValues = linkedNames + (linkedNames.isEmpty || taggedNames.count > 1 ? taggedNames : [])
        for value in artistValues {
            guard let repaired = MediaMetadataTextRepair.repaired(value),
                  !sourceArtistNames.contains(where: {
                    $0.caseInsensitiveCompare(repaired) == .orderedSame
                  }) else { continue }
            sourceArtistNames.append(repaired)
        }
        let artistCandidates = [
            sourceArtistNames.first,
            item.albumArtist,
            item.albumArtists?.first?.name
        ]
        let fallbackArtist = artistCandidates.lazy.compactMap(MediaMetadataTextRepair.repaired).first
            ?? MediaMetadataTextRepair.fileNameArtist(from: item.path)
        let displayNames = taggedNames.compactMap(MediaMetadataTextRepair.repaired)
        let artist = displayNames.isEmpty
            ? (sourceArtistNames.isEmpty ? fallbackArtist : sourceArtistNames.joined(separator: "; "))
            : displayNames.joined(separator: "; ")
        var sourceAlbumArtistNames: [String] = []
        for value in (item.albumArtists ?? []).map(\.name) {
            guard let repaired = MediaMetadataTextRepair.repaired(value),
                  !sourceAlbumArtistNames.contains(where: {
                    $0.caseInsensitiveCompare(repaired) == .orderedSame
                  }) else { continue }
            sourceAlbumArtistNames.append(repaired)
        }
        let explicitAlbumArtist: String? = if let single = MediaMetadataTextRepair.repaired(item.albumArtist) {
            single
        } else if sourceAlbumArtistNames.count > 1 {
            sourceAlbumArtistNames.joined(separator: "; ")
        } else {
            sourceAlbumArtistNames.first
        }
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: explicitAlbumArtist,
            trackArtistName: artist
        )
        let album = MediaMetadataTextRepair.repaired(item.album)
        let genres = item.genres?
            .compactMap(MediaMetadataTextRepair.repaired)
            .filter { !$0.isEmpty }
        let year = item.productionYear ?? item.dateCreated.map { Calendar.current.component(.year, from: $0) }
        let audioStream = item.mediaStreams?.first(where: { ($0.type ?? "").caseInsensitiveCompare("Audio") == .orderedSame })
            ?? item.mediaStreams?.first
        let duration = Double(item.runTimeTicks ?? 0) / 10_000_000
        let relativePath = "/items/\(item.id).\(fileExtension)"
        // Existing playlist/favorite identities must survive corrected stream
        // extensions, including STRM wrappers and audio-only MP4 containers.
        let identityExtension = legacyAudioFileExtension(for: item)
        let songID = hash("\(sourceID):/items/\(item.id).\(identityExtension)")
        let albumID = album == nil ? nil : item.albumId
        let artistID = sourceCredits.first?.sourceArtistID ?? item.albumArtists?.first(where: {
            guard let artist else { return false }
            return ArtistIdentityPolicy.groupingKey($0.name) == ArtistIdentityPolicy.groupingKey(artist)
        })?.id
        let fileSize = audioFileSize(for: item)
        let bitRate = audioStream?.bitRate.map { Int($0 / 1000) }
        let genre = genres.flatMap { GenreTagValues.joined($0) }
        let serverDateAdded = item.dateCreated.map(ServerSongCatalogMergePolicy.normalizedAddedDate)
        let dateAdded = serverDateAdded ?? dateAddedFallback
        let coverArtFileName = coverArtURL(for: item)?.absoluteString
        let artistArtworkFileName = artistArtworkReference(for: item, artistName: sourceArtistNames.first ?? artist)

        return Song(
            id: songID,
            title: title.isEmpty ? item.id : title,
            albumID: albumID,
            artistID: artistID,
            albumTitle: album,
            artistName: artist,
            sourceArtistNames: sourceArtistNames.isEmpty ? nil : sourceArtistNames,
            albumArtistName: albumArtist,
            trackNumber: item.indexNumber,
            discNumber: item.parentIndexNumber,
            duration: duration,
            fileFormat: format,
            filePath: relativePath,
            sourceID: sourceID,
            fileSize: fileSize,
            bitRate: bitRate,
            sampleRate: audioStream?.sampleRate,
            bitDepth: audioStream?.bitDepth,
            genre: genre,
            year: year,
            lastModified: item.dateCreated,
            dateAdded: dateAdded,
            serverPlayCount: item.userData?.playCount,
            coverArtFileName: coverArtFileName,
            artistArtworkFileName: artistArtworkFileName,
            serverLibraryID: library.id,
            audioCodec: ContainerAudioCodecPolicy.storedCodec(
                ContainerAudioCodecPolicy.codec(named: audioStream?.codec), container: format
            ),
            serverDateAdded: serverDateAdded,
            contentMetadata: sourceCredits.isEmpty ? nil : SongContentMetadata(artistCredits: sourceCredits),
            serverCatalogAlbum: albumID.map { ServerCatalogAlbumReference(id: $0, taggedArtist: explicitAlbumArtist) },
            serverFilePath: SongPathPresentationPolicy.providerPath(item.path) ?? item.mediaSources?.first?.path,
            sourceAlbumArtistNames: sourceAlbumArtistNames.count > 1 ? sourceAlbumArtistNames : nil
        )
    }

    private func buildSong(from item: PlexAudioItem, library: Library) -> Song {
        let serverDateAdded = item.addedAt.flatMap { timestamp -> Date? in
            guard timestamp > 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(timestamp))
        }
        let part = item.media?.first?.parts?.first
        let audioStream = part?.streams?.first(where: { $0.streamType == 2 }) ?? part?.streams?.first
        let fileExtension = plexAudioFileExtension(for: item)
        let format = AudioFormat.from(fileExtension: fileExtension) ?? .mp3
        let relativePath = "/items/\(item.ratingKey).\(fileExtension)"
        let title = MediaMetadataTextRepair.repaired(item.title)
            ?? MediaMetadataTextRepair.fileNameTitle(from: part?.file)
            ?? item.title
        let artist = PlexTrackArtistPolicy.trackArtist(
            originalTitle: item.originalTitle, grandparentTitle: item.grandparentTitle, filePath: part?.file
        )
        let explicitAlbumArtist = MediaMetadataTextRepair.repaired(item.grandparentTitle)
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: explicitAlbumArtist, trackArtistName: artist
        )
        let album = MediaMetadataTextRepair.repaired(item.parentTitle)
        let serverAlbumID = album == nil ? nil : item.parentRatingKey
        let genres = item.genres?.compactMap(MediaMetadataTextRepair.repaired).filter { !$0.isEmpty }

        return Song(
            id: hash("\(sourceID):\(relativePath)"),
            title: title,
            albumTitle: album,
            artistName: artist,
            albumArtistName: albumArtist,
            trackNumber: item.index,
            discNumber: item.parentIndex,
            duration: Double(item.duration ?? 0) / 1000,
            fileFormat: format,
            filePath: relativePath,
            sourceID: sourceID,
            fileSize: Int64(part?.size ?? 0),
            bitRate: item.media?.first?.bitrate,
            sampleRate: audioStream?.samplingRate,
            bitDepth: audioStream?.bitDepth,
            genre: genres.flatMap { GenreTagValues.joined($0) },
            year: item.year,
            dateAdded: serverDateAdded ?? Date(),
            serverPlayCount: item.viewCount,
            coverArtFileName: coverArtURL(for: item)?.absoluteString,
            artistArtworkFileName: artistArtworkReference(for: item, artistName: artist),
            serverLibraryID: library.id,
            audioCodec: ContainerAudioCodecPolicy.storedCodec(
                ContainerAudioCodecPolicy.codec(named: audioStream?.codec ?? item.media?.first?.audioCodec),
                container: format
            ),
            serverDateAdded: serverDateAdded,
            serverCatalogAlbum: serverAlbumID.map { ServerCatalogAlbumReference(id: $0, taggedArtist: explicitAlbumArtist) },
            serverFilePath: part?.file
        )
    }

    private func libraryFolderLocation(
        for item: AudioItem,
        library: Library
    ) -> ConnectorLibraryFolderLocation {
        let catalogAlbumArtist = item.albumArtists?.first
        let trackArtist = item.artistItems?.first
        let catalogAlbumArtistName = catalogAlbumArtist.flatMap {
            MediaMetadataTextRepair.repaired($0.name)
        }
        let explicitAlbumArtist = MediaMetadataTextRepair.repaired(item.albumArtist)
        let trackArtistName = trackArtist.flatMap {
            MediaMetadataTextRepair.repaired($0.name)
        }
        let fallbackTrackArtist = item.artists?.lazy
            .compactMap(MediaMetadataTextRepair.repaired)
            .first
        let artistName = explicitAlbumArtist
            ?? catalogAlbumArtistName
            ?? trackArtistName
            ?? fallbackTrackArtist
        var fallback: [ConnectorLibraryFolderComponent] = []
        if let artistName {
            let artistIdentity: String
            if explicitAlbumArtist != nil {
                let matchingCatalogArtist = item.albumArtists?.first { candidate in
                    guard let name = MediaMetadataTextRepair.repaired(candidate.name) else {
                        return false
                    }
                    return name.caseInsensitiveCompare(artistName) == .orderedSame
                }
                let identity = matchingCatalogArtist?.id.flatMap(MediaMetadataTextRepair.repaired)
                    ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName)
                artistIdentity = "album-artist:\(identity)"
            } else if catalogAlbumArtistName != nil {
                let identity = catalogAlbumArtist?.id.flatMap(MediaMetadataTextRepair.repaired)
                    ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName)
                artistIdentity = "album-artist:\(identity)"
            } else if trackArtistName != nil {
                let identity = trackArtist?.id.flatMap(MediaMetadataTextRepair.repaired)
                    ?? ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName)
                artistIdentity = "track-artist:\(identity)"
            } else {
                artistIdentity = "track-artist-name:\(ConnectorLibraryFolderHierarchy.stableNameIdentity(artistName))"
            }
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: artistIdentity,
                    displayName: artistName
                )
            )
        }
        if let album = item.album {
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "album:\(item.albumId ?? item.parentId ?? album)",
                    displayName: album
                )
            )
        }
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "\(kind):library:\(library.id)",
            rootDisplayName: library.name,
            providerFilePath: item.path,
            declaredLibraryRoots: library.locations ?? [],
            fallbackComponents: fallback
        )
    }

    private func libraryFolderLocation(
        for item: PlexAudioItem,
        library: Library
    ) -> ConnectorLibraryFolderLocation {
        var fallback: [ConnectorLibraryFolderComponent] = []
        if let artistName = item.grandparentTitle {
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "artist:\(item.grandparentRatingKey ?? artistName)",
                    displayName: artistName
                )
            )
        }
        if let albumName = item.parentTitle {
            fallback.append(
                ConnectorLibraryFolderComponent(
                    stableID: "album:\(item.parentRatingKey ?? albumName)",
                    displayName: albumName
                )
            )
        }
        return ConnectorLibraryFolderHierarchy.location(
            rootStableID: "plex:library:\(library.id)",
            rootDisplayName: library.name,
            providerFilePath: nil,
            fallbackComponents: fallback
        )
    }

    /// Jellyfin/Emby expose stable artist item IDs alongside every audio row.
    /// Persist a credential-free image URL; `imageURL(for:)` later rebases it
    /// onto the active LAN/public route and adds the current token.
    private func artistArtworkReference(for item: AudioItem, artistName: String?) -> String? {
        let candidates = (item.artistItems ?? []) + (item.albumArtists ?? [])
        let match = candidates.first { candidate in
            guard let artistName else { return false }
            return candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(artistName.trimmingCharacters(in: .whitespacesAndNewlines))
                == .orderedSame
        } ?? candidates.first
        guard let artistID = match?.id, !artistID.isEmpty else { return nil }
        return buildURL(
            path: "/Items/\(artistID)/Images/Primary",
            queryItems: [
                URLQueryItem(name: "maxWidth", value: "480"),
                URLQueryItem(name: "format", value: "png"),
            ]
        ).absoluteString
    }

    /// Plex track rows carry the artist's own `grandparentThumb`. Only attach
    /// it when the visible track artist is that grandparent, avoiding an album
    /// artist portrait on compilation tracks credited to somebody else.
    private func artistArtworkReference(for item: PlexAudioItem, artistName: String?) -> String? {
        guard let artistName,
              let grandparentTitle = item.grandparentTitle,
              artistName.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(grandparentTitle.trimmingCharacters(in: .whitespacesAndNewlines))
                == .orderedSame,
              let thumb = item.grandparentThumb,
              !thumb.isEmpty else { return nil }
        return buildURL(path: thumb).absoluteString
    }

    private func coverArtURL(for item: AudioItem) -> URL? {
        guard let accessToken else { return nil }

        if let albumID = item.albumId, let albumPrimaryImageTag = item.albumPrimaryImageTag {
            return buildURL(
                path: "/Items/\(albumID)/Images/Primary",
                queryItems: [
                    URLQueryItem(name: "maxWidth", value: "480"),
                    URLQueryItem(name: "format", value: "png"),
                    URLQueryItem(name: "tag", value: albumPrimaryImageTag),
                ] + tokenQueryItems
            )
        }

        if item.imageTags?["Primary"] != nil {
            return buildURL(
                path: "/Items/\(item.id)/Images/Primary",
                queryItems: [
                    URLQueryItem(name: "maxWidth", value: "480"),
                    URLQueryItem(name: "format", value: "png"),
                ] + tokenQueryItems
            )
        }

        return nil
    }

    /// Persist only a route-rewritable, credential-free URL. `imageURL(for:)`
    /// adds the current token after choosing the active LAN/public endpoint.
    private func playlistCoverArtReference(for item: AudioItem) -> String? {
        guard let tag = item.imageTags?["Primary"] else { return nil }
        return buildURL(
            path: "/Items/\(item.id)/Images/Primary",
            queryItems: [
                URLQueryItem(name: "maxWidth", value: "480"),
                URLQueryItem(name: "format", value: "png"),
                URLQueryItem(name: "tag", value: tag),
            ]
        ).absoluteString
    }

    private func playlistCoverArtReference(for entry: MediaServerPlaylistEntry, id: String) -> String? {
        guard let tag = entry.imageTags?["Primary"], !tag.isEmpty else { return nil }
        return buildURL(
            path: "/Items/\(id)/Images/Primary",
            queryItems: [
                URLQueryItem(name: "maxWidth", value: "480"),
                URLQueryItem(name: "format", value: "png"),
                URLQueryItem(name: "tag", value: tag),
            ]
        ).absoluteString
    }

    private func playlistCoverArtReference(for item: PlexPlaylistSummary) -> String? {
        guard let thumb = item.thumb, !thumb.isEmpty else { return nil }
        return buildURL(path: thumb).absoluteString
    }

    private func coverArtURL(for item: PlexAudioItem) -> URL? {
        guard let thumb = item.thumb, let accessToken else { return nil }
        return buildURL(
            path: thumb,
            queryItems: [URLQueryItem(name: "X-Plex-Token", value: accessToken)]
        )
    }

    private func audioFileExtension(for item: AudioItem) -> String {
        let source = item.mediaSources?.first
        for path in [source?.path, item.path].compactMap({ $0 }) {
            if let fileExtension = Self.supportedAudioExtension(Self.pathExtension(path)) {
                return fileExtension
            }
        }
        for container in source?.container?.split(separator: ",") ?? [] {
            if let fileExtension = Self.supportedAudioExtension(String(container)) {
                return fileExtension
            }
        }
        let streams = source?.mediaStreams ?? item.mediaStreams ?? []
        for stream in streams where stream.type?.caseInsensitiveCompare("Audio") == .orderedSame {
            guard let codec = stream.codec?.lowercased() else { continue }
            if codec == "alac" { return "m4a" }
            if codec == "vorbis" { return "ogg" }
            if let fileExtension = Self.supportedAudioExtension(codec) {
                return fileExtension
            }
        }
        return "mp3"
    }

    private func audioFileSize(for item: AudioItem) -> Int64 {
        guard let source = item.mediaSources?.first else { return 0 }
        let containers = source.container?.lowercased().split(separator: ",") ?? []
        let hasMediaContainer = containers.contains {
            Self.supportedAudioExtension(String($0)) != nil
        }
        let hasMediaPath = source.path.flatMap {
            Self.supportedAudioExtension(Self.pathExtension($0))
        } != nil
        if containers.contains("strm")
            || (legacyAudioFileExtension(for: item) == "strm" && !hasMediaContainer && !hasMediaPath) {
            return 0
        }
        return source.size ?? 0
    }

    private static func supportedAudioExtension(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "mp4" { return "m4a" }
        return PrimuseConstants.supportedAudioExtensions.contains(value) ? value : nil
    }

    private static func pathExtension(_ path: String) -> String {
        if let url = URL(string: path), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            return url.pathExtension.lowercased()
        }
        return URL(fileURLWithPath: path).pathExtension.lowercased()
    }

    private func legacyAudioFileExtension(for item: AudioItem) -> String {
        if let path = item.mediaSources?.first?.path ?? item.path {
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            if ext.isEmpty == false {
                return ext
            }
        }

        if let container = item.mediaSources?.first?.container,
           let firstContainer = container.split(separator: ",").first {
            let ext = String(firstContainer).lowercased()
            if ext.isEmpty == false {
                return ext
            }
        }

        return "mp3"
    }

    private func plexAudioFileExtension(for item: PlexAudioItem) -> String {
        if let file = item.media?.first?.parts?.first?.file {
            let ext = URL(fileURLWithPath: file).pathExtension.lowercased()
            if ext.isEmpty == false {
                return ext
            }
        }

        if let container = item.media?.first?.container?.lowercased(), container.isEmpty == false {
            return container
        }

        return "mp3"
    }

    private func fetchPlexServerInfo() async throws -> PlexServerInfoPayload {
        let data = try await performRequest(path: "/")
        let response = try decoder.decode(PlexServerInfoResponse.self, from: data)
        return response.mediaContainer
    }

    private func fetchPlexTracks(
        sectionID: String,
        startIndex: Int,
        limit: Int,
        sort: String = "titleSort:asc"
    ) async throws -> PlexTrackResponse {
        let data = try await performRequest(
            path: "/library/sections/\(sectionID)/all",
            queryItems: [
                URLQueryItem(name: "type", value: "10"),
                URLQueryItem(name: "sort", value: sort),
                URLQueryItem(name: "X-Plex-Container-Start", value: String(startIndex)),
                URLQueryItem(name: "X-Plex-Container-Size", value: String(limit))
            ]
        )
        return try decoder.decode(PlexTrackResponse.self, from: data)
    }

    private func fetchPlexHistoryPage(
        librarySectionID: String,
        startIndex: Int,
        limit: Int
    ) async throws -> PlexHistoryResponse? {
        let generation = transportGeneration
        let session = try requireSession(session)
        var request = URLRequest(
            url: buildURL(
                path: "/status/sessions/history/all",
                queryItems: [
                    URLQueryItem(name: "librarySectionID", value: librarySectionID),
                    URLQueryItem(name: "sort", value: "viewedAt:desc"),
                ]
            )
        )
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(startIndex), forHTTPHeaderField: "X-Plex-Container-Start")
        request.setValue(String(limit), forHTTPHeaderField: "X-Plex-Container-Size")
        for (header, value) in headers(requiresAuth: true) {
            request.setValue(value, forHTTPHeaderField: header)
        }

        let (data, response): (Data, URLResponse)
        let executor = ServerRequestScheduler.shared.executor(baseURL: baseURL, account: "media:" + username + ":" + authType.rawValue)
        let readRequest = request
        do {
            (data, response) = try await executor.execute(replay: .idempotent) { [requestDataLoader] in
                if let requestDataLoader { return try await requestDataLoader(readRequest) }
                return try await TrustedHTTPTransport.data(for: readRequest, session: session,
                    maxBytes: PlainHTTPClient.defaultMaxBytes)
            }
        } catch let failure as HTTPResponseFailure where [401, 403, 404, 405, 501].contains(failure.statusCode) {
            return nil
        }
        try checkTransportGeneration(generation)
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid server response")
        }
        // 播放历史只对服务器管理员开放：好友分享来的服务器在连接时已经验过 token，
        // 这里的 401/403 只是「没权限看历史」，退回按曲目播放次数统计。
        if [401, 403, 404, 405, 501].contains(http.statusCode) {
            return nil
        }
        try validate(response)
        guard data.count <= PlainHTTPClient.defaultMaxBytes else {
            throw ServerListeningStatsConnectorError.invalidSnapshot
        }
        return try decoder.decode(PlexHistoryResponse.self, from: data)
    }

    private func fetchPlexTrack(ratingKey: String) async throws -> PlexAudioItem {
        let data = try await performRequest(path: "/library/metadata/\(ratingKey)")
        let response = try decoder.decode(PlexTrackResponse.self, from: data)
        guard let item = response.mediaContainer.metadata.first else {
            throw SourceError.fileNotFound(ratingKey)
        }
        plexItems[ratingKey] = item
        return item
    }

    private func plexPlaybackURL(for ratingKey: String) async throws -> URL {
        guard let accessToken else {
            throw SourceError.authenticationFailed
        }

        let item: PlexAudioItem
        if let cachedItem = plexItems[ratingKey] {
            item = cachedItem
        } else {
            item = try await fetchPlexTrack(ratingKey: ratingKey)
        }
        guard let partKey = item.media?.first?.parts?.first?.key else {
            throw SourceError.fileNotFound(ratingKey)
        }

        return buildURL(
            path: partKey,
            queryItems: [URLQueryItem(name: "X-Plex-Token", value: accessToken)]
        )
    }

    private func hash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = Self.parseDate(value) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date: \(value)")
        }
        return decoder
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: value) {
            return date
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    private static func catalogPageSignature(_ ids: [String]) -> String {
        SHA256.hash(data: Data(ids.joined(separator: "\u{1F}").utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func makeBaseURL(
        host: String,
        port: Int?,
        useSsl: Bool,
        basePath: String?
    ) -> URL {
        let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = useSsl ? "https" : "http"
        let url = NetworkURLBuilder.baseURL(host: rawHost, scheme: scheme, port: port)
            ?? URL(string: "\(scheme)://localhost")!

        // 反代前缀(`https://proxy/https://emby:8096`)必须逐字接上去: 逐段
        // appendPathComponent 会把 `//` 折成 `/`、把 `https:` 转义成 `https%3A`。
        return ProxyPrefixedBasePathPolicy.appending(basePath, to: url)
    }
}

private final class MediaServerMediaSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let trustDelegate: SmartSSLDelegate

    init(trustDelegate: SmartSSLDelegate) {
        self.trustDelegate = trustDelegate
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trustDelegate.urlSession(session, didReceive: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trustDelegate.urlSession(session, task: task, didReceive: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // The same explicit redirect loop also handles raw 302 responses from
        // the public HTTP socket transport, including each subsequent hop.
        completionHandler(nil)
    }
}

private struct LoginResponse: Decodable {
    let accessToken: String
    let user: User

    enum CodingKeys: String, CodingKey {
        case accessToken = "AccessToken"
        case user = "User"
    }
}

private struct User: Decodable {
    let id: String

    enum CodingKeys: String, CodingKey {
        case id = "Id"
    }
}

private struct LibraryResponse: Decodable {
    let items: [Library]

    enum CodingKeys: String, CodingKey {
        case items = "Items"
    }
}

private struct Library: Decodable {
    let id: String
    let name: String
    let collectionType: String?
    let childCount: Int?
    let locations: [String]?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case collectionType = "CollectionType"
        case childCount = "ChildCount"
        case locations = "Locations"
    }

    var contentKind: ServerLibraryContentKind {
        MediaServerLibrarySelectionPolicy.contentKind(collectionType: collectionType)
    }

    var descriptor: ServerLibraryDescriptor {
        ServerLibraryDescriptor(id: id, name: name, kind: contentKind, itemCount: childCount)
    }
}

private struct MediaServerVirtualFolderResponse: Decodable {
    let items: [MediaServerVirtualFolder]

    private enum CodingKeys: String, CodingKey {
        case items = "Items"
    }

    init(from decoder: Decoder) throws {
        if var array = try? decoder.unkeyedContainer() {
            var items: [MediaServerVirtualFolder] = []
            while !array.isAtEnd {
                items.append(try array.decode(MediaServerVirtualFolder.self))
            }
            self.items = items
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decodeIfPresent(
            [MediaServerVirtualFolder].self,
            forKey: .items
        ) ?? []
    }
}

private struct MediaServerVirtualFolder: Decodable {
    let itemID: String?
    let locations: [String]

    enum CodingKeys: String, CodingKey {
        case itemID = "ItemId"
        case locations = "Locations"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemID = try container.decodeIfPresent(String.self, forKey: .itemID)
        locations = try container.decodeIfPresent([String].self, forKey: .locations) ?? []
    }
}

private struct ItemResponse: Decodable {
    let items: [AudioItem]
    let totalRecordCount: Int?

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }

}

/// 翻页时用来判重的条目 id。读不出 id 的宽松条目给空字符串。
private protocol MediaServerPagedItem: Decodable {
    var pagingID: String { get }
}

extension AudioItem: MediaServerPagedItem {
    var pagingID: String { id }
}

private struct MediaServerItemPage<Item: Decodable>: Decodable {
    let items: [Item]
    let totalRecordCount: Int?

    enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }
}

/// 歌单列表或歌单明细里的一条, 只读镜像要用的字段, 解码从不失败: 读不出 Id 的
/// 那条记为 `id == nil` 由调用方计数, 不让一条记录作废整页。Id 写成数字也认。
private struct MediaServerPlaylistEntry: MediaServerPagedItem {
    let id: String?
    let name: String?
    let overview: String?
    let imageTags: [String: String]?
    let artists: [String]
    let album: String?
    let duration: Double?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case overview = "Overview"
        case imageTags = "ImageTags"
        case artists = "Artists"
        case artistItems = "ArtistItems"
        case album = "Album"
        case runTimeTicks = "RunTimeTicks"
    }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        id = container.flatMap(Self.flexibleID)
        name = (try? container?.decodeIfPresent(String.self, forKey: .name)) ?? nil
        overview = try? container?.decode(String.self, forKey: .overview)
        imageTags = (try? container?.decodeIfPresent([String: String].self, forKey: .imageTags)) ?? nil
        let names = (try? container?.decode([String].self, forKey: .artists)) ?? []
        let items = (try? container?.decode([NameIDPair].self, forKey: .artistItems)) ?? []
        artists = names.isEmpty ? items.map(\.name) : names
        album = try? container?.decode(String.self, forKey: .album)
        duration = (try? container?.decode(Double.self, forKey: .runTimeTicks)).map { $0 / 10_000_000 }
    }

    var playlistTrack: ExternalPlaylistTrack? {
        id.map { ExternalPlaylistTrack(title: name ?? "", artists: artists, album: album,
                                      duration: duration, externalID: $0) }
    }

    var pagingID: String { id ?? "" }

    var displayName: String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func flexibleID(_ container: KeyedDecodingContainer<CodingKeys>) -> String? {
        if let text = try? container.decode(String.self, forKey: .id) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = try? container.decode(Int64.self, forKey: .id) { return String(number) }
        return nil
    }
}

private struct AudioItem: Decodable {
    var statisticsLibraryID: String? = nil
    let id: String
    let name: String
    /// `Audio`,或书籍库里的 `AudioBook`。
    let type: String?
    let album: String?
    let albumArtist: String?
    let albumArtists: [NameIDPair]?
    let artistItems: [NameIDPair]?
    let artists: [String]?
    let albumId: String?
    let albumPrimaryImageTag: String?
    let indexNumber: Int?
    let parentIndexNumber: Int?
    let productionYear: Int?
    let dateCreated: Date?
    /// Server-clock time of the last write to this record. It is the watermark
    /// an incremental pass advances, so it must never be replaced by this
    /// device's clock.
    let dateLastSaved: Date?
    let runTimeTicks: Int?
    let genres: [String]?
    let mediaStreams: [AudioStream]?
    let mediaSources: [AudioMediaSource]?
    let imageTags: [String: String]?
    let path: String?
    let parentId: String?
    let channelType: String?
    let userData: UserItemData?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case album = "Album"
        case albumArtist = "AlbumArtist"
        case albumArtists = "AlbumArtists"
        case artistItems = "ArtistItems"
        case artists = "Artists"
        case albumId = "AlbumId"
        case albumPrimaryImageTag = "AlbumPrimaryImageTag"
        case indexNumber = "IndexNumber"
        case parentIndexNumber = "ParentIndexNumber"
        case productionYear = "ProductionYear"
        case dateCreated = "DateCreated"
        case dateLastSaved = "DateLastSaved"
        case runTimeTicks = "RunTimeTicks"
        case genres = "Genres"
        case mediaStreams = "MediaStreams"
        case mediaSources = "MediaSources"
        case imageTags = "ImageTags"
        case path = "Path"
        case parentId = "ParentId"
        case channelType = "ChannelType"
        case userData = "UserData"
    }

    var embyLyricsStream: EmbyLyricsStreamDescriptor? {
        for source in mediaSources ?? [] {
            guard let mediaSourceID = source.id, !mediaSourceID.isEmpty else { continue }
            let streams = source.mediaStreams ?? mediaStreams ?? []
            if let stream = Self.lyricsStream(
                in: streams,
                preferredIndex: source.defaultSubtitleStreamIndex
            ), let streamIndex = stream.index {
                return EmbyLyricsStreamDescriptor(
                    mediaSourceID: mediaSourceID,
                    streamIndex: streamIndex
                )
            }
        }
        return nil
    }

    private static func lyricsStream(
        in streams: [AudioStream],
        preferredIndex: Int?
    ) -> AudioStream? {
        let candidates = streams.filter { stream in
            guard stream.type?.caseInsensitiveCompare("Subtitle") == .orderedSame,
                  stream.index != nil,
                  stream.isTextSubtitleStream != false else {
                return false
            }
            guard let codec = stream.codec?.lowercased(), !codec.isEmpty else { return true }
            // The content arrives as TrackEvents JSON, so the server has
            // already converted whatever the track really is.
            return ["text", "lrc", "srt", "subrip", "vtt", "webvtt"].contains(codec)
        }
        if let preferredIndex,
           let preferred = candidates.first(where: { $0.index == preferredIndex }) {
            return preferred
        }
        return candidates.first
    }
}

private struct UserItemData: Decodable {
    let playCount: Int?
    let lastPlayedDate: Date?
    let isFavorite: Bool?

    enum CodingKeys: String, CodingKey {
        case playCount = "PlayCount"
        case lastPlayedDate = "LastPlayedDate"
        case isFavorite = "IsFavorite"
    }
}

private struct EmbyLyricsStreamDescriptor: Sendable {
    let mediaSourceID: String
    let streamIndex: Int
}

/// Jellyfin serializes AlbumArtists as NameGuidPair objects, not strings.
/// Decoding it as `[String]` caused the entire paged Items response to fail as
/// soon as a track contained normal album-artist metadata.
private struct NameIDPair: Decodable {
    let name: String
    let id: String?

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case id = "Id"
    }

    init(from decoder: Decoder) throws {
        if let value = try? decoder.singleValueContainer().decode(String.self) {
            name = value
            id = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        id = try container.decodeIfPresent(String.self, forKey: .id)
    }
}

private struct AudioStream: Decodable {
    let type: String?
    let index: Int?
    let codec: String?
    let isTextSubtitleStream: Bool?
    let bitRate: Int?
    let sampleRate: Int?
    let bitDepth: Int?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case index = "Index"
        case codec = "Codec"
        case isTextSubtitleStream = "IsTextSubtitleStream"
        case bitRate = "BitRate"
        case sampleRate = "SampleRate"
        case bitDepth = "BitDepth"
    }
}

private struct AudioMediaSource: Decodable {
    let id: String?
    let size: Int64?
    let container: String?
    let path: String?
    let defaultSubtitleStreamIndex: Int?
    let mediaStreams: [AudioStream]?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case size = "Size"
        case container = "Container"
        case path = "Path"
        case defaultSubtitleStreamIndex = "DefaultSubtitleStreamIndex"
        case mediaStreams = "MediaStreams"
    }
}

private struct JellyfinLyricResponse: Decodable {
    let metadata: JellyfinLyricMetadata?
    let lyrics: [JellyfinLyricLine]?

    enum CodingKeys: String, CodingKey {
        case metadata = "Metadata"
        case lyrics = "Lyrics"
    }

    var editableContent: String? {
        let lyricLines = (lyrics ?? []).compactMap(\.editableLine)
        guard !lyricLines.isEmpty else { return nil }
        var output = metadata?.lrcHeaders ?? []
        if !output.isEmpty { output.append("") }
        output.append(contentsOf: lyricLines)
        return output.joined(separator: "\n")
    }
}

private struct JellyfinLyricMetadata: Decodable {
    let artist: String?
    let album: String?
    let title: String?
    let author: String?
    let by: String?
    let creator: String?
    let length: Int64?
    let offset: Int64?

    enum CodingKeys: String, CodingKey {
        case artist = "Artist"
        case album = "Album"
        case title = "Title"
        case author = "Author"
        case by = "By"
        case creator = "Creator"
        case length = "Length"
        case offset = "Offset"
    }

    var lrcHeaders: [String] {
        var values: [String] = []
        if let artist, !artist.isEmpty { values.append("[ar:\(artist)]") }
        if let album, !album.isEmpty { values.append("[al:\(album)]") }
        if let title, !title.isEmpty { values.append("[ti:\(title)]") }
        if let author, !author.isEmpty { values.append("[author:\(author)]") }
        if let by, !by.isEmpty { values.append("[by:\(by)]") }
        if let creator, !creator.isEmpty { values.append("[re:\(creator)]") }
        if let length, length > 0 {
            values.append("[length:\(Self.formatTimestamp(Double(length) / 10_000_000))]")
        }
        if let offset, offset != 0 {
            values.append("[offset:\(offset / 10_000)]")
        }
        return values
    }

    private static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let milliseconds = max(0, (seconds * 1_000).rounded()).finiteInt()
        return String(
            format: "%02d:%02d.%03d",
            milliseconds / 60_000,
            (milliseconds % 60_000) / 1_000,
            milliseconds % 1_000
        )
    }
}

private struct JellyfinLyricLine: Decodable {
    let text: String?
    let start: Int64?
    let cues: [JellyfinLyricCue]?

    enum CodingKeys: String, CodingKey {
        case text = "Text"
        case start = "Start"
        case cues = "Cues"
    }

    var editableLine: String? {
        guard let text, !text.isEmpty else { return nil }
        let orderedCues = (cues ?? []).sorted { ($0.position ?? 0) < ($1.position ?? 0) }
        if !orderedCues.isEmpty {
            let characters = Array(text)
            var body = ""
            for (index, cue) in orderedCues.enumerated() {
                guard let cueStart = cue.start else { continue }
                let startIndex = min(max(0, cue.position ?? 0), characters.count)
                let fallbackEnd = index + 1 < orderedCues.count
                    ? orderedCues[index + 1].position ?? characters.count
                    : characters.count
                let endIndex = min(max(startIndex, cue.endPosition ?? fallbackEnd), characters.count)
                guard startIndex < endIndex else { continue }
                body += "<\(Self.formatTicks(cueStart))>"
                body += String(characters[startIndex..<endIndex])
            }
            if let end = orderedCues.last?.end {
                body += "<\(Self.formatTicks(end))>"
            }
            guard !body.isEmpty else { return nil }
            let lineStart = start ?? orderedCues.first?.start ?? 0
            return "[\(Self.formatTicks(lineStart))]" + body
        }
        guard let start else { return text }
        return "[\(Self.formatTicks(start))]" + text
    }

    private static func formatTicks(_ ticks: Int64) -> String {
        let milliseconds = max(0, (Double(ticks) / 10_000).rounded()).finiteInt()
        return String(
            format: "%02d:%02d.%03d",
            milliseconds / 60_000,
            (milliseconds % 60_000) / 1_000,
            milliseconds % 1_000
        )
    }
}

private struct JellyfinLyricCue: Decodable {
    let position: Int?
    let endPosition: Int?
    let start: Int64?
    let end: Int64?

    enum CodingKeys: String, CodingKey {
        case position = "Position"
        case endPosition = "EndPosition"
        case start = "Start"
        case end = "End"
    }
}

private struct PlexServerInfoResponse: Decodable {
    let mediaContainer: PlexServerInfoPayload

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }
}

private struct PlexServerInfoPayload: Decodable {
    let friendlyName: String?
    let machineIdentifier: String?
    let version: String?
    let apiVersion: String?
    let myPlexSigninState: String?
}

private struct PlexLibraryResponse: Decodable {
    let mediaContainer: PlexLibraryContainer

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }
}

private struct PlexLibraryContainer: Decodable {
    let directories: [PlexLibraryDirectory]

    enum CodingKeys: String, CodingKey {
        case directories = "Directory"
    }
}

private struct PlexLibraryDirectory: Decodable {
    let key: String
    let title: String
    let type: String
    let locations: [PlexLibraryLocation]

    enum CodingKeys: String, CodingKey {
        case key
        case title
        case type
        case locations = "Location"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        title = try container.decode(String.self, forKey: .title)
        type = try container.decode(String.self, forKey: .type)
        locations = try container.decodeIfPresent([PlexLibraryLocation].self, forKey: .locations) ?? []
    }
}

private struct PlexLibraryLocation: Decodable {
    let path: String
}

private struct PlexTrackResponse: Decodable {
    let mediaContainer: PlexTrackContainer

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }

    var items: [PlexAudioItem] { mediaContainer.metadata }
    var totalCount: Int? { mediaContainer.totalSize }
}

private struct PlexTrackContainer: Decodable {
    let metadata: [PlexAudioItem]
    let totalSize: Int?

    enum CodingKeys: String, CodingKey {
        case metadata = "Metadata"
        case totalSize
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Plex leaves `Metadata` out of an empty page, which is what asking
        // past a section's end returns.
        metadata = try container.decodeIfPresent([PlexAudioItem].self, forKey: .metadata) ?? []
        totalSize = try container.decodeIfPresent(Int.self, forKey: .totalSize)
    }
}

private struct PlexHistoryResponse: Decodable {
    let mediaContainer: PlexHistoryContainer

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }

    var items: [PlexHistoryItem] { mediaContainer.metadata }
    var totalCount: Int? { mediaContainer.totalSize }
    var offset: Int? { mediaContainer.offset }
}

private struct PlexHistoryContainer: Decodable {
    let metadata: [PlexHistoryItem]
    let totalSize: Int?
    let size: Int?
    let offset: Int?

    enum CodingKeys: String, CodingKey {
        case metadata = "Metadata"
        case totalSize
        case size
        case offset
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalSize = try container.decodeLossyIntIfPresent(forKey: .totalSize)
        size = try container.decodeLossyIntIfPresent(forKey: .size)
        offset = try container.decodeLossyIntIfPresent(forKey: .offset)
        if let decoded = try container.decodeIfPresent([PlexHistoryItem].self, forKey: .metadata) {
            metadata = decoded
        } else if size == 0 || totalSize == 0 {
            metadata = []
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.metadata,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing Plex history Metadata")
            )
        }
    }
}

private struct PlexHistoryItem: Decodable {
    let historyKey: String
    let ratingKey: String
    let title: String
    let parentTitle: String?
    let grandparentTitle: String?
    let type: String
    let viewedAt: Int
    let accountID: String?

    enum CodingKeys: String, CodingKey {
        case historyKey
        case ratingKey
        case title
        case parentTitle
        case grandparentTitle
        case type
        case viewedAt
        case accountID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        historyKey = try container.decode(String.self, forKey: .historyKey)
        ratingKey = try container.decodeLossyString(forKey: .ratingKey)
        title = try container.decode(String.self, forKey: .title)
        parentTitle = try container.decodeIfPresent(String.self, forKey: .parentTitle)
        grandparentTitle = try container.decodeIfPresent(String.self, forKey: .grandparentTitle)
        type = try container.decode(String.self, forKey: .type)
        viewedAt = try container.decodeLossyInt(forKey: .viewedAt)
        accountID = try container.decodeLossyStringIfPresent(forKey: .accountID)
    }
}

private struct PlexAudioItem: Decodable {
    var statisticsLibraryID: String? = nil
    let librarySectionID: String?
    let ratingKey: String
    let title: String
    /// Epoch seconds the server recorded this track at. Only the catalogue
    /// probe reads it, to tell a section that gained tracks from one that did
    /// not when the count alone cannot.
    let addedAt: Int?
    let parentRatingKey: String?
    let grandparentRatingKey: String?
    let parentTitle: String?
    let grandparentTitle: String?
    let originalTitle: String?
    let index: Int?
    let parentIndex: Int?
    let year: Int?
    let duration: Int?
    let thumb: String?
    let grandparentThumb: String?
    let genres: [String]?
    let media: [PlexMedia]?
    let viewCount: Int?
    let lastViewedAt: Int?

    enum CodingKeys: String, CodingKey {
        case librarySectionID
        case ratingKey
        case title
        case addedAt
        case parentRatingKey
        case grandparentRatingKey
        case parentTitle
        case grandparentTitle
        case originalTitle
        case index
        case parentIndex
        case year
        case duration
        case thumb
        case grandparentThumb
        case media = "Media"
        case genre = "Genre"
        case viewCount
        case lastViewedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        librarySectionID = try container.decodeLossyStringIfPresent(forKey: .librarySectionID)
        ratingKey = try container.decode(String.self, forKey: .ratingKey)
        title = try container.decode(String.self, forKey: .title)
        // Plex sends this one as a number on some builds and as a numeric
        // string on others, like the view counters below it.
        addedAt = try container.decodeLossyIntIfPresent(forKey: .addedAt)
        parentRatingKey = try container.decodeIfPresent(String.self, forKey: .parentRatingKey)
        grandparentRatingKey = try container.decodeIfPresent(String.self, forKey: .grandparentRatingKey)
        parentTitle = try container.decodeIfPresent(String.self, forKey: .parentTitle)
        grandparentTitle = try container.decodeIfPresent(String.self, forKey: .grandparentTitle)
        originalTitle = try container.decodeIfPresent(String.self, forKey: .originalTitle)
        index = try container.decodeIfPresent(Int.self, forKey: .index)
        parentIndex = try container.decodeIfPresent(Int.self, forKey: .parentIndex)
        year = try container.decodeIfPresent(Int.self, forKey: .year)
        duration = try container.decodeIfPresent(Int.self, forKey: .duration)
        thumb = try container.decodeIfPresent(String.self, forKey: .thumb)
        grandparentThumb = try container.decodeIfPresent(String.self, forKey: .grandparentThumb)
        media = try container.decodeIfPresent([PlexMedia].self, forKey: .media)
        genres = try container.decodeIfPresent([PlexGenre].self, forKey: .genre)?.map(\.tag)
        viewCount = try container.decodeLossyIntIfPresent(forKey: .viewCount)
        lastViewedAt = try container.decodeLossyIntIfPresent(forKey: .lastViewedAt)
    }
}

private extension KeyedDecodingContainer {
    func decodeLossyInt(forKey key: Key) throws -> Int {
        if let value = try? decode(Int.self, forKey: key) { return value }
        if let value = try? decode(String.self, forKey: key), let parsed = Int(value) { return parsed }
        throw DecodingError.dataCorruptedError(
            forKey: key,
            in: self,
            debugDescription: "Expected an integer or integer string"
        )
    }

    func decodeLossyIntIfPresent(forKey key: Key) throws -> Int? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeLossyInt(forKey: key)
    }

    func decodeLossyString(forKey key: Key) throws -> String {
        if let value = try? decode(String.self, forKey: key) { return value }
        if let value = try? decode(Int.self, forKey: key) { return String(value) }
        throw DecodingError.dataCorruptedError(
            forKey: key,
            in: self,
            debugDescription: "Expected a string or integer"
        )
    }

    func decodeLossyStringIfPresent(forKey key: Key) throws -> String? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        return try decodeLossyString(forKey: key)
    }
}

private struct PlexGenre: Decodable {
    let tag: String
}

private struct PlexMedia: Decodable {
    let bitrate: Int?
    let container: String?
    let audioCodec: String?
    let parts: [PlexPart]?

    enum CodingKeys: String, CodingKey {
        case bitrate
        case container
        case audioCodec
        case parts = "Part"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bitrate = try container.decodeIfPresent(Int.self, forKey: .bitrate)
        self.container = try container.decodeIfPresent(String.self, forKey: .container)
        // 只用来分有损无损;类型不对时当作没给,别拖垮整页曲目。
        audioCodec = try? container.decodeIfPresent(String.self, forKey: .audioCodec)
        parts = try container.decodeIfPresent([PlexPart].self, forKey: .parts)
    }
}

private struct PlexPart: Decodable {
    let key: String?
    let file: String?
    let size: Int?
    let streams: [PlexStream]?

    enum CodingKeys: String, CodingKey {
        case key
        case file
        case size
        case streams = "Stream"
    }
}

private struct PlexStream: Decodable {
    // 可选: 个别 Stream(歌词/封面流)或老版 Plex 可能缺该字段, 非可选会让
    // 整页 PlexTrackResponse 解码失败 → 该源永远扫不出歌。streamType == 2 是音频。
    let streamType: Int?
    let samplingRate: Int?
    let codec: String?
    let bitDepth: Int?

    enum CodingKeys: String, CodingKey {
        case streamType
        case samplingRate
        case codec
        case bitDepth
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        streamType = try container.decodeIfPresent(Int.self, forKey: .streamType)
        samplingRate = try container.decodeIfPresent(Int.self, forKey: .samplingRate)
        // 编码与位深只用于标音质;类型不对时当作没给,别拖垮整页曲目。
        codec = try? container.decodeIfPresent(String.self, forKey: .codec)
        bitDepth = try? container.decodeIfPresent(Int.self, forKey: .bitDepth)
    }
}

private struct PlexPlaylistResponse: Decodable {
    let mediaContainer: PlexPlaylistContainer

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }
}

private struct PlexPlaylistContainer: Decodable {
    let playlists: [PlexPlaylistSummary]
    let totalSize: Int?
    let size: Int?

    enum CodingKeys: String, CodingKey {
        case playlists = "Metadata"
        case totalSize
        case size
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalSize = try container.decodeIfPresent(Int.self, forKey: .totalSize)
        size = try container.decodeIfPresent(Int.self, forKey: .size)
        if let decoded = try container.decodeIfPresent([PlexPlaylistSummary].self, forKey: .playlists) {
            playlists = decoded
        } else if size == 0 || totalSize == 0 {
            playlists = []
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.playlists,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing Plex playlist Metadata")
            )
        }
    }
}

/// 歌单列表里的一条。解码从不失败: 缺 ratingKey、缺标题或类型的那条照样占一个
/// 位置(翻页按它数), 由调用方决定怎么办; ratingKey 写成数字也认。
private struct PlexPlaylistSummary: Decodable {
    let ratingKey: String?
    let title: String?
    let summary: String?
    let playlistType: String?
    let thumb: String?
    /// 智能歌单按规则生成,不能手动加歌。JSON 里是布尔值,老版本也见过写成 0/1。
    let isSmart: Bool

    enum CodingKeys: String, CodingKey {
        case ratingKey
        case title
        case summary
        case playlistType
        case thumb
        case smart
    }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        ratingKey = container.flatMap { PlexFlexibleKey.decode($0, .ratingKey) }
        title = (try? container?.decodeIfPresent(String.self, forKey: .title)) ?? nil
        summary = try? container?.decode(String.self, forKey: .summary)
        playlistType = (try? container?.decodeIfPresent(String.self, forKey: .playlistType)) ?? nil
        thumb = (try? container?.decodeIfPresent(String.self, forKey: .thumb)) ?? nil
        if let flag = (try? container?.decodeIfPresent(Bool.self, forKey: .smart)) ?? nil {
            isSmart = flag
        } else if let number = (try? container?.decodeIfPresent(Int.self, forKey: .smart)) ?? nil {
            isSmart = number != 0
        } else {
            isSmart = ((try? container?.decodeIfPresent(String.self, forKey: .smart)) ?? nil) == "1"
        }
    }

    var displayTitle: String? {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

private enum PlexFlexibleKey {
    static func decode<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> String? {
        if let text = try? container.decode(String.self, forKey: key) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = try? container.decode(Int64.self, forKey: key) { return String(number) }
        return nil
    }
}

private struct PlexPlaylistItemsResponse: Decodable {
    let mediaContainer: PlexPlaylistItemsContainer

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }
}

private struct PlexPlaylistItemsContainer: Decodable {
    let tracks: [PlexPlaylistTrack]
    let totalSize: Int?
    let size: Int?

    enum CodingKeys: String, CodingKey {
        case tracks = "Metadata"
        case totalSize
        case size
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalSize = try container.decodeIfPresent(Int.self, forKey: .totalSize)
        size = try container.decodeIfPresent(Int.self, forKey: .size)
        if let decoded = try container.decodeIfPresent([PlexPlaylistTrack].self, forKey: .tracks) {
            tracks = decoded
        } else if size == 0 || totalSize == 0 {
            tracks = []
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.tracks,
                .init(codingPath: decoder.codingPath, debugDescription: "Missing Plex playlist item Metadata")
            )
        }
    }
}

/// 收藏（评分达标的曲目）只要 ratingKey, 和歌单明细一样逐条读: 一首的标题、年份写怪了
/// 只让它自己读不出, 不作废整页收藏。
private struct PlexFavoriteTrackResponse: Decodable {
    let mediaContainer: Container

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }

    struct Container: Decodable {
        let metadata: [PlexFavoriteTrack]
        let totalSize: Int?

        enum CodingKeys: String, CodingKey {
            case metadata = "Metadata"
            case totalSize
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // 越过末尾的空页 Plex 不给 `Metadata`。
            metadata = try container.decodeIfPresent([PlexFavoriteTrack].self, forKey: .metadata) ?? []
            totalSize = try container.decodeIfPresent(Int.self, forKey: .totalSize)
        }
    }

    var items: [PlexFavoriteTrack] { mediaContainer.metadata }
    var totalCount: Int? { mediaContainer.totalSize }
}

/// 歌单明细里的一条, 只要 ratingKey; 读不出的那条记为 nil, 不作废整页。
private struct PlexPlaylistTrack: Decodable {
    let ratingKey: String?
    let title: String?
    let artist: String?
    let album: String?
    let duration: Double?

    enum CodingKeys: String, CodingKey {
        case ratingKey
        case title, grandparentTitle, parentTitle, duration, originalTitle
    }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        ratingKey = container.flatMap { PlexFlexibleKey.decode($0, .ratingKey) }
        title = try? container?.decode(String.self, forKey: .title)
        artist = container.flatMap { PlexFlexibleKey.decode($0, .originalTitle) ?? PlexFlexibleKey.decode($0, .grandparentTitle) }
        album = try? container?.decode(String.self, forKey: .parentTitle)
        duration = (try? container?.decode(Double.self, forKey: .duration)).map { $0 / 1_000 }
    }

    var playlistTrack: ExternalPlaylistTrack? {
        ratingKey.map { ExternalPlaylistTrack(title: title ?? "", artists: artist.map { [$0] } ?? [],
                                             album: album, duration: duration, externalID: $0) }
    }
}

extension MediaServerSource: ServerCatalogChangeDetectingConnector {
    /// "Did the catalogue change?" without reading it: one total-plus-newest
    /// request per music library catches rows arriving or leaving, and on
    /// Jellyfin/Emby one `MinDateLastSaved` count per library catches edited
    /// rows. Plex has no expressible "saved since" filter, so a tag edited on a
    /// Plex server still waits for the next scan.
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await connect()
        lastServerDateHeader = nil
        let layout = try await measureCatalogLayout()
        let serverObservedAt = lastServerDateHeader.flatMap(ServerClockPolicy.date(fromHTTPDateHeader:))
        let totalCount = MediaServerCatalogPagingPolicy.totalCount(
            segmentCounts: layout.segments.map(\.count)
        )
        var changedItemCount: Int?
        if let changedSince, kind != .plex {
            do {
                var count = 0
                for segment in layout.segments where segment.count > 0 {
                    count += try await fetchModifiedAudioItemCount(
                        parentID: segment.library.id,
                        since: changedSince
                    )
                }
                changedItemCount = ServerCatalogChangeWindowPolicy.usableChangedItemCount(
                    count,
                    totalItemCount: totalCount
                )
            } catch PagedSongCatalogError.unavailable {
                changedItemCount = nil
            }
        }
        return ServerCatalogScanStatus(
            isScanning: false,
            itemCount: Int64(totalCount),
            lastCompletedScanAt: nil,
            contentRevision: layout.revision,
            changedItemCount: changedItemCount,
            serverObservedAt: serverObservedAt
        )
    }
}

extension MediaServerSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftInLastWalk = false }
        return catalogDriftInLastWalk
    }
}

/// 专辑、艺人在服务器上的「简介」:Jellyfin / Emby 的 Overview,Plex 的 summary。
/// 由某一首歌反查它所在的专辑、它的专辑艺人。
protocol LibraryInsightServerConnector: MusicSourceConnector {
    func collectionOverview(_ collection: LibraryInsightKind, for song: Song) async throws -> String?
    func writeCollectionOverview(
        _ summary: String,
        tags: [String],
        collection: LibraryInsightKind,
        for song: Song
    ) async throws
}

extension MediaServerSource: LibraryInsightServerConnector {
    func collectionOverview(_ collection: LibraryInsightKind, for song: Song) async throws -> String? {
        try await connect()
        guard let songItemID = itemID(from: song.filePath) else {
            throw SourceError.fileNotFound(song.filePath)
        }
        switch kind {
        case .jellyfin, .emby:
            guard let targetID = try await jellyfinOrEmbyCollectionID(collection, songItemID: songItemID) else {
                return nil
            }
            return try await jellyfinOrEmbyItem(targetID)["Overview"] as? String
        case .plex:
            guard let key = try await plexCollectionKey(collection, songRatingKey: songItemID) else { return nil }
            return try await plexSummary(ratingKey: key)
        }
    }

    func writeCollectionOverview(
        _ summary: String,
        tags: [String],
        collection: LibraryInsightKind,
        for song: Song
    ) async throws {
        try await connect()
        guard let songItemID = itemID(from: song.filePath) else {
            throw SourceError.fileNotFound(song.filePath)
        }
        switch kind {
        case .jellyfin, .emby:
            guard let targetID = try await jellyfinOrEmbyCollectionID(collection, songItemID: songItemID) else {
                throw SourceError.fileNotFound(song.filePath)
            }
            var item = try await jellyfinOrEmbyItem(targetID)
            item["Overview"] = summary
            // 只加不删:服务器上原有的标签留着。
            var existingTags = (item["Tags"] as? [String]) ?? []
            for tag in tags where !existingTags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                existingTags.append(tag)
            }
            item["Tags"] = existingTags
            // 锁住简介,免得服务器下次刷新元数据时用网上抓来的换掉。
            var locked = (item["LockedFields"] as? [String]) ?? []
            if !summary.isEmpty, !locked.contains("Overview") { locked.append("Overview") }
            item["LockedFields"] = locked
            let body = try SafeJSONSerialization.data(withJSONObject: item)
            _ = try await performRequest(path: "/Items/\(targetID)", method: "POST", body: body)
            let stored = try await jellyfinOrEmbyItem(targetID)["Overview"] as? String
            guard Self.sameOverview(stored, summary) else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
            }
        case .plex:
            guard let key = try await plexCollectionKey(collection, songRatingKey: songItemID) else {
                throw SourceError.fileNotFound(song.filePath)
            }
            _ = try await performRequest(
                path: "/library/metadata/\(key)",
                method: "PUT",
                queryItems: [
                    URLQueryItem(name: "summary", value: summary),
                    URLQueryItem(name: "summary.locked", value: summary.isEmpty ? "0" : "1")
                ],
                contentType: "application/octet-stream",
                accept: "*/*"
            )
            let stored = try await plexSummary(ratingKey: key)
            guard Self.sameOverview(stored, summary) else {
                throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
            }
        }
    }

    private static func sameOverview(_ stored: String?, _ expected: String) -> Bool {
        func comparable(_ text: String?) -> String {
            (text ?? "")
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return comparable(stored) == comparable(expected)
    }

    private func jellyfinOrEmbyItem(_ id: String) async throws -> [String: Any] {
        let path: String
        switch kind {
        case .jellyfin:
            path = "/Items/\(id)"
        case .emby:
            guard let userID else { throw SourceError.authenticationFailed }
            path = "/Users/\(userID)/Items/\(id)"
        case .plex:
            throw SourceError.connectionFailed("Invalid media-server item route")
        }
        let data = try await performRequest(path: path)
        guard let item = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceError.connectionFailed("Invalid item metadata response")
        }
        return item
    }

    /// 歌曲所在的专辑,或它的专辑艺人(没有就取第一位演出艺人)。
    private func jellyfinOrEmbyCollectionID(
        _ collection: LibraryInsightKind,
        songItemID: String
    ) async throws -> String? {
        let song = try await jellyfinOrEmbyItem(songItemID)
        switch collection {
        case .album:
            return song["AlbumId"] as? String
        case .artist:
            let albumArtists = song["AlbumArtists"] as? [[String: Any]]
            let artists = song["ArtistItems"] as? [[String: Any]]
            return (albumArtists?.first?["Id"] ?? artists?.first?["Id"]) as? String
        }
    }

    private func plexCollectionKey(_ collection: LibraryInsightKind, songRatingKey: String) async throws -> String? {
        let track = try await fetchPlexTrack(ratingKey: songRatingKey)
        return collection == .album ? track.parentRatingKey : track.grandparentRatingKey
    }

    private func plexSummary(ratingKey: String) async throws -> String? {
        let data = try await performRequest(path: "/library/metadata/\(ratingKey)")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = root["MediaContainer"] as? [String: Any],
              let metadata = container["Metadata"] as? [[String: Any]] else { return nil }
        return metadata.first?["summary"] as? String
    }
}

/// One read may recover its rejected session once within the executor budget.
private actor MediaRequestRecovery {
    private var used = false
    func claim() -> Bool {
        guard !used else { return false }
        used = true
        return true
    }
}

extension MediaServerSource: ServerPlaylistDescriptionConnector {
    func updateServerPlaylistDescription(id: String, description: String) async throws -> ServerPlaylist {
        guard !id.isEmpty, !id.contains("/"), id != ".", id != ".." else {
            throw ServerPlaylistAppendError.readOnly
        }
        try await connect()
        let text = PlaylistDescriptionPolicy.normalized(description)
        let refreshed: ServerPlaylist
        switch kind {
        case .plex:
            let current = try await plexPlaylistDetail(id: id)
            guard !current.isReadOnly else { throw ServerPlaylistAppendError.readOnly }
            _ = try await performRequest(path: "/playlists/\(id)", method: "PUT",
                queryItems: [URLQueryItem(name: "summary", value: text)])
            refreshed = try await plexPlaylistDetail(id: id)
        case .jellyfin, .emby:
            guard let userID else { throw SourceError.authenticationFailed }
            var item = try await jellyfinOrEmbyItem(id)
            guard (item["Type"] as? String)?.caseInsensitiveCompare("Playlist") == .orderedSame else {
                throw ServerPlaylistAppendError.readOnly
            }
            item["Overview"] = text
            _ = try await performRequest(path: "/Items/\(id)", method: "POST",
                body: SafeJSONSerialization.data(withJSONObject: item))
            refreshed = try await jellyfinOrEmbyPlaylistDetail(id: id, userID: userID)
        }
        guard PlaylistDescriptionPolicy.normalized(refreshed.descriptionText ?? "") == text else {
            throw SourceError.connectionFailed(String(localized: "metadata_writeback_media_readback_mismatch"))
        }
        return refreshed
    }
}

// MARK: - 回报播放 (ServerScrobblingConnector)

/// Jellyfin / Emby / Plex 只报「已播放」:Jellyfin / Emby 的开始播放(`/Sessions/Playing`)
/// 本身就会把播放次数加一,两样都报会算两次;Plex 的 `/:/timeline` 要一直报进度,
/// 只报开头会在服务器上留下一个停在 0 秒的会话。
extension MediaServerSource: ServerScrobblingConnector {
    func scrobble(songPath: String, submission: Bool, playedAt: Date) async throws {
        guard submission else { return }
        guard let itemID = itemID(from: songPath), !itemID.isEmpty, itemID != ".", itemID != ".." else {
            throw ServerPlaybackReportError.invalidSongReference
        }
        try await connect()
        switch kind {
        case .plex:
            try await sendPlaybackReport { _ in
                MediaServerPlaybackReportRequest.plexScrobble(ratingKey: itemID)
            }
        case .emby:
            try await sendPlaybackReport { userID in
                MediaServerPlaybackReportRequest.embyPlayed(userID: userID, itemID: itemID, playedAt: playedAt)
            }
        case .jellyfin:
            do {
                try await sendPlaybackReport { userID in
                    MediaServerPlaybackReportRequest.jellyfinPlayed(userID: userID, itemID: itemID, playedAt: playedAt)
                }
            } catch ServerPlaybackReportError.httpStatus(404) {
                // 旧路径哪天被拿掉时走 10.9 起的新路径;这首真不在了,新路径照样 404。
                try await sendPlaybackReport { userID in
                    MediaServerPlaybackReportRequest.jellyfinUserPlayedItem(
                        userID: userID,
                        itemID: itemID,
                        playedAt: playedAt
                    )
                }
            }
        }
    }

    /// 发一次回报,服务器回的状态原样带出去(待补报队列靠它分辨要不要留着)。
    /// 用户名密码登录的会话被拒(401/403)时服务器没记这一次,换个会话再发一次。
    private func sendPlaybackReport(
        _ makeRequest: (_ userID: String) -> MediaServerPlaybackReportRequest
    ) async throws {
        var reauthenticated = false
        while true {
            guard let userID else { throw SourceError.authenticationFailed }
            let request = makeRequest(userID)
            do {
                _ = try await performUnscheduledRequest(
                    path: request.path,
                    method: request.method,
                    queryItems: request.queryItems,
                    preservesHTTPFailure: true
                )
                return
            } catch let failure as HTTPResponseFailure {
                if [401, 403].contains(failure.statusCode), !reauthenticated,
                   kind != .plex, authType != .apiKey {
                    reauthenticated = true
                    discardRejectedSession()
                    try await connect()
                    continue
                }
                throw ServerPlaybackReportError.httpStatus(failure.statusCode)
            }
        }
    }
}

// MARK: - 服务器管理(Jellyfin、Emby)

extension MediaServerSource: ServerAdminConnector {
    private var supportsUserAdmin: Bool { kind == .jellyfin || kind == .emby }

    /// 管理接口一律保留 HTTP 状态:403 是「不是管理员」,400 带着服务器给的原因。
    private func adminRequest(
        _ path: String, method: String = "GET", body: Data? = nil, creatingUserNamed name: String? = nil
    ) async throws -> Data {
        guard supportsUserAdmin else { throw ServerAdmin.Failure.unavailable }
        try await connect()
        do {
            return try await performUnscheduledRequest(
                path: path, method: method, body: body, preservesHTTPFailure: true
            )
        } catch let failure as HTTPResponseFailure {
            let reason = MediaServerUserAdminPayloads.failure(status: failure.statusCode, body: failure.body)
            // Some Jellyfin versions return the same HTTP 400 text for duplicate names and other invalid input.
            if kind == .jellyfin, let name, [400, 409].contains(failure.statusCode), case .rejected = reason,
               let users = try? await serverAdminUsers(),
               users.contains(where: { $0.userName.caseInsensitiveCompare(name) == .orderedSame }) {
                throw ServerAdmin.Failure.duplicateName
            }
            throw reason
        }
    }

    func serverAdminAccess() async throws -> ServerAdmin.Access? {
        guard supportsUserAdmin else { return nil }
        try await connect()
        guard let userID else { return nil }
        let data = try await adminRequest("/Users/\(userID)")
        return ServerAdmin.Access(
            userID: userID,
            username: username,
            isAdmin: try MediaServerUserAdminPayloads.isAdministrator(userData: data),
            editsDisplayName: false,
            editsEmail: false
        )
    }

    func serverAdminUsers() async throws -> [ServerAdmin.User] {
        try MediaServerUserAdminPayloads.users(from: try await adminRequest("/Users"))
    }

    func serverAdminLibraries() async throws -> [ServerAdmin.Library]? {
        try MediaServerUserAdminPayloads.libraries(from: try await adminRequest("/Library/MediaFolders"))
    }

    func createServerAdminUser(_ draft: ServerAdmin.Draft) async throws {
        let password = draft.password ?? ""
        let created = try await adminRequest(
            "/Users/New", method: "POST",
            body: try MediaServerUserAdminPayloads.newUserBody(name: draft.userName, password: password),
            creatingUserNamed: draft.userName
        )
        guard let json = try? JSONSerialization.jsonObject(with: created) as? [String: Any],
              let id = json["Id"] as? String, !id.isEmpty else {
            throw ServerAdmin.Failure.invalidResponse
        }
        // Emby 新建时不收密码,建完再设一次;Jellyfin 设两次也一样。
        if !password.isEmpty {
            _ = try await adminRequest(
                "/Users/\(id)/Password", method: "POST",
                body: try MediaServerUserAdminPayloads.passwordBody(userID: id, newPassword: password)
            )
        }
        if draft.isAdmin || draft.libraryIDs != nil {
            try await applyAdminPolicy(userID: id, isAdmin: draft.isAdmin, libraryIDs: draft.libraryIDs)
        }
    }

    func updateServerAdminUser(id: String, _ draft: ServerAdmin.Draft) async throws {
        if let password = draft.password, !password.isEmpty {
            _ = try await adminRequest(
                "/Users/\(id)/Password", method: "POST",
                body: try MediaServerUserAdminPayloads.passwordBody(userID: id, newPassword: password)
            )
        }
        try await applyAdminPolicy(userID: id, isAdmin: draft.isAdmin, libraryIDs: draft.libraryIDs)
    }

    func deleteServerAdminUser(id: String) async throws {
        guard id != userID else { throw ServerAdmin.Failure.rejected(nil) }
        _ = try await adminRequest("/Users/\(id)", method: "DELETE")
    }

    /// 策略要整份发回去,所以先读这个用户现在的策略,只改管理员与库这两项。
    private func applyAdminPolicy(userID id: String, isAdmin: Bool, libraryIDs: [String]?) async throws {
        let current = try await adminRequest("/Users/\(id)")
        let body = try MediaServerUserAdminPayloads.policyUpdate(userData: current, isAdmin: isAdmin, libraryIDs: libraryIDs)
        _ = try await adminRequest("/Users/\(id)/Policy", method: "POST", body: body)
    }
}

private struct PlexHubSearchResponse: Decodable {
    struct Container: Decodable {
        let hubs: [Hub]

        enum CodingKeys: String, CodingKey {
            case hubs = "Hub"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hubs = try container.decodeIfPresent([Hub].self, forKey: .hubs) ?? []
        }
    }

    struct Hub: Decodable {
        let type: String?
        let metadata: [PlexAudioItem]

        enum CodingKeys: String, CodingKey {
            case type
            case metadata = "Metadata"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decodeIfPresent(String.self, forKey: .type)
            metadata = try container.decodeIfPresent([PlexAudioItem].self, forKey: .metadata) ?? []
        }
    }

    let mediaContainer: Container

    enum CodingKeys: String, CodingKey {
        case mediaContainer = "MediaContainer"
    }
}

extension MediaServerSource: ServerSongSearchingConnector {
    func searchServerSongs(query: String, limit: Int) async throws -> [Song] {
        guard let trimmed = ServerSearchAvailabilityPolicy.normalizedQuery(query) else { return [] }
        let capped = max(1, min(limit, 500))
        try await connect()

        let libraries = preferredLibraries(from: try await fetchLibraries())
            .filter { $0.contentKind != .audiobooks }
        guard !libraries.isEmpty else { return [] }

        switch kind {
        case .jellyfin, .emby:
            return try await searchJellyfinOrEmbySongs(query: trimmed, libraries: libraries, limit: capped)
        case .plex:
            return try await searchPlexSongs(query: trimmed, libraries: libraries, limit: capped)
        }
    }

    private func searchJellyfinOrEmbySongs(
        query: String,
        libraries: [Library],
        limit: Int
    ) async throws -> [Song] {
        guard let userID else { throw SourceError.authenticationFailed }
        var songs: [Song] = []
        var seenIDs = Set<String>()

        for library in libraries {
            try Task.checkCancellation()
            let remaining = limit - songs.count
            guard remaining > 0 else { break }
            let data = try await performRequest(
                path: "/Users/\(userID)/Items",
                queryItems: [
                    URLQueryItem(name: "ParentId", value: library.id),
                    URLQueryItem(name: "IncludeItemTypes", value: "Audio"),
                    URLQueryItem(name: "Recursive", value: "true"),
                    URLQueryItem(name: "searchTerm", value: query),
                    URLQueryItem(name: "Fields", value: Self.catalogItemFields),
                    URLQueryItem(name: "EnableUserData", value: "true"),
                    URLQueryItem(name: "Limit", value: String(remaining)),
                ]
            )
            let response = try decoder.decode(ItemResponse.self, from: data)
            for item in response.items {
                guard seenIDs.insert(item.id).inserted else { continue }
                songs.append(buildSong(from: item, dateAddedFallback: Date(), library: library))
                if songs.count >= limit { break }
            }
        }
        return songs
    }

    private func searchPlexSongs(
        query: String,
        libraries: [Library],
        limit: Int
    ) async throws -> [Song] {
        let librariesByID = Dictionary(libraries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var songs: [Song] = []
        var seenIDs = Set<String>()

        do {
            let data = try await performRequest(
                path: "/hubs/search",
                queryItems: [
                    URLQueryItem(name: "query", value: query),
                    URLQueryItem(name: "limit", value: String(limit)),
                ]
            )
            let response = try decoder.decode(PlexHubSearchResponse.self, from: data)
            for hub in response.mediaContainer.hubs where hub.type?.lowercased() == "track" {
                for item in hub.metadata {
                    guard seenIDs.insert(item.ratingKey).inserted else { continue }
                    let resolvedLibrary: Library?
                    if let sectionID = item.librarySectionID, !sectionID.isEmpty {
                        resolvedLibrary = librariesByID[sectionID]
                    } else {
                        resolvedLibrary = libraries.first
                    }
                    guard let library = resolvedLibrary else { continue }
                    plexItems[item.ratingKey] = item
                    songs.append(buildSong(from: item, library: library))
                    if songs.count >= limit { return songs }
                }
            }
            return songs
        } catch is CancellationError {
            throw CancellationError()
        } catch SourceError.authenticationFailed {
            throw SourceError.authenticationFailed
        } catch {
            // Fall back to per-section title search when /hubs/search is unavailable.
        }

        for library in libraries {
            try Task.checkCancellation()
            let remaining = limit - songs.count
            guard remaining > 0 else { break }
            let data = try await performRequest(
                path: "/library/sections/\(library.id)/all",
                queryItems: [
                    URLQueryItem(name: "type", value: "10"),
                    URLQueryItem(name: "title", value: query),
                    URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
                    URLQueryItem(name: "X-Plex-Container-Size", value: String(remaining)),
                ]
            )
            let response = try decoder.decode(PlexTrackResponse.self, from: data)
            for item in response.mediaContainer.metadata {
                guard seenIDs.insert(item.ratingKey).inserted else { continue }
                plexItems[item.ratingKey] = item
                songs.append(buildSong(from: item, library: library))
                if songs.count >= limit { break }
            }
        }
        return songs
    }
}

extension MediaServerSource: ServerSongPathProvidingConnector {
    func fetchServerFilePath(for path: String) async throws -> String? {
        guard let itemID = itemID(from: path) else { return nil }
        try await connect()
        if kind == .plex {
            let item = try await fetchPlexTrack(ratingKey: itemID)
            return SongPathPresentationPolicy.providerPath(item.media?.first?.parts?.first?.file)
        }
        guard let userID else { throw SourceError.authenticationFailed }
        let data = try await performRequest(
            path: "/Users/\(userID)/Items/\(itemID)",
            queryItems: [URLQueryItem(name: "Fields", value: "Path,MediaSources")]
        )
        let item = try decoder.decode(AudioItem.self, from: data)
        return SongPathPresentationPolicy.providerPath(item.path)
            ?? SongPathPresentationPolicy.providerPath(item.mediaSources?.first?.path)
    }
}
