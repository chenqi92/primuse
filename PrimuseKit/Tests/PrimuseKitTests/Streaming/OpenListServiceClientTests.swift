import Foundation
import Testing
@testable import PrimuseKit

@Suite("OpenList session client", .timeLimit(.minutes(1)))
struct OpenListServiceClientTests {
    // MARK: - 登录

    @Test func validateConnectionSignsInWithTheHashedPasswordAndRawTokenHeader() async throws {
        let server = OpenListFakeServer()
        let tokens = OpenListTokenBox()
        let client = server.client(username: "admin", password: "123456", hooks: tokens.hooks())

        let user = try await client.validateConnection()

        #expect(user.username == "admin" && user.basePath == "/team")
        #expect(await server.paths == ["/ol/api/public/settings", "/ol/api/auth/login/hash", "/ol/api/me"])
        let login = try #require(await server.requests.first { $0.url?.path == "/ol/api/auth/login/hash" })
        let body = try #require(try JSONSerialization.jsonObject(with: login.httpBody ?? Data()) as? [String: Any])
        #expect(body["username"] as? String == "admin")
        #expect(body["password"] as? String == OpenListAPIProtocol.passwordHash("123456"))
        #expect(body["otp_code"] as? String == "")
        let me = try #require(await server.requests.last)
        #expect(me.value(forHTTPHeaderField: "Authorization") == "token-1")
        #expect(tokens.value == "token-1")
    }

    @Test func guestsNeverSignInAndReportADisabledGuestAccount() async throws {
        let server = OpenListFakeServer()
        let client = server.client(username: "", password: "")
        let guest = try await client.validateConnection()
        #expect(guest.isGuest)
        #expect(await server.paths == ["/ol/api/public/settings", "/ol/api/me"])
        #expect(await server.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })

        await server.setGuestDisabled(true)
        await client.invalidateSession()
        await #expect(throws: OpenListServiceError.guestAccessDisabled) { try await client.currentUser(refresh: true) }
    }

