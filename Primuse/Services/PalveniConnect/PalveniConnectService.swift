import Foundation
import PalveniConnect
import PrimuseKit
#if os(macOS)
import SystemConfiguration
#else
import UIKit
#endif

/// Palveni Connect 账号:控制端地址、登录状态、节点列表,以及给各个源开隧道的端点池
/// (`PalveniConnectEndpointPool`)。
///
/// iPhone、iPad、Mac、Apple TV 各自登录、各自注册成一台设备。设备私钥、会话令牌和设备 id 只存在本机的
/// 设备专属钥匙串里(`DeviceKeychain`),不进同步钥匙串;控制端地址、设备名和上次见到的用户名存在本机
/// UserDefaults。一键开启远程访问的同意也存在本机 UserDefaults,每台设备各自同意,不经 iCloud 同步
/// (同意页说的是「这台设备的标识」;见 `RemoteAccessConsent`)。
@MainActor
@Observable
final class PalveniConnectService {
    /// 设置里填的控制端地址,原样保存;空着时用 Info.plist 带的默认值。
    private(set) var serverOverride: String
    /// 现在用的控制端(规范后的);nil 表示没配置。
    private(set) var controlURL: String?
    /// 登录着的用户名;nil 表示没登录。断网启动时是上次见到的那个。
    private(set) var username: String?
    /// 账号有没有数据中转额度;还没问到时为 nil。
    private(set) var dataRelay: Bool?
    /// 一键开启的身份(primuse-ai)关联到这个账号没有:关联后在别的设备上点「开启远程访问」也进这个账号;
    /// 还没问到时为 nil。一键开启建的账号本来就是它。
    private(set) var primuseAILinked: Bool?
    /// 这个版本的 App 上次一键开启时拿不出被认可的 App Store 购买凭证(开发版等):登录页先说明。
    var primuseAIStoreReceiptMissing: Bool
    /// 一键开启远程访问的同意记下的版本;没同意过或撤回了是 0。只由这个类改。
    private(set) var remoteAccessConsentVersion: Int
    /// 只由这个类和它的扩展改;界面只读。
    var activity: Activity?
    private(set) var isLoadingNodes = false
    private(set) var nodes: [ConnectNode] = []
    private(set) var nodesLoadedAt: Date?
    private(set) var enrollKey: ConnectEnrollKey?
    /// 最近一次操作失败的说明;下一次操作开始时清掉。只由这个类和它的扩展改。
    var lastError: String?
    /// 这台设备在账号里的名字。
    private(set) var deviceName: String
    @ObservationIgnored let keychain: DeviceKeychain
    @ObservationIgnored let endpoints: PalveniConnectEndpointPool
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored var client: ConnectClient?
    @ObservationIgnored var sessionGeneration: UInt64 = 0
    @ObservationIgnored var hasStarted = false
    @ObservationIgnored var backgroundedAt: Date?
    @ObservationIgnored var idleCloseTask: Task<Void, Never>?
    @ObservationIgnored var idleCloseAssertion: BackgroundTimeAssertion?
    #if os(macOS)
    @ObservationIgnored var macLifecycleObservers: PalveniConnectMacObserverBox?
    @ObservationIgnored var macKeepsTunnelsProvider: (@MainActor () -> Bool)?
    #endif
    @ObservationIgnored var certificatesRefreshedAt: Date?
    @ObservationIgnored var certificateRefreshTask: Task<Void, Never>?
    @ObservationIgnored var certificateRefreshToken: UInt64 = 0
    @ObservationIgnored var certificateRefresher: (@MainActor (ConnectClient, DeviceKeychain) async -> Bool)?

    init(
        defaults: UserDefaults = .standard,
        keychain: DeviceKeychain = DeviceKeychain(service: PalveniConnectService.keychainService),
        endpoints: PalveniConnectEndpointPool = .shared
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.endpoints = endpoints
        let override = defaults.string(forKey: Self.serverOverrideKey) ?? ""
        serverOverride = override
        controlURL = Self.effectiveControlURL(override: override)
        username = defaults.string(forKey: Self.usernameKey)
        deviceName = defaults.string(forKey: Self.deviceNameKey) ?? Self.defaultDeviceName
        primuseAIStoreReceiptMissing = PalveniConnectSignInOptions.PrimuseAIAccess.storeReceiptMissing(
            recordedBuild: defaults.string(forKey: Self.storeReceiptMissingBuildKey),
            currentBuild: Self.currentBuild
        )
        remoteAccessConsentVersion = defaults.integer(forKey: RemoteAccessConsent.storageKey)
    }
}

