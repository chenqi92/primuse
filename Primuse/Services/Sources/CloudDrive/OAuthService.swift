import Foundation
import CryptoKit
import PrimuseKit
#if os(iOS)
import AuthenticationServices
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Handles the complete OAuth 2.0 Authorization Code + PKCE flow for cloud drive sources.
/// Uses ASWebAuthenticationSession on iOS and system-browser callback bridging on macOS.
@MainActor
final class OAuthService: NSObject {

    static let shared = OAuthService()

    #if os(iOS)
    private var currentSession: ASWebAuthenticationSession?
    private var currentSessionID: UUID?
    #endif

    private let tokenSession: URLSession
    private let tokenRequests: OAuthTokenRequests

    init(session: URLSession = .shared, tokenRequests: OAuthTokenRequests = .init()) {
        self.tokenSession = session
        self.tokenRequests = tokenRequests
        super.init()
    }

    // MARK: - Public API

    /// Starts the full OAuth flow: authorize → get code → exchange for tokens.
    /// Returns the obtained tokens ready to be stored.
    func authorize(
        config: CloudOAuthConfig,
        loginIntent: CloudOAuthLoginIntent = .standard
    ) async throws -> CloudTokenManager.Tokens {
        try await authorize(config: config, loginIntent: loginIntent) { url, prefersEphemeralSession in
            try await self.presentAuthSession(
                url: url,
                callbackScheme: config.callbackURLScheme,
                registeredRedirectURI: config.redirectURI,
                prefersEphemeralSession: prefersEphemeralSession
            )
        }
    }

    /// 同上,打开授权页、等回跳那一步由调用方给:传入授权页地址和要不要用无痕会话,返回回跳地址。
    /// Mac 上用自己的桌面应用客户端登录 Google 时(`authorizeViaLoopback`)回跳到本机回环端口。
    func authorize(
        config: CloudOAuthConfig,
        loginIntent: CloudOAuthLoginIntent,
        presentingWith present: (URL, Bool) async throws -> URL
    ) async throws -> CloudTokenManager.Tokens {
        // 隐式授权没有授权码可换,PKCE 无从谈起。
        let pkce = config.usesPKCE && config.grant == .authorizationCode ? PKCEChallenge() : nil

        // CSRF / authorization-code-injection 防护:每次授权生成一次性随机 state,
        // 写进授权 URL,回调时校验它原样返回。对没有 PKCE 的 provider(如百度)
        // 这是唯一能阻止外来 primuse://?code=… 被错误接受的手段。
        let state = Self.makeRandomState()

        // 1. Build authorize URL
        let authURL = try buildAuthorizeURL(
            config: config,
            pkce: pkce,
            state: state,
            loginIntent: loginIntent
        )
        plog("☁️ OAuth authorize host=\(authURL.host ?? "?") path=\(authURL.path)")

        // 2. Present system browser
        let callbackURL = try await present(
            authURL,
            CloudOAuthAccountSelectionPolicy.prefersEphemeralSession(for: loginIntent)
        )
        if Task.isCancelled { throw OAuthError.userCancelled }

        if config.grant == .implicit {
            return try extractImplicitTokens(from: callbackURL, expectedState: state, config: config)
        }

        // 3. Extract authorization code from callback (校验 state 一致后才接受)
        let code = try extractCode(from: callbackURL, expectedState: state, config: config)
        var pickedFileIDs: [String] = []
        if config.usesGoogleFilePicker {
            // 选择器回来没带文件就停在这里,连授权码都不换:令牌、目录、扫描一样都不动。
            switch GoogleDrivePickerPolicy.callbackSelection(from: callbackURL) {
            case .nothingChosen:
                plog("☁️ Google Drive picker returned without picked files; nothing is changed")
                throw OAuthError.noFilesChosen
            case .chosen(let ids):
                pickedFileIDs = ids
            }
        }

        // 4. Exchange code for tokens
        var tokens = try await exchangeCodeForTokens(
            code: code,
            config: config,
            codeVerifier: pkce?.verifier
        )
        if Task.isCancelled { throw OAuthError.userCancelled }

        if config.provider == .googleDrive {
            var callbackExtra: [String: String] = [:]
            if let encodedIDs = GoogleDrivePickerPolicy.encodePickedFileIDs(pickedFileIDs) {
                callbackExtra[GoogleDrivePickerPolicy.pickedFileIDsExtraKey] = encodedIDs
            }
            let fallbackScope = config.scopes.joined(separator: config.scopeSeparator)
            tokens.extra = GoogleDrivePickerPolicy.mergedTokenExtra(
                existing: tokens.extra,
                incoming: callbackExtra,
                grantedScope: tokens.extra?[GoogleDrivePickerPolicy.oauthScopeExtraKey] ?? fallbackScope
            )
        }

        return tokens
    }

