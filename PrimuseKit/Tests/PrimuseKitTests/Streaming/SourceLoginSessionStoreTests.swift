import Foundation
import Security
import Testing
@testable import PrimuseKit

@Suite("Shared source login session")
struct SourceLoginSessionStoreTests {
    private let account = SourceLoginSessionStore.Account(sourceID: "source", username: "qa", secret: "test")
    private let lan = SourceLoginSessionStore.Route(
        host: "192.168.0.2", port: 5666, useSSL: false, basePath: nil, variant: "address"
    )
    private let remote = SourceLoginSessionStore.Route(
        host: "nas", port: nil, useSSL: true, basePath: nil, variant: "fnConnect"
    )

    @Test func concurrentCallersOnOneRouteShareOneLogin() async throws {
        let store = SourceLoginSessionStore()
        let logins = LoginCounter()
        let login: @Sendable () async throws -> String = {
            let count = await logins.increment()
            try await Task.sleep(for: .milliseconds(50))
            return "token-\(count)"
        }
        async let first = store.token(for: account, route: lan, holder: UUID(), login: login)
        async let second = store.token(for: account, route: lan, holder: UUID(), login: login)
        let tokens = try await [first, second]
        #expect(tokens == ["token-1", "token-1"])
        #expect(await logins.count == 1)
        // 已有 token 时后来的调用方直接用，不再登录。
        #expect(try await store.token(for: account, route: remote, holder: UUID(), login: login) == "token-1")
        #expect(await logins.count == 1)
    }

