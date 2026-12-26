import CryptoKit
import Foundation
#if os(macOS) && canImport(LocalAuthentication)
import LocalAuthentication
#endif
import Security

/// 同一台设备上，每个音乐源的每套凭据只维持一个登录会话，各功能共用。
///
/// 飞牛与 Jellyfin 都只认同一个设备号最后一次登录：再登录一次，之前发出去的 token 立刻失效。
/// 它们的网页端和官方客户端都是一台设备一个设备号、登录一次、所有功能共用那一个 token。
/// Primuse 的曲库与歌单、播放、写回、连接诊断、各条线路是各自独立的客户端实例，以前各存各的
/// token，谁重新登录都会把别人挤掉：歌单明细翻到一半被挤掉就整份漏掉，电视上正在播的歌后面的
/// 分段也取不到。
///
/// 现在都从这里取：已有就直接用；同时要登录的等同一次登录；某个请求被服务端拒绝，只作废它用的
/// 那一个再登录一次，其余实例下次被拒时发现已经换过，直接改用新的。
public actor SourceLoginSessionStore {
    /// 登录会话的本机持久化后端。仅落本机钥匙串（`ThisDeviceOnly`），绝不随 iCloud 同步，避免跨设备共用同一令牌导致互踢。
    public struct Persistence: Sendable {
        public let load: @Sendable (String) -> Data?
        public let save: @Sendable (Data?, String) -> Void

        public init(
            load: @escaping @Sendable (String) -> Data?,
            save: @escaping @Sendable (Data?, String) -> Void
        ) {
            self.load = load
            self.save = save
        }

        public static let none = Persistence(load: { _ in nil }, save: { _, _ in })
        public static let defaultKeychainService = "com.welape.yuanyin.login-session.v1"
        public static let localKeychain = localKeychain(service: defaultKeychainService)

        private static func makeKeychainQuery(
            service: String,
            account: String,
            useDataProtection: Bool
        ) -> [String: Any] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            #if os(macOS)
            if useDataProtection {
                query[kSecUseDataProtectionKeychain as String] = true
            }
            #if canImport(LocalAuthentication)
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
            #endif
            #endif
            return query
        }

        public static func localKeychain(service: String) -> Persistence {
            Persistence(
                load: { sourceID in
                    var query = keychainItem(service: service, sourceID: sourceID)
                    query[kSecReturnData as String] = true
                    query[kSecMatchLimit as String] = kSecMatchLimitOne
                    var result: AnyObject?
                    var status = SecItemCopyMatching(query as CFDictionary, &result)
                    #if os(macOS)
                    if status == errSecMissingEntitlement {
                        var fallback = makeKeychainQuery(service: service, account: sourceID, useDataProtection: false)
                        fallback[kSecReturnData as String] = true
                        fallback[kSecMatchLimit as String] = kSecMatchLimitOne
                        status = SecItemCopyMatching(fallback as CFDictionary, &result)
                    }
                    #endif
                    return status == errSecSuccess ? (result as? Data) : nil
                },
                save: { data, sourceID in
                    let protectedQuery = keychainItem(service: service, sourceID: sourceID)
                    guard let data else {
                        SecItemDelete(protectedQuery as CFDictionary)
                        #if os(macOS)
                        let legacyQuery = makeKeychainQuery(service: service, account: sourceID, useDataProtection: false)
                        SecItemDelete(legacyQuery as CFDictionary)
                        #endif
                        return
                    }
                    let update = [kSecValueData as String: data]
                    var baseQuery = protectedQuery
                    var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
                    #if os(macOS)
                    if status == errSecMissingEntitlement {
                        baseQuery = makeKeychainQuery(service: service, account: sourceID, useDataProtection: false)
                        status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
                    }
                    #endif
                    guard status == errSecItemNotFound else { return }
                    var addQuery = baseQuery
                    addQuery[kSecValueData as String] = data
                    addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                    SecItemAdd(addQuery as CFDictionary, nil)
                }
            )
        }

        /// Mac 上放进数据保护钥匙串，和 App 其他凭据一样：默认的登录钥匙串会弹系统授权框。
        static func keychainItem(service: String, sourceID: String) -> [String: Any] {
            makeKeychainQuery(service: service, account: sourceID, useDataProtection: true)
        }

        public func readRecord(for account: Account) -> Session? {
            guard let data = load(account.sourceID),
                  let records = try? JSONDecoder().decode([String: PersistedEntry].self, from: data),
                  let record = records[account.scopeKey],
                  record.username == account.username,
                  record.credentialHash == account.credentialHash,
                  !record.token.isEmpty else {
                return nil
            }
            return Session(
                token: record.token,
                userID: record.userID,
                refreshToken: record.refreshToken,
                expiresAt: record.expiresAt
            )
        }

        public func writeRecord(_ session: Session, for account: Account) {
            guard !session.token.isEmpty else { return }
            var records: [String: PersistedEntry] = [:]
            if let data = load(account.sourceID),
               let decoded = try? JSONDecoder().decode([String: PersistedEntry].self, from: data) {
                records = decoded
            }
            records[account.scopeKey] = PersistedEntry(
                username: account.username,
                credentialHash: account.credentialHash,
                token: session.token,
                userID: session.userID,
                refreshToken: session.refreshToken,
                expiresAt: session.expiresAt
            )
            if let encoded = try? JSONEncoder().encode(records) {
                save(encoded, account.sourceID)
            }
        }

        public func clearRecord(for account: Account, matchingToken: String? = nil) {
            guard let data = load(account.sourceID),
                  var records = try? JSONDecoder().decode([String: PersistedEntry].self, from: data),
                  let current = records[account.scopeKey] else { return }
            if let matchingToken, current.token != matchingToken { return }
            records.removeValue(forKey: account.scopeKey)
            if records.isEmpty {
                save(nil, account.sourceID)
            } else if let encoded = try? JSONEncoder().encode(records) {
                save(encoded, account.sourceID)
            }
        }
    }

    fileprivate struct PersistedEntry: Codable, Hashable, Sendable {
        let username: String
        let credentialHash: String
        let token: String
        let userID: String?
        let refreshToken: String?
        let expiresAt: Date?
    }

    public static let shared = SourceLoginSessionStore(persistence: .localKeychain)

    /// 登录拿到的凭证。Jellyfin/Emby 还要带上用户 ID，部分服务另带刷新令牌或过期时刻。
    public struct Session: Hashable, Sendable, Codable {
        public let token: String
        public let userID: String?
        public let refreshToken: String?
        public let expiresAt: Date?

        public init(
            token: String,
            userID: String? = nil,
            refreshToken: String? = nil,
            expiresAt: Date? = nil
        ) {
            self.token = token
            self.userID = userID
            self.refreshToken = refreshToken
            self.expiresAt = expiresAt
        }
    }

    /// 同一个源、同一套凭据。凭据一改就是另一个会话，旧 token 不会被新凭据拿去用。
    public struct Account: Hashable, Sendable {
        let sourceID: String
        let username: String
        let credentialHash: String
        let scopeKey: String

        /// `qualifiers` 放其余会改变登录结果的东西（飞牛的访问码、媒体服务器的种类）。
        public init(sourceID: String, username: String, secret: String, qualifiers: [String] = []) {
            self.sourceID = sourceID
            self.username = username
            let material = ([secret] + qualifiers).joined(separator: "\u{0}")
            credentialHash = SHA256.hash(data: Data(material.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
            scopeKey = qualifiers.isEmpty ? "default" : qualifiers.joined(separator: "\u{0}")
        }
    }

    /// 登录请求走的线路。token 哪条线路都能用，但只合并同一条线路上正在进行的登录：
    /// 卡在一条不通的线路上的登录，不能拖着另一条线路的调用方一起等。
    public struct Route: Hashable, Sendable {
        let host: String?
        let port: Int?
        let useSSL: Bool
        let basePath: String?
        let variant: String

        public init(host: String?, port: Int?, useSSL: Bool, basePath: String?, variant: String = "") {
            self.host = host
            self.port = port
            self.useSSL = useSSL
            self.basePath = basePath
            self.variant = variant
        }

        public init(source: MusicSource) {
            self.init(
                host: source.host,
                port: source.port,
                useSSL: source.useSsl,
                basePath: source.basePath,
                variant: source.type == .fnMusic ? source.effectiveFnMusicConnectionMode.rawValue : ""
            )
        }

        /// 已经拼好的服务地址（媒体服务器按它区分线路）。
        public init(endpoint: URL) {
            self.init(host: endpoint.absoluteString, port: nil, useSSL: endpoint.scheme == "https", basePath: nil)
        }
    }

    private struct PendingLogin {
        let id: UUID
        let task: Task<Session, Error>
        var waiters: Int
    }

    private struct Entry {
        var session: Session?
        var logins: [Route: PendingLogin] = [:]
        /// 各实例眼下拿着的 token，决定断开时能不能去服务端注销。
        var holders: [UUID: String] = [:]

        var isEmpty: Bool { session == nil && logins.isEmpty && holders.isEmpty }
    }

    private enum WaitOutcome: Sendable {
        case finished(Result<Session, Error>)
        case abandoned
    }

    private let persistence: Persistence
    private var entries: [Account: Entry] = [:]
    private var attemptedPersistenceLoad: Set<Account> = []

    public init(persistence: Persistence = .none) {
        self.persistence = persistence
    }

    public static func removePersistedSessions(
        forSourceID sourceID: String,
        persistence: Persistence = .localKeychain
    ) {
        persistence.save(nil, sourceID)
    }

    public func forgetSource(_ sourceID: String) {
        entries = entries.filter { $0.key.sourceID != sourceID }
        attemptedPersistenceLoad = attemptedPersistenceLoad.filter { $0.sourceID != sourceID }
        persistence.save(nil, sourceID)
    }

    /// 这套凭据眼下的会话。已有就直接给；这条线路上正有登录在进行就等它；都没有才调用
    /// `login` 登录一次。调用方取消只影响自己，等着的调用方全走了才取消那次登录。
    ///
    /// 本机钥匙串里存着上次启动的会话时先交给 `verify`：冷启动那次登录还证明了这条线路通、
    /// 账号有效，省掉密码登录不能把这一步也省了。服务端不认就忘掉它、照常登录；连不上按登录
    /// 失败算，双地址的源照旧换下一条线路。不传 `verify` 的调用方自己验证，存着的直接拿去用。
    public func session(
        for account: Account,
        route: Route,
        holder: UUID,
        login: @escaping @Sendable () async throws -> Session,
        verify: (@Sendable (Session) async throws -> Bool)? = nil
    ) async throws -> Session {
        var joinedForeignLogin = false
        while true {
            try Task.checkCancellation()
            if let session = entries[account]?.session
                ?? (verify == nil ? restorePersistedSessionIfNeeded(for: account) : nil) {
                entries[account, default: Entry()].holders[holder] = session.token
                return session
            }
            var entry = entries[account] ?? Entry()
            var pending: PendingLogin
            if let existing = entry.logins[route] {
                pending = existing
                joinedForeignLogin = true
            } else {
                pending = PendingLogin(id: UUID(), task: loginTask(for: account, login: login, verify: verify), waiters: 0)
                joinedForeignLogin = false
            }
            pending.waiters += 1
            entry.logins[route] = pending
            entries[account] = entry

            switch await Self.wait(for: pending.task) {
            case .abandoned:
                leave(account, route: route, loginID: pending.id)
                throw CancellationError()
            case .finished(let result):
                settle(account, route: route, loginID: pending.id, result: result)
                switch result {
                case .success(let session):
                    entries[account, default: Entry()].holders[holder] = session.token
                    return session
                case .failure(let error):
                    // 等的是别人发起的登录，它被发起方自己取消了：那不是这里的结论，自己登录一次。
                    if joinedForeignLogin, OperationCancellationPolicy.isCancellation(error) {
                        continue
                    }
                    throw error
                }
            }
        }
    }

    /// 只需要 token 的调用方（飞牛）用这个。
    public func token(
        for account: Account,
        route: Route,
        holder: UUID,
        login: @escaping @Sendable () async throws -> String,
        verify: (@Sendable (String) async throws -> Bool)? = nil
    ) async throws -> String {
        let verifySession: (@Sendable (Session) async throws -> Bool)? = verify.map { verify in
            { @Sendable saved in try await verify(saved.token) }
        }
        return try await session(
            for: account, route: route, holder: holder,
            login: { Session(token: try await login()) },
            verify: verifySession
        ).token
    }

    private func loginTask(
        for account: Account,
        login: @escaping @Sendable () async throws -> Session,
        verify: (@Sendable (Session) async throws -> Bool)?
    ) -> Task<Session, Error> {
        guard let verify, !attemptedPersistenceLoad.contains(account),
              let saved = persistence.readRecord(for: account) else { return Task { try await login() } }
        return Task { [persistence] in
            if try await verify(saved) { return saved }
            persistence.clearRecord(for: account, matchingToken: saved.token)
            return try await login()
        }
    }

    /// 用 `token` 的请求被服务端拒绝了。只在它仍是当前 token 时作废：别的实例可能已经
    /// 重新登录过，那份新的要留着。
    public func invalidate(_ account: Account, ifCurrent token: String) {
        if entries[account]?.session?.token == token { entries[account]?.session = nil }
        persistence.clearRecord(for: account, matchingToken: token)
    }

    /// 这个实例不再用它的 token 了。返回 true 表示没有别的实例还拿着同一个 token，调用方
    /// 可以去服务端注销，这里也一并忘掉；还有人在用就只摘掉这一个实例。
    @discardableResult
    public func release(_ account: Account, holder: UUID, token: String?) -> Bool {
        var entry = entries[account] ?? Entry()
        entry.holders[holder] = nil
        var isLastHolder = false
        if let token, !entry.holders.values.contains(token) {
            isLastHolder = true
            if entry.session?.token == token { entry.session = nil }
            persistence.clearRecord(for: account, matchingToken: token)
        }
        entries[account] = entry.isEmpty ? nil : entry
        return isLastHolder
    }

    private func settle(_ account: Account, route: Route, loginID: UUID, result: Result<Session, Error>) {
        // 第一个醒来的等待方负责落账，其余的看到登录已经摘掉就不再动。
        guard var entry = entries[account], entry.logins[route]?.id == loginID else { return }
        entry.logins[route] = nil
        if case .success(let session) = result {
            entry.session = session
            attemptedPersistenceLoad.insert(account)
            persistence.writeRecord(session, for: account)
        }
        entries[account] = entry.isEmpty ? nil : entry
    }

    private func restorePersistedSessionIfNeeded(for account: Account) -> Session? {
        if let existing = entries[account]?.session { return existing }
        guard attemptedPersistenceLoad.insert(account).inserted,
              let restored = persistence.readRecord(for: account) else { return nil }
        entries[account, default: Entry()].session = restored
        return restored
    }

    private func leave(_ account: Account, route: Route, loginID: UUID) {
        guard var entry = entries[account],
              var pending = entry.logins[route],
              pending.id == loginID else { return }
        pending.waiters -= 1
        if pending.waiters > 0 {
            entry.logins[route] = pending
        } else {
            pending.task.cancel()
            entry.logins[route] = nil
        }
        entries[account] = entry.isEmpty ? nil : entry
    }

    /// 等登录结果，但调用方一取消就立刻返回，不陪着一个不响应取消的请求等下去。
    private nonisolated static func wait(for task: Task<Session, Error>) async -> WaitOutcome {
        let race = CancellableResultRace<Session>()
        let observer = Task { race.resolve(await task.result) }
        defer { observer.cancel() }
        do {
            let session = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { race.install($0) }
            } onCancel: {
                race.cancel()
            }
            return .finished(.success(session))
        } catch {
            return Task.isCancelled ? .abandoned : .finished(.failure(error))
        }
    }
}