    // MARK: - Step 1: Build Authorize URL

    private func buildAuthorizeURL(
        config: CloudOAuthConfig,
        pkce: PKCEChallenge?,
        state: String,
        loginIntent: CloudOAuthLoginIntent
    ) throws -> URL {
        guard var components = URLComponents(string: config.authURL) else {
            throw OAuthError.invalidConfiguration("Invalid auth URL: \(config.authURL)")
        }

        var queryItems: [URLQueryItem] = [
            .init(name: "client_id", value: config.clientId),
            .init(name: "redirect_uri", value: config.redirectURI),
            .init(name: "state", value: state),
        ]

        // 123 云盘授权页(yun.123pan.com/auth)只接受 client_id/redirect_uri/scope/state
        // (官方示例不带 response_type);其余 provider 走标准 OAuth 加 response_type。
        if config.grant == .implicit {
            queryItems.append(.init(name: "response_type", value: "token"))
        } else if !config.authURL.contains("123pan.com") {
            queryItems.append(.init(name: "response_type", value: "code"))
        }

        if let pkce {
            queryItems.append(.init(name: "code_challenge", value: pkce.challenge))
            queryItems.append(.init(name: "code_challenge_method", value: "S256"))
        }

        if !config.scopes.isEmpty {
            queryItems.append(.init(name: "scope", value: config.scopes.joined(separator: config.scopeSeparator)))
        }

        // Platform-specific parameters
        if config.authURL.contains("baidu.com") {
            queryItems.append(.init(name: "display", value: "mobile"))
        } else if config.authURL.contains("dropbox.com") {
            queryItems.append(.init(name: "token_access_type", value: "offline"))
        } else if config.authURL.contains("microsoftonline.com") {
            queryItems.append(.init(name: "response_mode", value: "query"))
        }

        queryItems = CloudOAuthAccountSelectionPolicy.applyingAuthorizationParameters(
            to: queryItems,
            provider: config.provider,
            intent: loginIntent,
            usesGoogleFilePicker: config.usesGoogleFilePicker
        )

        components.queryItems = queryItems
        guard let url = components.url else {
            throw OAuthError.invalidConfiguration("Failed to build authorize URL")
        }
        return url
    }

    // MARK: - Step 2: Present Auth Session