extension PalveniConnectService {
    /// 正在做的事;设置页据此禁用按钮,并让对应的那个按钮转圈。
    enum Activity: Equatable, Sendable {
        case restoring
        /// 正在用这种方式登录(登录成功后读账号、节点的那一小段也算)。
        case signingIn(PalveniConnectSignInOptions.Method)
        case signingOut
        case approvingNode
        case creatingEnrollKey
        case renamingDevice
        /// 正在把这个身份提供方(`primuse-ai`)关联到现在的账号。
        case linkingIdentity(provider: String)
        case deletingAccount
    }

    typealias RemoteAccessConsent = PalveniConnectSignInOptions.RemoteAccessConsent

    static func makeForTesting(defaults: UserDefaults, keychainService: String) -> PalveniConnectService {
        PalveniConnectService(
            defaults: defaults,
            keychain: DeviceKeychain(service: keychainService),
            endpoints: PalveniConnectEndpointPool()
        )
    }

    static let shared = PalveniConnectService()
    static let keychainService = "com.welape.primuse.palveni-connect"
    static let sessionDidBecomeReadyNotification = Notification.Name("com.welape.primuse.palveniConnectSessionReady")
    /// primuse-ai 在控制端配置里的身份提供方 id。
    static let primuseAIProvider = "primuse-ai"
    private static let serverOverrideKey = "palveniConnect.serverAddress"
    private static let usernameKey = "palveniConnect.username"
    private static let dataRelayKey = "palveniConnect.dataRelay"
    private static let deviceNameKey = "palveniConnect.deviceName"

    /// Info.plist 带的默认控制端(xcconfig 的 `PALVENI_CONNECT_URL`)。
    static var bundledControlURL: String? {
        PalveniConnectServerAddress.normalizedOrNil(
            Bundle.main.object(forInfoDictionaryKey: "PrimusePalveniConnectURL") as? String
        )
    }

    /// 默认控制端的备用入口(xcconfig 的 `PALVENI_CONNECT_ALTERNATE_URLS`):主地址连不上时客户端自动换用。
    /// 只配给默认控制端,用户自己填的控制端没有备用入口。
    static func alternateURLs(for controlURL: String) -> [String] {
        guard let bundled = bundledControlURL,
              PalveniConnectServerAddress.isSameServer(controlURL, bundled) else { return [] }
        return PalveniConnectServerAddress.alternates(
            Bundle.main.object(forInfoDictionaryKey: "PrimusePalveniConnectAlternateURLs") as? String,
            primary: bundled
        )
    }

    static func effectiveControlURL(override: String) -> String? {
        let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? bundledControlURL : PalveniConnectServerAddress.normalizedOrNil(trimmed)
    }

    /// 注册设备时报的平台。
    static var platform: String {
        #if os(macOS)
        "macos"
        #elseif os(tvOS)
        "tvos"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }

    static var defaultDeviceName: String {
        #if os(macOS)
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }

    var isConfigured: Bool { controlURL != nil }
    var isSignedIn: Bool { username != nil }
    var isBusy: Bool { activity != nil }

    func isSigningIn(with method: PalveniConnectSignInOptions.Method) -> Bool {
        activity == .signingIn(method)
    }

    /// 刚登录或正在恢复上次的会话,账号还在核对:账号那一行转圈。
    var isSettlingSession: Bool {
        if case .signingIn = activity { return true }
        return activity == .restoring
    }

    func isLinking(_ provider: String) -> Bool {
        activity == .linkingIdentity(provider: provider)
    }
    /// 用的是 App 带的默认控制端。只有它认一键开启(primuse-ai)的登录票据,自建的控制端不给这个选项。
    var usesDefaultServer: Bool {
        PalveniConnectSignInOptions.isDefaultServer(controlURL, bundled: Self.bundledControlURL)
    }

    /// 没登录时给哪几种登录方式。一键开启只看是不是默认控制端,和内置 AI 开没开、同没同意、地区给不给用无关;
    /// 点之前要先同意的是它自己的同意(`hasRemoteAccessConsent`)。
    var signInOptions: PalveniConnectSignInOptions {
        PalveniConnectSignInOptions(
            isDefaultServer: usesDefaultServer,
            primuseAI: .init(storeReceiptMissing: primuseAIStoreReceiptMissing)
        )
    }