    @Test func aServerThatIsNotOpenListIsRejectedBeforeSignIn() async throws {
        let server = OpenListFakeServer()
        await server.setPublicSettings(#"{"code":200,"message":"success","data":{"items":[]}}"#)
        let client = server.client(username: "admin", password: "123456")
        await #expect(throws: OpenListServiceError.notOpenList) { try await client.validateConnection() }
        #expect(await server.paths == ["/ol/api/public/settings"])
    }

    @Test func twoFactorAccountsNeedACodeAndRejectAWrongOne() async throws {
        let server = OpenListFakeServer()
        await server.requireOneTimeCode("246810")
        let codes = OpenListCodeBox()
        let client = server.client(username: "admin", password: "123456", hooks: codes.hooks())

        await #expect(throws: OpenListServiceError.twoFactorRequired) { try await client.validateConnection() }
        codes.set("111111")
        await #expect(throws: OpenListServiceError.twoFactorRejected) { try await client.validateConnection() }
        #expect(codes.value == nil)  // 用过一次就作废
        codes.set("246810")
        let user = try await client.validateConnection()
        #expect(user.username == "admin")
        let logins = await server.requests.filter { $0.url?.path == "/ol/api/auth/login/hash" }
        let lastBody = try #require(try JSONSerialization.jsonObject(with: logins.last?.httpBody ?? Data()) as? [String: Any])
        #expect(lastBody["otp_code"] as? String == "246810")
    }

    @Test func wrongPasswordAndLockoutAreDistinct() async throws {
        let server = OpenListFakeServer()
        let wrong = server.client(username: "admin", password: "nope")
        await #expect(throws: OpenListServiceError.authenticationFailed) { try await wrong.validateConnection() }
        await server.setLoginLocked(true)
        let locked = server.client(username: "admin", password: "123456")
        await #expect(throws: OpenListServiceError.tooManyAttempts) { try await locked.validateConnection() }
    }

    @Test func aStoredTokenIsReusedAndAnExpiredOneSignsInAgainOnce() async throws {
        let server = OpenListFakeServer()
        let tokens = OpenListTokenBox(initial: "stored-token")
        await server.acceptToken("stored-token")
        let client = server.client(username: "admin", password: "123456", hooks: tokens.hooks())

        _ = try await client.currentUser()
        #expect(await server.paths == ["/ol/api/me"])

        // 令牌过期:401 → 清掉、重新登录一次、原请求再发一次。
        await server.revokeAllTokens()
        _ = try await client.currentUser(refresh: true)
        #expect(await server.paths.suffix(3) == ["/ol/api/me", "/ol/api/auth/login/hash", "/ol/api/me"])
        #expect(tokens.value == "token-1")
        #expect(tokens.cleared == 1)

        // 重登之后仍然 401(比如账号被停用):不再无限重试。
        await server.setAlwaysUnauthorized(true)
        await #expect(throws: OpenListServiceError.authenticationFailed) { try await client.currentUser(refresh: true) }
        #expect(await server.paths.filter { $0 == "/ol/api/auth/login/hash" }.count == 2)
    }

    @Test func concurrentRequestsShareOneLogin() async throws {
        let server = OpenListFakeServer()
        let client = server.client(username: "admin", password: "123456")
        async let first = client.listDirectory("/Music")
        async let second = client.listDirectory("/Music/Album")
        _ = try await (first, second)
        #expect(await server.paths.filter { $0 == "/ol/api/auth/login/hash" }.count == 1)
    }

    // MARK: - 目录

    @Test func emptyFoldersListAsEmpty() async throws {
        let server = OpenListFakeServer()
        let client = server.client(username: "", password: "")
        let listing = try await client.listDirectory("/Empty")
        #expect(listing.objects.isEmpty && listing.total == 0)
    }

    @Test func largeFoldersArePagedUntilTheTotalIsReached() async throws {
        let server = OpenListFakeServer()
        await server.setLargeFolder(count: 2_345)
        let client = server.client(username: "", password: "")
        let listing = try await client.listDirectory("/Big")
        #expect(listing.objects.count == 2_345)
        #expect(Set(listing.objects.map(\.name)).count == 2_345)
        let pages = await server.listPages(path: "/Big")
        #expect(pages == [1, 2, 3])
        #expect(await server.everyListUsesPageSize(OpenListAPIProtocol.listPageSize))
    }

    @Test func passwordProtectedFoldersAskForAPasswordAndUseTheNearestStoredOne() async throws {
        let server = OpenListFakeServer()
        await server.protectFolder("/Locked", password: "s3cret")
        let passwords = OpenListPasswordBox()
        let client = server.client(username: "", password: "", hooks: passwords.hooks())

        await #expect(throws: OpenListServiceError.passwordRequired(path: "/Locked/Album")) {
            try await client.listDirectory("/Locked/Album")
        }
        passwords.store["/Locked"] = "s3cret"
        let listing = try await client.listDirectory("/Locked/Album")
        #expect(listing.objects.map(\.name) == ["01.flac"])
        #expect(await server.lastListPassword() == "s3cret")
    }

    @Test func missingPathsAndServerErrorsAreTold() async throws {
        let server = OpenListFakeServer()
        let client = server.client(username: "", password: "")
        await #expect(throws: OpenListServiceError.notFound(path: "/Gone")) { try await client.listDirectory("/Gone") }
        await #expect(throws: OpenListServiceError.notFound(path: "/a/..")) { try await client.listDirectory("/a/..") }
        await server.setReverseProxyDown(true)
        await #expect(throws: OpenListServiceError.badHTTPStatus(502)) { try await client.listDirectory("/Music") }
    }

    // MARK: - 播放地址

    @Test func playbackLinkUsesTheSiblingListingSignAndTheAccountRoot() async throws {
        let server = OpenListFakeServer()
        let client = server.client(username: "admin", password: "123456")
        let link = try await client.playbackLink(for: "/Music/Album/01 某首歌.flac")
        #expect(link.url.absoluteString
            == "https://pan.example.com/ol/d/team/Music/Album/01%20%E6%9F%90%E9%A6%96%E6%AD%8C.flac?sign=sig-01%20%E6%9F%90%E9%A6%96%E6%AD%8C.flac")
        #expect(link.headers["User-Agent"] == "pan.baidu.com")
        #expect(link.provider == "BaiduNetdisk")