    private func presentAuthSession(
        url: URL,
        callbackScheme: String,
        registeredRedirectURI: String,
        prefersEphemeralSession: Bool
    ) async throws -> URL {
        #if os(macOS)
        // macOS 26 + sandbox 下 ASWebAuthenticationSession 的浏览器窗口经常
        // 不显示/不加载 URL(已确认设 prefersEphemeralWebBrowserSession 也无效)。
        // 改成走系统默认浏览器,通过 primuse:// URL Scheme 把 code 回调进 app。
        // 配合 PrimuseApp.onOpenURL → MacOAuthBridge.handle 完成回调链路。
        return try await presentMacAuthSession(
            url: url,
            callbackScheme: callbackScheme,
            registeredRedirectURI: registeredRedirectURI,
            prefersEphemeralSession: prefersEphemeralSession
        )
        #else
        let cancellationBox = WebAuthenticationCancellationBox()
        let sessionID = UUID()
        var completedNormally = false
        defer {
            if currentSessionID == sessionID {
                if !completedNormally {
                    currentSession?.cancel()
                }
                currentSession = nil
                currentSessionID = nil
            }
        }
        let callbackURL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // 会话起不来时(没有能挂的窗口等),系统可能既调完成回调、又让 `start()` 返回 false:只认先到的那一个。
                let reply = WebAuthenticationReply(continuation)
                // The completion closure must NOT inherit `@MainActor` from this
                // type — ASWebAuthenticationSession invokes it on its XPC reply
                // queue (`com.apple.NSXPCConnection.m-user.com.apple.SafariLaunchAgent`),
                // and Swift 6 / iOS 26 enforces that a main-actor-isolated
                // closure is actually running on main. Without `@Sendable`,
                // the runtime trips `_swift_task_checkIsolatedSwift` and the
                // process crashes (SIGTRAP) before the continuation resumes.
                // `reply.finish` is itself nonisolated, so running this
                // closure on a non-main queue is safe.
                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: callbackScheme
                ) { @Sendable callbackURL, error in
                    if let error {
                        if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            reply.finish(.failure(OAuthError.userCancelled))
                        } else {
                            reply.finish(.failure(OAuthError.authSessionFailed(error.localizedDescription)))
                        }
                        return
                    }

                    guard let callbackURL else {
                        reply.finish(.failure(OAuthError.noCallbackURL))
                        return
                    }

