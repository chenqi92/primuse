import Foundation

public enum OpenListServiceError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL
    /// 地址那头不是 OpenList / AList(`/api/public/settings` 不对)。
    case notOpenList
    case authenticationFailed
    /// 没填账号(游客),而服务端关了游客访问。
    case guestAccessDisabled
    /// 账号开了两步验证,这次登录没带验证码。
    case twoFactorRequired
    /// 带了验证码,但服务端说不对(或已过期)。
    case twoFactorRejected
    case tooManyAttempts
    /// 这个文件夹(或它的上级)设了密码,没存密码或存的不对;账号没有这个目录的权限时服务端回的也是同一句。
    case passwordRequired(path: String)
    /// 账号没有这项操作的权限(比如删除)。
    case permissionDenied
    case notFound(path: String)
    case server(code: Int, message: String)
    /// 回的不是 OpenList 的应答信封(反代的错误页之类)。
    case badHTTPStatus(Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .invalidURL: PMString("error.openlist.invalidURL")
        case .notOpenList: PMString("error.openlist.notOpenList")
        case .authenticationFailed: PMString("error.openlist.authenticationFailed")
        case .guestAccessDisabled: PMString("error.openlist.guestDisabled")
        case .twoFactorRequired: PMString("error.openlist.twoFactorRequired")
        case .twoFactorRejected: PMString("error.openlist.twoFactorRejected")
        case .tooManyAttempts: PMString("error.openlist.tooManyAttempts")
        case .passwordRequired(let path): PMString("error.openlist.passwordRequired", path)
        case .permissionDenied: PMString("error.openlist.permissionDenied")
        case .notFound(let path): PMString("error.openlist.notFound", path)
        case .server(let code, let message):
            PMString("error.openlist.server", message.isEmpty ? String(code) : "\(code) \(message)")
        case .badHTTPStatus(let status): PMString("error.openlist.http", String(status))
        case .invalidResponse: PMString("error.openlist.invalidResponse")
        }
    }

    /// 用户补一样东西(验证码、文件夹密码)就能继续的错误。
    public var needsUserInput: Bool {
        switch self {
        case .twoFactorRequired, .twoFactorRejected, .passwordRequired: true
        default: false
        }
    }

    /// 业务码换成错误。`path` 是这次请求的目录 / 文件,登录与账号接口传 nil。
    public static func classify(code: Int, message: String, path: String?) -> OpenListServiceError {
        switch code {
        case 401: return .authenticationFailed
        case 402: return .twoFactorRequired
        case 403:
            if let path { return .passwordRequired(path: path) }
            return .authenticationFailed
        case 429: return .tooManyAttempts
        default:
            // 路径不存在时服务端回 500,说明里带 "not found"(object not found、storage not found)。
            if let path, message.lowercased().contains("not found") { return .notFound(path: path) }
            return .server(code: code, message: message)
        }
    }
}

/// 收发请求的那一层:App 用会弹信任询问的 `TrustedHTTPTransport`,电视与测试各给各的。
public struct OpenListRequestTransport: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let data: DataLoader

    public init(data: @escaping DataLoader) {
        self.data = data
    }
}

/// 登录态与用户输入的存取。都由宿主决定存在哪儿(钥匙串、内存),客户端只管什么时候用。
public struct OpenListSessionHooks: Sendable {
    /// 上次存下的登录令牌(默认 48 小时有效),省一次登录;对开了两步验证的账号这是唯一不用
    /// 每次都输验证码的办法。
    public var storedToken: @Sendable () -> String?
    /// 登录拿到新令牌时存下;令牌被服务端拒绝时传 nil 清掉。
    public var storeToken: @Sendable (String?) -> Void
    /// 这一级目录上存的文件夹密码(只按这一级查,上级由客户端逐级问)。
    public var folderPassword: @Sendable (String) -> String?
    /// 用户刚输入、还没用过的两步验证码;取走即作废。
    public var takeOneTimeCode: @Sendable () -> String?