    /// 登录着时给不给「让一键开启也进入这个账号」:只在默认控制端、而且问到了这个账号还没关联一键开启的身份时
    /// (用账号密码登录的、以前用 palveni.com 账号登录的)。一键开启建的账号本来就是它,不显示;不再提供取消关联。
    var offersOneTapLink: Bool {
        usesDefaultServer && primuseAILinked == false
    }

    /// 启动时调一次:有存着的会话就恢复客户端,接上端点池,在后台核对一遍账号。
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        #if os(macOS)
        installMacLifecycleObserversIfNeeded()
        #endif
        Task { await restoreSession() }
    }

    func restoreSession() async {
        guard let controlURL else {
            await detachClient()
            return
        }
        guard username != nil else {
            await detachClient()
            return
        }
        let generation = sessionGeneration
        activity = .restoring
        defer { if activity == .restoring { activity = nil } }
        let keychain = keychain
        let alternateURLs = Self.alternateURLs(for: controlURL)
        let restored = await Task.detached(priority: .utility) { () -> ConnectClient? in
            guard (try? keychain.sessionToken()) != nil else { return nil }
            return try? ConnectClient.restore(controlURL: controlURL, alternateURLs: alternateURLs, keychain: keychain)
        }.value
        // Abort if signOut / deleteAccount / signIn / server switch happened while restoring.
        guard self.sessionGeneration == generation,
              self.controlURL == controlURL,
              self.username != nil else { return }
        guard let restored else {
            plog("🔗 Palveni Connect: no stored session, signed out")
            forgetAccount()
            await detachClient()
            return
        }
        await adopt(restored, user: nil, expectedGeneration: generation)
        guard self.sessionGeneration == generation else { return }
        await refreshAccount()
    }

    /// 问一遍控制端:账号还在不在、有没有数据中转额度,顺带刷新节点列表。
    func refreshAccount() async {
        guard let client else { return }
        let generation = sessionGeneration
        do {
            let user = try await client.me()
            guard self.sessionGeneration == generation, self.client === client else { return }
            remember(user)
            refreshCertificatesIfNeeded()
            await refreshIdentities()
            await refreshNodes()
        } catch ConnectError.Unauthorized {
            guard self.sessionGeneration == generation else { return }
            await sessionExpired()
        } catch {
            // 断网时留着会话,下次再问。
            plog("🔗 Palveni Connect: account check failed: \(error.localizedDescription)")
        }
    }

    private static var syncedAudienceKeys: Set<String> = []

    func syncAppAudienceScopeIfNeeded(for client: ConnectClient) async {
        guard let token = client.sessionToken(), !token.isEmpty,
              let deviceID = try? keychain.deviceId(), !deviceID.isEmpty else { return }
        let baseURL = client.currentControlUrl()
        let key = "\(baseURL)|\(deviceID)|\(token)"
        guard !Self.syncedAudienceKeys.contains(key) else { return }
        if await PalveniConnectDeviceScopeAPI.syncScopes(
            ["app:primuse"],
            controlURL: baseURL,
            deviceID: deviceID,
            sessionToken: token
        ) {
            Self.syncedAudienceKeys.insert(key)
        }
    }

    func refreshNodes() async {
        guard let client, !isLoadingNodes else { return }
        isLoadingNodes = true
        defer { isLoadingNodes = false }
        await syncAppAudienceScopeIfNeeded(for: client)
        do {
            nodes = try await client.nodes()
            nodesLoadedAt = Date()
        } catch ConnectError.Unauthorized {
            await sessionExpired()
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
        }
    }

    /// 改控制端地址。空字符串回到默认值;地址不能用时返回说明,什么都不改。
    /// 换到另一个控制端前先登出(设置页先问过用户)。
    func setServerAddress(_ raw: String) async -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let newURL: String?
        if trimmed.isEmpty {
            newURL = Self.bundledControlURL
        } else {
            switch PalveniConnectServerAddress.normalized(trimmed) {
            case .success(let value): newURL = value
            case .failure(let issue): return Self.message(for: issue)
            }
        }
        if newURL != controlURL {
            sessionGeneration &+= 1
            if isSignedIn { await signOut() }
        }
        serverOverride = trimmed
        defaults.set(trimmed, forKey: Self.serverOverrideKey)
        controlURL = newURL
        lastError = nil
        return nil
    }

    func signIn(username: String, password: String) async -> Bool {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let controlURL, !name.isEmpty, !password.isEmpty, activity == nil else { return false }
        sessionGeneration &+= 1
        let generation = sessionGeneration
        activity = .signingIn(.password)
        lastError = nil
        defer { if activity == .signingIn(.password) { activity = nil } }
        do {
            let client = try await makeClient(controlURL: controlURL)
            let session = try await client.signIn(
                username: name,
                password: password,
                deviceName: deviceName,
                platform: Self.platform,
                keychain: keychain
            )
            guard self.sessionGeneration == generation else { return false }
            await adopt(client, user: session.user, expectedGeneration: generation)
            await refreshIdentities()
            await refreshNodes()
            return true
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
            plog("🔗 Palveni Connect sign-in failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 一键开启远程访问:向 Primuse 的服务领一张票据(这台设备还没关联 Apple 账户时先关联),换成 Palveni Connect
    /// 的会话,再注册这台设备。领票据要发这台设备的标识和 App Store 下载记录,所以没同意过
    /// (`hasRemoteAccessConsent`)时一个请求都不发;内置 AI 的开关和同意不管这里。
    func signInWithPrimuseAI(using relay: PrimuseAIRelayClient) async -> Bool {
        guard let controlURL, usesDefaultServer, hasRemoteAccessConsent, activity == nil else { return false }
        sessionGeneration &+= 1
        let generation = sessionGeneration
        activity = .signingIn(.primuseAI)
        lastError = nil
        defer { if activity == .signingIn(.primuseAI) { activity = nil } }
        var wroteSessionToken = false
        do {
            let ticket = try await relay.connectTicket()
            let client = try await makeClient(controlURL: controlURL)
            let session = try await client.exchange(provider: Self.primuseAIProvider, ticket: ticket.ticket)
            guard self.sessionGeneration == generation else { return false }
            let keychain = keychain
            try keychain.setSessionToken(session.token)
            wroteSessionToken = true
            let device = try await client.registerDevice(name: deviceName, platform: Self.platform)
            try keychain.setDeviceId(device.id)
            guard self.sessionGeneration == generation else {
                try? keychain.setSessionToken(nil)
                try? keychain.setDeviceId(nil)
                return false
            }
            await adopt(client, user: session.user, expectedGeneration: generation)
            primuseAILinked = true
            rememberStoreReceiptOutcome(of: nil)
            await refreshNodes()
            return true
        } catch {
            if wroteSessionToken {
                try? keychain.setSessionToken(nil)
                try? keychain.setDeviceId(nil)
            }
            rememberStoreReceiptOutcome(of: error)
            lastError = Self.ticketSignInMessage(for: error)
            plog("🔗 Palveni Connect primuse-ai sign-in failed: \(Self.logDescription(for: error))")
            return false
        }
    }

    /// 把一键开启的身份关联到现在登录的账号(用账号密码登录的、以前用 palveni.com 账号登录的):以后在任何设备上
    /// 点「开启远程访问」,进的都是这个账号,节点和共享都在。和一键开启一样要领票据,同样先要同意过。
    func linkPrimuseAI(using relay: PrimuseAIRelayClient) async -> Bool {
        guard let client, usesDefaultServer, hasRemoteAccessConsent, activity == nil else { return false }
        activity = .linkingIdentity(provider: Self.primuseAIProvider)
        lastError = nil
        defer { activity = nil }
        do {
            let ticket = try await relay.connectTicket()
            try await client.linkIdentity(provider: Self.primuseAIProvider, ticket: ticket.ticket)
            primuseAILinked = true
            rememberStoreReceiptOutcome(of: nil)
            return true
        } catch ConnectError.Unauthorized {
            await sessionExpired()
        } catch ConnectError.Server(let status, _) where status == 409 {
            // 这个 Apple 账户已经有一个一键开启建的账号(例如之前在别的设备上直接开启过)。
            lastError = String(localized: "palveni_connect_link_conflict")
        } catch {
            rememberStoreReceiptOutcome(of: error)
            lastError = Self.ticketSignInMessage(for: error)
            plog("🔗 Palveni Connect primuse-ai link failed: \(Self.logDescription(for: error))")
        }
        return false
    }

    /// 问一遍这个账号关联了一键开启的身份没有;问不到(断网、旧控制端)时保持原样。
    func refreshIdentities() async {
        guard let client else { return }
        do {
            let identities = try await client.identities()
            primuseAILinked = identities.contains { $0.provider == Self.primuseAIProvider }
        } catch {
            plog("🔗 Palveni Connect: identity list failed: \(error.localizedDescription)")
        }
    }

    func signOut() async {
        guard activity != .signingOut else { return }
        sessionGeneration &+= 1
        activity = .signingOut
        defer { if activity == .signingOut { activity = nil } }
        let activeClient = client
        forgetAccount()
        await detachClient()
        if let activeClient {
            await activeClient.signOut(keychain: keychain)
        } else {
            try? keychain.setSessionToken(nil)
            try? keychain.setDeviceId(nil)
        }
    }

    /// 删除这个 Palveni Connect 账号:控制端删掉账号和它的设备、节点、共享与关联的登录方式,本机随之登出。
    /// 之后再一键开启会建一个新的空账号。一键开启的同意不跟着撤回(撤回在设置页里单独做)。
    func deleteAccount() async -> Bool {
        guard let client, activity == nil else { return false }
        activity = .deletingAccount
        lastError = nil
        defer { if activity == .deletingAccount { activity = nil } }
        do {
            try await client.deleteAccount(keychain: keychain)
        } catch ConnectError.Unauthorized {
            await sessionExpired()
            return false
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
            plog("🔗 Palveni Connect account deletion failed: \(Self.logDescription(for: error))")
            return false
        }
        sessionGeneration &+= 1
        plog("🔗 Palveni Connect account deleted")
        forgetAccount()
        await detachClient()
        return true
    }

    /// 控制端说会话失效了(在别处登出、过期):本机也登出,钥匙串里的会话清掉,设备私钥留着。
    func sessionExpired() async {
        guard isSignedIn else { return }
        sessionGeneration &+= 1
        plog("🔗 Palveni Connect session expired")
        try? keychain.setSessionToken(nil)
        forgetAccount()
        lastError = String(localized: "palveni_connect_error_signed_out")
        await detachClient()
    }

    /// 把节点上显示的那串代码加进这个账号。
    func approveNode(code: String) async -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let client, !trimmed.isEmpty, activity == nil else { return false }
        activity = .approvingNode
        lastError = nil
        defer { activity = nil }
        do {
            _ = try await client.approveNode(code: trimmed)
        } catch ConnectError.DifferentNetwork {
            // 只输了前 8 位,而这台设备和节点不在同一个网络:要输完整的 16 位,或者改用加入密钥。
            lastError = String(localized: "palveni_connect_add_node_different_network")
            return false
        } catch ConnectError.CodeUsed {
            // 这个代码已经把节点加进了别的账号:提醒主人在节点上重置身份。
            lastError = String(localized: "palveni_connect_add_node_code_used")
            return false
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
            return false
        }
        activity = nil
        await refreshNodes()
        return true
    }

    /// 一次性的加入密钥,给没有屏幕的节点(例如容器)用。
    func createEnrollKey() async {
        guard let client, activity == nil else { return }
        activity = .creatingEnrollKey
        lastError = nil
        defer { activity = nil }
        do {
            enrollKey = try await client.createEnrollKey()
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
        }
    }

    /// 改这台设备在账号里的名字;登录着时重新注册一遍,让控制端也换成新名字。
    func setDeviceName(_ name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != deviceName, activity == nil else { return }
        deviceName = trimmed
        defaults.set(trimmed, forKey: Self.deviceNameKey)
        guard let client else { return }
        activity = .renamingDevice
        defer { activity = nil }
        do {
            let device = try await client.registerDevice(name: trimmed, platform: Self.platform)
            try? keychain.setDeviceId(device.id)
            await syncAppAudienceScopeIfNeeded(for: client)
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
        }
    }

    /// 端点开着时这条线路走的是直连还是中转。
    func pathStatus(for binding: PalveniConnectBinding) async -> PalveniConnectPathStatus? {
        await endpoints.pathStatus(for: binding)
    }

    func node(id: String) -> ConnectNode? {
        nodes.first { $0.id == id }
    }

    // MARK: - 内部

    func makeClient(controlURL: String) async throws -> ConnectClient {
        let keychain = keychain
        let alternateURLs = Self.alternateURLs(for: controlURL)
        return try await Task.detached(priority: .userInitiated) {
            try ConnectClient.restore(controlURL: controlURL, alternateURLs: alternateURLs, keychain: keychain)
        }.value
    }

    func familySession() throws -> PalveniFamilySession {
        guard let client else { throw PalveniFamilyAPI.Failure.expired }
        return PalveniFamilySession(client: client, keychain: keychain)
    }

    static let certificateRefreshInterval: TimeInterval = 6 * 60 * 60

    func refreshCertificatesIfNeeded(force: Bool = false, now: Date = Date()) {
        guard let client, certificateRefreshTask == nil else { return }
        if !force, let refreshedAt = certificatesRefreshedAt,
           now.timeIntervalSince(refreshedAt) < Self.certificateRefreshInterval {
            return
        }
        let keychain = keychain
        let refresher = certificateRefresher ?? { client, keychain in
            await PalveniFamilySession(client: client, keychain: keychain).refreshCertificates()
        }
        certificateRefreshToken &+= 1
        let token = certificateRefreshToken
        certificateRefreshTask = Task { @MainActor [weak self] in
            let succeeded = await refresher(client, keychain)
            guard let self, self.certificateRefreshToken == token else { return }
            self.certificateRefreshTask = nil
            if succeeded, self.client === client {
                self.certificatesRefreshedAt = Date()
            }
        }
    }

    func adopt(_ client: ConnectClient, user: ConnectUser?, expectedGeneration: UInt64? = nil) async {
        if let expectedGeneration, sessionGeneration != expectedGeneration { return }
        certificateRefreshToken &+= 1
        certificateRefreshTask?.cancel()
        certificateRefreshTask = nil
        certificatesRefreshedAt = nil
        self.client = client
        refreshCertificatesIfNeeded(force: true)
        if let user { remember(user) }
        await endpoints.attach(client: client, controlURL: controlURL) { [weak self] in
            Task { @MainActor in await self?.sessionExpired() }
        }
        if let expectedGeneration, sessionGeneration != expectedGeneration {
            await detachClient()
            return
        }
        NotificationCenter.default.post(name: Self.sessionDidBecomeReadyNotification, object: self)
    }

    private func detachClient() async {
        certificateRefreshToken &+= 1
        certificateRefreshTask?.cancel()
        certificateRefreshTask = nil
        certificatesRefreshedAt = nil
        client = nil
        await endpoints.attach(client: nil, controlURL: nil, onUnauthorized: nil)
    }

    private func remember(_ user: ConnectUser) {
        username = user.username
        dataRelay = user.dataRelay
        defaults.set(user.username, forKey: Self.usernameKey)
        defaults.set(user.dataRelay, forKey: Self.dataRelayKey)
    }

    private func forgetAccount() {
        username = nil
        dataRelay = nil
        primuseAILinked = nil
        nodes = []
        nodesLoadedAt = nil
        enrollKey = nil
        defaults.removeObject(forKey: Self.usernameKey)
        defaults.removeObject(forKey: Self.dataRelayKey)
    }

    private static func message(for issue: PalveniConnectServerAddress.Issue) -> String {
        switch issue {
        case .empty: String(localized: "palveni_connect_server_not_configured")
        case .invalid: String(localized: "palveni_connect_server_invalid")
        case .insecure: String(localized: "palveni_connect_server_insecure")
        }
    }
}

// MARK: - 一键开启远程访问的同意

extension PalveniConnectService {
    /// 当前这一版同意页点过同意。没有它,一键开启和关联都不领票据(不发设备标识和下载记录)。
    var hasRemoteAccessConsent: Bool {
        RemoteAccessConsent.isGiven(storedVersion: remoteAccessConsentVersion)
    }

    /// 同意页上点了同意。
    func recordRemoteAccessConsent() {
        setRemoteAccessConsentVersion(RemoteAccessConsent.currentVersion)
    }

    /// 撤回同意:以后不再一键开启、不再关联;已经登录的账号不退出,账号也不删。
    func withdrawRemoteAccessConsent() {
        setRemoteAccessConsentVersion(0)
    }

    private func setRemoteAccessConsentVersion(_ version: Int) {
        guard remoteAccessConsentVersion != version else { return }
        defaults.set(version, forKey: RemoteAccessConsent.storageKey)
        remoteAccessConsentVersion = version
    }
}
