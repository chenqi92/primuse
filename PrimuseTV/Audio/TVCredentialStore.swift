#if os(tvOS)
import Foundation
import PrimuseKit
import Security

/// tvOS 凭据读取。
///
/// Phase 1:用户名取自同步过来的 `MusicSource.username`,密码从**可同步 iCloud 钥匙串**
/// 按 sourceID 读取(与 iOS `KeychainService` 同一 service + account 约定;同一 Apple ID
/// 且开启 iCloud 钥匙串时,手机写入的密码会同步到 TV)。
///
/// 链式设计:钥匙串 →(Phase 2)CloudKit 加密凭据包 →(Phase 2)设备配对缓存。
/// Phase 1 只接第一环;后续环加入时本方法签名不变。
enum TVCredentialStore {
    /// 与 iOS/macOS `CloudTokenManager.Tokens` 保持同一 Codable 结构和
    /// Keychain namespace，使同一 App ID 下的 iCloud Keychain 能直接漫游 OAuth 凭据。
    private struct OAuthTokens: Codable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var tokenType: String?
        var extra: [String: String]?
    }

    private struct OAuthAppCredentials: Codable, Equatable {
        var clientId: String
        var clientSecret: String?
    }

    private enum KeychainDataLookup {
        case found(Data)
        case notFound
        case temporarilyUnavailable
        case failed(OSStatus)
    }

    private static let cloudCredentialService = "com.welape.primuse.cloud"

    /// 凭据来源链:① 用户在 **TV 本地手动输入** 的凭据(最高优先,跨设备 session 不通用时
    /// 直接在 TV 登录)② 经 CloudKit 加密同步下来的凭据包 ③ 可同步 iCloud 钥匙串(兜底)。
    /// 网盘源在这台电视上登录过(`CloudCredentialOwnership`)时,本机钥匙串里那条自有链的 OAuth 字段
    /// 盖过凭据包;`ignoringDeviceChain` 只看共用的那条,自有链被拒后拿它重试。
    /// 中继类型还会附上 iPhone 中继端点(放 extra,供 RelayStreamResolver 拼 URL)。
    static func credential(
        for source: MusicSource,
        bundle: CredentialBundle?,
        password: String? = nil,
        fnConnectAccessCode: String? = nil,
        ignoringDeviceChain: Bool = false
    ) -> SourceCredential {
        var cred: SourceCredential
        let local = loadLocalCredential(sourceID: source.id)
        let entry = bundle?.entries[source.id]
        if source.authType == .none {
            // 显式访客模式优先级最高：即便 TV 本地、凭据包或同步钥匙串里还留有
            // 旧密码，也不能把它重新附加到匿名 SMB/WebDAV/FTP 请求上。
            cred = SourceCredential()
        } else if source.type == .fnMusic {
            // A username-only bundle entry must not hide a password available
            // from the synchronized Keychain. Merge fields independently.
            cred = entry?.toCredential(defaultUsername: source.username)
                ?? SourceCredential(username: source.username)
            if let local, !local.password.isEmpty {
                cred.username = local.username.isEmpty ? source.username : local.username
                cred.password = local.password
            } else if let bundledPassword = entry?.password, !bundledPassword.isEmpty {
                cred.username = source.username ?? entry?.username
                cred.password = bundledPassword
            } else {
                cred.username = source.username ?? entry?.username
                cred.password = keychainPassword(account: source.id)
            }
        } else if let local, !local.password.isEmpty {
            // 本地输入优先:用户在 TV 上为该源亲手登录过,胜过同步过来的(可能不通用的)凭据。
            cred = SourceCredential(username: local.username.isEmpty ? source.username : local.username,
                                    password: local.password)
        } else if let entry, !entry.isEmpty {
            cred = entry.toCredential(defaultUsername: source.username)
        } else {
            cred = SourceCredential(username: source.username, password: keychainPassword(account: source.id))
        }
        if source.type.requiresOAuth {
            let ownsChain = !ignoringDeviceChain && CloudCredentialOwnership.ownsChain(sourceID: source.id)
            let tokens: TokenVariant = ownsChain ? .deviceOnly : (ignoringDeviceChain ? .synchronizableOnly : .preferSynchronizable)
            if let oauth = oauthCredentialFromKeychain(sourceID: source.id, tokens: tokens) {
                cred = CloudCredentialOwnershipPolicy.overlaying(keychain: oauth, onto: cred, ownsChain: ownsChain)
            }
        }
        if source.authType == .password, let username = source.username, !username.isEmpty {
            cred.username = username
        }
        if source.authType != .none, let password, !password.isEmpty {
            cred.password = password
            if source.authType == .apiKey { cred.token = password }
        }
        if source.type == .fnMusic, source.authType != .none {
            let accessCode = [
                fnConnectAccessCode,
                local?.accessCode,
                cred.extra[FnMusicAPIProtocol.fnConnectAccessCodeCredentialKey],
            ].compactMap { $0 }.first { !$0.isEmpty }
                ?? keychainPassword(
                    account: FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: source.id)
                )
            if let accessCode, !accessCode.isEmpty {
                cred.extra[FnMusicAPIProtocol.fnConnectAccessCodeCredentialKey] = accessCode
            }
        }
        if source.type != .fnMusic, source.type.usesHTTPTransport {
            installGatewaySessionStoreIfNeeded()
            if cred.extra[FnConnectGatewayProtocol.credentialExtraKey] == nil {
                let encodedGateway: String? = {
                    if let binding = source.fnConnectGateway {
                        switch binding.scope {
                        case .dedicated:
                            if let dedicated = keychainPassword(
                                account: FnConnectGatewayProtocol.sourceCredentialAccount(sourceID: source.id)
                            ) {
                                return dedicated
                            }
                        case .shared:
                            if let shared = keychainPassword(
                                account: FnConnectGatewayProtocol.sharedCredentialAccount(fnID: binding.fnID)
                            ) {
                                return shared
                            }
                        }
                    }
                    if let fnID = source.fnConnectGateway?.fnID ?? source.fnConnectGatewayAddresses.first?.fnID {
                        return keychainPassword(
                            account: FnConnectGatewayProtocol.sharedCredentialAccount(fnID: fnID)
                        )
                    }
                    return nil
                }()
                if let encodedGateway, !encodedGateway.isEmpty {
                    cred.extra[FnConnectGatewayProtocol.credentialExtraKey] = encodedGateway
                }
            }
        }
        registerCustomHeaders(for: source, entry: entry, credential: &cred)
        if let relay = bundle?.relay, RelayStreamResolver.relayTypes.contains(source.type) {
            cred.extra["relay_host"] = relay.host
            cred.extra["relay_port"] = String(relay.port)
            cred.extra["relay_token"] = relay.token
        }
        return cred
    }

    /// 自定义请求头(Cloudflare Access 之类)随凭据包或可同步钥匙串来到电视。凭据包里有这个
    /// 源的条目时以它为准(条目里没有这一项就是手机上删掉了),没有条目才回退钥匙串。
    /// 每次读凭据都重新登记进进程内注册表:构建连接器、解析播放地址都先走这里,
    /// 头先登记、后发请求;没有头就注销,删除也能传到电视。
    private static func registerCustomHeaders(
        for source: MusicSource,
        entry: CredentialEntry?,
        credential cred: inout SourceCredential
    ) {
        guard SourceCustomHeaders.isSupported(for: source.type) else { return }
        let key = SourceCustomHeaders.credentialExtraKey
        let json: String?
        if let entry, !entry.isEmpty {
            json = entry.extra[key]
        } else {
            json = keychainPassword(account: SourceCustomHeaders.keychainAccount(sourceID: source.id))
        }
        if let json, !json.isEmpty { cred.extra[key] = json } else { cred.extra[key] = nil }
        SourceCustomHeaders.register(source: source, headers: SourceCustomHeaders.decode(json))
    }

    /// 是否已有 CloudTokenManager 格式的 OAuth 凭据。成功刷新后优先更新同一条
    /// synchronizable 记录；若当前设备持有局域网直传的本机 OAuth 项（可能来自另一 Apple ID），
    /// 返回 false 避免把刷新后的令牌提升进当前 Apple ID 的 iCloud 钥匙串。
    static func hasSynchronizableOAuthCredential(sourceID: String) -> Bool {
        let account = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
        if CloudTokenManager.isTransferredLocalItem(key: account) { return false }
        guard case .found(let data) = lookupCloudKeychain(
            account: account,
            synchronizable: true
        ),
        let tokens = try? JSONDecoder().decode(OAuthTokens.self, from: data) else {
            return false
        }
        return !tokens.accessToken.isEmpty || tokens.refreshToken?.isEmpty == false
    }

    @discardableResult
    static func saveOAuthRefresh(
        sourceID: String,
        refresh: CloudCredentialRefresh,
        synchronizable: Bool,
        transferred: Bool = false,
        allowReplacingTransferredLocal: Bool = false
    ) -> Bool {
        let accessToken = refresh.credential.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingRefresh = refresh.credential.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasIncomingRefresh = incomingRefresh?.isEmpty == false
        guard !accessToken.isEmpty || hasIncomingRefresh else { return false }
        let account = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
        let keepTransferredLocal = transferred
            || (CloudTokenManager.isTransferredLocalItem(key: account) && !allowReplacingTransferredLocal)
        // 刷新换来的一对跟着原来那份走,和扫描那边同一个规则;凭据包带来的(allowReplacing…)由调用方定。
        let staysLocal = keepTransferredLocal || (!allowReplacingTransferredLocal
            && CloudTokenManager.writesOnlyLocalItem(key: account, sourceID: sourceID, renewing: true))
        let effectiveSynchronizable = synchronizable && !staysLocal
        // 写同步项时只从同步项补字段，写本机项时只从本机项补字段，绝不把另一 Apple ID
        // 的局域网直传本机项合并进可同步 iCloud 钥匙串。
        let existing: OAuthTokens? = {
            guard case .found(let data) = lookupCloudKeychain(
                account: account,
                synchronizable: effectiveSynchronizable
            ) else { return nil }
            return try? JSONDecoder().decode(OAuthTokens.self, from: data)
        }()
        var extra = existing?.extra ?? [:]
        for (key, value) in refresh.credential.extra where !value.isEmpty {
            extra[key] = value
        }
        let sameTokenPair = existing?.accessToken == accessToken
            && (!hasIncomingRefresh || existing?.refreshToken == incomingRefresh)
        let tokens = OAuthTokens(
            accessToken: accessToken,
            refreshToken: hasIncomingRefresh ? incomingRefresh : existing?.refreshToken,
            expiresAt: refresh.expiresAt ?? (sameTokenPair ? existing?.expiresAt : nil),
            tokenType: refresh.tokenType ?? (sameTokenPair ? existing?.tokenType : nil),
            extra: extra.isEmpty ? nil : extra
        )
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        if effectiveSynchronizable,
           upsertCloudKeychain(data: data, account: account, synchronizable: true) {
            // 同步项写入成功后移除过期本地副本，避免下次读到旧值。
            deleteCloudKeychain(account: account, synchronizable: false)
            return true
        }
        return upsertCloudKeychain(
            data: data,
            account: account,
            synchronizable: false,
            marker: keepTransferredLocal ? KeychainService.transferredSecretMarker : nil
        )
    }

    /// 扫码直传或云端凭据包带回某个源的新 OAuth 令牌与自定义 OAuth client 后,同步写进 `CloudTokenManager`
    /// 共用的钥匙串项,使 115 / 个人客户端 Google Drive 等连接器与播放解析器立刻拿到最新凭据。
    @discardableResult
    static func syncIncomingOAuthCredential(
        sourceID: String,
        sourceType: MusicSourceType? = nil,
        entry: CredentialEntry,
        synchronizable: Bool,
        transferred: Bool = false
    ) -> Bool {
        let token = entry.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let refreshToken = entry.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var savedAny = false
        if transferred, synchronizableItemHolds(token: token, refreshToken: refreshToken, sourceID: sourceID) {
            // 手机和电视用的是同一个 Apple ID,iCloud 钥匙串里就是这份登录。再存一份只留在电视上的,
            // 两边各刷新各的,先刷新的那边会让另一边的刷新令牌作废。
            savedAny = deleteCloudKeychain(
                account: CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID),
                synchronizable: false
            )
        } else if !token.isEmpty || !refreshToken.isEmpty {
            let credential = SourceCredential(
                token: token.isEmpty ? nil : token,
                refreshToken: refreshToken.isEmpty ? nil : refreshToken,
                extra: entry.extra
            )
            savedAny = saveOAuthRefresh(
                sourceID: sourceID,
                refresh: CloudCredentialRefresh(credential: credential, expiresAt: nil, tokenType: nil),
                synchronizable: synchronizable,
                transferred: transferred,
                allowReplacingTransferredLocal: !transferred
            )
        }
        if syncIncomingOAuthAppCredentials(
            sourceID: sourceID,
            sourceType: sourceType,
            entry: entry,
            synchronizable: synchronizable,
            transferred: transferred
        ) {
            savedAny = true
        }
        return savedAny
    }

    /// iCloud 钥匙串里已经是同一份登录:刷新令牌相同;两边都没有刷新令牌时看访问令牌。
    private static func synchronizableItemHolds(token: String, refreshToken: String, sourceID: String) -> Bool {
        guard !token.isEmpty || !refreshToken.isEmpty,
              case .found(let data) = lookupCloudKeychain(
                account: CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID),
                synchronizable: true
              ),
              let stored = try? JSONDecoder().decode(OAuthTokens.self, from: data) else { return false }
        let storedRefreshToken = stored.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return refreshToken.isEmpty && storedRefreshToken.isEmpty
            ? stored.accessToken == token
            : storedRefreshToken == refreshToken
    }

    @discardableResult
    private static func syncIncomingOAuthAppCredentials(
        sourceID: String,
        sourceType: MusicSourceType?,
        entry: CredentialEntry,
        synchronizable: Bool,
        transferred: Bool = false
    ) -> Bool {
        let incomingClientID = entry.clientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingSecret = entry.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
        let credentials: OAuthAppCredentials?
        if !incomingClientID.isEmpty {
            credentials = OAuthAppCredentials(
                clientId: incomingClientID,
                clientSecret: incomingSecret?.isEmpty == false ? incomingSecret : nil
            )
        } else if sourceType == .googleDrive,
                  let builtIn = BuiltInCloudCredentials.credentials(for: .googleDrive) {
            credentials = OAuthAppCredentials(
                clientId: builtIn.clientId,
                clientSecret: builtIn.clientSecret
            )
        } else {
            credentials = nil
        }
        guard let credentials,
              let data = try? JSONEncoder().encode(credentials) else { return false }
        let account = CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: sourceID)
        if transferred,
           case .found(let stored) = lookupCloudKeychain(account: account, synchronizable: true),
           let shared = try? JSONDecoder().decode(OAuthAppCredentials.self, from: stored),
           shared == credentials {
            return deleteCloudKeychain(account: account, synchronizable: false)
        }
        let effectiveSynchronizable = synchronizable && !transferred
        if effectiveSynchronizable,
           upsertCloudKeychain(data: data, account: account, synchronizable: true) {
            deleteCloudKeychain(account: account, synchronizable: false)
            return true
        }
        return upsertCloudKeychain(
            data: data,
            account: account,
            synchronizable: false,
            marker: transferred ? KeychainService.transferredSecretMarker : nil
        )
    }

    /// 读哪一份令牌:自有链只看本机项,重试共用链时只看可同步项,平时可同步项优先。
    private enum TokenVariant {
        case preferSynchronizable
        case deviceOnly
        case synchronizableOnly
    }

    private static func oauthCredentialFromKeychain(
        sourceID: String,
        tokens variant: TokenVariant = .preferSynchronizable
    ) -> SourceCredential? {
        let account = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: sourceID)
        let tokenData: Data?
        switch variant {
        case .preferSynchronizable:
            tokenData = cloudKeychainData(account: account)
        case .deviceOnly, .synchronizableOnly:
            if case .found(let data) = lookupCloudKeychain(account: account, synchronizable: variant == .synchronizableOnly) {
                tokenData = data
            } else {
                tokenData = nil
            }
        }
        let tokens = tokenData.flatMap { try? JSONDecoder().decode(OAuthTokens.self, from: $0) }
        let appCredentials: OAuthAppCredentials? = cloudKeychainData(
            account: CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: sourceID)
        ).flatMap { try? JSONDecoder().decode(OAuthAppCredentials.self, from: $0) }
        guard tokens != nil || appCredentials != nil else { return nil }
        return SourceCredential(
            token: tokens?.accessToken,
            refreshToken: tokens?.refreshToken,
            clientID: appCredentials?.clientId,
            clientSecret: appCredentials?.clientSecret,
            extra: tokens?.extra ?? [:]
        )
    }

    /// 和扫描用的 `CloudTokenManager` 读同一条钥匙串项(规则见 `CloudTokenManager.storedItem`)。
    private static func cloudKeychainData(account: String) -> Data? {
        guard let sourceID = CloudTokenManager.sourceID(fromCloudKey: account) else { return nil }
        return CloudTokenManager.storedItem(key: account, sourceID: sourceID).value?.data
    }

    private static func lookupCloudKeychain(
        account: String,
        synchronizable: Bool
    ) -> KeychainDataLookup {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cloudCredentialService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = CredentialKeychain.copy(query, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { return .failed(errSecDecode) }
            return .found(data)
        case errSecItemNotFound:
            return .notFound
        case errSecInteractionNotAllowed, errSecNotAvailable:
            return .temporarilyUnavailable
        default:
            return .failed(status)
        }
    }

    private static func upsertCloudKeychain(
        data: Data,
        account: String,
        synchronizable: Bool,
        marker: Data? = nil
    ) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cloudCredentialService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any,
        ]
        // 标记和可访问性每次都写:换成别的登录时,旧的「局域网带来的」标记留在项上会一直把它当成只归这台电视。
        let updates: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrGeneric as String: marker ?? CloudTokenManager.ordinaryItemMarker,
            kSecAttrAccessible as String: marker != nil
                ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                : kSecAttrAccessibleAfterFirstUnlock,
        ]
        let update = CredentialKeychain.update(query, updates)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        let inserted = CredentialKeychain.add(query.merging(updates) { _, new in new })
        if inserted == errSecSuccess { return true }
        if inserted == errSecDuplicateItem {
            return CredentialKeychain.update(query, updates) == errSecSuccess
        }
        return false
    }

    @discardableResult
    private static func deleteCloudKeychain(account: String, synchronizable: Bool) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cloudCredentialService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any,
        ]
        let status = CredentialKeychain.delete(query)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - TV 本地手动输入凭据(本地钥匙串,不同步)
    //
    // 存在 **本地(non-synchronizable)钥匙串** 的独立 account 命名空间下,与同步读取
    // (上面的 keychainPassword)彻底隔离:既不会被 iCloud 覆盖,也总能压过 bundle。
    // 用户名 + 密码打包成一个 JSON blob 存一条目。

    private static func localAccount(_ sourceID: String) -> String { "tv-local-cred." + sourceID }

    private struct LocalCred: Codable {
        var u: String
        var p: String
        var a: String?
    }

    @discardableResult
    static func saveLocalCredential(
        sourceID: String,
        username: String,
        password: String,
        accessCode: String? = nil
    ) -> Bool {
        let preservedAccessCode = accessCode
            ?? loadLocalCredential(sourceID: sourceID)?.accessCode
        return replaceLocalCredential(
            sourceID: sourceID,
            username: username,
            password: password,
            accessCode: preservedAccessCode
        )
    }

    /// Replaces the complete local credential payload. Unlike
    /// `saveLocalCredential`, a nil access code is written as nil rather than
    /// inheriting the currently stored value, which is required for rollback.
    @discardableResult
    static func replaceLocalCredential(
        sourceID: String,
        username: String,
        password: String,
        accessCode: String?
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(
            LocalCred(u: username, p: password, a: accessCode)
        ) else {
            return false
        }
        return upsert(data: data, account: localAccount(sourceID))
    }

    static func loadLocalCredential(
        sourceID: String
    ) -> (username: String, password: String, accessCode: String?)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: localAccount(sourceID),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let cred = try? JSONDecoder().decode(LocalCred.self, from: data) else {
            return nil
        }
        return (cred.u, cred.p, cred.a)
    }

    @discardableResult
    static func clearLocalCredential(sourceID: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: localAccount(sourceID),
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    static func hasLocalCredential(sourceID: String) -> Bool {
        if let c = loadLocalCredential(sourceID: sourceID), !c.password.isEmpty { return true }
        return false
    }

    /// 是否能从同步 iCloud 钥匙串读到该源密码(供 UI 判断「有无可用凭据」)。
    static func hasSyncedPassword(sourceID: String) -> Bool {
        keychainPassword(account: sourceID) != nil
    }

    // MARK: - Plex 账号 token

    /// 用 Plex 账号绑定的源日后靠它重新查服务器地址。手机上登录后经 iCloud 钥匙串同步来的那份也读得到。
    static func plexAccountToken(sourceID: String) -> String? {
        keychainPassword(account: PlexAccountAPI.accountTokenKeychainAccount(sourceID: sourceID))
    }

    /// 「最近删除」里清除这个源时删掉电视本机存的 Plex 账号 token(本机项,不同步)。
    static func clearPlexAccountToken(sourceID: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: PlexAccountAPI.accountTokenKeychainAccount(sourceID: sourceID),
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 电视上登录得到的账号 token 只存本机。
    @discardableResult
    static func savePlexAccountToken(_ token: String, sourceID: String) -> Bool {
        upsert(
            data: Data(token.utf8),
            account: PlexAccountAPI.accountTokenKeychainAccount(sourceID: sourceID)
        )
    }

    // MARK: - 局域网直传凭据包(本地钥匙串,跨重启保留)
    //
    // LAN 扫码直传(`primuse://pair`)绕开 iCloud,收到的整包凭据存这里,使「不同
    // Apple ID」的 TV 在重启后(CloudKit 兜底取不到时)仍有凭据可播。整包 JSON 存
    // 一条非同步钥匙串项,与同步读取彻底隔离。

    private static let pairedBundleAccount = "tv-paired-bundle"
    static let pairedBundleReferenceDefaultsKey = "tv.pairedCredentialReferenceID"
    static var pairedBundleReferenceURL: URL {
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse/paired-credential-reference.json")
    }

    /// Mirrors the committed paired-bundle UUID into `UserDefaults` (Library/Preferences)
    /// so tvOS evicting `Library/Caches` never orphans the intact Keychain entry.
    static func persistActivePairedBundleReference(_ reference: Data, defaults: UserDefaults = .standard) {
        guard let id = try? JSONDecoder().decode(UUID.self, from: reference) else { return }
        defaults.set(id.uuidString, forKey: pairedBundleReferenceDefaultsKey)
    }

    private static var activePairedBundleAccount: String {
        if let data = try? Data(contentsOf: pairedBundleReferenceURL),
           let id = try? JSONDecoder().decode(UUID.self, from: data) {
            if UserDefaults.standard.string(forKey: pairedBundleReferenceDefaultsKey) != id.uuidString {
                UserDefaults.standard.set(id.uuidString, forKey: pairedBundleReferenceDefaultsKey)
            }
            return "\(pairedBundleAccount).\(id.uuidString)"
        }
        if let raw = UserDefaults.standard.string(forKey: pairedBundleReferenceDefaultsKey),
           let id = UUID(uuidString: raw) {
            return "\(pairedBundleAccount).\(id.uuidString)"
        }
        return pairedBundleAccount
    }

    /// Only this non-secret reference enters the file transaction. The bundle
    /// is staged in a separate Keychain item before any catalogue is replaced.
    static func stagePairedBundle(_ bundle: CredentialBundle) -> Data? {
        let id = UUID()
        guard let data = try? bundle.jsonData(),
              upsert(data: data, account: "\(pairedBundleAccount).\(id.uuidString)") else { return nil }
        return try? JSONEncoder().encode(id)
    }

    static func discardInactiveStagedBundle(reference: Data) {
        guard let id = try? JSONDecoder().decode(UUID.self, from: reference) else { return }
        let account = "\(pairedBundleAccount).\(id.uuidString)"
        guard account != activePairedBundleAccount else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    @discardableResult
    static func savePairedBundle(_ bundle: CredentialBundle) -> Bool {
        guard CredentialBundlePolicy.writeAction(for: bundle) == .saveRecord else {
            return clearPairedBundle()
        }
        guard let data = try? bundle.jsonData() else { return false }
        return upsert(data: data, account: activePairedBundleAccount)
    }

    /// 先尝试原地更新，只有条目不存在时才新增。写入失败不会删除旧值，避免
    /// 临时 Keychain 错误把数小时前仍可用的密码一并清掉。
    private static func upsert(data: Data, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]

        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecSuccess { return true }
        // 极小概率下另一个写入者在 update 与 add 之间创建了条目；重试更新即可。
        if addStatus == errSecDuplicateItem {
            return SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            ) == errSecSuccess
        }
        return false
    }

    @discardableResult
    static func clearPairedBundle() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: activePairedBundleAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        let cleared = status == errSecSuccess || status == errSecItemNotFound
        if cleared {
            UserDefaults.standard.removeObject(forKey: pairedBundleReferenceDefaultsKey)
        }
        return cleared
    }

    static func loadPairedBundle() -> CredentialBundle? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: activePairedBundleAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return CredentialBundle.decode(data)
    }

    private static let gatewayProviderInstalledLock = NSLock()
    nonisolated(unsafe) private static var gatewayProviderInstalled = false

    static func installGatewaySessionStoreIfNeeded() {
        gatewayProviderInstalledLock.lock()
        let shouldInstall = !gatewayProviderInstalled
        if shouldInstall { gatewayProviderInstalled = true }
        gatewayProviderInstalledLock.unlock()
        guard shouldInstall else { return }

        Task {
            await FnConnectGatewaySessionStore.shared.configure(
                credentialResolver: { _, fnID, _, explicitSourceID in
                    if let sourceID = explicitSourceID,
                       let raw = keychainPassword(account: FnConnectGatewayProtocol.sourceCredentialAccount(sourceID: sourceID)),
                       let cred = FnConnectGatewayCredential.decode(from: raw) {
                        return cred
                    }
                    if let raw = keychainPassword(account: FnConnectGatewayProtocol.sharedCredentialAccount(fnID: fnID)),
                       let cred = FnConnectGatewayCredential.decode(from: raw) {
                        return cred
                    }
                    return nil
                },
                sessionLoader: { fnID, username in
                    let account = FnConnectGatewayProtocol.localSessionAccount(fnID: fnID, username: username)
                    let query: [String: Any] = [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: PrimuseConstants.keychainServiceName,
                        kSecAttrAccount as String: account,
                        kSecReturnData as String: true,
                        kSecMatchLimit as String: kSecMatchLimitOne,
                        kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                    ]
                    var result: AnyObject?
                    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                          let data = result as? Data,
                          let text = String(data: data, encoding: .utf8) else {
                        return nil
                    }
                    return FnConnectGatewayPersistedSession.decode(from: text)
                },
                sessionSaver: { session in
                    guard let encoded = session.encodedJSONString() else { return }
                    let account = FnConnectGatewayProtocol.localSessionAccount(
                        fnID: session.fnID,
                        username: session.username
                    )
                    _ = upsert(data: Data(encoded.utf8), account: account)
                },
                sessionRemover: { fnID, username in
                    let account = FnConnectGatewayProtocol.localSessionAccount(fnID: fnID, username: username)
                    let query: [String: Any] = [
                        kSecClass as String: kSecClassGenericPassword,
                        kSecAttrService as String: PrimuseConstants.keychainServiceName,
                        kSecAttrAccount as String: account,
                        kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
                    ]
                    _ = SecItemDelete(query as CFDictionary)
                }
            )
        }
    }

    /// service = `PrimuseConstants.keychainServiceName`,account = sourceID。
    /// `kSecAttrSynchronizableAny` 同时匹配本地项与 iCloud 钥匙串项。
    private static func keychainPassword(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: PrimuseConstants.keychainServiceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}
#endif
