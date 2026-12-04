import CryptoKit
import Foundation

/// 「用 Palveni 账号登录」Palveni Connect:palveni.com 的授权码流程(PKCE,S256)。
///
/// 协议以 palveni.com 仓库的 `backend/internal/connect/service.go` 为准:
/// 1. 用系统的网页登录窗口打开 `https://palveni.com/connect/authorize?client_id&redirect_uri&code_challenge&
///    code_challenge_method=S256&state`(网站按浏览器语言加语言前缀),用户在网页上登录 palveni.com(可以用
///    Apple、Google、GitHub)并点「继续」;
/// 2. 网页回到 `primuse://palveni-connect?code=…&state=…`,点「取消」回到 `…?error=access_denied&state=…`;
/// 3. 60 秒内拿 code 和 verifier 到 `POST /api/connect/token` 换一张登录票据
///    (`{"ticket","expiresAt","provider"}`,错误是 `{"error":{"code","message"}}`);
/// 4. App 把票据交给 Palveni Connect:`exchange(provider: "palveni", ticket:)`。
///
/// 这里只放纯逻辑:生成 verifier、challenge 和 state,拼授权地址,认回调,拼换票据的请求,读回答。
/// verifier、code 和票据都是凭据,不存盘、不写日志。
public struct PalveniAccountAuthorization: Equatable, Sendable {
    /// palveni.com。
    public static let siteURL = URL(string: "https://palveni.com")!
    /// 在 palveni.com 登记的 App(`CONNECT_CLIENTS` 的默认值)。
    public static let clientID = "primuse"
    /// 登记的回调地址,必须一字不差。
    public static let redirectURI = "primuse://palveni-connect"
    public static let callbackScheme = "primuse"
    static let callbackHost = "palveni-connect"
    /// Palveni Connect 控制端配置里网站这个身份提供方的 id。
    public static let provider = "palveni"

    /// PKCE 的 code_verifier:43 个 base64url 字符(32 字节随机数)。
    public let codeVerifier: String
    /// 防止别人伪造回调:回来的 state 必须和这次发出去的一样。
    public let state: String

    public init(codeVerifier: String, state: String) {
        self.codeVerifier = codeVerifier
        self.state = state
    }

    /// 新的一次登录:verifier 和 state 各用 32 字节的系统随机数。
    public static func make() -> PalveniAccountAuthorization {
        var generator = SystemRandomNumberGenerator()
        return PalveniAccountAuthorization(
            verifierBytes: randomBytes(32, using: &generator),
            stateBytes: randomBytes(32, using: &generator)
        )
    }

    init(verifierBytes: [UInt8], stateBytes: [UInt8]) {
        self.init(codeVerifier: Self.base64URL(verifierBytes), state: Self.base64URL(stateBytes))
    }

    /// `base64url(SHA-256(code_verifier))`,不带填充。
    public var codeChallenge: String {
        Self.base64URL(Array(SHA256.hash(data: Data(codeVerifier.utf8))))
    }

    /// 授权页地址。参数值按 RFC 3986 的非保留字符之外一律百分号编码(回调地址写成 `primuse%3A%2F%2F…`)。
    public var authorizeURL: URL {
        let items: [(String, String)] = [
            ("client_id", Self.clientID),
            ("redirect_uri", Self.redirectURI),
            ("code_challenge", codeChallenge),
            ("code_challenge_method", "S256"),
            ("state", state),
        ]
        let query = items.map { "\($0.0)=\(Self.percentEncoded($0.1))" }.joined(separator: "&")
        return URL(string: Self.siteURL.absoluteString + "/connect/authorize?" + query)!
    }

    // MARK: - 回调

    /// 网页回到 App 时带回的结果。
    public enum CallbackOutcome: Equatable, Sendable {
        case code(String)
        /// 用户在网页上点了「取消」(`error=access_denied`)。
        case denied
        /// 网页说这次请求不对(`error=invalid_request` 等);`error` 原样带上。
        case rejected(error: String)
    }

    public enum CallbackProblem: Error, Equatable, Sendable {
        /// 不是 `primuse://palveni-connect`。
        case notThisCallback
        /// state 对不上:不是这一次登录的回调。
        case stateMismatch
        /// 没有 code,或者 code 的样子不对。
        case missingCode
    }