        // 同一张专辑的下一首用缓存的签名,不再列目录,也不问 fs/get。
        let before = await server.paths.count
        let next = try await client.playbackLink(for: "/Music/Album/02.flac")
        #expect(await server.paths.count == before)
        #expect(next.url.query == "sign=sig-02.flac")
        #expect(await server.paths.contains("/ol/api/fs/get") == false)
    }

    @Test func playbackLinkFallsBackToFileInfoForHugeFolders() async throws {
        let server = OpenListFakeServer()
        await server.setLargeFolder(count: 2_345)
        let client = server.client(username: "", password: "")
        let link = try await client.playbackLink(for: "/Big/track-2000.flac")
        #expect(link.url.query == "sign=get-track-2000.flac")
        #expect(link.headers.isEmpty)
        #expect(await server.paths.suffix(2) == ["/ol/api/fs/list", "/ol/api/fs/get"])
    }

    @Test func removeMapsForbiddenToPermissionDenied() async throws {
        let server = OpenListFakeServer()
        let client = server.client(username: "admin", password: "123456")
        try await client.removeFile("/Music/Album/02.flac")
        let removed = try #require(await server.firstRemove())
        #expect(removed.dir == "/Music/Album" && removed.names == ["02.flac"])
        await server.setRemoveForbidden(true)
        await #expect(throws: OpenListServiceError.permissionDenied) { try await client.removeFile("/Music/Album/01 某首歌.flac") }
    }

    // MARK: - 电视端解析

    @Test func streamResolverReturnsTheDownloadLinkAndHeaders() async throws {
        let server = OpenListFakeServer()
        let resolver = OpenListStreamResolver(transport: server.transport())
        let source = MusicSource(id: "ol", name: "OpenList", type: .openList, host: "https://pan.example.com", port: nil,
                                 useSsl: true, username: "admin", basePath: "/ol")
        let song = Song(id: "s", title: "某首歌", fileFormat: .flac, filePath: "/Music/Album/02.flac", sourceID: "ol")
        let resolved = try await resolver.resolve(for: song, source: source, credential: SourceCredential(username: "admin", password: "123456"))
        // 源没填端口时 `MusicSource` 记下 OpenList 的默认 HTTPS 端口 5245，地址带了 scheme 也照用记下的端口（和别的源一致）。
        #expect(resolved.url.absoluteString == "https://pan.example.com:5245/ol/d/team/Music/Album/02.flac?sign=sig-02.flac")
        #expect(resolved.headers == ["User-Agent": "pan.baidu.com"])

        let wrong = SourceCredential(username: "admin", password: "nope")
        await #expect(throws: StreamResolveError.authFailed) {
            var other = source
            other.id = "ol-2"
            _ = try await resolver.resolve(for: song, source: other, credential: wrong)
        }
    }
}

// MARK: - 假服务器

private final class OpenListTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var clears = 0
    init(initial: String? = nil) { stored = initial }
    var value: String? { lock.withLock { stored } }
    var cleared: Int { lock.withLock { clears } }
    func hooks() -> OpenListSessionHooks {
        OpenListSessionHooks(
            storedToken: { self.lock.withLock { self.stored } },
            storeToken: { token in self.lock.withLock { if token == nil { self.clears += 1 }; self.stored = token } }
        )
    }
}

private final class OpenListCodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var code: String?
    var value: String? { lock.withLock { code } }
    func set(_ value: String) { lock.withLock { code = value } }
    func hooks() -> OpenListSessionHooks {
        OpenListSessionHooks(takeOneTimeCode: { self.lock.withLock { defer { self.code = nil }; return self.code } })
    }
}

private final class OpenListPasswordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [String: String] = [:]
    var store: [String: String] {
        get { lock.withLock { passwords } }
        set { lock.withLock { passwords = newValue } }
    }
    func hooks() -> OpenListSessionHooks {
        OpenListSessionHooks(folderPassword: { path in self.lock.withLock { self.passwords[path] } })
    }
}

