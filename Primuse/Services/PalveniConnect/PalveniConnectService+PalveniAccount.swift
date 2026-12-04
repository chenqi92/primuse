import Foundation
import PalveniConnect
import PrimuseKit

/// 用户在网页登录窗口上关掉窗口,或者在 palveni.com 上点了「取消」:不算失败,不报错。
struct PalveniAccountSignInCancelled: Error {}

/// 用 Palveni 账号登录时、换票据之前的错。
enum PalveniAccountSignInError: Error, Equatable {
    /// 网页登录窗口没打开。
    case webSignInUnavailable
    /// 回调对不上(不是这个回调、state 不对、没有授权码);写的是 `CallbackProblem`,不含授权码。
    case invalidCallback(String)
    /// palveni.com 带着 `error=…` 回来(不是用户取消)。
    case rejected(String)
}

/// 「用 Palveni 账号登录」(palveni.com 的账号,可以用 Apple、Google、GitHub 登录网站):打开授权页,用户批准后
/// 拿授权码到 palveni.com 换一张登录票据,再交给 Palveni Connect 换会话(`exchange(provider: "palveni", …)`),
/// 收尾和 Primuse AI 一键登录一样:存会话、注册这台设备、读节点。协议见 `PalveniAccountAuthorization`。
///
/// 打开网页登录窗口的那一步由界面层传进来(iPhone、iPad 用 `ASWebAuthenticationSession`,Mac 用系统浏览器),
/// 这里不碰界面框架;Apple TV 没有网页登录窗口,不提供这个入口。只有默认控制端认网站签的票据。
extension PalveniConnectService {
    /// 打开授权页、等网页回到 App,返回回调地址。用户取消时抛 `PalveniAccountSignInCancelled`。
    typealias PalveniAuthorizationPageOpener = @MainActor (URL) async throws -> URL

    func signInWithPalveniAccount(openAuthorizationPage: PalveniAuthorizationPageOpener) async -> Bool {
        guard let controlURL, usesDefaultServer, activity == nil else { return false }
        activity = .signingIn(.palveniAccount)
        lastError = nil
        defer { activity = nil }
        do {
            let ticket = try await palveniTicket(openAuthorizationPage: openAuthorizationPage)
            let client = try await makeClient(controlURL: controlURL)
            let session = try await client.exchange(provider: PalveniAccountAuthorization.provider, ticket: ticket.ticket)
            let keychain = keychain
            try keychain.setSessionToken(session.token)
            let device = try await client.registerDevice(name: deviceName, platform: Self.platform)
            try keychain.setDeviceId(device.id)
            await adopt(client, user: session.user)
            palveniLinked = true
            await refreshIdentities()
            await refreshNodes()
            return true
        } catch is PalveniAccountSignInCancelled {
            plog("🔗 Palveni Connect palveni sign-in cancelled")
            return false
        } catch {
            lastError = Self.palveniSignInMessage(for: error)
            plog("🔗 Palveni Connect palveni sign-in failed: \(Self.logDescription(for: error))")
            return false
        }
    }

    /// 把 Palveni 账号关联到现在登录的账号:以后在任何设备、任何 App 上用 Palveni 账号登录,进的都是这个账号。
    func linkPalveniAccount(openAuthorizationPage: PalveniAuthorizationPageOpener) async -> Bool {
        guard let client, usesDefaultServer, activity == nil else { return false }
        activity = .linkingIdentity(provider: PalveniAccountAuthorization.provider)
        lastError = nil
        defer { activity = nil }
        do {
            let ticket = try await palveniTicket(openAuthorizationPage: openAuthorizationPage)
            try await client.linkIdentity(provider: PalveniAccountAuthorization.provider, ticket: ticket.ticket)
            palveniLinked = true
            return true
        } catch is PalveniAccountSignInCancelled {
            return false
        } catch ConnectError.Unauthorized {
            await sessionExpired()
        } catch ConnectError.Server(let status, _) where status == 409 {
            // 这个 Palveni 账号已经是另一个 Palveni Connect 账号的登录方式(例如之前直接用它登录过)。
            lastError = String(localized: "palveni_connect_link_palveni_conflict")
        } catch {
            lastError = Self.palveniSignInMessage(for: error)
            plog("🔗 Palveni Connect palveni link failed: \(Self.logDescription(for: error))")
        }
        return false
    }

    /// 不再让 Palveni 账号登录进这个账号。账号没有密码、它又是唯一的登录方式时控制端会拒绝。
    func unlinkPalveniAccount() async -> Bool {
        guard let client, activity == nil else { return false }
        activity = .linkingIdentity(provider: PalveniAccountAuthorization.provider)
        lastError = nil
        defer { activity = nil }
        do {
            try await client.unlinkIdentity(provider: PalveniAccountAuthorization.provider)
            palveniLinked = false
            return true
        } catch ConnectError.Unauthorized {
            await sessionExpired()
        } catch ConnectError.Server(let status, _) where status == 400 {
            lastError = String(localized: "palveni_connect_unlink_only_way")
        } catch {
            lastError = PalveniConnectEndpointPool.message(for: error)
        }
        return false
    }

    /// 打开授权页,核对回调,到 palveni.com 换票据。授权码、verifier 和票据都只在内存里。
    private func palveniTicket(
        openAuthorizationPage: PalveniAuthorizationPageOpener
    ) async throws -> PalveniAccountAuthorization.Ticket {
        let authorization = PalveniAccountAuthorization.make()
        let callback = try await openAuthorizationPage(authorization.authorizeURL)
        let outcome: PalveniAccountAuthorization.CallbackOutcome
        do {
            outcome = try authorization.outcome(of: callback)
        } catch {
            throw PalveniAccountSignInError.invalidCallback(String(describing: error))
        }
        let code: String
        switch outcome {
        case .code(let value): code = value
        case .denied: throw PalveniAccountSignInCancelled()
        case .rejected(let error): throw PalveniAccountSignInError.rejected(error)
        }
        let (body, response) = try await URLSession.shared.data(for: authorization.tokenRequest(code: code))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return try PalveniAccountAuthorization.ticket(status: status, body: body).get()
    }
}

extension PalveniConnectService {
    /// 用 Palveni 账号登录或关联失败时给用户看的一句话。
    nonisolated static func palveniSignInMessage(for error: any Error) -> String {
        guard let failure = palveniSignInFailure(for: error) else {
            return PalveniConnectEndpointPool.message(for: error)
        }
        return signInMessage(for: failure)
    }

    nonisolated static func palveniSignInFailure(for error: any Error) -> PalveniConnectSignInFailure? {
        if let token = error as? PalveniAccountAuthorization.TokenFailure { return .palveniToken(token) }
        if let signIn = error as? PalveniAccountSignInError {
            switch signIn {
            case .webSignInUnavailable: return .palveniWebSignInUnavailable
            case .invalidCallback, .rejected: return .palveniDenied
            }
        }
        if let connectError = error as? ConnectError { return exchangeFailure(for: connectError) }
        // 换票据之前只有到 palveni.com 的那一次请求。
        if error is URLError { return .palveniNetwork }
        return nil
    }
}