    /// 认一个回调地址:先认是不是这个回调、state 对不对,对上了才看是成功还是拒绝。不对时抛 `CallbackProblem`。
    public func outcome(of callback: URL) throws -> CallbackOutcome {
        guard let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.callbackScheme,
              components.host?.lowercased() == Self.callbackHost,
              components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/" else {
            throw CallbackProblem.notThisCallback
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let returned = value("state"), Self.constantTimeEquals(returned, state) else {
            throw CallbackProblem.stateMismatch
        }
        if let error = value("error") {
            return error == "access_denied" ? .denied : .rejected(error: error)
        }
        guard let code = value("code"), Self.isWellFormedCode(code) else { throw CallbackProblem.missingCode }
        return .code(code)
    }

    // MARK: - 换票据

    /// `POST /api/connect/token` 的请求(JSON)。
    public func tokenRequest(code: String) -> URLRequest {
        var request = URLRequest(url: URL(string: Self.siteURL.absoluteString + "/api/connect/token")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 30
        let body = TokenRequestBody(
            code: code,
            codeVerifier: codeVerifier,
            clientID: Self.clientID,
            redirectURI: Self.redirectURI,
            grantType: "authorization_code"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        request.httpBody = try? encoder.encode(body)
        return request
    }

    /// 换到的登录票据。
    public struct Ticket: Equatable, Sendable {
        public let ticket: String
        public let expiresAt: Date

        public init(ticket: String, expiresAt: Date) {
            self.ticket = ticket
            self.expiresAt = expiresAt
        }
    }

    /// 换票据没成。错误码见 palveni.com 的 `token`。
    public enum TokenFailure: Error, Equatable, Sendable {
        /// 参数格式不对(400 `invalid_request`)。
        case invalidRequest
        /// App 没登记(401 `invalid_client`)。
        case invalidClient
        /// 授权码不对、过期、用过了,或者 verifier、App、回调地址对不上(400 `invalid_grant`)。
        case invalidGrant
        /// 账号被封禁或邮箱还没验证(403 `account_unavailable`)。
        case accountUnavailable
        /// 网站还没配好签票据的密钥或暂时出错(503 `connect_unavailable`)。
        case unavailable
        /// 每个地址每分钟 30 次(429 `rate_limited`)。
        case rateLimited
        /// 其他回答;HTTP 状态和错误码原样带上。
        case server(status: Int, code: String)
    }

    /// 读 `/api/connect/token` 的回答。
    public static func ticket(status: Int, body: Data) -> Result<Ticket, TokenFailure> {
        if status == 200 {
            guard let answer = try? JSONDecoder().decode(TokenAnswer.self, from: body) else {
                return .failure(.server(status: status, code: "malformed_answer"))
            }
            let ticket = answer.ticket.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ticket.isEmpty, ticket.utf8.count <= 8_192, answer.expiresAt > 0 else {
                return .failure(.server(status: status, code: "malformed_answer"))
            }
            return .success(Ticket(ticket: ticket, expiresAt: Date(timeIntervalSince1970: TimeInterval(answer.expiresAt))))
        }
        let code = (try? JSONDecoder().decode(ErrorAnswer.self, from: body))?.error.code ?? ""
        switch code {
        case "invalid_request": return .failure(.invalidRequest)
        case "invalid_client": return .failure(.invalidClient)
        case "invalid_grant": return .failure(.invalidGrant)
        case "account_unavailable": return .failure(.accountUnavailable)
        case "connect_unavailable": return .failure(.unavailable)
        case "rate_limited": return .failure(.rateLimited)
        default: return .failure(status == 429 ? .rateLimited : .server(status: status, code: code))
        }
    }

    // MARK: - 内部

    private struct TokenRequestBody: Encodable {
        let code: String
        let codeVerifier: String
        let clientID: String
        let redirectURI: String
        let grantType: String

        enum CodingKeys: String, CodingKey {
            case code
            case codeVerifier = "code_verifier"
            case clientID = "client_id"
            case redirectURI = "redirect_uri"
            case grantType = "grant_type"
        }
    }

    private struct TokenAnswer: Decodable {
        let ticket: String
        let expiresAt: Int64
    }

    private struct ErrorAnswer: Decodable {
        struct Body: Decodable { let code: String }
        let error: Body
    }

    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBytes(_ count: Int, using generator: inout SystemRandomNumberGenerator) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    /// RFC 3986 的非保留字符。
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func percentEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /// 网站发的授权码:32 字节随机数的 base64url,43 个字符。
    static func isWellFormedCode(_ code: String) -> Bool {
        code.utf8.count == 43 && code.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x5F
        }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}
