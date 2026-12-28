import Foundation
import CryptoKit
import PrimuseKit

/// Last.fm scrobble provider。需要 API key + secret (Primuse 应用维护方持有,
/// 通过 xcconfig 注入 AppSecrets) + 用户 sessionKey (走 desktop auth flow 之后
/// 存 Keychain)。
///
/// API doc: https://www.last.fm/api
struct LastFmProvider: ScrobbleProvider {
    let id: ScrobbleProviderID = .lastFm

    /// API key/secret 由 Primuse 应用持有 (一份, 所有用户共用)。空字符串
    /// 表示构建时没注入凭证, 此时 validateCredentials 返回 false 让 settings
    /// UI 显示"未配置"。
    let apiKey: String
    let apiSecret: String
    /// 用户授权后拿到的永久 sessionKey (存 Keychain)。
    let sessionKey: String

    let requests: ScrobbleRequests
    let session: URLSession
    init(apiKey: String, apiSecret: String, sessionKey: String, session: URLSession = .shared, requests: ScrobbleRequests = .init()) {
        self.requests = requests
        self.apiKey = apiKey; self.apiSecret = apiSecret; self.sessionKey = sessionKey; self.session = session
    }

    private let baseURL = URL(string: "https://ws.audioscrobbler.com/2.0/")!

    var credentialFingerprint: String {
        ScrobbleCredentialFingerprint.of(id.rawValue, apiKey, sessionKey)
    }

    func validateCredentials() async -> Bool? {
        guard !apiKey.isEmpty, !apiSecret.isEmpty, !sessionKey.isEmpty else { return false }
        let params = ["method": "user.getInfo", "api_key": apiKey, "sk": sessionKey, "format": "json"]
        // Keep the session key in the POST body, never URLs or diagnostic output.
        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(params.sorted { $0.key < $1.key }
            .map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }.joined(separator: "&").utf8)
        do {
            let (data, http) = try await requests.send(request, session: session, service: .lastFM, account: apiKey) { data, response in
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let code = json?["error"] as? Int
                let delay = HTTPResponseFailure.retryDelay(from: response)
                if code != nil, code == 29 || delay != nil {
                    throw HTTPResponseFailure(statusCode: response.statusCode,
                        retryAfter: delay ?? RequestQuota.Service.lastFM.policy.defaultCooldown, isRateLimited: code == 29)
                }
                // A proxy's bare 403 is not evidence that the session is invalid. Neither is
                // user.getInfo refused for a key without Last.fm Pro (33): that stays unconfirmed.
                if let code, [4, 9, 10, 26].contains(code), delay == nil,
                   (200...499).contains(response.statusCode), response.statusCode != 429 {
                    throw ScrobbleError.invalidCredentials
                }
            }
            guard http.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["error"] == nil,
                  let user = json["user"] as? [String: Any],
                  let name = user["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return true
        } catch ScrobbleError.invalidCredentials {
            return false
        } catch {
            return nil
        }
    }

    func sendNowPlaying(_ entry: ScrobbleEntry) async throws {
        guard !apiKey.isEmpty else { throw ScrobbleError.notConfigured }
        var params: [String: String] = [
            "method": "track.updateNowPlaying",
            "artist": entry.artist,
            "track": entry.title,
            "api_key": apiKey,
            "sk": sessionKey
        ]
        if let album = entry.album { params["album"] = album }
        if let albumArtist = entry.albumArtist, !albumArtist.isEmpty { params["albumArtist"] = albumArtist }
        if let dur = entry.durationSec { params["duration"] = String(dur) }
        if let n = entry.trackNumber { params["trackNumber"] = String(n) }
        try await callSigned(method: "POST", params: params)
    }

    func submitListens(_ entries: [ScrobbleEntry]) async throws {
        guard !apiKey.isEmpty else { throw ScrobbleError.notConfigured }
        // Last.fm 一次请求最多 50 条 — 上层 ScrobbleQueue 应该已经分批,
        // 这里再 enforce 一遍防止意外超限被服务端 reject 整批。
        for batch in entries.chunked(by: 50) {
            var params: [String: String] = [
                "method": "track.scrobble",
                "api_key": apiKey,
                "sk": sessionKey
            ]
            for (i, e) in batch.enumerated() {
                params["artist[\(i)]"] = e.artist
                params["track[\(i)]"] = e.title
                params["timestamp[\(i)]"] = String(e.startedAt)
                if let album = e.album { params["album[\(i)]"] = album }
                if let albumArtist = e.albumArtist, !albumArtist.isEmpty { params["albumArtist[\(i)]"] = albumArtist }
                if let dur = e.durationSec { params["duration[\(i)]"] = String(dur) }
                if let n = e.trackNumber { params["trackNumber[\(i)]"] = String(n) }
            }
            try await callSigned(method: "POST", params: params)
        }
    }