                    reply.finish(.success(callbackURL))
                }

                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = prefersEphemeralSession
                self.currentSession = session
                self.currentSessionID = sessionID
                let started = cancellationBox.install(reply: reply) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.cancelCurrentSessionIfMatching(sessionID)
                    }
                }
                guard started else {
                    self.cancelCurrentSessionIfMatching(sessionID)
                    reply.finish(.failure(CancellationError()))
                    return
                }

                if !session.start() {
                    reply.finish(.failure(OAuthError.authSessionFailed("Failed to start auth session")))
                }
            }
        } onCancel: {
            cancellationBox.cancel()
        }
        completedNormally = true
        return callbackURL
        #endif
    }

    #if !os(macOS)
    private func cancelCurrentSessionIfMatching(_ sessionID: UUID) {
        guard currentSessionID == sessionID else { return }
        currentSession?.cancel()
        currentSession = nil
        currentSessionID = nil
    }
    #endif

    // MARK: - Step 3: Extract Code

    private func extractCode(
        from url: URL,
        expectedState: String,
        config: CloudOAuthConfig
    ) throws -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw OAuthError.invalidCallback("Cannot parse callback URL")
        }

        guard OAuthCallbackURLMatcher.matches(
            url,
            registeredRedirectURI: config.redirectURI,
            callbackScheme: config.callbackURLScheme
        ) else {
            throw OAuthError.invalidCallback("Callback URL does not match registered redirect URI")
        }

        // 校验 state 与本次会话生成的随机数一致:授权服务器会原样回传 state,
        // 任意第三方构造的 primuse://?code=… 因拿不到本次 state 而被拒,
        // 阻断授权码注入 / 登录 CSRF(对无 PKCE 的百度尤为关键)。
        let returnedState = components.queryItems?.first(where: { $0.name == "state" })?.value
        guard let returnedState, constantTimeEquals(returnedState, expectedState) else {
            throw OAuthError.invalidCallback("State mismatch in callback URL")
        }

        // OAuth error callbacks must carry the same state before they are
        // accepted as belonging to this authorization session.
        if let error = components.queryItems?.first(where: { $0.name == "error" })?.value {
            let desc = components.queryItems?.first(where: { $0.name == "error_description" })?.value
            throw OAuthError.authorizationDenied(error, desc)
        }

        guard
            let code = components.queryItems?.first(where: { $0.name == "code" })?.value,
            !code.isEmpty
        else {
            throw OAuthError.invalidCallback("No authorization code in callback URL")
        }

        return code
    }

    // MARK: - Implicit grant

    /// 隐式授权(pCloud):token 在回调 URL 的 fragment 里,不经过 token 端点。
    /// 和授权码一样,先认回调地址、再认 state,state 对得上才看是成功还是拒绝。
    private func extractImplicitTokens(
        from url: URL,
        expectedState: String,
        config: CloudOAuthConfig
    ) throws -> CloudTokenManager.Tokens {
        guard OAuthCallbackURLMatcher.matches(
            url,
            registeredRedirectURI: config.redirectURI,
            callbackScheme: config.callbackURLScheme
        ) else {
            throw OAuthError.invalidCallback("Callback URL does not match registered redirect URI")
        }

        // 结果按规范在 fragment 里;个别拒绝回调把 error 放在 query,两处合起来看。
        var parameters = PCloudAPIProtocol.parameters(fromFragment: url.fragment)
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        where parameters[item.name] == nil {
            parameters[item.name] = item.value ?? ""
        }
        guard let returnedState = parameters["state"], constantTimeEquals(returnedState, expectedState) else {
            // pCloud 在用户拒绝时回跳不带任何参数(官方 SDK 也按拒绝处理),
            // 这时没有 state 可校验,但也没有任何凭据会被接受。
            if parameters.isEmpty { throw OAuthError.authorizationDenied("access_denied", nil) }
            throw OAuthError.invalidCallback("State mismatch in callback URL")
        }
        if let error = parameters["error"], !error.isEmpty {
            throw OAuthError.authorizationDenied(error, parameters["error_description"])
        }

        switch config.provider {
        case .pcloud:
            guard let authorization = PCloudAPIProtocol.authorization(from: parameters) else {
                plog("☁️ OAuth implicit callback without usable token keys=\(parameters.keys.sorted())")
                throw OAuthError.tokenExchangeFailed("No access_token or API host in callback")
            }
            plog("☁️ OAuth token OK provider=pcloud host=\(authorization.apiHost) location=\(authorization.locationID ?? "-")")
            // token 不过期、没有 refresh_token;账号所在区的 API 主机随 token 一起落钥匙串。
            return CloudTokenManager.Tokens(
                accessToken: authorization.accessToken,
                refreshToken: nil,
                expiresAt: nil,
                tokenType: parameters["token_type"] ?? "bearer",
                extra: authorization.credentialExtra
            )
        default:
            throw OAuthError.invalidConfiguration("Implicit grant is not supported for \(config.provider.rawValue)")
        }
    }

    // MARK: - Step 4: Exchange Code for Tokens

    func exchangeCodeForTokens(
        code: String,
        config: CloudOAuthConfig,
        codeVerifier: String?
    ) async throws -> CloudTokenManager.Tokens {
        guard let tokenURL = URL(string: config.tokenURL) else {
            throw OAuthError.invalidConfiguration("Invalid token URL")
        }

        var bodyParams: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": config.redirectURI,
            "client_id": config.clientId,
        ]

        if let codeVerifier {
            bodyParams["code_verifier"] = codeVerifier
        }

        if let secret = config.clientSecret, !secret.isEmpty {
            bodyParams["client_secret"] = secret
        }

        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30

        // Decide content type based on platform
        if config.tokenURL.contains("alipan.com") {
            // Aliyun Drive prefers JSON
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try SafeJSONSerialization.data(withJSONObject: bodyParams)
        } else if config.tokenURL.contains("guangyapan.com") {
            // 光鸭盘的 /v1/auth/token 收 JSON;账号域接口统一走 tokenHeaders
            // (携带 x-client-id、恒定 x-device-id、x-project-id 与 traceparent)。
            for (field, value) in GuangYaAPIProtocol.tokenHeaders(
                clientID: config.clientId,
                projectID: GuangYaAPIProtocol.bundledAppConfig()?.projectID
            ) {
                request.setValue(value, forHTTPHeaderField: field)
            }
            request.httpBody = try SafeJSONSerialization.data(withJSONObject: bodyParams)
        } else if config.tokenURL.contains("123pan.com") {
            // 123 云盘 oauth2/access_token 用 QueryString 传参(POST, body 空)+ Platform 头。
            var comps = URLComponents(string: config.tokenURL)!
            comps.queryItems = bodyParams.keys.sorted().map { URLQueryItem(name: $0, value: bodyParams[$0]) }
            guard let url = FormSafeQueryURLBuilder.url(from: comps) else {
                throw OAuthError.invalidConfiguration("Failed to build token URL")
            }
            request.url = url
            request.setValue("open_platform", forHTTPHeaderField: "Platform")
        } else {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            // Sort keys for stable, debuggable bodies, and use strict
            // x-www-form-urlencoded escaping (only unreserved chars stay raw).
            let bodyString = bodyParams.keys.sorted()
                .map { key in "\(key)=\(formURLEncode(bodyParams[key] ?? ""))" }
                .joined(separator: "&")
            request.httpBody = bodyString.data(using: .utf8)
        }

        // Log endpoint and parameter names only; codes and token bodies stay private.
        plog("☁️ OAuth token POST host=\(tokenURL.host ?? "?") path=\(tokenURL.path) paramKeys=\(bodyParams.keys.sorted())")

        let data: Data
        do {
            (data, _) = try await tokenRequests.data(for: request, clientID: config.clientId, session: tokenSession)
        } catch let failure as HTTPResponseFailure {
            let code = OAuthTokenRequests.providerErrorCode(in: failure.body)
            // 用户自己注册的应用配错了(回调地址、client)只有这段说明讲得清,已按日志规则脱敏。
            let message = OAuthTokenRequests.providerMessage(in: failure.body)
            plog("☁️ OAuth token HTTP \(failure.statusCode) error=\(code ?? "-") message=\(message ?? "-")")
            guard !failure.isRateLimitFailure,
                  CloudTokenRefreshPolicy.disposition(statusCode: failure.statusCode, providerErrorCode: code) == .permanent else {
                throw failure
            }
            throw OAuthError.tokenExchangeFailed(
                ["HTTP \(failure.statusCode)", code, message].compactMap { $0 }.joined(separator: ": ")
            )
        }

        var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        // 部分网盘(123 / 115 等)把 token 包在 {state/code/message, data:{…}} 里;
        // 顶层没有 access_token 但 data 里有,就解包。其余 provider 顶层直出,不受影响。
        if json["access_token"] == nil,
           let inner = json["data"] as? [String: Any], inner["access_token"] != nil {
            json = inner
        }

        guard let accessToken = json["access_token"] as? String else {
            let message = OAuthTokenRequests.providerMessage(in: data)
            plog("☁️ OAuth token response without access_token keys=\(json.keys.sorted()) message=\(message ?? "-")")
            throw OAuthError.tokenExchangeFailed(
                ["No access_token in response", message].compactMap { $0 }.joined(separator: ": ")
            )
        }

        let refreshToken = json["refresh_token"] as? String
        let expiresIn = json["expires_in"] as? TimeInterval ?? 3600
        let expiresAt = Date().addingTimeInterval(expiresIn)
        plog("☁️ OAuth token OK provider=\(providerName(for: config.tokenURL)) refresh=\(refreshToken != nil) expiresIn=\(Int(expiresIn))s")

        // Extract extra fields (e.g. drive_id for Aliyun, oauth_scope for Google Drive)
        var extra: [String: String] = [:]
        if let driveId = json["default_drive_id"] as? String {
            extra["drive_id"] = driveId
        }
        // 授权范围只对 Google Drive 有意义(区分整盘与已选文件),别的网盘不存。
        if config.provider == .googleDrive,
           let grantedScope = (json["scope"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !grantedScope.isEmpty {
            extra[GoogleDrivePickerPolicy.oauthScopeExtraKey] = grantedScope
        }

        return CloudTokenManager.Tokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            tokenType: json["token_type"] as? String,
            extra: extra.isEmpty ? nil : extra
        )
    }

    // MARK: - PKCE

    private struct PKCEChallenge {
        let verifier: String
        let challenge: String

        init() {
            // Generate 32-byte random verifier
            var buffer = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
            verifier = Data(buffer)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")

            // SHA-256 hash of verifier
            let verifierData = Data(verifier.utf8)
            let hash = SHA256.hash(data: verifierData)
            challenge = Data(hash)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
    }

    // MARK: - Helpers

    /// 生成加密随机的一次性 OAuth `state`(URL-safe base64,与 PKCE verifier 同样的
    /// CSPRNG 来源)。用于把回调绑定到本次授权会话,防授权码注入 / 登录 CSRF。
    private static func makeRandomState() -> String {
        var buffer = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
        return Data(buffer)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 定长时间比较,避免 state 校验泄漏时序信息。
    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
    }

    private func percentEncode(_ string: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    /// Strict `application/x-www-form-urlencoded` escaping: only unreserved
    /// characters (`A–Z a–z 0–9 - _ . ~`) stay raw, everything else gets
    /// percent-encoded. Matches what most OAuth providers — including Baidu —
    /// expect, where leaving `:` or `/` raw inside the body can cause the
    /// server to reject `redirect_uri` validation.
    private func formURLEncode(_ string: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return string.addingPercentEncoding(withAllowedCharacters: unreserved) ?? string
    }

    private func providerName(for tokenURL: String) -> String {
        if tokenURL.contains("baidu.com") { return "baidu" }
        if tokenURL.contains("alipan.com") { return "aliyun" }
        if tokenURL.contains("googleapis.com") { return "google" }
        if tokenURL.contains("microsoftonline.com") { return "onedrive" }
        if tokenURL.contains("dropboxapi.com") { return "dropbox" }
        return URL(string: tokenURL)?.host ?? "unknown"
    }
}

#if os(iOS)
extension OAuthService: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // ASWebAuthenticationSession calls this on main thread, but we need nonisolated for the protocol
        MainActor.assumeIsolated {
            WebAuthenticationReply.presentationWindow ?? ASPresentationAnchor()
        }
    }
}
#endif

