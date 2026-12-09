import Foundation

extension Pan115APIProtocol {
    /// 99(未登录)、401,以及 4014xxxx 这一族(40140123~40140126 是 access_token 格式错、签名错、
    /// 已失效、校验失败)。4010xxxx(参数缺失、设备码)与 4011xxxx(请求异常)不是 token 的问题。
    static func isAuthorizationCode(_ code: Int) -> Bool {
        code == 99 || code == 401 || (40_140_000...40_149_999).contains(code)
    }

    // MARK: 刷新 token

    public struct TokenGrant: Equatable, Sendable {
        public let accessToken: String
        public let refreshToken: String?
        public let expiresIn: TimeInterval?
        public let tokenType: String?

        public init(accessToken: String, refreshToken: String?, expiresIn: TimeInterval?, tokenType: String?) {
            self.accessToken = accessToken
            self.refreshToken = refreshToken
            self.expiresIn = expiresIn
            self.tokenType = tokenType
        }
    }

    public enum RefreshOutcome: Equatable, Sendable {
        case refreshed(TokenGrant)
        /// 刷新太频繁(40140117)或别的限流说法:稍后再试,refresh_token 本身还能用。
        case rateLimited
        /// refresh_token 格式或签名不对、已解除授权、已过期、已经被用过或被新的一对顶替(40140114~40140120):
        /// 只能重新拿一个。
        case invalidRefreshToken(code: Int?, message: String)
        /// 服务端暂时出错,或说成功却没给 token:refresh_token 没被认定失效,下次照样能试。
        case temporaryFailure(code: Int?, message: String)
    }

    static let refreshRateLimitedCode = 40_140_117
    static let invalidRefreshTokenCodes: Set<Int> = [40_140_114, 40_140_115, 40_140_116, 40_140_119, 40_140_120]
    /// 「请求异常需要重试」「access_token 刷新失败」。
    static let temporaryRefreshCodes: Set<Int> = [40_110_000, 40_140_121]

    /// 刷新 / 粘贴 refresh_token 换 token 的响应。只要 body 里有 access_token(且 `state` 不是假),就是成功:
    /// 服务端此时已经把旧的 refresh_token 作废,新的一对必须收下,不能因为别的字段(比如空的 `error`)丢掉。
    public static func refreshOutcome(_ data: Data) -> RefreshOutcome {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .temporaryFailure(code: nil, message: "")
        }
        let state = boolValue(json["state"])
        let code = businessCode(in: json)
        if state != false,
           let grant = tokenGrant(in: json["data"] as? [String: Any] ?? [:]) ?? tokenGrant(in: json) {
            return .refreshed(grant)
        }
        let message = providerMessage(in: json)
        if state == true || (state == nil && (code ?? 0) == 0) {
            return .temporaryFailure(code: code, message: message)
        }
        if let code {
            if code == refreshRateLimitedCode { return .rateLimited }
            if invalidRefreshTokenCodes.contains(code) || code == 99 {
                return .invalidRefreshToken(code: code, message: message)
            }
            if temporaryRefreshCodes.contains(code) { return .temporaryFailure(code: code, message: message) }
        }
        // 4014xxxx 这一族(应用、开发者、授权状态)没有一个是刷新一下就好的;放在说法判断前面,
        // 免得「超出授权应用个数上限」这类说法被当成限流。
        if let code, isAuthorizationCode(code) { return .invalidRefreshToken(code: code, message: message) }
        if mentionsRateLimit(message) { return .rateLimited }
        return .temporaryFailure(code: code, message: message)
    }

    static func tokenGrant(in payload: [String: Any]) -> TokenGrant? {
        guard let accessToken = nonEmptyString(payload["access_token"]) else { return nil }
        return TokenGrant(
            accessToken: accessToken,
            refreshToken: nonEmptyString(payload["refresh_token"]),
            expiresIn: doubleValue(payload["expires_in"]),
            tokenType: nonEmptyString(payload["token_type"])
        )
    }

    // MARK: 直链与列表字段

    public enum DownloadLink: Equatable, Sendable {
        case link(fileID: String, url: URL)
        /// `data` 里没有这个文件:pick_code 已经对不上文件了。
        case missingFile
        /// 有这个文件但没给地址(还在处理、被屏蔽等),不算文件不在。
        case unavailable(fileID: String)
    }

    /// downurl 响应:`{"data":{"<file_id>":{"url":{"url":"https://…"}}}}`。
    public static func downloadLink(in json: [String: Any]) -> DownloadLink {
        guard let payload = json["data"] as? [String: Any], let entry = payload.first else { return .missingFile }
        let fields = entry.value as? [String: Any] ?? [:]
        let rawLink = (fields["url"] as? [String: Any])?["url"] as? String ?? fields["url"] as? String
        guard let link = rawLink?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty,
              let url = URL(string: link) else { return .unavailable(fileID: entry.key) }
        return .link(fileID: entry.key, url: url)
    }

    /// 列表里的 `upt` / `uet`:Unix 秒(字符串或数字);误给成毫秒时也认。
    public static func date(fromTimestamp value: Any?) -> Date? {
        guard let seconds = doubleValue(value), seconds.isFinite, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds > 100_000_000_000 ? seconds / 1000 : seconds)
    }

    public static func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    // MARK: 私有

    /// `code` 优先;没有 `code` 时看 `errno`。
    static func businessCode(in json: [String: Any]) -> Int? {
        intValue(json["code"]) ?? intValue(json["errno"])
    }

    static func providerMessage(in json: [String: Any]) -> String {
        for key in ["message", "error", "msg", "error_msg"] {
            if let text = nonEmptyString(json[key]) { return String(text.prefix(300)) }
        }
        return ""
    }

    static func boolValue(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let value = value as? NSNumber { return value.boolValue }
        if let value = value as? String {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }
        return nil
    }

    static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    static func nonEmptyString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public extension Pan115APIProtocol {
    /// 同账号并发读取 115 CDN 直链(扫描读 CUE、回填读标签、封面与播放预读共用)的节奏:
    /// 多路无间隔打 `*.115cdn.net` 会触发边缘节点连续回 HTTP 403。
    static let cdnMinimumRequestInterval: TimeInterval = 0.15
    static let cdnMaximumConcurrentRequests = 2

    static func isCDNHost(_ host: String?) -> Bool {
        guard let lower = host?.lowercased(), !lower.isEmpty else { return false }
        return lower == "115cdn.net"
            || lower.hasSuffix(".115cdn.net")
            || lower == "115cdn.com"
            || lower.hasSuffix(".115cdn.com")
    }
}