/// Jellyfin / Emby / Plex 认的设备号：每台设备、每个源一个，同一个源的各功能共用。
///
/// 以前是 `primuse-<源 ID>`，而源经 iCloud 同步，iPhone、Mac、Apple TV 就成了同一台「设备」：
/// Jellyfin 对同一用户同一设备号只留最后一次登录，几台设备互相踢下线。Emby 还会注销同一设备号
/// 下别的用户的 token，所以不同源（可能是不同账号）也不能共用一个号。
public enum MediaServerDeviceIdentity {
    private static let seedDefaultsKey = "com.primuse.media-server.device-seed.v1"
    private static let seedLock = NSLock()

    public static func deviceID(sourceID: String, defaults: UserDefaults = .standard) -> String {
        let material = "\(installationSeed(defaults: defaults)):\(sourceID)"
        let digest = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
        return "primuse-" + digest.prefix(32)
    }

    /// 服务器设备列表里显示的名字。
    public static var deviceName: String {
        #if os(tvOS)
        return "Apple TV"
        #elseif os(macOS)
        return "Mac"
        #else
        return "iOS"
        #endif
    }

    private static func installationSeed(defaults: UserDefaults) -> String {
        seedLock.lock()
        defer { seedLock.unlock() }
        if let stored = defaults.string(forKey: seedDefaultsKey), stored.count == 32 {
            return stored
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(generated, forKey: seedDefaultsKey)
        return generated
    }
}
