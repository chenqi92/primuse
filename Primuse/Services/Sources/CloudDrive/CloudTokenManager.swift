import Foundation
import PrimuseKit
import Security

/// Manages OAuth tokens for cloud drive sources, storing securely in Keychain.
/// Tokens are written as iCloud-synchronizable keychain items so they roam across
/// the user's devices alongside the source list.
actor CloudTokenManager {
    private let sourceID: String
    static let serviceName = "com.welape.primuse.cloud"
    private let sourceState: CloudTokenSourceState
    private var volatileTokens: (coordinator: CloudTokenSourceState.Coordinator, tokens: Tokens)?
    private let onRefreshedTokensPersisted: @Sendable (String, Tokens) async -> Void
    private let syncedTokensProvider: @Sendable (String) async -> SyncedTokens?

    init(
        sourceID: String,
        onRefreshedTokensPersisted: @escaping @Sendable (String, Tokens) async -> Void = CloudTokenManager.propagateRefreshedTokensToCloudBundle,
        syncedTokensProvider: @escaping @Sendable (String) async -> SyncedTokens? = CloudTokenManager.loadSyncedTokens
    ) {
        self.sourceID = sourceID
        self.sourceState = .shared(for: sourceID)
        self.onRefreshedTokensPersisted = onRefreshedTokensPersisted
        self.syncedTokensProvider = syncedTokensProvider
    }

    /// 「同步来的那一份」里这个源的令牌(见 `CloudTokenSyncHooks`)。
    struct SyncedTokens: Sendable, Equatable {
        var accessToken: String?
        var refreshToken: String?
    }

    struct Tokens: Codable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var tokenType: String?
        var extra: [String: String]?  // e.g. drive_id for AliDrive

        var isExpired: Bool {
            if accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                return true
            }
            guard let expiresAt else { return false }
            return Date().timeIntervalSinceReferenceDate >= expiresAt.addingTimeInterval(-300).timeIntervalSinceReferenceDate  // 5 min before expiry
        }
    }

    enum LookupResult<Value: Sendable>: Sendable {
        case found(Value)
        case notFound
        case temporarilyUnavailable(OSStatus)
        case failed(OSStatus)

        var value: Value? {
            guard case .found(let value) = self else { return nil }
            return value
        }
    }

    // MARK: - Public API

    private var tokenKey: String {
        CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
    }

    private var appCredentialsKey: String {
        CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: sourceID)
    }

    func lookupTokens() -> LookupResult<Tokens> {
        tokenRead(reusing: false).result
    }

    private func tokenRead(reusing: Bool) -> (
        result: LookupResult<Tokens>, coordinator: CloudTokenSourceState.Coordinator, pending: Bool
    ) {
        sourceState.access { session in
            if let volatileTokens, volatileTokens.coordinator === session.coordinator {
                return (.found(volatileTokens.tokens), session.coordinator, true)
            }
            volatileTokens = nil
            // 电视的 TVCredentialStore 也会直接更新钥匙串，不能跨调用复用先前读到的值。
            #if os(tvOS)
            let mode: Bool? = nil
            #else
            let mode = reusing ? CloudSyncChannel.usesSynchronizableKeychain() : nil
            #endif
            let result = session.lookup(reuseForSyncMode: mode, read: readStoredTokens)
            return (result, session.coordinator, session.pendingRotation != nil)
        }
    }

    #if DEBUG
    private(set) var storedTokenReadsForTesting = 0
    #endif

    private func readStoredTokens() -> LookupResult<Tokens> {
        #if DEBUG
        storedTokenReadsForTesting += 1
        #endif
        let start = ContinuousClock.now
        switch keychainRead(key: tokenKey) {
        case .found(let data):
            guard let tokens = try? JSONDecoder().decode(Tokens.self, from: data) else {
                plog("⛔ Keychain token decode failed sourceID=\(sourceID.prefix(8))…")
                return .failed(errSecDecode)
            }
            let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
            plog("☁️ Keychain getTokens HIT sourceID=\(sourceID.prefix(8))… hasRefresh=\(tokens.refreshToken != nil) ms=\(ms)")
            return .found(tokens)
        case .notFound:
            plog("☁️ Keychain getTokens MISS sourceID=\(sourceID.prefix(8))…")
            return .notFound
        case .temporarilyUnavailable(let status):
            plog("⏳ Keychain tokens temporarily unavailable sourceID=\(sourceID.prefix(8))… status=\(status)")
            return .temporarilyUnavailable(status)
        case .failed(let status):
            plog("⛔ Keychain token read failed sourceID=\(sourceID.prefix(8))… status=\(status)")
            return .failed(status)
        }
    }

    func getTokens() -> Tokens? {
        lookupTokens().value
    }

    func requireTokens() throws -> Tokens {
        try requireTokens(lookupTokens())
    }

    /// 令牌不会过期的来源（Drime 用自己建的 API 令牌）每发一次请求取一次令牌：和 `refreshDeduped(.ifExpired)` 共用十秒内的
    /// 那次读取，列几百个文件夹不必读几百次钥匙串。换令牌、删除之后照样立刻读到新的。
    func sharedTokens() throws -> Tokens {
        try requireTokens(tokenRead(reusing: true).result)
    }

    private func requireTokens(_ result: LookupResult<Tokens>) throws -> Tokens {
        switch result {
        case .found(let tokens): return tokens
        case .notFound: throw CloudDriveError.notAuthenticated
        case .temporarilyUnavailable(let status):
            throw CloudDriveError.credentialTemporarilyUnavailable(status)
        case .failed(let status):
            throw CloudDriveError.credentialReadFailed(status)
        }
    }

    @discardableResult
    func saveTokens(_ tokens: Tokens) -> Bool {
        sourceState.access { session in
            session = .init()
            let persisted = writeTokens(tokens)
            volatileTokens = persisted ? nil : (session.coordinator, tokens)
            return persisted
        }
    }

    private func writeTokens(_ tokens: Tokens) -> Bool {
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        let primary = keychainWrite(key: tokenKey, data: data)
        plog("☁️ Keychain saveTokens sourceID=\(sourceID.prefix(8))… ok=\(primary.safe)")
        let persisted: Bool
        if primary.safe {
            persisted = true
        } else if !primary.targetStored, !usesDeviceOwnedTokenItem {
            // Fallback: try writing as a local-only (non-synchronizable) item.
            // Sandboxed macOS apps without an explicit keychain-access-group
            // can fail on synchronizable adds with errSecMissingEntitlement.
            let okLocal = keychainWriteLocal(key: tokenKey, data: data)
            plog("☁️ Keychain saveTokens FALLBACK local-only sourceID=\(sourceID.prefix(8))… ok=\(okLocal)")
            persisted = okLocal
        } else {
            // The fresh target value is already durable. A cleanup/mirror
            // failure must not trigger the local fallback because that path
            // would delete the newly written synchronizable rotation.
            persisted = false
        }
        return persisted
    }

    @discardableResult
    func deleteTokens() -> Bool {
        sourceState.replace {
            volatileTokens = nil
            return Self.keychainDelete(key: tokenKey)
        }
    }

    func getAccessToken() -> String? {
        getTokens()?.accessToken
    }

    // MARK: - Deduplicated refresh

    /// 刷新触发条件。
    enum RefreshTrigger: Sendable {
        case ifExpired               // proactive: 本地标记过期才刷
        case ifMatches(String)       // reactive(401): 仅当当前 token 仍是被拒的那个才刷
        case force                   // 无条件刷新
    }

    /// 显式换号和删除会替换协调器，旧请求即使晚到也不能把新凭据覆盖掉。
    private func persistRotation(_ tokens: Tokens, for coordinator: CloudTokenSourceState.Coordinator) throws -> Bool {
        try sourceState.access { session in
            guard session.coordinator === coordinator else {
                if case .found(let stored) = readStoredTokens(),
                   stored.accessToken == tokens.accessToken, stored.refreshToken == tokens.refreshToken {
                    return false
                }
                throw CancellationError()
            }
            let saved = writeTokens(tokens)
            volatileTokens = nil
            session.finishRotation(tokens, persisted: saved)
            guard saved else { throw CloudDriveError.tokenPersistenceFailed }
            return true
        }
    }

    func refreshDeduped(
        _ trigger: RefreshTrigger,
        refresh: @Sendable @escaping (Tokens) async throws -> Tokens
    ) async throws -> Tokens {
        try Task.checkCancellation()
        let reuse: Bool
        if case .ifExpired = trigger { reuse = true } else { reuse = false }
        let read = tokenRead(reusing: reuse)
        let coordinator = read.coordinator
        var current = try requireTokens(read.result)
        try Task.checkCancellation()
        // 轮换成功但落盘失败，只补写，不再消费旧的单次令牌。
        if read.pending {
            current = try await coordinator.retryPersistence(of: current) { [self] tokens in
                let rotated = sourceState.access { $0.coordinator === coordinator && $0.pendingRotation != nil }
                if try await persistRotation(tokens, for: coordinator), rotated {
                    await onRefreshedTokensPersisted(sourceID, tokens)
                }
            }
            try Task.checkCancellation()
            try sourceState.checkCurrent(coordinator)
        }
        switch trigger {
        case .ifExpired where !current.isExpired: return current
        case .ifMatches(let rejected) where current.accessToken != rejected: return current
        default: break
        }
        let input = current
        let result = try await coordinator.run(
            operation: { [self] in
                try sourceState.checkCurrent(coordinator)
                if input.isExpired && input.refreshToken?.isEmpty != false {
                    plog("Cloud access expired sourceID=\(sourceID.prefix(8))… hasRefresh=false")
                }
                do {
                    return try await refresh(input)
                } catch CloudDriveError.tokenRefreshFailed(let reason) {
                    if input.refreshToken?.isEmpty != false {
                        plog("Cloud refresh rejected sourceID=\(sourceID.prefix(8))… hasRefresh=false expired=\(input.isExpired)")
                    }
                    if let rotated = await tokensRotatedElsewhere(since: input) {
                        if !rotated.isExpired, rotated.accessToken != input.accessToken { return rotated }
                        try sourceState.checkCurrent(coordinator)
                        return try await refresh(rotated)
                    }
                    try sourceState.checkCurrent(coordinator)
                    guard let adopted = try await adoptSyncedTokens(rejected: input, coordinator: coordinator, refresh: refresh) else {
                        throw CloudDriveError.tokenRefreshFailed(reason)
                    }
                    return adopted
                }
            },
            persist: { [self] refreshed in
                guard try await persistRotation(refreshed, for: coordinator) else { return }
                if refreshed.accessToken != input.accessToken || refreshed.refreshToken != input.refreshToken {
                    await onRefreshedTokensPersisted(sourceID, refreshed)
                }
            }
        )
        try Task.checkCancellation()
        if !sourceState.access({ $0.coordinator === coordinator }) {
            guard let stored = lookupTokens().value, stored.accessToken == result.accessToken,
                  stored.refreshToken == result.refreshToken else { throw CancellationError() }
            return stored
        }
        return result
    }

    /// 同步来的那一对和被拒的不同(见 `CloudTokenSyncedFallbackPolicy`)就改用它:access token 不同直接用,
    /// 只有 refresh_token 不同就拿它再换一次。用上之后告诉平台(电视据此把这个源改回共用的那条链)。
    private func adoptSyncedTokens(
        rejected: Tokens, coordinator: CloudTokenSourceState.Coordinator,
        refresh: @escaping @Sendable (Tokens) async throws -> Tokens
    ) async throws -> Tokens? {
        guard let synced = await syncedTokensProvider(sourceID) else { return nil }
        try sourceState.checkCurrent(coordinator)
        let action = CloudTokenSyncedFallbackPolicy.action(
            rejectedAccessToken: rejected.accessToken,
            rejectedRefreshToken: rejected.refreshToken,
            syncedAccessToken: synced.accessToken,
            syncedRefreshToken: synced.refreshToken
        )
        let candidate = Tokens(
            accessToken: synced.accessToken ?? "",
            refreshToken: synced.refreshToken,
            expiresAt: nil,
            tokenType: rejected.tokenType,
            extra: rejected.extra
        )
        let adopted: Tokens
        switch action {
        case .none: return nil
        case .adopt: adopted = candidate
        case .refresh: adopted = try await refresh(candidate)
        }
        try sourceState.checkCurrent(coordinator)
        plog("☁️ Cloud refresh token rejected; adopted synced tokens sourceID=\(sourceID.prefix(8))… refreshed=\(action == .refresh)")
        await Self.syncedTokensAdopted(sourceID: sourceID)
        return adopted
    }

    /// 绕过内存里待写的那份,直接读钥匙串:refresh_token 和这次拿去刷新的不一样,说明别的设备
    /// (或这台设备的另一条路径)已经刷新过,返回那一对;一样或读不到时返回 nil。
    private func tokensRotatedElsewhere(since input: Tokens) -> Tokens? {
        guard case .found(let data) = keychainRead(key: tokenKey),
              let stored = try? JSONDecoder().decode(Tokens.self, from: data),
              let storedRefresh = stored.refreshToken, !storedRefresh.isEmpty,
              storedRefresh != input.refreshToken else { return nil }
        plog("Cloud refresh token was rotated elsewhere; adopting stored tokens sourceID=\(sourceID.prefix(8))…")
        return stored
    }

    // MARK: - App Credentials (user-provided client_id/secret)

    struct AppCredentials: Codable, Sendable {
        var clientId: String
        var clientSecret: String?
    }

    struct AliyunAuthorization: Sendable {
        let sourceID: String
        let input: AliyunRefreshRequest
        let credentials: AppCredentials
        private(set) var tokens: Tokens

        /// 独立播放解析器从凭据读取 drive_id，不能沿用上一个账号的盘。
        func resolvingDrive(session: URLSession = .shared) async throws -> Self {
            guard tokens.extra?["drive_id"] == nil else { return self }
            let helper = CloudDriveHelper(sourceID: sourceID)
            let (data, response) = try await helper.makeAuthorizedRequest(
                url: URL(string: "https://openapi.alipan.com/adrive/v1.0/user/getDriveInfo")!,
                method: "POST", body: Data("{}".utf8), contentType: "application/json",
                accessToken: tokens.accessToken, session: session
            )
            var grant = self
            grant.tokens.extra = ["drive_id": try AliyunDriveSource.driveID(data: data, response: response)]
            return grant
        }
    }

    /// 手填的令牌是一次性的。保存失败时只重试写入，不重复消耗它。
    func authorizeAliyun(
        _ input: AliyunRefreshRequest, pending: AliyunAuthorization?, session: URLSession = .shared
    ) async throws -> AliyunAuthorization {
        if let pending, pending.sourceID == sourceID, pending.input == input { return pending }
        let existing = try readableAppCredentials()
        let secret = input.clientSecret ?? (existing?.clientId == input.clientID ? existing?.clientSecret : nil)
        guard let request = AliyunRefreshRequest(
            clientID: input.clientID, clientSecret: secret, refreshToken: input.refreshToken
        ) else { throw CloudDriveError.notAuthenticated }
        try Task.checkCancellation()
        let tokens = try await CloudDriveHelper(sourceID: sourceID).exchangeAliyunToken(request, session: session)
        return AliyunAuthorization(sourceID: sourceID, input: input,
            credentials: .init(clientId: request.clientID, clientSecret: request.clientSecret), tokens: tokens)
    }

    private func readableAppCredentials() throws -> AppCredentials? {
        switch lookupAppCredentials() {
        case .found(let credentials): return credentials
        case .notFound: return nil
        case .temporarilyUnavailable(let status): throw CloudDriveError.credentialTemporarilyUnavailable(status)
        case .failed(let status): throw CloudDriveError.credentialReadFailed(status)
        }
    }

    func saveAliyunAuthorization(_ grant: AliyunAuthorization) throws {
        guard grant.sourceID == sourceID, grant.tokens.extra?["drive_id"]?.isEmpty == false else {
            throw CloudDriveError.notAuthenticated
        }
        let old = try readableAppCredentials()
        let changed = old?.clientId != grant.credentials.clientId || old?.clientSecret != grant.credentials.clientSecret
        let owned = CloudCredentialOwnership.ownsChain(sourceID: sourceID)
        func restoreClient() {
            guard changed else { return }
            if let old { saveAppCredentials(old) } else { deleteAppCredentials() }
        }
        if changed, !saveAppCredentials(grant.credentials) {
            restoreClient()
            throw CloudDriveError.tokenPersistenceFailed
        }
        CloudCredentialOwnership.setOwnsChain(true, sourceID: sourceID)
        guard saveTokens(grant.tokens) else {
            // 写入新令牌后清理旧钥匙串项失败也会返回 false，回读确认后才能回滚客户端。
            volatileTokens = nil
            switch lookupTokens() {
            case .found(let stored) where stored.refreshToken == grant.tokens.refreshToken:
                break
            case .notFound, .found:
                CloudCredentialOwnership.setOwnsChain(owned, sourceID: sourceID)
                restoreClient()
            case .temporarilyUnavailable, .failed:
                break
            }
            throw CloudDriveError.tokenPersistenceFailed
        }
    }

    func lookupAppCredentials() -> LookupResult<AppCredentials> {
        switch keychainRead(key: appCredentialsKey) {
        case .found(let data):
            guard let credentials = try? JSONDecoder().decode(AppCredentials.self, from: data) else {
                plog("⛔ Keychain app credential decode failed sourceID=\(sourceID.prefix(8))…")
                return .failed(errSecDecode)
            }
            return .found(credentials)
        case .notFound:
            return .notFound
        case .temporarilyUnavailable(let status):
            plog("⏳ Keychain app credentials temporarily unavailable sourceID=\(sourceID.prefix(8))… status=\(status)")
            return .temporarilyUnavailable(status)
        case .failed(let status):
            plog("⛔ Keychain app credential read failed sourceID=\(sourceID.prefix(8))… status=\(status)")
            return .failed(status)
        }
    }

    func getAppCredentials() -> AppCredentials? {
        lookupAppCredentials().value
    }

    func requireAppCredentials() throws -> AppCredentials {
        switch lookupAppCredentials() {
        case .found(let credentials): return credentials
        case .notFound: throw CloudDriveError.notAuthenticated
        case .temporarilyUnavailable(let status):
            throw CloudDriveError.credentialTemporarilyUnavailable(status)
        case .failed(let status):
            throw CloudDriveError.credentialReadFailed(status)
        }
    }

    @discardableResult
    func saveAppCredentials(_ creds: AppCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(creds) else { return false }
        defer { sourceState.access { $0.invalidateRead() } }
        let primary = keychainWrite(key: appCredentialsKey, data: data)
        if primary.safe { return true }
        guard !primary.targetStored else { return false }
        // 与 saveTokens 一致:沙盒 macOS 在没开 iCloud Keychain 时
        // synchronizable 写会 errSecMissingEntitlement,回退本地。
        return keychainWriteLocal(key: appCredentialsKey, data: data)
    }

    @discardableResult
    func deleteAppCredentials() -> Bool {
        defer { sourceState.access { $0.invalidateRead() } }
        return Self.keychainDelete(key: appCredentialsKey)
    }

    enum AppCredentialsEditOutcome: Sendable, Equatable {
        case unchanged
        case saved
        case failed
    }

    /// 编辑自定义 OAuth 凭据时的安全落盘：同 `client_id` 留空密钥时保留原 Keychain 项，
    /// 钥匙串临时不可读时中止而不静默清空。
    func applyEditedAppCredentials(
        isEditing: Bool,
        enteredClientID: String,
        enteredClientSecret: String,
        willChange: @MainActor @Sendable () throws -> Void,
        didChange: @MainActor @Sendable () throws -> Void,
        markUncertain: @MainActor @Sendable () -> Void
    ) async -> AppCredentialsEditOutcome {
        let existing: CloudAppCredentialsEditPolicy.ExistingCredentials
        if CloudAppCredentialsEditPolicy.needsExistingLookup(
            isEditing: isEditing,
            enteredClientID: enteredClientID,
            enteredClientSecret: enteredClientSecret
        ) {
            switch lookupAppCredentials() {
            case .found(let creds): existing = .found(clientID: creds.clientId, clientSecret: creds.clientSecret)
            case .notFound: existing = .notFound
            case .temporarilyUnavailable, .failed: existing = .unavailable
            }
        } else {
            existing = .notFound
        }

        let resolution = CloudAppCredentialsEditPolicy.resolve(
            isEditing: isEditing,
            enteredClientID: enteredClientID,
            enteredClientSecret: enteredClientSecret,
            existing: existing
        )
        switch resolution {
        case .keepExisting:
            return .unchanged
        case .abortUnavailable:
            return .failed
        case .save(let clientID, let clientSecret):
            do { try await willChange() } catch { return .failed }
            guard saveAppCredentials(.init(clientId: clientID, clientSecret: clientSecret)) else {
                await markUncertain()
                return .failed
            }
            do { try await didChange() } catch {
                await markUncertain()
                return .failed
            }
            return .saved
        case .delete:
            do { try await willChange() } catch { return .failed }
            guard deleteAppCredentials() else {
                await markUncertain()
                return .failed
            }
            do { try await didChange() } catch {
                await markUncertain()
                return .failed
            }
            return .saved
        }
    }

    /// Used by source tombstone pruning, where deletion must finish before the
    /// row is removed so a Keychain failure still has a retry target.
    nonisolated static func deleteStoredCredentials(for sourceID: String) -> Bool {
        CloudTokenSourceState.shared(for: sourceID).replace {
            let tokensDeleted = keychainDelete(key: CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID))
            let appDeleted = keychainDelete(key: CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: sourceID))
            return tokensDeleted && appDeleted
        }
    }

    /// 只删本机(非同步)那一份令牌和 client 凭据,可同步项不动。电视在「最近删除」里清除一个别的设备上
    /// 还在用的源时用它:开着 iCloud 钥匙串的设备上删可同步项会连别的设备那份一起删。
    nonisolated static func deleteDeviceLocalCredentials(for sourceID: String) -> Bool {
        CloudTokenSourceState.shared(for: sourceID).replace { deleteLocalItems(for: sourceID) }
    }

    private nonisolated static func deleteLocalItems(for sourceID: String) -> Bool {
        [
            CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID),
            CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: sourceID),
        ].allSatisfy { key in
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: key,
                kSecAttrService as String: Self.serviceName,
            ]
            if Self.supportsSynchronizableKeychainAttributes {
                query[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
            }
            let status = CredentialKeychain.delete(query)
            return status == errSecSuccess || status == errSecItemNotFound
        }
    }

    // MARK: - Keychain helpers

    /// 这台电视自己登录的那条令牌链(`CloudCredentialOwnership`)只放在本机(非同步)项里:读只看它,
    /// 写只写它,可同步项原样不动。client 凭据不是轮换链,照常读写。
    private var usesDeviceOwnedTokenItem: Bool {
        Self.supportsSynchronizableKeychainAttributes && CloudCredentialOwnership.ownsChain(sourceID: sourceID)
    }

    private func keychainRead(key: String) -> LookupResult<Data> {
        guard Self.supportsSynchronizableKeychainAttributes else {
            return keychainRead(key: key, synchronizable: false)
        }
        if key == tokenKey, usesDeviceOwnedTokenItem {
            return keychainRead(key: key, synchronizable: false)
        }

        let preferredSynchronizable = CloudSyncChannel.usesSynchronizableKeychain()
        let preferred: LookupResult<Data>
        #if os(macOS)
        if preferredSynchronizable {
            switch Self.readKeychainRecord(key: key, synchronizable: true) {
            case .found(let sync):
                if MacCredentialKeychain.shared.localTokenIsNewer(account: key, than: sync.modifiedAt) {
                    let local = Self.readKeychainRecord(key: key, synchronizable: false)
                    switch local {
                    case .found(let record) where CloudCredentialVariantPolicy.shouldReplaceSynchronizableValue(
                        localModifiedAt: record.modifiedAt, synchronizableModifiedAt: sync.modifiedAt
                    ): return .found(record.data)
                    case .temporarilyUnavailable(let status): return .temporarilyUnavailable(status)
                    case .failed(let status): return .failed(status)
                    default: break
                    }
                }
                return .found(sync.data)
            case .notFound: preferred = .notFound
            case .temporarilyUnavailable(let status): preferred = .temporarilyUnavailable(status)
            case .failed(let status): preferred = .failed(status)
            }
        } else {
            preferred = keychainRead(key: key, synchronizable: false)
        }
        #else
        preferred = keychainRead(key: key, synchronizable: preferredSynchronizable)
        #endif
        switch preferred {
        case .found:
            return preferred
        case .temporarilyUnavailable:
            // A fallback variant may be an obsolete refresh token left behind
            // by a failed cleanup. Do not use it while the authoritative
            // variant is merely locked/unavailable.
            return preferred
        case .failed(let status)
            where status != errSecMissingEntitlement || !preferredSynchronizable:
            return preferred
        case .failed, .notFound:
            break
        }

        return keychainRead(key: key, synchronizable: !preferredSynchronizable)
    }

    private func keychainRead(key: String, synchronizable: Bool) -> LookupResult<Data> {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: Self.serviceName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if Self.supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = synchronizable
                ? kCFBooleanTrue as Any
                : kCFBooleanFalse as Any
        }
        var result: AnyObject?
        let status = CredentialKeychain.copy(query, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failed(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        case errSecInteractionNotAllowed, errSecNotAvailable:
            return .temporarilyUnavailable(status)
        default:
            return .failed(status)
        }
    }

    private struct KeychainWriteOutcome {
        let targetStored: Bool
        let safe: Bool
    }

    private func keychainWrite(key: String, data: Data) -> KeychainWriteOutcome {
        if key == tokenKey, usesDeviceOwnedTokenItem {
            // 不删也不改可同步项:在开着 iCloud 钥匙串的设备上删它会连别的设备那份一起删。
            let stored = Self.upsertKeychainItem(key: key, data: data, synchronizable: false)
            return KeychainWriteOutcome(targetStored: stored, safe: stored)
        }
        let synchronizable = CloudSyncChannel.usesSynchronizableKeychain()
            && Self.supportsSynchronizableKeychainAttributes
        let success = Self.upsertKeychainItem(key: key, data: data, synchronizable: synchronizable)
        guard success else {
            return KeychainWriteOutcome(targetStored: false, safe: false)
        }
        guard Self.supportsSynchronizableKeychainAttributes else {
            return KeychainWriteOutcome(targetStored: true, safe: true)
        }
        return KeychainWriteOutcome(
            targetStored: true,
            safe: Self.removeOrMirrorObsoleteItem(
                key: key,
                synchronizable: !synchronizable,
                targetData: data
            )
        )
    }

    @discardableResult
    private func keychainWriteLocal(key: String, data: Data) -> Bool {
        let success = Self.upsertKeychainItem(key: key, data: data, synchronizable: false)
        guard success else { return false }
        guard Self.supportsSynchronizableKeychainAttributes else { return true }
        return Self.removeOrMirrorObsoleteItem(
            key: key,
            synchronizable: true,
            targetData: data
        )
    }

    @discardableResult
    private nonisolated static func keychainDelete(key: String) -> Bool {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: Self.serviceName,
        ]
        if Self.supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        let status = CredentialKeychain.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            plog("⚠️ Cloud credential delete failed key=\(key.prefix(24))… status=\(status)")
            return false
        }
        return true
    }

    /// Re-write any pre-iCloud (non-synchronizable) cloud-token entries as synchronizable.
    /// Idempotent — safe to call on every launch.
    nonisolated static func migrateLegacyEntriesToICloud() {
        #if targetEnvironment(simulator)
        return
        #else
        var copyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        #if os(macOS)
        copyQuery.removeValue(forKey: kSecReturnData as String)
        #endif
        var result: AnyObject?
        let status = CredentialKeychain.copy(copyQuery, &result)
        guard status == errSecSuccess else { return }
        let items: [[String: Any]]
        if let matches = result as? [[String: Any]] {
            items = matches
        } else if let match = result as? [String: Any] {
            items = [match]
        } else {
            return
        }

        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            defer {
                let tokenPrefix = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: "")
                if account.hasPrefix(tokenPrefix) {
                    let sourceID = String(account.dropFirst(tokenPrefix.count))
                    CloudTokenSourceState.shared(for: sourceID).access { $0.invalidateRead() }
                }
            }
            #if os(macOS)
            let prefix = ["cloud_tokens_", "cloud_creds_"].first(where: account.hasPrefix)
            guard let prefix, !SourceCloudSyncOptOutRegistry.isOptedOut(account: String(account.dropFirst(prefix.count))),
                  let data = MacCredentialKeychain.shared.localDataForMigration(service: serviceName, account: account) else { continue }
            let localModifiedAt = MacCredentialKeychain.originalTokenDate(item) ?? item[kSecAttrModificationDate as String] as? Date
            #else
            guard let data = item[kSecValueData as String] as? Data else { continue }
            let localModifiedAt = item[kSecAttrModificationDate as String] as? Date
            #endif
            let synchronizable = readKeychainRecord(key: account, synchronizable: true)
            let targetData: Data

            switch synchronizable {
            case .found(let record):
                if record.data == data {
                    targetData = record.data
                } else if CloudCredentialVariantPolicy.shouldReplaceSynchronizableValue(
                    localModifiedAt: localModifiedAt,
                    synchronizableModifiedAt: record.modifiedAt
                ) {
                    guard upsertKeychainItem(key: account, data: data, synchronizable: true),
                          keychainItemMatches(key: account, data: data, synchronizable: true) else {
                        plog("⚠️ Cloud token migration retained local item after sync write failure key=\(account.prefix(24))…")
                        continue
                    }
                    targetData = data
                } else {
                    // The synchronizable item is newer (or the ordering is
                    // ambiguous), so the legacy/local copy must never replace
                    // a rotated refresh token.
                    targetData = record.data
                }
            case .notFound:
                guard upsertKeychainItem(key: account, data: data, synchronizable: true),
                      keychainItemMatches(key: account, data: data, synchronizable: true) else {
                    plog("⚠️ Cloud token migration retained local item after sync write failure key=\(account.prefix(24))…")
                    continue
                }
                targetData = data
            case .temporarilyUnavailable(let status), .failed(let status):
                plog("⚠️ Cloud token migration deferred while sync item is unavailable key=\(account.prefix(24))… status=\(status)")
                continue
            }

            guard removeOrMirrorObsoleteItem(
                key: account,
                synchronizable: false,
                targetData: targetData
            ) else {
                plog("⚠️ Cloud token migration could not reconcile local item key=\(account.prefix(24))…")
                continue
            }
        }
        #endif
    }

    @discardableResult
    private nonisolated static func upsertKeychainItem(
        key: String,
        data: Data,
        synchronizable: Bool
    ) -> Bool {
        var lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: serviceName,
        ]
        if supportsSynchronizableKeychainAttributes {
            lookup[kSecAttrSynchronizable as String] = synchronizable
                ? kCFBooleanTrue as Any
                : kCFBooleanFalse as Any
        }
        var updates: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        #if os(macOS)
        updates[kSecAttrGeneric as String] = Data("primuse.cloud-token".utf8)
        #endif
        let updateStatus = CredentialKeychain.update(lookup, updates)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else {
            plog("⚠️ Cloud token update failed key=\(key.prefix(24))… sync=\(synchronizable) status=\(updateStatus)")
            return false
        }

        let add = lookup.merging(updates) { _, new in new }
        let addStatus = CredentialKeychain.add(add)
        if addStatus == errSecSuccess { return true }
        plog("⚠️ Cloud token add failed key=\(key.prefix(24))… sync=\(synchronizable) status=\(addStatus)")
        return false
    }

    private struct KeychainRecord: Sendable {
        let data: Data
        let modifiedAt: Date?
    }

    private nonisolated static func readKeychainRecord(
        key: String,
        synchronizable: Bool
    ) -> LookupResult<KeychainRecord> {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: serviceName,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = synchronizable
                ? kCFBooleanTrue as Any
                : kCFBooleanFalse as Any
        }
        var result: AnyObject?
        let status = CredentialKeychain.copy(query, &result)
        switch status {
        case errSecSuccess:
            guard let item = result as? [String: Any],
                  let data = item[kSecValueData as String] as? Data else {
                return .failed(errSecDecode)
            }
            var modifiedAt = item[kSecAttrModificationDate as String] as? Date
            #if os(macOS)
            if !synchronizable { modifiedAt = MacCredentialKeychain.originalTokenDate(item) ?? modifiedAt }
            #endif
            return .found(KeychainRecord(data: data, modifiedAt: modifiedAt))
        case errSecItemNotFound:
            return .notFound
        case errSecInteractionNotAllowed, errSecNotAvailable:
            return .temporarilyUnavailable(status)
        default:
            return .failed(status)
        }
    }

    private nonisolated static func keychainItemMatches(
        key: String,
        data: Data,
        synchronizable: Bool
    ) -> Bool {
        guard case .found(let record) = readKeychainRecord(
            key: key,
            synchronizable: synchronizable
        ) else {
            return false
        }
        return record.data == data
    }

    private nonisolated static func removeOrMirrorObsoleteItem(
        key: String,
        synchronizable: Bool,
        targetData: Data
    ) -> Bool {
        let deleteStatus = deleteKeychainItem(key: key, synchronizable: synchronizable)
        let removed = deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound
        // A synchronizable item cannot override the local fallback while the
        // process lacks its entitlement. If that entitlement later becomes
        // available, launch migration reconciles both variants by modification
        // date before connectors read credentials.
        let inaccessible = synchronizable && deleteStatus == errSecMissingEntitlement
        var mirrored = false

        if !removed && !inaccessible {
            plog("⚠️ Cloud token obsolete-variant cleanup failed key=\(key.prefix(24))… sync=\(synchronizable) status=\(deleteStatus)")
            mirrored = upsertKeychainItem(
                key: key,
                data: targetData,
                synchronizable: synchronizable
            ) && keychainItemMatches(
                key: key,
                data: targetData,
                synchronizable: synchronizable
            )
            if !mirrored {
                plog("⚠️ Cloud token obsolete-variant mirror failed key=\(key.prefix(24))… sync=\(synchronizable)")
            }
        }

        return CloudCredentialVariantPolicy.isWriteSafe(
            targetStored: true,
            obsoleteVariantRemoved: removed,
            obsoleteVariantMatchesTarget: mirrored,
            obsoleteVariantCannotOverrideTarget: inaccessible
        )
    }

    @discardableResult
    private nonisolated static func deleteKeychainItem(
        key: String,
        synchronizable: Bool
    ) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: serviceName,
        ]
        if supportsSynchronizableKeychainAttributes {
            query[kSecAttrSynchronizable as String] = synchronizable
                ? kCFBooleanTrue as Any
                : kCFBooleanFalse as Any
        }
        return CredentialKeychain.delete(query)
    }

    private nonisolated static var supportsSynchronizableKeychainAttributes: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }
}
