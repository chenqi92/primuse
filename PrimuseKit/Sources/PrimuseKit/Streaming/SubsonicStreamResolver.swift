import CryptoKit
import Foundation

public enum SubsonicResponseCompatibility {
    /// Some compatible servers serialize XML attributes into an `_attributes`
    /// object even when `f=json` is requested. Flatten those objects so the
    /// regular Subsonic models can decode both response shapes.
    public static func normalizedJSONData(_ data: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data)
        let normalized = normalize(object)
        return try JSONSerialization.data(withJSONObject: normalized)
    }

    public static func shouldRetryWithEncodedPassword(
        errorCode: Int,
        alreadyUsingEncodedPassword: Bool
    ) -> Bool {
        errorCode == 41 && alreadyUsingEncodedPassword == false
    }

    private static func normalize(_ value: Any) -> Any {
        if let array = value as? [Any] {
            return array.map(normalize)
        }

        guard let dictionary = value as? [String: Any] else {
            return value
        }

        var result: [String: Any] = [:]
        if let attributes = dictionary["_attributes"] as? [String: Any] {
            for (key, attributeValue) in attributes {
                result[key] = normalize(attributeValue)
            }
        }

        for (key, childValue) in dictionary where key != "_attributes" {
            result[key] = normalize(childValue)
        }
        return result
    }
}