    public init(
        storedToken: @escaping @Sendable () -> String? = { nil },
        storeToken: @escaping @Sendable (String?) -> Void = { _ in },
        folderPassword: @escaping @Sendable (String) -> String? = { _ in nil },
        takeOneTimeCode: @escaping @Sendable () -> String? = { nil }
    ) {
        self.storedToken = storedToken
        self.storeToken = storeToken
        self.folderPassword = folderPassword
        self.takeOneTimeCode = takeOneTimeCode
    }
}

/// 播放 / 下载一个文件用的地址:`/d` 链接(带签名),以及这个存储的直链需要的请求头。
public struct OpenListPlaybackLink: Sendable, Equatable {
    public let url: URL
    public let headers: [String: String]
    public let provider: String?

    public init(url: URL, headers: [String: String], provider: String?) {
        self.url = url
        self.headers = headers
        self.provider = provider
    }
}

/// 一个 OpenList 服务器、一个账号的会话:登录(含两步验证)、令牌失效后自动重登一次、
/// 文件夹密码、列目录翻页、播放地址。三端共用:iPhone / Mac 的连接器包一层信任询问,
/// 电视的流解析直接用。
public actor OpenListServiceClient {
    private struct CachedDirectory: Sendable {
        /// 文件名 → 签名(没有签名的是空串)。只缓存一页就列完的目录,项数不超过 `listPageSize`。
        let signs: [String: String]
        let provider: String?
        let cachedAt: Date
    }

    public nonisolated let baseURL: URL?
    private let username: String
    private let password: String
    private let hooks: OpenListSessionHooks
    private let transport: OpenListRequestTransport
    private let ownedSession: URLSession?
    private let now: @Sendable () -> Date

    private var token: String?
    private var didConsultStoredToken = false
    private var user: OpenListUser?
    private var loginTask: (id: UUID, task: Task<String, Error>)?
    /// 最近播放过的几个目录的签名与驱动名:同一张专辑接着放不用每首再问服务端。
    /// 上限 `maximumCachedDirectories` 个目录,每个不超过 `listPageSize` 项。
    private var directories: [String: CachedDirectory] = [:]  // library-scale: bounded to 16 directories × 1000 names; playback-only sign cache

    private static let maximumCachedDirectories = 16
    private static let directoryCacheLifetime: TimeInterval = 10 * 60
    private static let maximumListPages = 10_000

    public init(
        baseURL: URL?,
        username: String,
        password: String,
        hooks: OpenListSessionHooks = OpenListSessionHooks(),
        transport: OpenListRequestTransport? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.baseURL = baseURL
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
        self.hooks = hooks
        self.now = now
        if let transport {
            self.transport = transport
            ownedSession = nil
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 300
            configuration.httpMaximumConnectionsPerHost = 4
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            let session = StreamResolverSessionFactory.make(configuration: configuration)
            self.transport = OpenListRequestTransport(data: {
                try await StreamResolverHTTPTransport.data(
                    for: $0, session: session, maximumBytes: OpenListAPIProtocol.maximumResponseBytes
                )
            })
            ownedSession = session
        }
    }

    public init(source: MusicSource, credential: SourceCredential?, hooks: OpenListSessionHooks = OpenListSessionHooks(),
                transport: OpenListRequestTransport? = nil) {
        self.init(
            baseURL: OpenListAPIProtocol.serverBaseURL(
                host: source.host ?? "", port: source.port, useSSL: source.useSsl, basePath: source.basePath
            ),
            username: credential?.username ?? source.username ?? "",
            password: credential?.password ?? "",
            hooks: hooks,
            transport: transport
        )
    }

    deinit { ownedSession?.invalidateAndCancel() }

    /// 没填账号就是游客:不登录,不带令牌。
    public nonisolated var usesGuestAccess: Bool { username.isEmpty }

    /// 丢掉内存里的会话与缓存(换线路、改了设置)。存下的令牌不动,下次还能用。
    public func invalidateSession() {
        loginTask?.task.cancel()
        loginTask = nil
        token = nil
        didConsultStoredToken = false
        user = nil
        directories.removeAll()
    }

    // MARK: - 账号

    /// 免登录的站点信息。认不出是 OpenList / AList 时抛 `.notOpenList`。
    public func serverInfo() async throws -> OpenListServerInfo {
        let data = try await send(makeRequest(endpoint: "api/public/settings", method: "GET", body: nil, token: nil))
        guard let info = OpenListAPIProtocol.parseServerInfo(data) else { throw OpenListServiceError.notOpenList }
        return info
    }

    /// 「测试连接」:确认对面是 OpenList,登录(游客则不登录),再读一次当前用户。
    public func validateConnection() async throws -> OpenListUser {
        _ = try await serverInfo()
        return try await currentUser(refresh: true)
    }

    public func currentUser(refresh: Bool = false) async throws -> OpenListUser {
        if !refresh, let user { return user }
        let data = try await authorizedCall(endpoint: "api/me", method: "GET", body: nil, path: nil)
        guard let parsed = OpenListAPIProtocol.parseUser(data) else { throw OpenListServiceError.invalidResponse }
        guard !parsed.isDisabled else {
            throw usesGuestAccess ? OpenListServiceError.guestAccessDisabled : OpenListServiceError.authenticationFailed
        }
        user = parsed
        return parsed
    }

    // MARK: - 目录与文件

    /// 一个目录的全部条目(按页取完)。翻页途中目录变了就从头再列一次,还变就以合并去重后的为准。
    public func listDirectory(_ path: String) async throws -> OpenListListing {
        guard let directory = OpenListAPIProtocol.normalizedPath(path) else {
            throw OpenListServiceError.notFound(path: path)
        }
        var objects: [OpenListObject] = []
        var page = 1
        var expectedTotal: Int?
        var restarted = false
        var provider: String?
        var canWrite = false
        while true {
            try Task.checkCancellation()
            let listing = try await listPage(directory, page: page, perPage: OpenListAPIProtocol.listPageSize)
            if let expected = expectedTotal, listing.total != expected, !restarted {
                restarted = true
                objects.removeAll()
                page = 1
                expectedTotal = nil
                continue
            }
            expectedTotal = listing.total
            provider = listing.provider ?? provider
            canWrite = listing.canWrite
            objects.append(contentsOf: listing.objects)
            if listing.objects.isEmpty || objects.count >= listing.total || page >= Self.maximumListPages { break }
            page += 1
        }
        var seen = Set<String>()
        let unique = objects.filter { seen.insert($0.name).inserted }
        if page == 1 { remember(directory: directory, objects: unique, provider: provider) }
        return OpenListListing(objects: unique, total: unique.count, provider: provider, canWrite: canWrite)
    }

    /// 列一页。目录或上级设了密码时带上存着的那个。
    public func listPage(_ path: String, page: Int, perPage: Int) async throws -> OpenListListing {
        guard let directory = OpenListAPIProtocol.normalizedPath(path) else {
            throw OpenListServiceError.notFound(path: path)
        }
        let body = OpenListAPIProtocol.listBody(
            path: directory, password: folderPassword(for: directory), page: max(1, page), perPage: max(1, perPage)
        )
        let data = try await authorizedCall(endpoint: "api/fs/list", method: "POST", body: body, path: directory)
        guard let listing = OpenListAPIProtocol.parseListing(data) else { throw OpenListServiceError.invalidResponse }
        return listing
    }

    public func fileInfo(_ path: String) async throws -> OpenListFileInfo {
        guard let file = OpenListAPIProtocol.normalizedPath(path), file != "/" else {
            throw OpenListServiceError.notFound(path: path)
        }
        let body = OpenListAPIProtocol.getBody(path: file, password: folderPassword(for: file))
        let data = try await authorizedCall(endpoint: "api/fs/get", method: "POST", body: body, path: file)
        guard let info = OpenListAPIProtocol.parseFile(data) else { throw OpenListServiceError.invalidResponse }
        return info
    }

    /// 播放 / 下载地址。签名优先从最近列过的同目录里拿(一张专辑只问一次);没有就列父目录的
    /// 第一页,目录太大、第一页里找不到再单独问这个文件(`/api/fs/get` 会让服务端去网盘取一次直链,
    /// 所以不当首选)。
    public func playbackLink(for path: String) async throws -> OpenListPlaybackLink {
        guard let file = OpenListAPIProtocol.normalizedPath(path), file != "/" else {
            throw OpenListServiceError.notFound(path: path)
        }
        guard let baseURL else { throw OpenListServiceError.invalidURL }
        let account = try await currentUser()
        let directory = OpenListAPIProtocol.parentPath(of: file)
        let name = OpenListAPIProtocol.lastComponent(of: file)

        var found = false
        var sign: String?
        var provider: String?
        if let cached = freshDirectory(directory), let cachedSign = cached.signs[name] {
            found = true
            sign = cachedSign
            provider = cached.provider
        } else {
            let firstPage = try await listPage(directory, page: 1, perPage: OpenListAPIProtocol.listPageSize)
            if firstPage.objects.count >= firstPage.total {
                remember(directory: directory, objects: firstPage.objects, provider: firstPage.provider)
            }
            provider = firstPage.provider
            if let object = firstPage.objects.first(where: { $0.name == name && !$0.isDirectory }) {
                found = true
                sign = object.sign
            }
        }
        if !found {
            let info = try await fileInfo(file)
            guard !info.object.isDirectory else { throw OpenListServiceError.notFound(path: file) }
            sign = info.object.sign
            provider = info.provider ?? provider
        }
        guard let url = OpenListAPIProtocol.downloadURL(
            baseURL: baseURL, userBasePath: account.basePath, path: file, sign: sign
        ) else { throw OpenListServiceError.invalidURL }
        var headers: [String: String] = [:]
        if let agent = OpenListAPIProtocol.userAgent(forProvider: provider) {
            headers["User-Agent"] = agent
        }
        return OpenListPlaybackLink(url: url, headers: headers, provider: provider)
    }

    /// 某个目录挂的存储驱动名(列过才知道)。
    public func provider(forDirectory path: String) -> String? {
        guard let directory = OpenListAPIProtocol.normalizedPath(path) else { return nil }
        return freshDirectory(directory)?.provider
    }

    /// 删掉一个文件(进不进回收站由存储决定)。账号要有删除权限、目录要可写,服务端回 403 就是没有。
    public func removeFile(_ path: String) async throws {
        guard let file = OpenListAPIProtocol.normalizedPath(path), file != "/" else {
            throw OpenListServiceError.notFound(path: path)
        }
        let body = OpenListAPIProtocol.removeBody(
            directory: OpenListAPIProtocol.parentPath(of: file), names: [OpenListAPIProtocol.lastComponent(of: file)]
        )
        do {
            _ = try await authorizedCall(endpoint: "api/fs/remove", method: "POST", body: body, path: file)
        } catch OpenListServiceError.passwordRequired {
            throw OpenListServiceError.permissionDenied
        }
        forgetCachedLink(for: file)
    }

    /// 直链失效、签名换了之后,下次从服务端重新问。
    public func forgetCachedLink(for path: String) {
        directories.removeValue(forKey: OpenListAPIProtocol.parentPath(of: path))
    }

    // MARK: - 内部

    private func folderPassword(for path: String) -> String? {
        for candidate in OpenListAPIProtocol.selfAndAncestors(of: path) {
            if let stored = hooks.folderPassword(candidate), !stored.isEmpty { return stored }
        }
        return nil
    }

    private func freshDirectory(_ directory: String) -> CachedDirectory? {
        guard let cached = directories[directory] else { return nil }
        guard now().timeIntervalSince(cached.cachedAt) < Self.directoryCacheLifetime else {
            directories.removeValue(forKey: directory)
            return nil
        }
        return cached
    }

    private func remember(directory: String, objects: [OpenListObject], provider: String?) {
        guard objects.count <= OpenListAPIProtocol.listPageSize else { return }
        if directories[directory] == nil, directories.count >= Self.maximumCachedDirectories,
           let oldest = directories.min(by: { $0.value.cachedAt < $1.value.cachedAt })?.key {
            directories.removeValue(forKey: oldest)
        }
        var signs: [String: String] = [:]
        for object in objects where !object.isDirectory { signs[object.name] = object.sign ?? "" }
        directories[directory] = CachedDirectory(signs: signs, provider: provider, cachedAt: now())
    }

    /// 带令牌发一次;令牌被拒(401)时重新登录再发一次,还不行才报错。
    private func authorizedCall(endpoint: String, method: String, body: Data?, path: String?) async throws -> Data {
        var retriedLogin = false
        while true {
            let token = try await sessionToken()
            let data = try await send(makeRequest(endpoint: endpoint, method: method, body: body, token: token))
            guard let envelope = OpenListAPIProtocol.envelope(data) else { throw OpenListServiceError.invalidResponse }
            if envelope.code == 200 { return data }
            if envelope.code == 401 {
                if !usesGuestAccess, !retriedLogin {
                    retriedLogin = true
                    discard(token: token)
                    continue
                }
                throw usesGuestAccess ? OpenListServiceError.guestAccessDisabled : OpenListServiceError.authenticationFailed
            }
            throw OpenListServiceError.classify(code: envelope.code, message: envelope.message, path: path)
        }
    }

    private func sessionToken() async throws -> String? {
        guard !usesGuestAccess else { return nil }
        if let token { return token }
        if !didConsultStoredToken {
            didConsultStoredToken = true
            if let stored = hooks.storedToken()?.trimmingCharacters(in: .whitespacesAndNewlines), !stored.isEmpty {
                token = stored
                return stored
            }
        }
        return try await login()
    }

    private func discard(token rejected: String?) {
        guard token == rejected else { return }
        token = nil
        user = nil
        hooks.storeToken(nil)
    }

    /// 并发的几路请求同时发现没登录时只登录一次。
    private func login() async throws -> String {
        if let loginTask { return try await loginTask.task.value }
        let id = UUID()
        let task = Task { try await self.performLogin() }
        loginTask = (id, task)
        defer { if loginTask?.id == id { loginTask = nil } }
        let value = try await task.value
        token = value
        hooks.storeToken(value)
        return value
    }

    private func performLogin() async throws -> String {
        let oneTimeCode = hooks.takeOneTimeCode()?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = oneTimeCode?.isEmpty == false ? oneTimeCode : nil
        var data: Data
        do {
            data = try await send(makeRequest(
                endpoint: "api/auth/login/hash", method: "POST",
                body: OpenListAPIProtocol.loginBody(username: username, password: password, otpCode: code), token: nil
            ))
        } catch OpenListServiceError.badHTTPStatus(404) {
            // 没有 `/login/hash` 的老 AList:退回明文密码的旧接口。
            data = try await send(makeRequest(
                endpoint: "api/auth/login", method: "POST",
                body: OpenListAPIProtocol.loginBody(username: username, password: password, otpCode: code, hashed: false),
                token: nil
            ))
        }
        guard let envelope = OpenListAPIProtocol.envelope(data) else { throw OpenListServiceError.invalidResponse }
        switch envelope.code {
        case 200:
            guard let token = OpenListAPIProtocol.parseToken(data) else { throw OpenListServiceError.invalidResponse }
            return token
        case 402:
            throw code == nil ? OpenListServiceError.twoFactorRequired : OpenListServiceError.twoFactorRejected
        case 400, 401, 403:
            throw OpenListServiceError.authenticationFailed
        default:
            throw OpenListServiceError.classify(code: envelope.code, message: envelope.message, path: nil)
        }
    }

    private func makeRequest(endpoint: String, method: String, body: Data?, token: String?) throws -> URLRequest {
        guard let baseURL, let url = OpenListAPIProtocol.apiURL(baseURL: baseURL, endpoint: endpoint) else {
            throw OpenListServiceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json;charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        // OpenList 直接认 Authorization 里的令牌本身,不带 "Bearer"。
        if let token { request.setValue(token, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.data(request)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode),
           OpenListAPIProtocol.envelope(data) == nil {
            throw OpenListServiceError.badHTTPStatus(http.statusCode)
        }
        return data
    }
}