    /// Web auth URL — 引导用户去 Last.fm 授权, 授权后回调到 cb URL 带 token。
    /// 然后用 auth.getSession 把 token 换 sessionKey 存 Keychain。
    static func makeAuthURL(apiKey: String, callback: URL) -> URL? {
        guard !apiKey.isEmpty else { return nil }
        var components = URLComponents(string: "https://www.last.fm/api/auth/")
        components?.queryItems = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "cb", value: callback.absoluteString)
        ]
        return components?.url
    }

    struct AuthorizedSession: Equatable {
        let key: String
        /// 账号名;auth.getSession 自带,不用再调要 Pro 的 user.getInfo。
        let username: String
    }

    /// Web auth 回调拿到 token 后调用, 把 token 换成永久 sessionKey。
    static func exchangeToken(token: String, apiKey: String, apiSecret: String,
                              session: URLSession = .shared) async throws -> AuthorizedSession {
        let params: [String: String] = [
            "method": "auth.getSession",
            "api_key": apiKey,
            "token": token,
            "format": "json"
        ]
        let signed = sign(params: params, secret: apiSecret)
        let provider = LastFmProvider(apiKey: apiKey, apiSecret: apiSecret, sessionKey: "", session: session)
        let (data, response) = try await provider.call(method: "POST", params: signed, signed: false)
        guard response.statusCode == 200 else {
            throw ScrobbleError.http(response.statusCode, String(data: data, encoding: .utf8))
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let authorized = json?["session"] as? [String: Any],
              let key = authorized["key"] as? String else {
            throw ScrobbleError.invalidResponse
        }
        let name = (authorized["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return AuthorizedSession(key: key, username: name)
    }

    // MARK: - Internal HTTP

    /// Last.fm write 操作 (POST) 必须带 api_sig 签名 + format=json。
    private func callSigned(method: String, params: [String: String]) async throws {
        var p = params
        p["api_sig"] = Self.sign(params: p, secret: apiSecret)["api_sig"]
        p["format"] = "json"
        let (data, response) = try await call(method: method, params: p, signed: true)
        guard 200..<300 ~= response.statusCode else {
            if response.statusCode == 429 { throw ScrobbleError.rateLimited }
            if [401, 403].contains(response.statusCode),
               let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let code = envelope["error"] as? Int, [4, 9, 10, 26].contains(code) {
                throw ScrobbleError.invalidCredentials
            }
            throw ScrobbleError.http(response.statusCode, String(data: data, encoding: .utf8))
        }
    }

    private func call(method: String, params: [String: String], signed: Bool) async throws -> (Data, HTTPURLResponse) {
        var request: URLRequest
        if method == "GET" {
            var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
            components.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
            request = URLRequest(url: components.url!)
        } else {
            request = URLRequest(url: baseURL)
            request.httpMethod = "POST"
            // 必须手动做 form-urlencoded 编码: URLComponents 走 RFC 3986,
            // "+" 是合法 query 字符不会被转义, 但 application/x-www-form-urlencoded
            // 下服务端会把 "+" 解成空格 -> 客户端按原始 "+" 算的 api_sig 与服务端
            // 按空格算的不匹配 (error 13 / HTTP 403), 含 "+" 的 title/artist/album
            // 会签名失败。用 alphanumerics + "-._~" 的 allowed 集合把 "+" 编成 %2B。
            let body = params
                .sorted { $0.key < $1.key }
                .map { "\(Self.formEncode($0.key))=\(Self.formEncode($0.value))" }
                .joined(separator: "&")
            request.httpBody = body.data(using: .utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        request.timeoutInterval = 30

        if signed {
            // Use the existing application-key quota shared with discovery.
            return try await requests.send(request, session: session, service: .lastFM, account: apiKey) { data, http in
                let retryAfter = HTTPResponseFailure.retryDelay(from: http)
                let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let code = envelope?["error"] as? Int
                if code == 29 {
                    throw HTTPResponseFailure(statusCode: http.statusCode,
                        retryAfter: retryAfter ?? RequestQuota.Service.lastFM.policy.defaultCooldown, isRateLimited: true)
                }
                // Match validateCredentials(): only explicit Last.fm auth error codes (4/9/10/26)
                // prove invalid credentials. A proxy/WAF bare 403 or 401 without Last.fm error JSON
                // must remain retryable with shared cooldown instead of locking out the session.
                if let code, [4, 9, 10, 26].contains(code), retryAfter == nil,
                   (200...499).contains(http.statusCode), http.statusCode != 429 {
                    throw ScrobbleError.invalidCredentials
                }
                // 8 = operation failed (try again), 11 = service offline, 16 = temporarily unavailable.
                if let code, [8, 11, 16].contains(code) {
                    throw HTTPResponseFailure(statusCode: http.statusCode, retryAfter: retryAfter, isRetryable: true)
                }
                if [401, 403].contains(http.statusCode) {
                    throw HTTPResponseFailure(statusCode: http.statusCode, retryAfter: retryAfter ?? 60, isRetryable: true)
                }
                guard (200...299).contains(http.statusCode), code != nil else { return }
                throw ScrobbleError.invalidResponse
            }
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ScrobbleError.network(error)
        }
        guard let http = response as? HTTPURLResponse else { throw ScrobbleError.invalidResponse }
        return (data, http)
    }

    /// application/x-www-form-urlencoded 转义: 只保留 unreserved 字符
    /// (alphanumerics + "-._~"), 其余 (含 "+"/空格) 一律 %XX 编码, 确保服务端
    /// 解出的值与客户端计算 api_sig 时的原始值一致。
    private static let formAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func formEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? s
    }

    /// Last.fm api_sig 算法: 把 params (除 format/callback) 按 key 字母序拼接
    /// "key1value1key2value2..." + apiSecret, 取 MD5 hex。
    static func sign(params: [String: String], secret: String) -> [String: String] {
        let exclude: Set<String> = ["format", "callback"]
        let sorted = params.filter { !exclude.contains($0.key) }.sorted { $0.key < $1.key }
        let str = sorted.map { "\($0.key)\($0.value)" }.joined() + secret
        let hash = Insecure.MD5.hash(data: Data(str.utf8))
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        var result = params
        result["api_sig"] = hex
        return result
    }
}

private extension Array {
    func chunked(by size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
