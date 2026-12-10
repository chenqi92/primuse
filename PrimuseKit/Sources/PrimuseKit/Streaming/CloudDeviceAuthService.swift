import CryptoKit
import Foundation

/// Apple TV 上的云盘授权:电视画二维码,手机扫码确认,电视轮询拿 token。
///
/// 与 iOS / macOS 的区别只在「怎么把用户送到提供方的授权页」这一段 —— 手机端拉
/// `ASWebAuthenticationSession`,电视端换成提供方的扫码 / 设备码通道。拿到 token 之后
/// 两边完全一样:同一个 `SourceCredential`,同一套 `StreamResolverRegistry` 刷新与播放。
public actor CloudDeviceAuthService {
    public static let shared = CloudDeviceAuthService()

    // Task-local so concurrent authorization flows retain independent expiry deadlines.
    private enum PollingContext {
        @TaskLocal static var deadline: TimeInterval?
    }

    private let session: URLSession
    /// pCloud 的 poll_token 轮询:请求在用户点同意之前一直挂着不回数据,
    /// 20 秒的空闲超时会把它掐断,所以单开一个按整段等待时长放宽的会话。
    private let longPollSession: URLSession
    private let quotaRegistry: RequestQuotaRegistry
    private let timing: RequestExecutor.Timing
    private let guangYaAppConfig: GuangYaAPIProtocol.AppConfig?
    private let guangYaDeviceIDProvider: @Sendable () -> String

    public init(
        session: URLSession? = nil,
        quotaRegistry: RequestQuotaRegistry = .shared,
        timing: RequestExecutor.Timing = .init(),
        guangYaAppConfig: GuangYaAPIProtocol.AppConfig? = nil,
        guangYaDeviceIDProvider: @escaping @Sendable () -> String = { GuangYaAPIProtocol.deviceIdentifier() }
    ) {
        self.quotaRegistry = quotaRegistry
        self.timing = timing
        self.guangYaAppConfig = guangYaAppConfig
        self.guangYaDeviceIDProvider = guangYaDeviceIDProvider
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        self.session = session ?? URLSession(configuration: configuration)
        if let session {
            self.longPollSession = session
        } else {
            let longPoll = URLSessionConfiguration.ephemeral
            longPoll.timeoutIntervalForRequest = PCloudAPIProtocol.pollAuthorizationLifetime + 30
            longPoll.timeoutIntervalForResource = PCloudAPIProtocol.pollAuthorizationLifetime + 60
            self.longPollSession = URLSession(configuration: longPoll)
        }
    }

    /// Wait for this device authorization while reporting scan progress to its UI.
    public func pollUntilFinished(_ authSession: CloudDeviceAuthSession, clientID: String, clientSecret: String?,
        onProgress: @escaping @MainActor @Sendable (CloudDeviceAuthProgress) -> Void = { _ in }
    ) async throws -> CloudDeviceAuthProgress {
        try Task.checkCancellation()
        guard authSession.expiresIn.isFinite, authSession.expiresIn > 0 else { return .expired }
        let deadline = timing.now() + authSession.expiresIn
        var interval = authSession.interval.isFinite ? max(1, authSession.interval) : 5
        var nextPoll = timing.now() + interval
        while timing.now() < deadline {
            // Chunk very long waits so untrusted durations never overflow a clock conversion.
            while timing.now() < min(nextPoll, deadline) {
                try await timing.sleep(min(60, min(nextPoll, deadline) - timing.now()))
                try Task.checkCancellation()
            }
            guard timing.now() < deadline else { return .expired }
            let progress: CloudDeviceAuthProgress
            do {
                progress = try await PollingContext.$deadline.withValue(deadline) {
                    try await poll(authSession, clientID: clientID, clientSecret: clientSecret)
                }
            }
            catch let failure as HTTPResponseFailure where failure.isRateLimitFailure {
                if OAuthTokenRequests.providerErrorCode(in: failure.body) == "slow_down" { interval += 5 }
                let retryAfter = failure.retryAfter ?? RequestQuota.Service.oauthToken.policy.defaultCooldown
                nextPoll = timing.now() + max(interval, retryAfter)
                continue
            } catch let error as URLError where error.code == .timedOut && timing.now() >= deadline {
                return .expired
            }
            try Task.checkCancellation()
            switch progress {
            case .slowDown: interval += 5
            case .pending: break
            case .scanned: await onProgress(progress)
            case .authorized, .denied, .expired: return progress
            }
            nextPoll = timing.now() + interval
        }
        return .expired
    }

    // MARK: - 开始授权

    public func begin(
        provider: MusicSourceType,
        clientID: String,
        clientSecret: String?
    ) async throws -> CloudDeviceAuthSession {
        guard let kind = CloudDeviceAuthSupport.kind(for: provider) else {
            throw CloudDeviceAuthError.unsupportedProvider(provider)
        }
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { throw CloudDeviceAuthError.missingClientCredentials }
        let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
        if CloudDeviceAuthSupport.requiresClientSecret(provider), secret?.isEmpty != false {
            throw CloudDeviceAuthError.missingClientCredentials
        }

        switch kind {
        case .deviceCode:
            return try await beginDeviceCode(provider: provider, clientID: trimmedID)
        case .qrCode:
            switch provider {
            case .aliyunDrive:
                return try await beginAliyun(clientID: trimmedID, clientSecret: secret ?? "")
            case .pan115:
                return try await beginPan115(clientID: trimmedID)
            default:
                throw CloudDeviceAuthError.unsupportedProvider(provider)
            }
        case .manualCode:
            return try beginDropbox(clientID: trimmedID)
        case .pollToken:
            return try beginPCloud(clientID: trimmedID)
        }
    }

    // MARK: - 轮询

    /// Poll once; use `pollUntilFinished` to enforce slow_down, cooldown and expiry across polls.
    public func poll(
        _ authSession: CloudDeviceAuthSession,
        clientID: String,
        clientSecret: String?
    ) async throws -> CloudDeviceAuthProgress {
        switch authSession.provider {
        case .baiduPan, .oneDrive, .googleDrive, .guangya:
            return try await pollDeviceCode(
                authSession, clientID: clientID, clientSecret: clientSecret
            )
        case .aliyunDrive:
            return try await pollAliyun(authSession, clientID: clientID, clientSecret: clientSecret)
        case .pan115:
            return try await pollPan115(authSession, clientID: clientID)
        case .dropbox:
            // Dropbox 没有设备码通道,授权码只能由用户从手机上抄到电视里。
            return .pending
        case .pcloud:
            return try await pollPCloud(authSession, clientID: clientID)
        default:
            throw CloudDeviceAuthError.unsupportedProvider(authSession.provider)
        }
    }

    /// Dropbox 这类「手机上回显授权码」的提供方:用户输完码后调用。
    public func redeemManualCode(
        _ authSession: CloudDeviceAuthSession,
        code: String,
        clientID: String,
        clientSecret: String?
    ) async throws -> CloudDeviceAuthResult {
        guard authSession.provider == .dropbox else {
            throw CloudDeviceAuthError.unsupportedProvider(authSession.provider)
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CloudDeviceAuthError.invalidResponse }
        var fields = [
            "code": trimmed,
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code_verifier": authSession.extra["code_verifier"] ?? "",
        ]
        if let secret = clientSecret, !secret.isEmpty { fields["client_secret"] = secret }
        let request = CloudDeviceAuthRequests.form(
            url: URL(string: "https://api.dropboxapi.com/oauth2/token")!,
            fields: fields
        )
        let data = try await send(request, clientID: clientID)
        guard var result = CloudDeviceAuthParsing.parseTokenResponse(data) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
        }
        result = Self.stamping(result, clientID: clientID, clientSecret: clientSecret)
        return result
    }

    // MARK: - 设备码(百度 / OneDrive / Google)

    private func beginDeviceCode(
        provider: MusicSourceType,
        clientID: String
    ) async throws -> CloudDeviceAuthSession {
        let scope = CloudDeviceAuthRequests.deviceCodeScope(for: provider)
        let request: URLRequest
        var sessionExtra: [String: String] = [:]
        switch provider {
        case .baiduPan:
            guard let url = CloudDeviceAuthRequests.get(
                "https://openapi.baidu.com/oauth/2.0/device/code",
                ["response_type": "device_code", "client_id": clientID, "scope": scope]
            ) else { throw CloudDeviceAuthError.cannotBuildURL }
            request = URLRequest(url: url)
        case .oneDrive:
            request = CloudDeviceAuthRequests.form(
                url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/devicecode")!,
                fields: ["client_id": clientID, "scope": scope]
            )
        case .googleDrive:
            request = CloudDeviceAuthRequests.form(
                url: URL(string: "https://oauth2.googleapis.com/device/code")!,
                fields: ["client_id": clientID, "scope": scope]
            )
        case .guangya:
            let config = try guangYaConfig(clientID: clientID)
            let deviceID = guangYaDeviceIDProvider()
            sessionExtra["device_id"] = deviceID
            request = CloudDeviceAuthRequests.json(
                url: GuangYaAPIProtocol.deviceCodeURL,
                body: GuangYaAPIProtocol.deviceCodeBody(config: config, scope: scope),
                headers: GuangYaAPIProtocol.deviceAuthHeaders(
                    config: config,
                    deviceID: deviceID
                )
            )
        default:
            throw CloudDeviceAuthError.unsupportedProvider(provider)
        }
        let data = try await send(request, clientID: clientID)
        guard let start = CloudDeviceAuthParsing.parseDeviceCodeStart(data) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
        }
        let payload = CloudDeviceAuthRequests.deviceAuthorizationURL(for: provider, start: start)
        guard let payload, !payload.isEmpty else {
            throw CloudDeviceAuthError.invalidResponse
        }
        return CloudDeviceAuthSession(
            provider: provider,
            kind: .deviceCode,
            qrCode: .content(payload),
            userCode: start.userCode,
            verificationURL: start.verificationURL ?? start.verificationURLComplete,
            handle: start.deviceCode,
            interval: start.interval,
            expiresIn: start.expiresIn,
            extra: sessionExtra
        )
    }

    private func pollDeviceCode(
        _ authSession: CloudDeviceAuthSession,
        clientID: String,
        clientSecret: String?
    ) async throws -> CloudDeviceAuthProgress {
        let request: URLRequest
        switch authSession.provider {
        case .baiduPan:
            guard let url = CloudDeviceAuthRequests.get(
                "https://openapi.baidu.com/oauth/2.0/token",
                [
                    "grant_type": "device_token",
                    "code": authSession.handle,
                    "client_id": clientID,
                    "client_secret": clientSecret ?? "",
                ]
            ) else { throw CloudDeviceAuthError.cannotBuildURL }
            request = URLRequest(url: url)
        case .oneDrive:
            request = CloudDeviceAuthRequests.form(
                url: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!,
                fields: [
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                    "client_id": clientID,
                    "device_code": authSession.handle,
                ]
            )
        case .googleDrive:
            var fields = [
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "client_id": clientID,
                "device_code": authSession.handle,
            ]
            if let clientSecret, !clientSecret.isEmpty { fields["client_secret"] = clientSecret }
            request = CloudDeviceAuthRequests.form(
                url: URL(string: "https://oauth2.googleapis.com/token")!, fields: fields
            )
        case .guangya:
            let config = try guangYaConfig(clientID: clientID)
            let deviceID = authSession.extra["device_id"]
                .flatMap(GuangYaAPIProtocol.normalizedDeviceIdentifier)
                ?? guangYaDeviceIDProvider()
            request = CloudDeviceAuthRequests.json(
                url: GuangYaAPIProtocol.tokenURL,
                body: GuangYaAPIProtocol.deviceTokenBody(
                    config: config,
                    deviceCode: authSession.handle
                ),
                headers: GuangYaAPIProtocol.deviceAuthHeaders(
                    config: config,
                    deviceID: deviceID
                )
            )
        default:
            throw CloudDeviceAuthError.unsupportedProvider(authSession.provider)
        }
        // 设备码端点在「还没授权」时按规范回 400 + error=authorization_pending,
        // 所以这里不能把非 2xx 当失败,必须先看 body。
        let data = try await send(request, clientID: clientID, allowingBodyErrors: true)
        guard let progress = CloudDeviceAuthParsing.parseDeviceCodePoll(data) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
        }
        if case .authorized(let result) = progress {
            return .authorized(Self.stamping(result, clientID: clientID, clientSecret: clientSecret))
        }
        return progress
    }

    // MARK: - 阿里云盘扫码

    private func beginAliyun(clientID: String, clientSecret: String) async throws -> CloudDeviceAuthSession {
        let request = CloudDeviceAuthRequests.json(
            url: URL(string: "https://openapi.alipan.com/oauth/authorize/qrcode")!,
            body: [
                "client_id": clientID,
                "client_secret": clientSecret,
                "scopes": CloudDeviceAuthRequests.aliyunScopes,
                "width": 430,
                "height": 430,
            ]
        )
        let data = try await send(request, clientID: clientID)
        guard let start = CloudDeviceAuthParsing.parseAliyunQRStart(data) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
        }
        guard let imageURL = URL(string: start.qrCodeURL), imageURL.scheme == "https" else {
            throw CloudDeviceAuthError.invalidResponse
        }
        return CloudDeviceAuthSession(
            provider: .aliyunDrive,
            kind: .qrCode,
            qrCode: .imageURL(imageURL),
            handle: start.sid,
            interval: 3,
            expiresIn: 180
        )
    }

    private func pollAliyun(
        _ authSession: CloudDeviceAuthSession,
        clientID: String,
        clientSecret: String?
    ) async throws -> CloudDeviceAuthProgress {
        guard let url = URL(string:
            "https://openapi.alipan.com/oauth/qrcode/\(authSession.handle)/status") else {
            throw CloudDeviceAuthError.cannotBuildURL
        }
        let data = try await send(URLRequest(url: url), clientID: clientID)
        guard let status = CloudDeviceAuthParsing.parseAliyunQRStatus(data) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
        }
        switch status {
        case .waiting: return .pending
        case .scanned: return .scanned
        case .expired: return .expired
        case .confirmed(let authCode):
            let exchange = CloudDeviceAuthRequests.json(
                url: URL(string: "https://openapi.alipan.com/oauth/access_token")!,
                body: [
                    "client_id": clientID,
                    "client_secret": clientSecret ?? "",
                    "grant_type": "authorization_code",
                    "code": authCode,
                ]
            )
            let tokenData = try await send(exchange, clientID: clientID)
            guard let result = CloudDeviceAuthParsing.parseTokenResponse(tokenData) else {
                throw CloudDeviceAuthError.providerRejected(Self.errorText(tokenData))
            }
            return .authorized(Self.stamping(result, clientID: clientID, clientSecret: clientSecret))
        }
    }

    // MARK: - 115 扫码

    private func beginPan115(clientID: String) async throws -> CloudDeviceAuthSession {
        let verifier = Self.makeCodeVerifier()
        let request = CloudDeviceAuthRequests.form(
            url: URL(string: "https://passportapi.115.com/open/authDeviceCode")!,
            fields: [
                "client_id": clientID,
                "code_challenge": Self.codeChallenge(for: verifier),
                "code_challenge_method": "sha256",
            ]
        )
        let data = try await send(request, clientID: clientID)
        guard let start = CloudDeviceAuthParsing.parsePan115QRStart(data) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
        }
        return CloudDeviceAuthSession(
            provider: .pan115,
            kind: .qrCode,
            qrCode: .content(start.qrPayload),
            handle: start.uid,
            interval: 3,
            expiresIn: 300,
            extra: ["time": start.time, "sign": start.sign, "code_verifier": verifier]
        )
    }

    private func pollPan115(
        _ authSession: CloudDeviceAuthSession,
        clientID: String
    ) async throws -> CloudDeviceAuthProgress {
        guard let url = CloudDeviceAuthRequests.get(
            "https://qrcodeapi.115.com/get/status/",
            [
                "uid": authSession.handle,
                "time": authSession.extra["time"] ?? "",
                "sign": authSession.extra["sign"] ?? "",
            ]
        ) else { throw CloudDeviceAuthError.cannotBuildURL }
        let data = try await send(URLRequest(url: url), clientID: clientID)
        guard CloudDeviceAuthParsing.pan115IsConfirmed(data) else {
            guard let progress = CloudDeviceAuthParsing.parsePan115QRStatus(data) else {
                throw CloudDeviceAuthError.providerRejected(Self.errorText(data))
            }
            return progress
        }
        let exchange = CloudDeviceAuthRequests.form(
            url: URL(string: "https://passportapi.115.com/open/deviceCodeToToken")!,
            fields: [
                "uid": authSession.handle,
                "code_verifier": authSession.extra["code_verifier"] ?? "",
            ]
        )
        let tokenData = try await send(exchange, clientID: clientID)
        guard let result = CloudDeviceAuthParsing.parsePan115Token(tokenData) else {
            throw CloudDeviceAuthError.providerRejected(Self.errorText(tokenData))
        }
        // 115 刷新只认 refresh_token,不需要 client_secret,但 client_id 仍要留着
        // 供重新授权时复用。
        return .authorized(Self.stamping(result, clientID: clientID, clientSecret: nil))
    }

    // MARK: - Dropbox(手机授权 + 电视手输授权码)

    private func beginDropbox(clientID: String) throws -> CloudDeviceAuthSession {
        let verifier = Self.makeCodeVerifier()
        // 不带 redirect_uri:Dropbox 会在授权成功后直接把授权码显示在网页上,
        // 由用户抄进电视 —— 这是 Dropbox 官方为无浏览器设备提供的做法。
        guard let url = CloudDeviceAuthRequests.get(
            "https://www.dropbox.com/oauth2/authorize",
            [
                "client_id": clientID,
                "response_type": "code",
                "token_access_type": "offline",
                "code_challenge": Self.codeChallenge(for: verifier),
                "code_challenge_method": "S256",
                "scope": CloudDeviceAuthRequests.dropboxScopes.joined(separator: " "),
            ]
        ) else { throw CloudDeviceAuthError.cannotBuildURL }
        return CloudDeviceAuthSession(
            provider: .dropbox,
            kind: .manualCode,
            qrCode: .content(url.absoluteString),
            verificationURL: url.absoluteString,
            handle: "",
            interval: 5,
            expiresIn: 900,
            extra: ["code_verifier": verifier]
        )
    }

    // MARK: - pCloud(poll_token)

    private func beginPCloud(clientID: String) throws -> CloudDeviceAuthSession {
        let requestID = PCloudAPIProtocol.makeRequestID()
        guard let url = PCloudAPIProtocol.pollAuthorizeURL(clientID: clientID, requestID: requestID) else {
            throw CloudDeviceAuthError.cannotBuildURL
        }
        // 授权网址里带着 40 位请求号,没法手输,电视上只画二维码,不列网址。
        return CloudDeviceAuthSession(
            provider: .pcloud,
            kind: .pollToken,
            qrCode: .content(url.absoluteString),
            handle: requestID,
            interval: 2,
            expiresIn: PCloudAPIProtocol.pollAuthorizationLifetime
        )
    }

    private enum PCloudPollAttempt: Sendable {
        case authorized(PCloudAPIProtocol.Authorization)
        case rejected(PCloudAPIProtocol.Envelope)
        case waiting
    }

    /// 美国、欧洲两区各挂一个长连接,谁先回 token 用谁;都到点没回就算还在等,
    /// 由 `pollUntilFinished` 再挂下一轮。两区都明确拒绝(client_id 不对之类)才报错,
    /// 只有一区拒绝时继续等另一区 —— 账号在哪个区事先不知道。
    ///
    /// 长连接不走 token 端点的公共配额:那份配额同一时间只放一个请求、30 秒就超时,
    /// 而这里一个请求要挂到用户点同意为止,占着它会把其他云盘的 token 刷新全部堵住。
    private func pollPCloud(
        _ authSession: CloudDeviceAuthSession,
        clientID: String
    ) async throws -> CloudDeviceAuthProgress {
        let remaining = PollingContext.deadline.map { $0 - timing.now() } ?? authSession.expiresIn
        guard remaining > 1 else { return .expired }
        let timeout = min(remaining, PCloudAPIProtocol.pollAuthorizationLifetime)
        let session = longPollSession
        let requestID = authSession.handle
        let authorization = try await withThrowingTaskGroup(
            of: PCloudPollAttempt.self
        ) { group -> PCloudAPIProtocol.Authorization? in
            for host in PCloudAPIProtocol.apiHosts {
                group.addTask {
                    try await Self.longPollPCloud(
                        host: host, clientID: clientID, requestID: requestID,
                        timeout: timeout, session: session
                    )
                }
            }
            var rejections: [PCloudAPIProtocol.Envelope] = []
            for try await attempt in group {
                switch attempt {
                case .authorized(let authorization):
                    group.cancelAll()
                    return authorization
                case .rejected(let envelope):
                    rejections.append(envelope)
                case .waiting:
                    break
                }
            }
            if rejections.count == PCloudAPIProtocol.apiHosts.count, let first = rejections.first {
                throw CloudDeviceAuthError.providerRejected("\(first.result) \(first.message)")
            }
            return nil
        }
        guard let authorization else { return .pending }
        var credential = SourceCredential()
        credential.token = authorization.accessToken
        // 账号所在区的 API 主机随 token 一起落钥匙串,之后列目录、取直链都打这台。
        credential.extra = authorization.credentialExtra
        // pCloud 的 token 不过期,也没有 refresh_token。
        let result = CloudDeviceAuthResult(credential: credential, expiresAt: nil, tokenType: "bearer")
        return .authorized(Self.stamping(result, clientID: clientID, clientSecret: nil))
    }

    private static func longPollPCloud(
        host: String,
        clientID: String,
        requestID: String,
        timeout: TimeInterval,
        session: URLSession
    ) async throws -> PCloudPollAttempt {
        guard let url = PCloudAPIProtocol.pollTokenURL(host: host, clientID: clientID, requestID: requestID) else {
            throw CloudDeviceAuthError.cannotBuildURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut || error.code == .networkConnectionLost {
            // 挂到点或中途断开都只说明这一轮没等到,下一轮重新挂。
            return .waiting
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            // 网关替上游掐断长连接时回的 502 / 504 之类,同样只是这一轮没等到。
            return .waiting
        }
        switch PCloudAPIProtocol.parsePollResponse(data, answeringHost: host) {
        case .authorized(let authorization):
            return .authorized(authorization)
        case .rejected(let envelope):
            return .rejected(envelope)
        case nil:
            return .rejected(.init(result: -1, message: errorText(data)))
        }
    }

    // MARK: - 传输与小工具

    private func send(_ request: URLRequest, clientID: String, allowingBodyErrors: Bool = false) async throws -> Data {
        guard let url = request.url, let quota = OAuthTokenRequests.quota(for: url, clientID: clientID) else {
            throw CloudDeviceAuthError.cannotBuildURL
        }
        let session = self.session
        let timing = self.timing
        let deadline = PollingContext.deadline
        let remaining = deadline.map { $0 - timing.now() }
        if let remaining, remaining <= 0 { throw URLError(.timedOut) }
        return try await quotaRegistry.execute(for: quota, replay: .never, timeout: remaining, operation: {
            if let deadline, timing.now() >= deadline { throw URLError(.timedOut) }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudDeviceAuthError.invalidResponse }
            let delay = HTTPResponseFailure.retryDelay(from: http, now: timing.date())
            let slowing = allowingBodyErrors && CloudDeviceAuthParsing.parseDeviceCodePoll(data) == .slowDown
            if slowing, delay != nil || http.statusCode == 429 {
                throw HTTPResponseFailure(statusCode: http.statusCode, body: Data(#"{"error":"slow_down"}"#.utf8),
                    retryAfter: delay, isRateLimited: true)
            }
            if (200...299).contains(http.statusCode) { return data }
            // Pending/denied are provider body states, not transport errors.
            // An explicit HTTP cooldown takes precedence over those body statuses.
            if allowingBodyErrors, delay == nil, [400, 401, 403, 428].contains(http.statusCode) { return data }
            throw HTTPResponseFailure(statusCode: http.statusCode, retryAfter: delay)
        })
    }

    /// 光鸭的设备码接口除 client_id 外还要 project_id。project_id 与 sign_secret
    /// 一样是构建期注入的接入方信息;调用方传进来的 clientID 优先(用户自带凭据时),
    /// 没传就用内置的那一份。
    private func guangYaConfig(clientID: String) throws -> GuangYaAPIProtocol.AppConfig {
        guard let bundled = guangYaAppConfig ?? GuangYaAPIProtocol.bundledAppConfig() else {
            throw CloudDeviceAuthError.missingClientCredentials
        }
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != bundled.clientID else { return bundled }
        return GuangYaAPIProtocol.AppConfig(
            clientID: trimmed,
            projectID: bundled.projectID,
            signSecret: bundled.signSecret
        )
    }

    private static func errorText(_ data: Data) -> String {
        String(data: data.prefix(512), encoding: .utf8) ?? ""
    }

    /// 把 client 凭据留在 credential 里,后续 token 过期时 `CloudDriveStreamResolver`
    /// 才能自己拿 refresh_token 换新的,不用再把用户拉回扫码页。
    private static func stamping(
        _ result: CloudDeviceAuthResult,
        clientID: String,
        clientSecret: String?
    ) -> CloudDeviceAuthResult {
        var credential = result.credential
        credential.clientID = clientID
        if let clientSecret, !clientSecret.isEmpty { credential.clientSecret = clientSecret }
        return CloudDeviceAuthResult(
            credential: credential,
            expiresAt: result.expiresAt,
            tokenType: result.tokenType
        )
    }

    static func makeCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return base64URL(Data(bytes))
    }

    static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
