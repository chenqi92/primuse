import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// 百度网盘流式解析(逻辑 mirror iOS BaiduPanSource)。
///
/// 三步:① list 父目录按文件名找 `fs_id` ② filemetas 取 dlink ③ HEAD `dlink&access_token`
/// (UA=pan.baidu.com,不自动跳转)读 302 Location 得 CDN 直链。播放需带 UA/Referer
/// (走 resource loader)。song.filePath = 百度网盘完整路径。
public actor BaiduPanStreamResolver: StreamResolver {
    static let apiBase = "https://pan.baidu.com"
    public static let userAgent = "pan.baidu.com"
    public static let referer = "https://pan.baidu.com/"
    public static let maximumRedirects = HTTPMediaRedirectRequestPolicy.maximumRedirects
    static let pageSize = 1000

    @TaskLocal public static var diagnosticLogger: (@Sendable (String) -> Void)?
    #if canImport(OSLog)
    private static let osLogger = Logger(subsystem: "com.welape.primuse", category: "BaiduPanStreamResolver")
    #endif

    private struct DirectoryEntry: Sendable {
        let name: String
        let fsId: Int64
    }

    private struct DirectoryListing: Sendable {
        let entries: [DirectoryEntry]
        let rawCount: Int
        var isEmpty: Bool { rawCount == 0 }
    }

    private static let directoryListingTTL: Duration = .seconds(300)
    private static let maximumCachedDirectories = 128

    private var accessTokens: [String: String] = [:]
    private var accessTokenTasks: [String: (id: UUID, forceRefresh: Bool, task: Task<String, Error>)] = [:]
    private var directoryListings: [String: (listing: DirectoryListing, expiresAt: ContinuousClock.Instant)] = [:]
    private var directoryListingOrder: [String] = []
    private var directoryListingTasks: [String: (id: UUID, task: Task<DirectoryListing, Error>)] = [:]
    private let session: URLSession
    private let requests: CloudResolverRequests
    private let noRedirectSession: URLSession

    public init(session: URLSession? = nil, quotaRegistry: RequestQuotaRegistry = .shared) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        self.session = session ?? URLSession(configuration: cfg)
        self.requests = CloudResolverRequests(registry: quotaRegistry)
        self.noRedirectSession = URLSession(configuration: session?.configuration ?? cfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    public func invalidateSession(sourceID: String) async {
        accessTokens[sourceID] = nil
        accessTokenTasks.removeValue(forKey: sourceID)?.task.cancel()
        let prefix = sourceID + "\0"
        for key in directoryListings.keys where key.hasPrefix(prefix) { directoryListings[key] = nil }
        directoryListingOrder.removeAll { $0.hasPrefix(prefix) }
        for key in Array(directoryListingTasks.keys) where key.hasPrefix(prefix) {
            directoryListingTasks.removeValue(forKey: key)?.task.cancel()
        }
    }

    public func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        // 百度播放需 UA,不能直连;由 resolve 提供带头的结果。
        try await resolve(for: song, source: source, credential: credential).url
    }

    public func resolve(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> ResolvedStream {
        let cred = credential ?? SourceCredential()
        return try await CloudResolverRequests.$account.withValue(.init(source: source, credential: cred)) {
            let token = try await accessToken(for: source, cred: cred, forceRefresh: false)
            let cdn = try await resolveCdnURL(path: song.filePath, token: token)
            return ResolvedStream(url: cdn, headers: ["User-Agent": Self.userAgent, "Referer": Self.referer])
        }
    }

    // MARK: 解析链

    private func resolveCdnURL(path: String, token: String) async throws -> URL {
        guard let account = CloudResolverRequests.account else { throw StreamResolveError.missingCredential }
        let dlink = try await getDlink(path: path, token: token)
        let link = BaiduLinkAttempt(dlink: dlink)
        let initialURL = try Self.authenticatedDlink(dlink, token: token)
        let attempt = CloudResolverReadAttempt()
        return try await requests.execute(url: initialURL, account: account,
            replay: .idempotent, recover: { error in
                guard let failure = error as? HTTPResponseFailure,
                      [401, 403, 410].contains(failure.statusCode), failure.retryAfter == nil,
                      !failure.isRateLimited, await attempt.claimRecovery() else { return false }
                try await self.renew(account: account, rejectedToken: await attempt.token)
                let token = try await self.accessToken(for: account.source, cred: account.credential, forceRefresh: false)
                // Refresh the expired dlink only as authentication recovery. A
                // quota/transport failure must not restart the directory chain.
                let fresh = try await self.getDlink(path: path, token: token)
                await link.replace(with: fresh)
                return true
            }, operation: {
                let token = try await self.accessToken(for: account.source, cred: account.credential, forceRefresh: false)
                await attempt.record(token: token)
                let url = try Self.authenticatedDlink(await link.dlink, token: token)
                var currentHead = URLRequest(url: url)
                currentHead.httpMethod = "HEAD"
                currentHead.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                currentHead.setValue(Self.referer, forHTTPHeaderField: "Referer")
                for hop in 0..<Self.maximumRedirects {
                    let currentURL = currentHead.url ?? url
                    let (data, response) = try await self.noRedirectSession.data(for: currentHead)
                    guard let http = response as? HTTPURLResponse else {
                        Self.log("⚠️ BaiduPanStreamResolver HEAD non-HTTP response host=\(currentURL.host ?? "?")")
                        throw StreamResolveError.cannotBuildURL
                    }
                    switch http.statusCode {
                    case 301, 302, 303, 307, 308:
                        guard let nextRequest = Self.redirectedRequest(from: currentHead, response: http),
                              let nextURL = nextRequest.url else {
                            let hasLocation = http.value(forHTTPHeaderField: "Location")?.isEmpty == false
                            Self.log("⚠️ BaiduPanStreamResolver redirect missing or invalid Location status=\(http.statusCode) hasLocation=\(hasLocation) host=\(currentURL.host ?? "?")")
                            throw StreamResolveError.cannotBuildURL
                        }
                        if Self.isBaiduDispatcherHost(nextURL.host), hop + 1 < Self.maximumRedirects {
                            currentHead = nextRequest
                            continue
                        }
                        return nextURL
                    case 200:
                        return currentURL
                    default:
                        Self.log("⚠️ BaiduPanStreamResolver HEAD failed status=\(http.statusCode) host=\(currentURL.host ?? "?")")
                        throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                            retryAfter: HTTPResponseFailure.retryDelay(from: http))
                    }
                }
                Self.log("⚠️ BaiduPanStreamResolver exceeded redirect limit (\(Self.maximumRedirects))")
                throw StreamResolveError.cannotBuildURL
            })
    }

    private static func authenticatedDlink(_ value: String, token: String) throws -> URL {
        guard var components = URLComponents(string: value) else { throw StreamResolveError.cannotBuildURL }
        let item = "access_token=" + CloudDriveStreamResolver.formEncode(token)
        components.percentEncodedQuery = components.percentEncodedQuery.map { $0 + "&" + item } ?? item
        guard let url = components.url else { throw StreamResolveError.cannotBuildURL }
        return url
    }

    private func renew(account: CloudResolverRequests.Account, rejectedToken: String?) async throws {
        if let cached = accessTokens[account.source.id], let rejectedToken, cached != rejectedToken { return }
        _ = try await accessToken(for: account.source, cred: account.credential, forceRefresh: true)
    }

    private func getDlink(path: String, token: String) async throws -> String {
        let (fsId, wasKept) = try await fileID(path: path, token: token, forceRefresh: false)
        if let dlink = try await dlink(fsId: fsId, token: token) { return dlink }
        // 同名文件换过内容,百度会给它新的 fs_id:留着的列表里那个要不到直链,重新列一次再要。
        if wasKept {
            let fresh = try await fileID(path: path, token: token, forceRefresh: true).fsId
            if fresh != fsId, let dlink = try await dlink(fsId: fresh, token: token) { return dlink }
        }
        throw StreamResolveError.cannotBuildURL
    }

    /// 按名字找这个文件的 fs_id。`wasKept`:用的是留着的列表,没有当场去列。
    private func fileID(path: String, token: String, forceRefresh: Bool) async throws -> (fsId: Int64, wasKept: Bool) {
        let rawDir = (path as NSString).deletingLastPathComponent
        let dir = rawDir.isEmpty ? "/" : rawDir
        let name = (path as NSString).lastPathComponent
        func listed(refresh: Bool) async throws -> (listing: DirectoryListing, cameFromCache: Bool) {
            let result = try await cachedListEntries(in: dir, token: token, forceRefresh: refresh)
            let nfcDir = dir.precomposedStringWithCanonicalMapping
            guard result.listing.isEmpty, nfcDir != dir else { return result }
            return try await cachedListEntries(in: nfcDir, token: token, forceRefresh: refresh)
        }
        var found = try await listed(refresh: forceRefresh)
        if Self.fsId(in: found.listing.entries, name: name) == nil, found.cameFromCache {
            found = try await listed(refresh: true)
        }
        guard let fsId = Self.fsId(in: found.listing.entries, name: name) else {
            let sourcePrefix = CloudResolverRequests.account?.source.id.prefix(8) ?? "?"
            Self.log("⚠️ BaiduPanStreamResolver fsId miss source=\(sourcePrefix) dirEntries=\(found.listing.rawCount) nfcAdjusted=\(name.precomposedStringWithCanonicalMapping != name)")
            throw StreamResolveError.cannotBuildURL
        }
        return (fsId, found.cameFromCache)
    }

    private func dlink(fsId: Int64, token: String) async throws -> String? {
        let meta = try await callAPI(base: "\(Self.apiBase)/rest/2.0/xpan/multimedia", token: token, query: [
            URLQueryItem(name: "method", value: "filemetas"),
            URLQueryItem(name: "fsids", value: "[\(fsId)]"),
            URLQueryItem(name: "dlink", value: "1"),
        ])
        if let dlink = Self.dlink(in: meta) { return dlink }
        let sourcePrefix = CloudResolverRequests.account?.source.id.prefix(8) ?? "?"
        let listCount = (meta["list"] as? [[String: Any]])?.count ?? 0
        Self.log("⚠️ BaiduPanStreamResolver empty dlink source=\(sourcePrefix) fsId=\(fsId) listCount=\(listCount)")
        return nil
    }

    private func cachedListEntries(
        in dir: String,
        token: String,
        forceRefresh: Bool
    ) async throws -> (listing: DirectoryListing, cameFromCache: Bool) {
        guard let account = CloudResolverRequests.account else {
            let raw = try await listEntries(in: dir, token: token)
            return (Self.parseDirectoryListing(raw), false)
        }
        let key = account.source.id + "\0" + dir
        let now = ContinuousClock.now
        if !forceRefresh, let cached = directoryListings[key] {
            if cached.expiresAt > now {
                return (cached.listing, true)
            }
            directoryListings[key] = nil
            directoryListingOrder.removeAll { $0 == key }
        }
        if forceRefresh {
            directoryListings[key] = nil
            directoryListingOrder.removeAll { $0 == key }
        } else if let shared = directoryListingTasks[key] {
            do { return (try await CloudResolverRequests.wait(for: shared.task), true) }
            catch {
                // 搭的是别人那一趟,它没列成不等于这一次也不成(比如那边换登录令牌失败):自己再列一次;
                // 一起等的有人先重列了就等他那一趟。源的登录被作废时不拿旧凭据重来。
                try Task.checkCancellation()
                if shared.task.isCancelled { throw error }
                if let retried = directoryListingTasks[key], retried.id != shared.id {
                    return (try await CloudResolverRequests.wait(for: retried.task), true)
                }
            }
        }
        let taskID = UUID()
        let task = Task<DirectoryListing, Error> { [self] in
            defer {
                if directoryListingTasks[key]?.id == taskID { directoryListingTasks[key] = nil }
            }
            return try await CloudResolverRequests.$account.withValue(account) {
                let raw = try await listEntries(in: dir, token: token)
                try Task.checkCancellation()
                let parsed = Self.parseDirectoryListing(raw)
                storeDirectoryListing(parsed, forKey: key)
                return parsed
            }
        }
        directoryListingTasks[key] = (taskID, task)
        return (try await CloudResolverRequests.wait(for: task), false)
    }

    private func storeDirectoryListing(_ listing: DirectoryListing, forKey key: String) {
        directoryListings[key] = (listing, ContinuousClock.now.advanced(by: Self.directoryListingTTL))
        directoryListingOrder.removeAll { $0 == key }
        directoryListingOrder.append(key)
        while directoryListingOrder.count > Self.maximumCachedDirectories {
            let evicted = directoryListingOrder.removeFirst()
            directoryListings[evicted] = nil
        }
    }

    private func listEntries(in dir: String, token: String) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        var start = 0
        while true {
            let json = try await callAPI(base: "\(Self.apiBase)/rest/2.0/xpan/file", token: token, query: [
                URLQueryItem(name: "method", value: "list"),
                URLQueryItem(name: "dir", value: dir),
                URLQueryItem(name: "start", value: String(start)),
                URLQueryItem(name: "limit", value: String(Self.pageSize)),
            ])
            let entries = json["list"] as? [[String: Any]] ?? []
            all.append(contentsOf: entries)
            if entries.count < Self.pageSize { break }
            start += Self.pageSize
        }
        return all
    }

    /// 百度的 errno 错误可出现在 2xx 或非 2xx 响应；附加当前 access_token。
    private func callAPI(base: String, token: String, query: [URLQueryItem]) async throws -> [String: Any] {
        guard let account = CloudResolverRequests.account, let endpoint = URL(string: base) else {
            throw StreamResolveError.cannotBuildURL
        }
        let attempt = CloudResolverReadAttempt()
        let data = try await requests.execute(url: endpoint, account: account,
            replay: .idempotent, recover: { error in
                let unauthorized = CloudResolverRequests.isAuthenticationFailure(error)
                guard unauthorized, await attempt.claimRecovery() else { return false }
                try await self.renew(account: account, rejectedToken: await attempt.token)
                return true
            }, operation: {
                let token = try await self.accessToken(for: account.source, cred: account.credential, forceRefresh: false)
                await attempt.record(token: token)
                guard var comp = URLComponents(string: base) else { throw StreamResolveError.cannotBuildURL }
                comp.queryItems = query + [URLQueryItem(name: "access_token", value: token)]
                guard let url = FormSafeQueryURLBuilder.url(from: comp) else { throw StreamResolveError.cannotBuildURL }
                let (data, response) = try await self.session.data(from: url)
                guard let http = response as? HTTPURLResponse else { throw StreamResolveError.cannotBuildURL }
                // HTTP/body quota signals take precedence over authentication;
                // errno 111/-6 also occurs on non-2xx Baidu responses.
                if [429, 503].contains(http.statusCode) || (!(200...299).contains(http.statusCode) && HTTPResponseFailure.retryDelay(from: http) != nil) {
                    _ = try CloudResolverRequests.validate(data, response: http)
                }
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let errno = (json?["errno"] as? NSNumber)?.intValue ?? (json?["errno"] as? String).flatMap(Int.init) ?? 0
                if errno == 31034 {
                    throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                        retryAfter: HTTPResponseFailure.retryDelay(from: http), isRateLimited: true)
                }
                if errno == 111 || errno == -6 { throw StreamResolveError.authFailed }
                _ = try CloudResolverRequests.validate(data, response: http)
                guard json != nil else { throw StreamResolveError.cannotBuildURL }
                if errno != 0 { throw StreamResolveError.badServerResponse(errno) }
                return data
            })
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private func accessToken(for source: MusicSource, cred: SourceCredential, forceRefresh: Bool) async throws -> String {
        if !forceRefresh, let cached = accessTokens[source.id] { return cached }
        if forceRefresh { accessTokens[source.id] = nil }
        if let inFlight = accessTokenTasks[source.id], !forceRefresh || inFlight.forceRefresh {
            return try await CloudResolverRequests.wait(for: inFlight.task)
        }
        let taskID = UUID()
        let task = Task<String, Error> { [self] in
            // Completion owns cleanup/cache publication, even if the initiating
            // waiter has already cancelled. A replaced task cannot clear its successor.
            defer {
                if accessTokenTasks[source.id]?.id == taskID { accessTokenTasks[source.id] = nil }
            }
            let token = try await loadAccessToken(source: source, cred: cred, forceRefresh: forceRefresh)
            try Task.checkCancellation()
            if accessTokenTasks[source.id]?.id == taskID { accessTokens[source.id] = token }
            return token
        }
        accessTokenTasks[source.id] = (taskID, forceRefresh, task)
        return try await CloudResolverRequests.wait(for: task)
    }

    private func loadAccessToken(source: MusicSource, cred: SourceCredential, forceRefresh: Bool) async throws -> String {
        let trimmedToken = cred.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !forceRefresh, !trimmedToken.isEmpty { return trimmedToken }
        let rt = cred.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cid = cred.clientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rt.isEmpty, !cid.isEmpty else {
            Self.log(
                "⚠️ BaiduPanStreamResolver missing credential source=\(source.id.prefix(8)) "
                    + "forceRefresh=\(forceRefresh) hasToken=\(!trimmedToken.isEmpty) "
                    + "hasRefreshToken=\(!rt.isEmpty) hasClientID=\(!cid.isEmpty)"
            )
            throw StreamResolveError.missingCredential
        }
        var comp = URLComponents(string: "https://openapi.baidu.com/oauth/2.0/token")!
        comp.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: rt),
            URLQueryItem(name: "client_id", value: cid),
            URLQueryItem(name: "client_secret", value: cred.clientSecret ?? ""),
        ]
        guard let url = FormSafeQueryURLBuilder.url(from: comp) else {
            throw StreamResolveError.cannotBuildURL
        }
        guard let account = CloudResolverRequests.account else { throw StreamResolveError.missingCredential }
        let data = try await requests.execute(url: url, account: account,replay: .never, operation: { [session] in
            let (data, response) = try await session.data(from: url)
            _ = try CloudResolverRequests.validate(data, response: response)
            return data
        })
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty else {
            Self.log("⚠️ BaiduPanStreamResolver token refresh missing access_token source=\(source.id.prefix(8))")
            throw StreamResolveError.authFailed
        }
        return token
    }

    // MARK: 纯函数(可单测)

    /// Rebuilds a cross-origin 302 redirect request for Baidu Pan dlink/CDN hops
    /// so CFNetwork never strips `User-Agent: pan.baidu.com` or `Referer` across origins,
    /// while removing origin-scoped auth headers (`Authorization`, `Cookie`, `Host`).
    public static func redirectedRequest(
        from original: URLRequest,
        response: HTTPURLResponse,
        newRequest: URLRequest? = nil
    ) -> URLRequest? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let sourceURL = response.url ?? original.url,
              let location = response.value(forHTTPHeaderField: "Location")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !location.isEmpty,
              let rawDestinationURL = URL(string: location, relativeTo: sourceURL)?.absoluteURL,
              rawDestinationURL.user == nil,
              rawDestinationURL.password == nil else {
            return nil
        }
        let method = (original.httpMethod ?? "GET").uppercased()
        guard method == "GET" || method == "HEAD" else { return nil }

        let destinationURL = upgradedPublicMediaURL(rawDestinationURL)
        guard let sourceEndpoint = NetworkEndpointIdentity(url: sourceURL),
              let destinationEndpoint = NetworkEndpointIdentity(url: destinationURL),
              sourceEndpoint.scheme != "https" || destinationEndpoint.scheme == "https" else {
            return nil
        }

        var redirected = newRequest ?? original
        redirected.url = destinationURL
        redirected.httpMethod = original.httpMethod
        redirected.setValue(nil, forHTTPHeaderField: "Host")
        for name in HTTPMediaRedirectRequestPolicy.credentialHeaders {
            redirected.setValue(nil, forHTTPHeaderField: name)
        }
        redirected.setValue(
            original.value(forHTTPHeaderField: "User-Agent") ?? Self.userAgent,
            forHTTPHeaderField: "User-Agent"
        )
        redirected.setValue(
            original.value(forHTTPHeaderField: "Referer") ?? Self.referer,
            forHTTPHeaderField: "Referer"
        )
        if let range = original.value(forHTTPHeaderField: "Range") {
            redirected.setValue(range, forHTTPHeaderField: "Range")
        }
        if let acceptEncoding = original.value(forHTTPHeaderField: "Accept-Encoding") {
            redirected.setValue(acceptEncoding, forHTTPHeaderField: "Accept-Encoding")
        }
        redirected.timeoutInterval = original.timeoutInterval
        return redirected
    }

    private static func isBaiduDispatcherHost(_ host: String?) -> Bool {
        guard let lower = host?.lowercased() else { return false }
        return lower == "pan.baidu.com" || lower == "pcs.baidu.com" || lower.hasSuffix(".pcs.baidu.com")
    }

    private static func upgradedPublicMediaURL(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              let host = url.host,
              !PrivateOverlayHostPolicy.isPrivateOrOverlayHost(host),
              url.port == nil || url.port == 80,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url ?? url
    }

    static func fsId(in entries: [[String: Any]], name: String) -> Int64? {
        fsId(in: parseDirectoryListing(entries).entries, name: name)
    }

    private static func parseDirectoryListing(_ entries: [[String: Any]]) -> DirectoryListing {
        let parsed = entries.compactMap { entry -> DirectoryEntry? in
            guard let serverName = entry["server_filename"] as? String,
                  let id = parseFsId(entry["fs_id"]) else { return nil }
            return DirectoryEntry(name: serverName, fsId: id)
        }
        return DirectoryListing(entries: parsed, rawCount: entries.count)
    }

    private static func fsId(in entries: [DirectoryEntry], name: String) -> Int64? {
        if let exact = entries.first(where: { $0.name == name }) { return exact.fsId }
        let normalizedName = name.precomposedStringWithCanonicalMapping
        return entries.first(where: { $0.name.precomposedStringWithCanonicalMapping == normalizedName })?.fsId
    }

    private static func parseFsId(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? UInt64, v <= UInt64(Int64.max) { return Int64(v) }
        if let v = (raw as? NSNumber)?.int64Value { return v }
        if let s = raw as? String, let v = Int64(s) { return v }
        return nil
    }

    static func dlink(in filemetas: [String: Any]) -> String? {
        guard let list = filemetas["list"] as? [[String: Any]],
              let raw = list.first?["dlink"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func log(_ message: String) {
        diagnosticLogger?(message)
        #if canImport(OSLog)
        osLogger.notice("\(message, privacy: .public)")
        #endif
    }
}

private actor BaiduLinkAttempt {
    private(set) var dlink: String
    init(dlink: String) { self.dlink = dlink }
    func replace(with dlink: String) { self.dlink = dlink }
}

/// 不自动跟随重定向,以便读取 302 的 Location(百度 dlink → CDN)。
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Structured diagnostics for CloudKit portable snapshot source filtering and preparation failures.
public enum SnapshotSourceFilterDiagnosticsPolicy {
    public struct Diagnosis: Equatable, Sendable {
        public let isExpectedEmptyWithoutOAuthSources: Bool
        public let message: String

        public init(isExpectedEmptyWithoutOAuthSources: Bool, message: String) {
            self.isExpectedEmptyWithoutOAuthSources = isExpectedEmptyWithoutOAuthSources
            self.message = message
        }
    }

    /// Inspects whether the top-level `"songs"` JSON array in `exportData` is empty without materializing `[Song]`.
    public static func isSongsArrayEmpty(in exportData: Data?) -> Bool? {
        guard let exportData else { return nil }
        guard let reader = try? TopLevelJSONArrayReader(data: exportData, key: "songs"),
              reader.arrayRange.count >= 2 else {
            return nil
        }
        return exportData.withUnsafeBytes { raw -> Bool in
            let start = reader.arrayRange.lowerBound + 1
            let end = reader.arrayRange.upperBound - 1
            guard start <= end else { return true }
            for index in start..<end {
                let byte = raw[index]
                if byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D {
                    return false
                }
            }
            return true
        }
    }

    public static func diagnose(
        stage: String,
        sourcesURL: URL,
        deletionsURL: URL,
        cloudSources: [MusicSource]?,
        excludedSourceIDs: Set<String>,
        exportData: Data?,
        preparationFailureDetail: String? = nil
    ) -> Diagnosis {
        let emptyLibrary = isSongsArrayEmpty(in: exportData)

        guard let cloudSources else {
            let fm = FileManager.default
            if !fm.fileExists(atPath: sourcesURL.path) {
                let hasTombstones: Bool = {
                    guard let data = try? Data(contentsOf: deletionsURL),
                          let decoderResult = try? makeISO8601Decoder().decode([MusicSourceDeletionRecord].self, from: data) else {
                        return false
                    }
                    return decoderResult.contains { $0.tombstone != nil && !excludedSourceIDs.contains($0.id) }
                }()
                if emptyLibrary == true && !hasTombstones {
                    return Diagnosis(
                        isExpectedEmptyWithoutOAuthSources: true,
                        message: "LibrarySnapshotSync: cloud snapshot source filtering skipped (expected: empty library songs=0 and no configured/OAuth sources at \(sourcesURL.lastPathComponent), stage=\(stage))"
                    )
                }
                let readError: String
                do {
                    _ = try Data(contentsOf: sourcesURL)
                    readError = "sources ledger missing"
                } catch {
                    readError = describeError(error)
                }
                return Diagnosis(
                    isExpectedEmptyWithoutOAuthSources: false,
                    message: "LibrarySnapshotSync: cloud snapshot source filtering failed (stage=\(stage), sources=missing, emptyLibrary=\(emptyLibrary.map(String.init) ?? "unreadable"), excluded=\(excludedSourceIDs.count), error=\(readError))"
                )
            }

            var fileBytes = 0
            let sourceErrorDescription: String
            do {
                let raw = try Data(contentsOf: sourcesURL)
                fileBytes = raw.count
                _ = try makeISO8601Decoder().decode([MusicSource].self, from: raw)
                if fm.fileExists(atPath: deletionsURL.path) {
                    let deletionRaw = try Data(contentsOf: deletionsURL)
                    _ = try makeISO8601Decoder().decode([MusicSourceDeletionRecord].self, from: deletionRaw)
                }
                sourceErrorDescription = "merged source ledger produced nil data"
            } catch {
                sourceErrorDescription = describeError(error)
            }
            return Diagnosis(
                isExpectedEmptyWithoutOAuthSources: false,
                message: "LibrarySnapshotSync: cloud snapshot source filtering failed (stage=\(stage), sourcesFileBytes=\(fileBytes), excluded=\(excludedSourceIDs.count), emptyLibrary=\(emptyLibrary.map(String.init) ?? "unknown"), error=\(sourceErrorDescription))"
            )
        }

        let total = cloudSources.count
        let eligible = cloudSources.filter(MusicSourceCloudSyncPolicy.isEligible).count
        let oauth = cloudSources.filter { $0.type.requiresOAuth }.count
        let deviceLocal = MusicSourceCloudSyncPolicy.deviceLocalSourceIDs(in: cloudSources).count

        let exportError: String = {
            if let preparationFailureDetail, !preparationFailureDetail.isEmpty {
                return preparationFailureDetail
            }
            guard let exportData else { return "missingExportData" }
            do {
                _ = try TopLevelJSONArrayReader(data: exportData, key: "songs")
                return "snapshotPreparationReturnedNil (possible size limit exceeded or transient I/O failure)"
            } catch {
                return "invalidExportJSON(\(describeError(error)))"
            }
        }()

        let expectedEmpty = (emptyLibrary == true && oauth == 0 && eligible == 0 && preparationFailureDetail == nil)
        let prefix = expectedEmpty
            ? "LibrarySnapshotSync: cloud snapshot source filtering skipped (expected empty library without OAuth/cloud sources, "
            : "LibrarySnapshotSync: cloud snapshot source filtering failed ("
        return Diagnosis(
            isExpectedEmptyWithoutOAuthSources: expectedEmpty,
            message: "\(prefix)stage=\(stage), sources=\(total) eligible=\(eligible) oauth=\(oauth) deviceLocal=\(deviceLocal) excluded=\(excludedSourceIDs.count), exportBytes=\(exportData?.count ?? 0), emptyLibrary=\(emptyLibrary.map(String.init) ?? "unknown"), error=\(exportError))"
        )
    }

    public static func describeError(_ error: any Error) -> String {
        if let decodingError = error as? DecodingError {
            switch decodingError {
            case .keyNotFound(let key, let ctx):
                return "DecodingError.keyNotFound(\(key.stringValue) at \(codingPathText(ctx.codingPath)): \(ctx.debugDescription))"
            case .typeMismatch(let type, let ctx):
                return "DecodingError.typeMismatch(\(type) at \(codingPathText(ctx.codingPath)): \(ctx.debugDescription))"
            case .valueNotFound(let type, let ctx):
                return "DecodingError.valueNotFound(\(type) at \(codingPathText(ctx.codingPath)): \(ctx.debugDescription))"
            case .dataCorrupted(let ctx):
                return "DecodingError.dataCorrupted(at \(codingPathText(ctx.codingPath)): \(ctx.debugDescription))"
            @unknown default:
                break
            }
        }
        let nsError = error as NSError
        return "\(nsError.localizedDescription) [\(nsError.domain) \(nsError.code)]"
    }

    private static func codingPathText(_ path: [any CodingKey]) -> String {
        path.isEmpty ? "$" : path.map(\.stringValue).joined(separator: ".")
    }

    private static func makeISO8601Decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