/// 网页登录会话的一次性回执:完成回调与 `start()` 返回 false 都可能来报结果,后到的丢掉。
final class WebAuthenticationReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, any Error>?

    init(_ continuation: CheckedContinuation<URL, any Error>) { self.continuation = continuation }

    func finish(_ result: Result<URL, any Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<URL, any Error>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
    }

    #if os(iOS)
    /// 登录页挂在哪个窗口上。先只看窗口场景:车机场景也在前台时,别拿到它就当没有窗口。
    @MainActor
    static var presentationWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        return (active + scenes).lazy.compactMap(\.keyWindow).first
    }
    #endif
}

/// 协调任务取消与 `ASWebAuthenticationSession` 启动的竞态:无论取消先到还是后到,
/// 都能关闭系统认证会话并立刻以 `CancellationError` 结束等待。
final class WebAuthenticationCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var reply: WebAuthenticationReply?
    private var cancelSession: (@Sendable () -> Void)?

    func install(reply: WebAuthenticationReply, cancelSession: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            if cancelled { return false }
            self.reply = reply
            self.cancelSession = cancelSession
            return true
        }
    }

    func cancel() {
        let action: (WebAuthenticationReply?, (@Sendable () -> Void)?) = lock.withLock {
            cancelled = true
            let pair = (reply, cancelSession)
            reply = nil
            cancelSession = nil
            return pair
        }
        action.1?()
        action.0?.finish(.failure(CancellationError()))
    }
}

