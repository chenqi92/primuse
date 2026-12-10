import Foundation
import PrimuseKit

/// Last.fm 相似歌曲、相似艺人与简介客户端。相似结果返回 raw 数据,
/// 本地匹配交给 `SimilarTracksService`。
///
/// 不需要用户 sessionKey, 只用 application apiKey (内置在 AppSecrets)。
/// 同一 API key 的各端点共享请求节奏和服务端冷却。
/// 这里的方法都要 key 的持有者订阅 Last.fm Pro (见 `LastFmProGate`)。
struct LastFmSimilarAPI: Sendable {
    private let apiKey: @Sendable () -> String
    private let session: URLSession
    private let quotaRegistry: RequestQuotaRegistry
    private let proGate: LastFmProGate

    init(apiKey: @escaping @Sendable () -> String = { LastFmCredentialsStore.effectiveAPIKey() },
         session: URLSession = .shared, quotaRegistry: RequestQuotaRegistry = .shared,
         proGate: LastFmProGate = .shared) {
        self.apiKey = apiKey
        self.session = session
        self.quotaRegistry = quotaRegistry
        self.proGate = proGate
    }

    struct SimilarTrack: Sendable, Hashable {
        let title: String
        let artist: String
        /// 0~1 的相似度分数, Last.fm 内部按"听众重叠"计算。
        let match: Double
        let lastFmURL: URL?
    }

    enum SimilarError: LocalizedError {
        case missingAPIKey
        /// 这把 key 的持有者没订阅 Last.fm Pro。`usesOwnKey`: 用户在设置里填了自己的 key,
        /// 要订阅的是用户自己;否则是 App 内置的 key,用户自己订阅也没用。
        case proRequired(usesOwnKey: Bool)
        case api(code: Int, message: String, response: HTTPResponseFailure)
        case decode(String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return String(localized: "error_lastfm_api_key_missing")
            case .proRequired(let usesOwnKey):
                return String(localized: usesOwnKey ? "error_lastfm_pro_required_own_key" : "error_lastfm_pro_required")
            case .api(_, let message, _):
                return message
            case .decode(let message):
                return String(format: String(localized: "error_lastfm_decode %@"), message)
            }
        }
    }

    func libraryInsight(for subject: LibraryInsightSubject, languageCode: String) async throws -> LibraryInsightImportedDraft? {
        let key = apiKey()
        guard !key.isEmpty else { throw SimilarError.missingAPIKey }
        let language = LastFmLibraryInsight.language(languageCode)
        for code in language == "en" ? ["en"] : [language, "en"] {
            try Task.checkCancellation()
            guard var items = LastFmLibraryInsight.queryItems(for: subject, languageCode: code) else { return nil }
            items += [URLQueryItem(name: "api_key", value: key), URLQueryItem(name: "format", value: "json")]
            var components = URLComponents(string: "https://ws.audioscrobbler.com/2.0/")!
            components.queryItems = items
            let data: Data
            do {
                data = try await response(for: components.url!, apiKey: key)
            } catch SimilarError.api(let code, _, _) where code == 6 || code == 7 {
                return nil
            }
            try Task.checkCancellation()
            if let draft = try LastFmLibraryInsight.decode(data, for: subject) { return draft }
        }
        return nil
    }

    /// 拿一首歌的相似歌。`limit` 上限 100 (Last.fm 接口最大值)。
    func similarTracks(artist: String, track: String, limit: Int = 30) async throws -> [SimilarTrack] {
        let apiKey = apiKey()
        guard !apiKey.isEmpty else { throw SimilarError.missingAPIKey }
        var components = URLComponents(string: "https://ws.audioscrobbler.com/2.0/")!
        components.queryItems = [
            URLQueryItem(name: "method", value: "track.getSimilar"),
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "track", value: track),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 100)))),
            URLQueryItem(name: "autocorrect", value: "1"),
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "format", value: "json")
        ]
        return try await fetchList(url: components.url!, apiKey: apiKey, listKey: "similartracks", itemKey: "track")
    }

    /// `track.getSimilar` 没返回结果时降级用 (例如冷门歌)。
    func similarArtistTracks(artist: String, limit: Int = 30) async throws -> [SimilarTrack] {
        let apiKey = apiKey()
        guard !apiKey.isEmpty else { throw SimilarError.missingAPIKey }
        var components = URLComponents(string: "https://ws.audioscrobbler.com/2.0/")!
        components.queryItems = [
            URLQueryItem(name: "method", value: "artist.getSimilar"),
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 100)))),
            URLQueryItem(name: "autocorrect", value: "1"),
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "format", value: "json")
        ]
        // artist.getSimilar 返回的是相似艺术家 (不是 tracks), 我们 wrap 成 SimilarTrack
        // title 留空，调用方按 artist 匹配 library。
        let data = try await response(for: components.url!, apiKey: apiKey)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let container = json?["similarartists"] as? [String: Any],
              let items = container["artist"] as? [[String: Any]] else {
            throw SimilarError.decode("Missing similarartists.artist")
        }
        return items.compactMap { dict in
            guard let name = dict["name"] as? String, !name.isEmpty else { return nil }
            let match = (dict["match"] as? String).flatMap(Double.init) ?? 0
            let url = (dict["url"] as? String).flatMap(URL.init)
            return SimilarTrack(title: "", artist: name, match: match, lastFmURL: url)
        }
    }

    // MARK: - Private

    private func fetchList(url: URL, apiKey: String, listKey: String, itemKey: String) async throws -> [SimilarTrack] {
        let data = try await response(for: url, apiKey: apiKey)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let container = json?[listKey] as? [String: Any],
              let items = container[itemKey] as? [[String: Any]] else {
            throw SimilarError.decode("Missing \(listKey).\(itemKey)")
        }
        return items.compactMap { dict in
            guard let name = dict["name"] as? String, !name.isEmpty else { return nil }
            let artist = (dict["artist"] as? [String: Any])?["name"] as? String ?? ""
            let match = (dict["match"] as? String).flatMap(Double.init) ?? 0
            let lastFmURL = (dict["url"] as? String).flatMap(URL.init)
            return SimilarTrack(title: name, artist: artist, match: match, lastFmURL: lastFmURL)
        }
    }

    private func response(for url: URL, apiKey: String) async throws -> Data {
        let account = RequestQuota.Account(stableID: apiKey)
        // 不用共享冷却记「要 Pro」:上报也走这份额度,而上报不要 Pro。
        guard !proGate.isBlocked(account) else { throw proRequired(apiKey) }
        let quota = RequestQuota(service: .lastFM, url: url, account: account)!
        let request = URLRequest(url: url, timeoutInterval: 15)
        do {
            return try await quotaRegistry.execute(for: quota, replay: .idempotent, operation: {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                let retryAfter = HTTPResponseFailure.retryDelay(from: http)
                // Last.fm 的应用额度(29)写在错误体里,HTTP 200 和 400 都可能;先认它再看状态码,
                // 否则 400 + 29 会被当成普通拒绝,不建立共享冷却。
                let envelopeCode = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? Int
                if envelopeCode == 29 {
                    throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                        retryAfter: retryAfter ?? RequestQuota.Service.lastFM.policy.defaultCooldown,
                        isRateLimited: true, isRetryable: true)
                }
                guard (200...299).contains(http.statusCode) else {
                    throw HTTPResponseFailure(statusCode: http.statusCode, body: data, retryAfter: retryAfter)
                }
                if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   json["error"] is Int {
                    throw HTTPResponseFailure(statusCode: http.statusCode, body: data, retryAfter: retryAfter)
                }
                return data
            })
        } catch let failure as HTTPResponseFailure {
            if let json = (try? JSONSerialization.jsonObject(with: failure.body)) as? [String: Any],
               let code = json["error"] as? Int {
                let message = json["message"] as? String
                if LastFmProGate.isProRequired(code: code, message: message) {
                    proGate.block(account)
                    throw proRequired(apiKey)
                }
                throw SimilarError.api(code: code, message: message ?? "Last.fm error \(code)", response: failure)
            }
            throw failure
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    private func proRequired(_ apiKey: String) -> SimilarError {
        .proRequired(usesOwnKey: apiKey != AppSecrets.lastFmAPIKey)
    }
}