/// Subsonic / OpenSubsonic 家族(Subsonic / Navidrome / Airsonic / gonic)的流式解析。
///
/// 通用 Subsonic 先探测 token 鉴权，仅在服务端返回 41 时回退编码密码。
/// 认证方式按来源、地址与凭据缓存，流 URL 仍可交给播放器直接使用。
public actor SubsonicStreamResolver: StreamResolver {
    static let apiVersion = "1.16.1"
    static let airsonicAPIVersion = "1.15.0"
    static let clientName = "Primuse"
    static let transcodeBitRate = 320   // WMA → 服务端转码 mp3 的目标码率 kbps

    private struct AuthenticationIdentity: Equatable, Sendable {
        let base: URL
        let username: String
        let passwordHash: SHA256.Digest
    }

    private struct AuthenticationEntry {
        let identity: AuthenticationIdentity
        let usesEncodedPassword: Bool
    }

    private struct AuthenticationRun {
        let id: UUID
        let identity: AuthenticationIdentity
        let task: Task<Bool, Error>
    }

    private struct PingEnvelope: Decodable {
        struct Response: Decodable {
            struct APIError: Decodable { let code: Int }
            let status: String
            let error: APIError?
        }
        let response: Response
        enum CodingKeys: String, CodingKey { case response = "subsonic-response" }
    }

    private enum AuthenticationError: Error { case tokenUnsupported }

    private let session: URLSession
    private var authentication: [String: AuthenticationEntry] = [:]
    private var authenticationRuns: [String: AuthenticationRun] = [:]

    public init(session: URLSession? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        self.session = session ?? StreamResolverSessionFactory.make(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    public func invalidateSession(sourceID: String) async {
        authentication[sourceID] = nil
        authenticationRuns.removeValue(forKey: sourceID)?.task.cancel()
    }

    public func streamURL(for song: Song,
                          source: MusicSource,
                          credential: SourceCredential?) async throws -> URL {
        try Task.checkCancellation()
        let username = credential?.username ?? source.username ?? ""
        guard let password = credential?.password, !password.isEmpty, !username.isEmpty else {
            throw StreamResolveError.missingCredential
        }
        guard let base = Self.makeBaseURL(host: source.host ?? "", port: source.port,
                                          useSsl: source.useSsl, basePath: source.basePath) else {
            throw StreamResolveError.cannotBuildURL
        }
        guard let songID = Self.songID(from: song.filePath) else {
            throw StreamResolveError.cannotBuildURL
        }
        let salt = Self.randomSalt()
        let token = Self.md5Hex(password + salt)
        let apiVersion = source.type == .airsonic ? Self.airsonicAPIVersion : Self.apiVersion
        let usesEncodedPassword: Bool
        if source.type == .subsonic || source.type == .zspace {
            usesEncodedPassword = try await negotiatedAuthentication(
                sourceID: source.id, base: base, username: username, password: password
            )
        } else {
            usesEncodedPassword = source.type == .airsonic
        }
        try Task.checkCancellation()
        let encodedPassword = usesEncodedPassword ? Self.hexEncoded(password) : nil
        // 本地能解的格式取原文件(format=raw);WMA 让服务端转码 mp3 渐进流。
        let transcode = song.fileFormat == .wma
        guard let url = Self.streamURL(base: base, username: username, token: token, salt: salt,
                                       songID: songID, transcode: transcode, apiVersion: apiVersion,
                                       encodedPassword: encodedPassword) else {
            throw StreamResolveError.cannotBuildURL
        }
        return url
    }

    private func negotiatedAuthentication(
        sourceID: String, base: URL, username: String, password: String
    ) async throws -> Bool {
        let identity = AuthenticationIdentity(
            base: base, username: username, passwordHash: SHA256.hash(data: Data(password.utf8))
        )
        if let cached = authentication[sourceID], cached.identity == identity {
            return cached.usesEncodedPassword
        }
        if let run = authenticationRuns[sourceID], run.identity == identity {
            return try await CloudResolverRequests.wait(for: run.task)
        }
        authentication[sourceID] = nil
        authenticationRuns.removeValue(forKey: sourceID)?.task.cancel()
        let id = UUID()
        let task = Task<Bool, Error> { [self] in
            defer {
                if authenticationRuns[sourceID]?.id == id { authenticationRuns[sourceID] = nil }
            }
            var usesEncodedPassword = false
            do {
                try await ping(base: base, username: username, password: password, usesEncodedPassword: false)
            } catch AuthenticationError.tokenUnsupported {
                try Task.checkCancellation()
                usesEncodedPassword = true
                try await ping(base: base, username: username, password: password, usesEncodedPassword: true)
            }
            try Task.checkCancellation()
            guard authenticationRuns[sourceID]?.id == id else { throw StreamResolveError.authFailed }
            authentication[sourceID] = AuthenticationEntry(
                identity: identity, usesEncodedPassword: usesEncodedPassword
            )
            return usesEncodedPassword
        }
        authenticationRuns[sourceID] = AuthenticationRun(id: id, identity: identity, task: task)
        return try await CloudResolverRequests.wait(for: task)
    }

    private func ping(
        base: URL, username: String, password: String, usesEncodedPassword: Bool
    ) async throws {
        let url = ProxyPrefixedBasePathPolicy.appending("rest/ping.view", to: base)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw StreamResolveError.cannotBuildURL
        }
        var query = [URLQueryItem(name: "u", value: username)]
        if usesEncodedPassword {
            query.append(URLQueryItem(name: "p", value: "enc:\(Self.hexEncoded(password))"))
        } else {
            let salt = Self.randomSalt()
            query.append(URLQueryItem(name: "t", value: Self.md5Hex(password + salt)))
            query.append(URLQueryItem(name: "s", value: salt))
        }
        query += [
            URLQueryItem(name: "v", value: Self.apiVersion),
            URLQueryItem(name: "c", value: Self.clientName),
            URLQueryItem(name: "f", value: "json"),
        ]
        components.queryItems = query
        guard let url = FormSafeQueryURLBuilder.url(from: components) else {
            throw StreamResolveError.cannotBuildURL
        }
        var request = URLRequest(url: url)
        request.setValue("Primuse/1.0", forHTTPHeaderField: "User-Agent")
        let executor = ServerRequestScheduler.shared.executor(baseURL: base, account: "subsonic:" + username)
        let readRequest = SourceCustomHeaderStore.shared.normalizing(request)
        let (data, _) = try await executor.execute(replay: .idempotent) { [session] in
            try await StreamResolverHTTPTransport.data(for: readRequest, session: session, maximumBytes: 64 * 1_024)
        }
        try Task.checkCancellation()
        let normalized = try SubsonicResponseCompatibility.normalizedJSONData(data)
        let response = try JSONDecoder().decode(PingEnvelope.self, from: normalized).response
        guard response.status.caseInsensitiveCompare("ok") != .orderedSame else { return }
        let code = response.error?.code ?? -1
        if SubsonicResponseCompatibility.shouldRetryWithEncodedPassword(
            errorCode: code, alreadyUsingEncodedPassword: usesEncodedPassword
        ) {
            throw AuthenticationError.tokenUnsupported
        }
        if [40, 41, 50].contains(code) { throw StreamResolveError.authFailed }
        throw StreamResolveError.badServerResponse(code)
    }

    // MARK: - 纯函数(可单测)

    /// 构造 `{base}/rest/stream.view?u=&t=&s=&v=&c=&f=json&id=&format=...`。
    /// salt 作参数注入以便测试断言固定输出。
    static func streamURL(base: URL, username: String, token: String, salt: String,
                          songID: String, transcode: Bool, bitRate: Int = transcodeBitRate,
                          apiVersion: String = apiVersion, encodedPassword: String? = nil) -> URL? {
        let url = ProxyPrefixedBasePathPolicy.appending("rest/stream.view", to: base)
        guard var comp = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var items = [
            URLQueryItem(name: "u", value: username),
        ]
        if let encodedPassword {
            items.append(URLQueryItem(name: "p", value: "enc:\(encodedPassword)"))
        } else {
            items.append(URLQueryItem(name: "t", value: token))
            items.append(URLQueryItem(name: "s", value: salt))
        }
        items.append(URLQueryItem(name: "v", value: apiVersion))
        items.append(URLQueryItem(name: "c", value: clientName))
        items.append(URLQueryItem(name: "f", value: "json"))
        items.append(URLQueryItem(name: "id", value: songID))
        if transcode {
            items.append(URLQueryItem(name: "format", value: "mp3"))
            items.append(URLQueryItem(name: "maxBitRate", value: String(bitRate)))
        } else {
            items.append(URLQueryItem(name: "format", value: "raw"))
        }
        comp.queryItems = items
        return FormSafeQueryURLBuilder.url(from: comp)
    }

    /// host 可能已含 scheme / 端口 / 路径;basePath 接在它后面。返回不含 /rest
    /// 的基址。host 自带的那截路径以前在第一个 `/` 处被截掉,反代前缀写在地址
    /// 栏里时整段就丢了。
    static func makeBaseURL(host: String, port: Int?, useSsl: Bool, basePath: String?) -> URL? {
        let address = ProxyPrefixedBasePathPolicy.splitAddress(host)
        // 裸 IPv6 字面量自带冒号,旧的 `!h.contains(":")` 判断会把端口整个丢掉。
        let split = NetworkHostAuthority.splitHostAndPort(address.authority)
        guard let hostPort = NetworkHostAuthority.authority(
            host: split.host,
            port: split.port ?? port
        ) else { return nil }
        return ProxyPrefixedBasePathPolicy.baseURL(
            scheme: address.scheme ?? (useSsl ? "https" : "http"),
            authority: hostPort,
            hostPath: address.pathPrefix,
            basePath: basePath
        )
    }

    /// 从 `/songs/{id}.{suffix}` 形式的 filePath 取回服务端 songID（保留桥接源 ID 中可能出现的 `/` 或 `.`）。
    public static func songID(from filePath: String) -> String? {
        if filePath.hasPrefix("/songs/") {
            let body = String(filePath.dropFirst("/songs/".count))
            guard !body.isEmpty else { return nil }
            if let dot = body.lastIndex(of: "."), dot > body.startIndex {
                let ext = String(body[body.index(after: dot)...]).lowercased()
                if AudioFormat.from(fileExtension: ext) != nil || ext == "strm" || ext == "raw" {
                    let stripped = String(body[..<dot])
                    return stripped.isEmpty ? nil : stripped
                }
            }
            return body
        }
        let last = (filePath as NSString).lastPathComponent
        guard !last.isEmpty else { return nil }
        let id = (last as NSString).deletingPathExtension
        return id.isEmpty ? nil : id
    }

    static func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func hexEncoded(_ value: String) -> String {
        value.utf8.map { String(format: "%02x", $0) }.joined()
    }

    static func randomSalt() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

public typealias SubsonicLyricsReadResult = ServerLyricsReadResult

/// Lightweight Subsonic lyrics reader shared by clients that only need the
/// protocol document and should not depend on the full library connector.
public struct SubsonicLyricsClient: @unchecked Sendable {
    private struct RequestContext: Sendable {
        let baseURL: URL
        let username: String
        let password: String
        let salt: String
        let token: String
        let apiVersion: String
        var usesEncodedPassword: Bool

        var authQueryItems: [URLQueryItem] {
            var items = [URLQueryItem(name: "u", value: username)]
            if usesEncodedPassword {
                items.append(URLQueryItem(
                    name: "p",
                    value: "enc:\(SubsonicStreamResolver.hexEncoded(password))"
                ))
            } else {
                items.append(URLQueryItem(name: "t", value: token))
                items.append(URLQueryItem(name: "s", value: salt))
            }
            items.append(URLQueryItem(name: "v", value: apiVersion))
            items.append(URLQueryItem(name: "c", value: SubsonicStreamResolver.clientName))
            items.append(URLQueryItem(name: "f", value: "json"))
            return items
        }
    }

    private enum RequestError: Error {
        case invalidURL
        case httpStatus(Int)
        case server(Int)
    }

    private struct APIError: Decodable {
        let code: Int
        let message: String?
    }

    private protocol ResponsePayload: Decodable {
        var status: String { get }
        var error: APIError? { get }
    }

    private struct Envelope<Payload: Decodable>: Decodable {
        let response: Payload

        enum CodingKeys: String, CodingKey {
            case response = "subsonic-response"
        }
    }

    private struct PingPayload: ResponsePayload {
        let status: String
        let error: APIError?
        let type: String?
        let openSubsonic: Bool?
    }

    private struct LyricsPayload: ResponsePayload {
        let status: String
        let error: APIError?
        let lyricsList: LyricsList?
    }

    private struct LyricsList: Decodable {
        let structuredLyrics: [OpenSubsonicLyricsConverter.Track]?
    }

    private struct SongPayload: ResponsePayload {
        let status: String
        let error: APIError?
        let song: SongIdentity?
    }

    private struct SongIdentity: Decodable {
        let title: String?
        let artist: String?
        let displayArtist: String?
    }

    private struct LegacyLyricsPayload: ResponsePayload {
        let status: String
        let error: APIError?
        let lyrics: LegacyLyrics?
    }

    private struct LegacyLyrics: Decodable {
        let value: String?
    }

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func readLyrics(
        forSongPath path: String,
        source: MusicSource,
        credential: SourceCredential?
    ) async -> SubsonicLyricsReadResult {
        guard source.type.isSubsonicFamily,
              let password = credential?.password,
              !password.isEmpty else {
            return .unavailable
        }
        let username = credential?.username.flatMap { $0.isEmpty ? nil : $0 }
            ?? source.username
            ?? ""
        guard !username.isEmpty,
              let baseURL = SubsonicStreamResolver.makeBaseURL(
                host: source.host ?? "",
                port: source.port,
                useSsl: source.useSsl,
                basePath: source.basePath
              ),
              let songID = SubsonicStreamResolver.songID(from: path) else {
            return .unavailable
        }

        let salt = SubsonicStreamResolver.randomSalt()
        var context = RequestContext(
            baseURL: baseURL,
            username: username,
            password: password,
            salt: salt,
            token: SubsonicStreamResolver.md5Hex(password + salt),
            apiVersion: source.type == .airsonic
                ? SubsonicStreamResolver.airsonicAPIVersion
                : SubsonicStreamResolver.apiVersion,
            usesEncodedPassword: source.type == .airsonic
        )

        do {
            let ping: PingPayload
            do {
                ping = try await request("ping", context: context)
            } catch let error as RequestError {
                guard case .server(let code) = error,
                      SubsonicResponseCompatibility.shouldRetryWithEncodedPassword(
                        errorCode: code,
                        alreadyUsingEncodedPassword: context.usesEncodedPassword
                      ) else {
                    throw error
                }
                context.usesEncodedPassword = true
                ping = try await request("ping", context: context)
            }

            if ping.openSubsonic == true {
                return try await modernLyrics(songID: songID, context: context)
            }
            guard let text = try await legacyLyrics(songID: songID, context: context) else {
                return .absent
            }
            return .content(text)
        } catch {
            return .unavailable
        }
    }

    private func modernLyrics(songID: String, context: RequestContext) async throws -> ServerLyricsReadResult {
        let payload: LyricsPayload
        do {
            payload = try await request(
                "getLyricsBySongId",
                query: [
                    URLQueryItem(name: "id", value: songID),
                    URLQueryItem(name: "enhanced", value: "true"),
                ],
                context: context
            )
        } catch {
            try Task.checkCancellation()
            if OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
            // Older servers may return malformed enhanced responses or a body
            // error instead of rejecting the parameter explicitly. Keep that
            // compatibility path, without restarting an exhausted HTTP budget.
            if let failure = error as? HTTPResponseFailure {
                guard failure.statusCode == 400, failure.retryAfter == nil, !failure.isRateLimited else { throw failure }
            }
            payload = try await request(
                "getLyricsBySongId",
                query: [URLQueryItem(name: "id", value: songID)],
                context: context
            )
        }
        return OpenSubsonicLyricsConverter.read(from: payload.lyricsList?.structuredLyrics ?? [])
    }

    private func legacyLyrics(songID: String, context: RequestContext) async throws -> String? {
        let song: SongPayload = try await request(
            "getSong",
            query: [URLQueryItem(name: "id", value: songID)],
            context: context
        )
        guard let title = cleaned(song.song?.title) else { return nil }
        var query = [URLQueryItem(name: "title", value: title)]
        if let artist = cleaned(song.song?.artist) ?? cleaned(song.song?.displayArtist) {
            query.append(URLQueryItem(name: "artist", value: artist))
        }
        let lyrics: LegacyLyricsPayload = try await request(
            "getLyrics",
            query: query,
            context: context
        )
        return cleaned(lyrics.lyrics?.value)
    }

    private func request<Payload: ResponsePayload>(
        _ method: String,
        query: [URLQueryItem] = [],
        context: RequestContext
    ) async throws -> Payload {
        guard let url = requestURL(method, query: query, context: context) else {
            throw RequestError.invalidURL
        }
        var request = URLRequest(url: url)
        request.setValue("Primuse/1.0", forHTTPHeaderField: "User-Agent")
        let executor = ServerRequestScheduler.shared.executor(baseURL: context.baseURL, account: "subsonic:" + context.username)
        let readRequest = SourceCustomHeaderStore.shared.normalizing(request)
        let (data, response) = try await executor.execute(replay: .idempotent) { [session] in
            try await StreamResolverHTTPTransport.data(for: readRequest, session: session, maximumBytes: 4 * 1_024 * 1_024)
        }
        if let response = response as? HTTPURLResponse,
           !(200...299).contains(response.statusCode) {
            throw RequestError.httpStatus(response.statusCode)
        }
        let normalized = try SubsonicResponseCompatibility.normalizedJSONData(data)
        let payload = try JSONDecoder().decode(Envelope<Payload>.self, from: normalized).response
        guard payload.status.caseInsensitiveCompare("ok") == .orderedSame else {
            throw RequestError.server(payload.error?.code ?? -1)
        }
        return payload
    }

    private func requestURL(
        _ method: String,
        query: [URLQueryItem],
        context: RequestContext
    ) -> URL? {
        let url = ProxyPrefixedBasePathPolicy.appending("rest/\(method).view", to: context.baseURL)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.queryItems = context.authQueryItems + query
        return FormSafeQueryURLBuilder.url(from: components)
    }

    private func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// 整首原文件该走哪个接口。`download` 被服务器拒绝时改走 `stream?format=raw`:
/// 播放本来就用它取原文件, 字节与 `download` 一致。
public enum SubsonicOriginalFileRoutePolicy {
    /// 「不许下载」: Navidrome 关掉下载时回 Subsonic 错误 50(not authorized,
    /// "downloads are disabled"), Airsonic 一族用户没有下载权限也是 50; 前面挂了代理或者
    /// 别的实现会直接回 HTTP 403。认证失败(40/41)、文件不存在(70)、服务器出错这些换个接口
    /// 也一样失败, 不改道。
    public static func downloadIsRejected(httpStatus: Int?, subsonicErrorCode: Int?) -> Bool {
        if httpStatus == 403 { return true }
        return subsonicErrorCode == 50
    }

    /// `format=raw` 按协议原样给文件。服务端仍然给了另一种编码(没照约定, 或者被播放器设置
    /// 强制转码)时字节与原文件对不上, 读标签和当原文件缓存都不能用。只在声明的扩展名与
    /// 文件头两边都认得出、又不是同一类时判定为转码; 认不出的不拦。
    public static func rawStreamLooksTranscoded(
        declaredExtension: String,
        signature: AudioFileSignatureKind
    ) -> Bool {
        guard let actual = signature.parserFileExtension.flatMap(family(of:)),
              let declared = family(of: declaredExtension) else { return false }
        return actual != declared
    }

    private static func family(of fileExtension: String) -> String? {
        let ext = fileExtension
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            .lowercased()
        return families[ext]
    }

    /// 同一种封装的扩展名归成一类(.opus 是 Ogg、.m4b 是 MP4、.dtswav 是 WAV …)。
    private static let families: [String: String] = [
        "mp3": "mpeg", "mp2": "mpeg", "mp1": "mpeg", "mpa": "mpeg", "m2a": "mpeg",
        "m4a": "mp4", "m4b": "mp4", "m4r": "mp4", "mp4": "mp4", "m4v": "mp4", "mov": "mp4", "alac": "mp4",
        "aac": "adts", "adts": "adts",
        "flac": "flac",
        "ogg": "ogg", "oga": "ogg", "opus": "ogg", "spx": "ogg", "speex": "ogg",
        "wav": "wav", "wave": "wav", "bwf": "wav", "dtswav": "wav",
        "aiff": "aiff", "aif": "aiff", "aifc": "aiff",
        "wma": "asf", "asf": "asf",
        "mka": "matroska", "mkv": "matroska", "webm": "matroska", "weba": "matroska",
        "ape": "ape", "wv": "wavpack", "mpc": "musepack", "mpp": "musepack",
        "tta": "tta", "tak": "tak", "dsf": "dsf", "dff": "dff", "caf": "caf",
        "w64": "w64", "rf64": "rf64", "bw64": "rf64",
        "dts": "dts", "ac3": "ac3", "eac3": "eac3", "ec3": "eac3",
        "amr": "amr", "au": "au", "snd": "au", "shn": "shn", "qoa": "qoa",
    ]
}