// MARK: - Errors

enum OAuthError: Error, LocalizedError {
    case invalidConfiguration(String)
    case userCancelled
    case authSessionFailed(String)
    case noCallbackURL
    case invalidCallback(String)
    case authorizationDenied(String, String?)
    case tokenExchangeFailed(String)
    /// Google 文件选择器回来时没有带回任何文件。
    case noFilesChosen

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return String(format: String(localized: "error_oauth_configuration %@"), message)
        case .userCancelled:
            return String(localized: "error_oauth_cancelled")
        case .authSessionFailed(let message):
            return String(format: String(localized: "error_oauth_session %@"), message)
        case .noCallbackURL:
            return String(localized: "error_oauth_missing_callback")
        case .invalidCallback(let message):
            return String(format: String(localized: "error_oauth_invalid_callback %@"), message)
        case .authorizationDenied(let error, let description):
            return String(
                format: String(localized: "error_oauth_denied %@ %@"),
                error,
                description ?? ""
            )
        case .tokenExchangeFailed(let message):
            return String(format: String(localized: "error_oauth_token_exchange %@"), message)
        case .noFilesChosen:
            return String(localized: "gdrive_no_files_chosen")
        }
    }
}

#if os(macOS)
extension OAuthService {
    func presentMacAuthSession(
        url: URL,
        callbackScheme: String,
        registeredRedirectURI: String,
        prefersEphemeralSession: Bool,
        bridge: MacOAuthBridge = .shared,
        timeout: TimeInterval = MacOAuthBridge.defaultTimeout,
        openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) async throws -> URL {
        if Task.isCancelled { throw OAuthError.userCancelled }
        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: OAuthError.userCancelled)
                    return
                }
                bridge.expectCallback(
                    id: requestID,
                    scheme: callbackScheme,
                    registeredRedirectURI: registeredRedirectURI,
                    timeout: timeout
                ) { @Sendable result in
                    switch result {
                    case .success(let callbackURL):
                        continuation.resume(returning: callbackURL)
                    case .failure(let err):
                        continuation.resume(throwing: err)
                    }
                }
                plog("☁️ OAuth NSWorkspace.open authURL callbackScheme=\(callbackScheme) differentAccountRequested=\(prefersEphemeralSession)")
                let opened = openURL(url)
                plog("☁️ OAuth NSWorkspace.open returned \(opened)")
                if !opened {
                    bridge.cancel(
                        id: requestID,
                        reason: .failure(OAuthError.authSessionFailed("Failed to open browser"))
                    )
                }
            }
        } onCancel: {
            Task { @MainActor in
                bridge.cancel(id: requestID)
            }
        }
    }
}