/// 照 OpenList v4 的路由与应答形状回话:信封一律 HTTP 200,业务码在 `code`。
private actor OpenListFakeServer {
    private(set) var requests: [URLRequest] = []
    private(set) var listBodies: [[String: Any]] = []
    private(set) var removeBodies: [[String: Any]] = []
    private var issued = 0

    // 请求体是 `[String: Any]`，不是 Sendable，不能整个带出 actor：只交出测试要看的那几样。
    func listPages(path: String) -> [Int] {
        listBodies.filter { $0["path"] as? String == path }.compactMap { $0["page"] as? Int }
    }

    func everyListUsesPageSize(_ size: Int) -> Bool {
        listBodies.allSatisfy { $0["per_page"] as? Int == size }
    }

    func lastListPassword() -> String? {
        listBodies.last?["password"] as? String
    }

    func firstRemove() -> (dir: String?, names: [String]?)? {
        removeBodies.first.map { (dir: $0["dir"] as? String, names: $0["names"] as? [String]) }
    }
    private var validTokens: Set<String> = []
    private var oneTimeCode: String?
    private var guestDisabled = false
    private var loginLocked = false
    private var alwaysUnauthorized = false
    private var reverseProxyDown = false
    private var removeForbidden = false
    private var largeFolderCount = 0
    private var protectedFolders: [String: String] = [:]
    private var publicSettings = #"{"code":200,"message":"success","data":{"allow_indexed":"false","version":"v4.2.10"}}"#

    var paths: [String] { requests.compactMap { $0.url?.path } }

    nonisolated func client(username: String, password: String, hooks: OpenListSessionHooks = OpenListSessionHooks()) -> OpenListServiceClient {
        OpenListServiceClient(
            baseURL: URL(string: "https://pan.example.com/ol"), username: username, password: password,
            hooks: hooks, transport: transport()
        )
    }

    nonisolated func transport() -> OpenListRequestTransport {
        OpenListRequestTransport(data: { try await self.reply($0) })
    }

    func setGuestDisabled(_ value: Bool) { guestDisabled = value }
    func setLoginLocked(_ value: Bool) { loginLocked = value }
    func setAlwaysUnauthorized(_ value: Bool) { alwaysUnauthorized = value }
    func setReverseProxyDown(_ value: Bool) { reverseProxyDown = value }
    func setRemoveForbidden(_ value: Bool) { removeForbidden = value }
    func setLargeFolder(count: Int) { largeFolderCount = count }
    func setPublicSettings(_ json: String) { publicSettings = json }
    func requireOneTimeCode(_ code: String) { oneTimeCode = code }
    func acceptToken(_ token: String) { validTokens.insert(token) }
    func revokeAllTokens() { validTokens.removeAll() }
    func protectFolder(_ path: String, password: String) { protectedFolders[path] = password }

    private func reply(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard let url = request.url else { throw URLError(.badURL) }
        if reverseProxyDown { return (Data("<html>502 Bad Gateway</html>".utf8), response(url, status: 502)) }
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        let path = url.path.replacingOccurrences(of: "/ol", with: "", options: .anchored)
        switch path {
        case "/api/public/settings":
            return ok(url, publicSettings)
        case "/api/auth/login/hash":
            try await Task.sleep(for: .milliseconds(5))
            if loginLocked { return envelope(url, 429, "Too many unsuccessful sign-in attempts") }
            guard body["username"] as? String == "admin",
                  body["password"] as? String == OpenListAPIProtocol.passwordHash("123456") else {
                return envelope(url, 401, "Invalid username or password")
            }
            if let oneTimeCode, body["otp_code"] as? String != oneTimeCode { return envelope(url, 402, "Invalid 2FA code") }
            issued += 1
            let token = "token-\(issued)"
            validTokens.insert(token)
            return ok(url, #"{"code":200,"message":"success","data":{"token":"\#(token)"}}"#)
        default:
            break
        }
        let token = request.value(forHTTPHeaderField: "Authorization")
        if let token {
            guard !alwaysUnauthorized, validTokens.contains(token) else { return envelope(url, 401, "token is expired") }
        } else if guestDisabled {
            return envelope(url, 401, "Guest user is disabled, login please")
        }
        let isGuest = token == nil
        switch path {
        case "/api/me":
            return ok(url, isGuest
                ? #"{"code":200,"message":"success","data":{"id":2,"username":"guest","password":"","base_path":"/","role":1,"disabled":false,"permission":0,"sso_id":"","allow_ldap":true,"otp":false}}"#
                : #"{"code":200,"message":"success","data":{"id":1,"username":"admin","password":"","base_path":"/team","role":2,"disabled":false,"permission":16383,"sso_id":"","allow_ldap":true,"otp":false}}"#)
        case "/api/fs/list":
            listBodies.append(body)
            let directory = body["path"] as? String ?? "/"
            let password = body["password"] as? String ?? ""
            if let locked = protectedFolders.first(where: { directory == $0.key || directory.hasPrefix($0.key + "/") }),
               locked.value != password {
                return envelope(url, 403, "password is incorrect or you have no permission")
            }
            let page = body["page"] as? Int ?? 1
            let perPage = body["per_page"] as? Int ?? 0
            return ok(url, listing(directory: directory, page: page, perPage: perPage))
        case "/api/fs/get":
            let file = body["path"] as? String ?? ""
            let name = (file as NSString).lastPathComponent
            return ok(url, #"{"code":200,"message":"success","data":{"name":"\#(name)","size":1024,"is_dir":false,"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"get-\#(name)","thumb":"","type":3,"hashinfo":"null","hash_info":null,"raw_url":"https://cdn.example/\#(name)","readme":"","header":"","provider":"Local","related":null}}"#)
        case "/api/fs/remove":
            removeBodies.append(body)
            if removeForbidden { return envelope(url, 403, "permission denied") }
            return ok(url, #"{"code":200,"message":"success","data":null}"#)
        default:
            return (Data("404 page not found".utf8), response(url, status: 404))
        }
    }

    private func listing(directory: String, page: Int, perPage: Int) -> String {
        func object(_ name: String, dir: Bool = false) -> String {
            #"{"name":"\#(name)","size":\#(dir ? 0 : 1024),"is_dir":\#(dir),"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"\#(dir ? "" : "sig-" + name)","thumb":"","type":\#(dir ? 1 : 3),"hashinfo":"null","hash_info":null}"#
        }
        let names: [(String, Bool)]
        var provider = "Local"
        switch directory {
        case "/Empty":
            return #"{"code":200,"message":"success","data":{"content":null,"total":0,"readme":"","header":"","write":false,"provider":"Local"}}"#
        case "/Gone":
            return #"{"code":500,"message":"failed get objs: failed get dir: object not found","data":null}"#
        case "/Big":
            names = (0..<largeFolderCount).map { ("track-\($0).flac", false) }
        case "/Music/Album":
            names = [("01 某首歌.flac", false), ("02.flac", false), ("cover.jpg", false)]
            provider = "BaiduNetdisk"
        case "/Locked/Album":
            names = [("01.flac", false)]
        default:
            names = [("Album", true)]
        }
        let start = min(names.count, (max(page, 1) - 1) * max(perPage, 1))
        let end = perPage > 0 ? min(names.count, start + perPage) : names.count
        let content = names[start..<end].map { object($0.0, dir: $0.1) }.joined(separator: ",")
        return #"{"code":200,"message":"success","data":{"content":[\#(content)],"total":\#(names.count),"readme":"","header":"","write":true,"provider":"\#(provider)"}}"#
    }

    private func ok(_ url: URL, _ json: String) -> (Data, URLResponse) {
        (Data(json.utf8), response(url, status: 200))
    }

    private func envelope(_ url: URL, _ code: Int, _ message: String) -> (Data, URLResponse) {
        ok(url, #"{"code":\#(code),"message":"\#(message)","data":null}"#)
    }

    private func response(_ url: URL, status: Int) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    }
}