/// Last.fm 从 2026-12-01 起,上报和登录以外的方法(相似歌曲、相似艺人、简介、user.getInfo)
/// 只给持有者订阅了 Pro 的 API key 用,别的 key 调用被拒(公告写的是错误码 33)。
/// 被拒后这把 key 在 `retryInterval` 内不再发这类请求,到时再试一次:持有者开通 Pro 后
/// 不用重启或发版就能恢复。只在内存里记,重启 App 也会重新试。
final class LastFmProGate: @unchecked Sendable {
    static let shared = LastFmProGate()
    static let retryInterval: TimeInterval = 3600

    private let lock = NSLock()
    private var blockedUntil: [RequestQuota.Account: Date] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    func isBlocked(_ account: RequestQuota.Account) -> Bool {
        let now = now()
        return lock.withLock {
            guard let until = blockedUntil[account] else { return false }
            if until > now { return true }
            blockedUntil[account] = nil
            return false
        }
    }

    func block(_ account: RequestQuota.Account) {
        let until = now().addingTimeInterval(Self.retryInterval)
        lock.withLock { blockedUntil[account] = until }
    }

    /// 错误码 33 是公告里写的;Last.fm 还没公布最终的码,错误信息里单独出现 "Pro" 也算。
    /// 6 (没收录)的信息可能带上查询的歌名、艺人名,不看它的信息。
    static func isProRequired(code: Int, message: String?) -> Bool {
        if code == 33 { return true }
        guard code != 6, let message else { return false }
        return message.range(of: #"\bpro\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