// MARK: - macOS OAuth callback bridge

/// macOS 上 OAuth 走系统浏览器,callback 通过 `primuse://` URL Scheme 回到 app。
/// PrimuseApp 的 `.onOpenURL` 会把 URL 转给 `handle(_:)`,这里负责唤醒等着
/// continuation 的 OAuth 请求。同一时间只支持一个未完成的请求(再次 expect
/// 会取消上一个),超过 600 秒未回调则自动超时清理。
@MainActor
final class MacOAuthBridge {
    static let shared = MacOAuthBridge()
    static let defaultTimeout: TimeInterval = 600

    private var pending: (@Sendable (Result<URL, Error>) -> Void)?
    private var pendingID: UUID?
    private var expectedScheme: String?
    private var registeredRedirectURI: String?
    private var timeoutTask: Task<Void, Never>?

    init() {}

    var hasPendingCallback: Bool { pending != nil }

    @discardableResult
    func expectCallback(
        id: UUID = UUID(),
        scheme: String,
        registeredRedirectURI: String,
        timeout: TimeInterval = defaultTimeout,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) -> UUID {
        cancel(reason: .failure(OAuthError.userCancelled))
        pendingID = id
        expectedScheme = scheme.lowercased()
        self.registeredRedirectURI = registeredRedirectURI
        pending = completion
        if timeout > 0 {
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                self?.cancel(
                    id: id,
                    reason: .failure(OAuthError.authSessionFailed("Timed out waiting for the browser"))
                )
            }
        }
        return id
    }

    /// 由 `PrimuseApp.onOpenURL` 调用。返回 true 表示已消费这个 URL。
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard
            let expectedScheme,
            let registeredRedirectURI,
            OAuthCallbackURLMatcher.matches(
                url,
                registeredRedirectURI: registeredRedirectURI,
                callbackScheme: expectedScheme
            )
        else {
            return false
        }
        let cb = clearPending()
        cb?(.success(url))
        return true
    }

    func cancel(id: UUID? = nil, reason: Result<URL, Error> = .failure(OAuthError.userCancelled)) {
        if let id, pendingID != id { return }
        let cb = clearPending()
        cb?(reason)
    }

    private func clearPending() -> (@Sendable (Result<URL, Error>) -> Void)? {
        timeoutTask?.cancel()
        timeoutTask = nil
        let cb = pending
        pending = nil
        pendingID = nil
        expectedScheme = nil
        registeredRedirectURI = nil
        return cb
    }
}
#endif