    /// 卡在一条线路上的登录不拖着另一条线路的调用方一起等。
    @Test func aLoginStuckOnOneRouteDoesNotHoldBackAnotherRoute() async throws {
        let store = SourceLoginSessionStore()
        let stuck = Task {
            try await store.token(for: account, route: lan, holder: UUID()) {
                try await Task.sleep(for: .seconds(30))
                return "lan"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        let started = Date()
        let token = try await store.token(for: account, route: remote, holder: UUID()) { "remote" }
        #expect(token == "remote")
        #expect(Date().timeIntervalSince(started) < 5)
        stuck.cancel()
    }

    @Test func onlyTheCurrentTokenIsInvalidated() async throws {
        let store = SourceLoginSessionStore()
        let logins = LoginCounter()
        let login: @Sendable () async throws -> String = { "token-\(await logins.increment())" }
        #expect(try await store.token(for: account, route: lan, holder: UUID(), login: login) == "token-1")
        await store.invalidate(account, ifCurrent: "token-1")
        #expect(try await store.token(for: account, route: lan, holder: UUID(), login: login) == "token-2")
        // 另一个实例晚到的拒绝针对的是旧 token，不能把刚换上的新 token 也作废。
        await store.invalidate(account, ifCurrent: "token-1")
        #expect(try await store.token(for: account, route: lan, holder: UUID(), login: login) == "token-2")
        #expect(await logins.count == 2)
    }

    @Test func oneWaiterLeavingDoesNotCancelTheLoginOthersStillWaitFor() async throws {
        let store = SourceLoginSessionStore()
        let login: @Sendable () async throws -> String = {
            try await Task.sleep(for: .milliseconds(200))
            return "token"
        }
        let leaving = Task { try await store.token(for: account, route: lan, holder: UUID(), login: login) }
        try await Task.sleep(for: .milliseconds(20))
        let staying = Task { try await store.token(for: account, route: lan, holder: UUID(), login: login) }
        try await Task.sleep(for: .milliseconds(20))
        leaving.cancel()
        await #expect(throws: CancellationError.self) { try await leaving.value }
        #expect(try await staying.value == "token")
    }

    @Test func theLastWaiterLeavingCancelsTheLogin() async throws {
        let store = SourceLoginSessionStore()
        let observed = LoginCounter()
        let waiter = Task {
            try await store.token(for: account, route: lan, holder: UUID()) {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    await observed.increment()
                    throw error
                }
                return "token"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        for _ in 0..<100 {
            if await observed.count > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await observed.count == 1)
        // 下一个调用方重新登录，而不是拿到那次被取消的结果。
        #expect(try await store.token(for: account, route: lan, holder: UUID()) { "fresh" } == "fresh")
    }

    /// 等的是别人发起的登录、它被发起方那边取消了：自己再登录一次，而不是跟着失败。
    @Test func aJoinedLoginCancelledByItsStarterIsRetriedWithTheWaitersOwnLogin() async throws {
        let store = SourceLoginSessionStore()
        let starter = Task {
            try await store.token(for: account, route: lan, holder: UUID()) {
                try await Task.sleep(for: .milliseconds(100))
                throw CancellationError()
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        let joined = try await store.token(for: account, route: lan, holder: UUID()) { "own" }
        #expect(joined == "own")
        _ = try? await starter.value
    }

    @Test func onlyTheLastHolderMayLogTheSessionOut() async throws {
        let store = SourceLoginSessionStore()
        let playback = UUID()
        let writeback = UUID()
        let logins = LoginCounter()
        let login: @Sendable () async throws -> String = { "token-\(await logins.increment())" }
        _ = try await store.token(for: account, route: lan, holder: playback, login: login)
        _ = try await store.token(for: account, route: lan, holder: writeback, login: login)

        #expect(await store.release(account, holder: writeback, token: "token-1") == false)
        #expect(try await store.token(for: account, route: lan, holder: writeback, login: login) == "token-1")
        #expect(await store.release(account, holder: writeback, token: nil) == false)
        #expect(await store.release(account, holder: playback, token: "token-1") == true)
        // 注销过的会话不再发给别人。
        #expect(try await store.token(for: account, route: lan, holder: UUID(), login: login) == "token-2")
    }

    @Test func differentCredentialsNeverShareASession() async throws {
        let store = SourceLoginSessionStore()
        let changed = SourceLoginSessionStore.Account(sourceID: "source", username: "qa", secret: "changed")
        _ = try await store.token(for: account, route: lan, holder: UUID()) { "old" }
        #expect(try await store.token(for: changed, route: lan, holder: UUID()) { "new" } == "new")
    }
}

/// Jellyfin / Emby：设备号每台设备、每个源一个；同一个源的播放与其它功能共用一次登录。
@Suite("Media server shared login")
struct MediaServerSharedLoginTests {
    @Test func deviceIDIsStablePerDeviceAndDistinctPerSourceAndDevice() throws {
        let phone = try Self.defaults()
        let television = try Self.defaults()
        defer {
            phone.suite.removePersistentDomain(forName: phone.name)
            television.suite.removePersistentDomain(forName: television.name)
        }
        let first = MediaServerDeviceIdentity.deviceID(sourceID: "jellyfin", defaults: phone.suite)
        #expect(first == MediaServerDeviceIdentity.deviceID(sourceID: "jellyfin", defaults: phone.suite))
        #expect(first.hasPrefix("primuse-"))
        #expect(first.dropFirst("primuse-".count).count == 32)
        // 源经 iCloud 同步，源 ID 在每台设备上都一样；设备号不能跟着一样。
        #expect(first != MediaServerDeviceIdentity.deviceID(sourceID: "jellyfin", defaults: television.suite))
        #expect(first != MediaServerDeviceIdentity.deviceID(sourceID: "emby", defaults: phone.suite))
        #expect(first != "primuse-jellyfin")
    }

    @Test func playbackAndAnotherClientShareOneLoginAndRenewItOnceAfterRejection() async throws {
        let host = "media-\(UUID().uuidString.lowercased()).invalid"
        MediaLoginURLProtocol.register(host: host)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaLoginURLProtocol.self]
        let store = SourceLoginSessionStore()
        let playback = MediaServerStreamResolver(session: URLSession(configuration: config), sessionStore: store)
        let other = MediaServerStreamResolver(session: URLSession(configuration: config), sessionStore: store)
        let source = MusicSource(id: host, name: "Jellyfin", type: .jellyfin, host: host, useSsl: true, username: "user")
        let song = Song(id: "song", title: "Song", fileFormat: .flac, filePath: "/items/song.flac", sourceID: source.id)
        let credential = SourceCredential(username: "user", password: "password")

        let first = try await playback.streamURL(for: song, source: source, credential: credential)
        let adopted = try await other.streamURL(for: song, source: source, credential: credential)
        #expect(first.absoluteString.contains("ApiKey=token-1&api_key=token-1"))
        #expect(adopted.absoluteString.contains("ApiKey=token-1"))
        #expect(MediaLoginURLProtocol.logins(host: host).count == 1)

        // 播放地址被拒：播放端作废会话，重新登录一次。
        await playback.invalidateSession(sourceID: source.id)
        let renewed = try await playback.streamURL(for: song, source: source, credential: credential)
        #expect(renewed.absoluteString.contains("ApiKey=token-2"))
        // 另一方随后也被拒：作废的是旧 token，直接接手新的，不再登录。
        await other.invalidateSession(sourceID: source.id)
        let followed = try await other.streamURL(for: song, source: source, credential: credential)
        #expect(followed.absoluteString.contains("ApiKey=token-2"))

        let logins = MediaLoginURLProtocol.logins(host: host)
        #expect(logins.count == 2)
        let expectedDevice = "DeviceId=\"\(MediaServerDeviceIdentity.deviceID(sourceID: source.id))\""
        #expect(logins.allSatisfy { ($0.value(forHTTPHeaderField: "Authorization") ?? "").contains(expectedDevice) })
    }

    @Test func loginResponseUserIDTravelsWithTheSharedSession() {
        let body = Data(#"{"AccessToken":"token","User":{"Id":"user-id"}}"#.utf8)
        #expect(MediaServerStreamResolver.parseAccessToken(body) == "token")
        #expect(MediaServerStreamResolver.parseUserID(body) == "user-id")
        #expect(MediaServerStreamResolver.parseUserID(Data(#"{"AccessToken":"token"}"#.utf8)) == nil)
    }

    @Test func persistedSessionSurvivesColdRestartAndInvalidation() async throws {
        let lan = SourceLoginSessionStore.Route(endpoint: try #require(URL(string: "http://192.168.1.2:8096")))
        let remote = SourceLoginSessionStore.Route(endpoint: try #require(URL(string: "https://emby.example.com")))
        let box = InMemoryPersistenceBox()
        let persistence = box.persistence
        let counter = LoginCounter()
        let embyAccount = SourceLoginSessionStore.Account(
            sourceID: "emby-src", username: "qa", secret: "pw", qualifiers: ["emby"]
        )

        let firstLaunch = SourceLoginSessionStore(persistence: persistence)
        let first = try await firstLaunch.session(for: embyAccount, route: lan, holder: UUID()) {
            SourceLoginSessionStore.Session(token: "tok-\(await counter.increment())", userID: "u-1")
        }
        #expect(first == .init(token: "tok-1", userID: "u-1"))
        #expect(await counter.count == 1)

        let secondLaunch = SourceLoginSessionStore(persistence: persistence)
        let restored = try await secondLaunch.session(for: embyAccount, route: remote, holder: UUID()) {
            SourceLoginSessionStore.Session(token: "tok-\(await counter.increment())", userID: "u-1")
        }
        #expect(restored == first)
        #expect(await counter.count == 1)

        let changedPassword = SourceLoginSessionStore.Account(
            sourceID: "emby-src", username: "qa", secret: "new-pw", qualifiers: ["emby"]
        )
        let afterPasswordChange = try await secondLaunch.session(for: changedPassword, route: lan, holder: UUID()) {
            SourceLoginSessionStore.Session(token: "tok-\(await counter.increment())", userID: "u-1")
        }
        #expect(afterPasswordChange.token == "tok-2")

        let thirdLaunch = SourceLoginSessionStore(persistence: persistence)
        await thirdLaunch.invalidate(changedPassword, ifCurrent: "tok-2")
        let rotated = try await thirdLaunch.session(for: changedPassword, route: lan, holder: UUID()) {
            SourceLoginSessionStore.Session(token: "tok-\(await counter.increment())", userID: "u-1")
        }
        #expect(rotated.token == "tok-3")

        await thirdLaunch.forgetSource("emby-src")
        let fourthLaunch = SourceLoginSessionStore(persistence: persistence)
        let fresh = try await fourthLaunch.session(for: changedPassword, route: lan, holder: UUID()) {
            SourceLoginSessionStore.Session(token: "tok-\(await counter.increment())", userID: "u-1")
        }
        #expect(fresh.token == "tok-4")
    }

    @Test func savedSessionIsVerifiedBeforeReuseAndPreservedAcrossUnreachableRoute() async throws {
        let lan = SourceLoginSessionStore.Route(endpoint: try #require(URL(string: "http://192.168.1.2:8096")))
        let wan = SourceLoginSessionStore.Route(endpoint: try #require(URL(string: "https://media.example.com")))
        let box = InMemoryPersistenceBox()
        let persistence = box.persistence
        let account = SourceLoginSessionStore.Account(
            sourceID: "emby-verify", username: "qa", secret: "pw", qualifiers: ["emby"]
        )
        let logins = LoginCounter()
        let probes = LoginCounter()

        let firstLaunch = SourceLoginSessionStore(persistence: persistence)
        let initial = try await firstLaunch.session(for: account, route: lan, holder: UUID()) {
            SourceLoginSessionStore.Session(token: "tok-\(await logins.increment())", userID: "u-1")
        }
        #expect(initial.token == "tok-1")

        // 冷启动先试不通的内网：探针抛网络错，不能把存着的令牌清掉，换公网线路后验证通过仍直接复用。
        let secondLaunch = SourceLoginSessionStore(persistence: persistence)
        await #expect(throws: URLError.self) {
            _ = try await secondLaunch.session(
                for: account, route: lan, holder: UUID(),
                login: { SourceLoginSessionStore.Session(token: "tok-\(await logins.increment())", userID: "u-1") },
                verify: { _ in throw URLError(.cannotConnectToHost) }
            )
        }
        let reusedOnWAN = try await secondLaunch.session(
            for: account, route: wan, holder: UUID(),
            login: { SourceLoginSessionStore.Session(token: "tok-\(await logins.increment())", userID: "u-1") },
            verify: { saved in
                await probes.increment()
                return saved.token == "tok-1"
            }
        )
        #expect(reusedOnWAN.token == "tok-1")
        #expect(await logins.count == 1)
        #expect(await probes.count == 1)

        // 已激活到内存后，同进程后续调用不再重复发探针。
        let cached = try await secondLaunch.session(
            for: account, route: lan, holder: UUID(),
            login: { SourceLoginSessionStore.Session(token: "tok-\(await logins.increment())", userID: "u-1") },
            verify: { _ in
                await probes.increment()
                return true
            }
        )
        #expect(cached.token == "tok-1")
        #expect(await probes.count == 1)

        // 下次冷启动令牌已在服务端过期：探针返回 false，清掉旧记录并重新登录落盘。
        let thirdLaunch = SourceLoginSessionStore(persistence: persistence)
        let refreshed = try await thirdLaunch.session(
            for: account, route: wan, holder: UUID(),
            login: { SourceLoginSessionStore.Session(token: "tok-\(await logins.increment())", userID: "u-1") },
            verify: { _ in
                await probes.increment()
                return false
            }
        )
        #expect(refreshed.token == "tok-2")
        #expect(await logins.count == 2)
        #expect(persistence.readRecord(for: account)?.token == "tok-2")
    }

    @Test func mediaServerStreamResolverVerifiesPersistedTokenAndRelogsOnRejection() async throws {
        let host = "verify-\(UUID().uuidString.lowercased()).jellyfin.local"
        MediaLoginURLProtocol.register(host: host)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MediaLoginURLProtocol.self]
        let box = InMemoryPersistenceBox()
        let persistence = box.persistence
        let source = MusicSource(
            id: "jf-verify-\(UUID().uuidString)", name: "JF", type: .jellyfin,
            host: host, port: 8096, username: "user"
        )
        let song = Song(id: "s", title: "T", fileFormat: .flac, filePath: "/items/item-1.flac", sourceID: source.id)
        let credential = SourceCredential(username: "user", password: "password")

        // 首次启动：密码登录一次并持久化 token-1。
        let firstResolver = MediaServerStreamResolver(
            session: URLSession(configuration: cfg),
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        let firstURL = try await firstResolver.streamURL(for: song, source: source, credential: credential)
        #expect(firstURL.absoluteString.contains("ApiKey=token-1"))
        #expect(MediaLoginURLProtocol.logins(host: host).count == 1)

        // 第二次冷启动：探针认可 token-1，不再调 AuthenticateByName。
        MediaLoginURLProtocol.setAcceptedToken("token-1", host: host)
        let secondResolver = MediaServerStreamResolver(
            session: URLSession(configuration: cfg),
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        let secondURL = try await secondResolver.streamURL(for: song, source: source, credential: credential)
        #expect(secondURL.absoluteString.contains("ApiKey=token-1"))
        #expect(MediaLoginURLProtocol.logins(host: host).count == 1)
        #expect(MediaLoginURLProtocol.probes(host: host) == 1)

        // 第三次冷启动：服务端已踢掉 token-1（401），探针发现后自动重登换 token-2。
        MediaLoginURLProtocol.setAcceptedToken("token-2", host: host)
        let thirdResolver = MediaServerStreamResolver(
            session: URLSession(configuration: cfg),
            sessionStore: SourceLoginSessionStore(persistence: persistence)
        )
        let thirdURL = try await thirdResolver.streamURL(for: song, source: source, credential: credential)
        #expect(thirdURL.absoluteString.contains("ApiKey=token-2"))
        #expect(MediaLoginURLProtocol.logins(host: host).count == 2)
        #expect(MediaLoginURLProtocol.probes(host: host) == 2)
    }

    @Test func localKeychainQueryUsesDataProtectionKeychainOnMac() {
        let item = SourceLoginSessionStore.Persistence.keychainItem(service: "svc", sourceID: "src-1")
        #expect(item["svce"] as? String == "svc")
        #expect(item["acct"] as? String == "src-1")
        #if os(macOS)
        #expect(item[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #endif
    }

    @Test func serviceClientPreservesPersistedTokenAcrossDisconnectAndPurgesOnExplicitInvalidation() async throws {
        let box = InMemoryPersistenceBox()
        let persistence = box.persistence
        let logins = LoginCounter()
        let transport = AudiobookshelfRequestTransport(
            data: { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/login") {
                    let seq = await logins.increment()
                    let body = #"{"user":{"id":"u1","username":"qa","accessToken":"abs-tok-\#(seq)"}}"#
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json"])!
                    return (Data(body.utf8), resp)
                }
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let status = auth.hasPrefix("Bearer abs-tok-") ? 200 : 401
                let body = status == 200
                    ? #"{"libraries":[{"id":"lib-1","name":"Books","mediaType":"book","displayOrder":1}]}"#
                    : #"{"error":"unauthorized"}"#
                let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
                return (Data(body.utf8), resp)
            },
            download: { _ in throw URLError(.unsupportedURL) }
        )

        let sourceID = "abs-persist-\(UUID().uuidString)"
        let client1 = AudiobookshelfServiceClient(
            sourceID: sourceID, host: "192.168.1.2", port: 13378, useSSL: false, basePath: nil,
            username: "qa", secret: "pw", authType: .password,
            transport: transport, sessionPersistence: persistence
        )
        let libs1 = try await client1.libraries()
        #expect(libs1.count == 1)
        #expect(await logins.count == 1)

        // 模拟扫描结束 disconnect() 或切网丢弃旧实例：仅清内存会话，不删钥匙串持久化令牌。
        await client1.invalidateSession()
        let client2 = AudiobookshelfServiceClient(
            sourceID: sourceID, host: "192.168.1.2", port: 13378, useSSL: false, basePath: nil,
            username: "qa", secret: "pw", authType: .password,
            transport: transport, sessionPersistence: persistence
        )
        let libs2 = try await client2.libraries()
        #expect(libs2 == libs1)
        #expect(await logins.count == 1)

        // 模拟播放鉴权失败或显式作废：连同持久化令牌一并清除，下次重新登录。
        await client2.invalidateSession(purgePersisted: true)
        let client3 = AudiobookshelfServiceClient(
            sourceID: sourceID, host: "192.168.1.2", port: 13378, useSSL: false, basePath: nil,
            username: "qa", secret: "pw", authType: .password,
            transport: transport, sessionPersistence: persistence
        )
        _ = try await client3.libraries()
        #expect(await logins.count == 2)
    }

    private static func defaults() throws -> (suite: UserDefaults, name: String) {
        let name = "MediaServerDeviceIdentityTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: name)), name)
    }
}

private final class MediaLoginURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loginRequests: [String: [URLRequest]] = [:]
    nonisolated(unsafe) private static var acceptedTokens: [String: String] = [:]
    nonisolated(unsafe) private static var probeCounts: [String: Int] = [:]

    static func register(host: String) {
        lock.withLock {
            loginRequests[host] = []
            acceptedTokens.removeValue(forKey: host)
            probeCounts[host] = 0
        }
    }
    static func logins(host: String) -> [URLRequest] { lock.withLock { loginRequests[host] ?? [] } }
    static func setAcceptedToken(_ token: String?, host: String) { lock.withLock { acceptedTokens[host] = token } }
    static func probes(host: String) -> Int { lock.withLock { probeCounts[host] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if url.path.hasSuffix("/Views") || url.path.hasSuffix("/System/Info") {
            let token = request.value(forHTTPHeaderField: "X-Emby-Token") ?? ""
            let accepted = Self.lock.withLock { () -> Bool in
                Self.probeCounts[host, default: 0] += 1
                guard let expected = Self.acceptedTokens[host] else { return true }
                return token == expected
            }
            let response = HTTPURLResponse(
                url: url, statusCode: accepted ? 200 : 401, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"Items":[]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard url.path.hasSuffix("/Users/AuthenticateByName") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let count = Self.lock.withLock {
            Self.loginRequests[host, default: []].append(request)
            return Self.loginRequests[host]?.count ?? 0
        }
        let body = #"{"AccessToken":"token-\#(count)","User":{"Id":"user"}}"#
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor LoginCounter {
    private(set) var count = 0

    @discardableResult
    func increment() -> Int {
        count += 1
        return count
    }
}

private final class InMemoryPersistenceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    var persistence: SourceLoginSessionStore.Persistence {
        SourceLoginSessionStore.Persistence(
            load: { [self] sourceID in lock.withLock { storage[sourceID] } },
            save: { [self] data, sourceID in
                lock.withLock {
                    if let data { storage[sourceID] = data }
                    else { storage.removeValue(forKey: sourceID) }
                }
            }
        )
    }
}
