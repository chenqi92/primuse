import CryptoKit
import Foundation
import Network

/// 飞牛曲目、专辑和歌单明细接口的分页约束。
public enum FnMusicPagingPolicy {
    /// 服务端接受 2,000；超过上限会静默使用默认的 50，而不是截到上限。
    public static let pageSize = 2_000
    private static let fallbackPageSize = 50

    /// 仅在第一页识别服务端回退，随后固定页宽，避免 page × size 变化漏掉曲目。
    public static func pageSize(firstPageCount: Int, total: Int?) -> Int {
        if firstPageCount == fallbackPageSize,
           total.map({ $0 > firstPageCount }) ?? true {
            return fallbackPageSize
        }
        return pageSize
    }
}

public enum FnMusicConnectionMode: String, Codable, CaseIterable, Sendable {
    case fnConnect
    case address
}

public struct FnMusicResolvedEndpoint: Equatable, Sendable {
    public enum Route: String, Sendable {
        case direct
        case relay
    }

    public let baseURL: URL
    public let route: Route

    public init(baseURL: URL, route: Route) {
        self.baseURL = baseURL
        self.route = route
    }

    public var usesRelay: Bool { route == .relay }
}

public enum FnConnectError: Error, LocalizedError, Equatable, Sendable {
    case invalidID
    case serverNotFound
    case invalidResponse
    case accessCodeRequired
    case accessCodeRejected
    case discoveryUnavailable
    case musicServiceUnavailable
    case unreachable

    public var errorDescription: String? {
        switch self {
        case .invalidID:
            return PMString("error.fnConnect.invalidID")
        case .serverNotFound:
            return PMString("error.fnConnect.serverNotFound")
        case .invalidResponse:
            return PMString("error.fnConnect.invalidResponse")
        case .accessCodeRequired:
            return PMString("error.fnConnect.accessCodeRequired")
        case .accessCodeRejected:
            return PMString("error.fnConnect.accessCodeRejected")
        case .discoveryUnavailable:
            return PMString("error.fnConnect.discoveryUnavailable")
        case .musicServiceUnavailable:
            return PMString("error.fnConnect.musicServiceUnavailable")
        case .unreachable:
            return PMString("error.fnConnect.unreachable")
        }
    }
}

/// Shared request construction for the Feiniu Music web service.
///
/// The service is mounted below `/music/api/v1`. Media responses are
/// authorized by the `music-token` cookie returned from password login.
public enum FnMusicAPIProtocol {
    public static let apiPath = "/music/api/v1"
    public static let authxHeaderField = "authx"
    public static let defaultAuthxSigningPrefix = "NDzZTVxnRKP8Z0jXg1VAMonaG8akvh"
    public static let defaultAuthxClientKey = "6D5602D4-A342-4799-A0F0-BB795E7167D0"
    public static let fnConnectAccessCodeCredentialKey = "fnconnect_access_code"

    private static let deviceIDDefaultsKey = "com.primuse.fnmusic.device-id.v1"
    private static let deviceIDLock = NSLock()
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public static func serverBaseURL(
        host rawHost: String,
        port: Int?,
        useSSL: Bool,
        basePath: String? = nil
    ) -> URL? {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let defaultScheme = useSSL ? "https" : "http"
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else if isIPv6Literal(trimmed) {
            candidate = "\(defaultScheme)://[\(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))]"
        } else {
            candidate = "\(defaultScheme)://\(trimmed)"
        }
        guard var components = URLComponents(string: candidate),
              components.host?.isEmpty == false else { return nil }
        if components.scheme?.isEmpty != false { components.scheme = defaultScheme }
        if components.port == nil, let port, port > 0 { components.port = port }

        if components.path.isEmpty || components.path == "/" {
            let suppliedPath = basePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            components.path = normalizedPrefix(suppliedPath)
        } else {
            components.path = normalizedPrefix(components.path)
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public static func endpointURL(
        serverBaseURL: URL,
        path: String,
        queryItems: [URLQueryItem] = []
    ) -> URL? {
        guard var components = URLComponents(url: serverBaseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var prefix = normalizedPrefix(components.path)
        if prefix.hasSuffix(apiPath) {
            // The caller supplied the full API base.
        } else if prefix.hasSuffix("/music") {
            prefix += "/api/v1"
        } else {
            prefix += apiPath
        }
        let endpoint = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = endpoint.isEmpty ? prefix : "\(prefix)/\(endpoint)"
        components.percentEncodedQuery = canonicalQuery(queryItems)
        return components.url
    }

    /// Reproduces the Feiniu Music browser request signature. GET requests
    /// hash the sorted, URL-decoded query string; other methods hash the exact
    /// bytes sent as the request body.
    public static func authxHeader(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        nonce: String,
        timestampMilliseconds: Int64,
        prefix: String = defaultAuthxSigningPrefix,
        key: String = defaultAuthxClientKey
    ) -> String {
        let payload: Data
        if method.caseInsensitiveCompare("GET") == .orderedSame {
            let encoded = canonicalQuery(queryItems) ?? ""
            let plusDecoded = encoded.replacingOccurrences(of: "+", with: " ")
            payload = Data((plusDecoded.removingPercentEncoding ?? encoded).utf8)
        } else {
            payload = bodyData ?? Data()
        }

        let payloadHash = Insecure.MD5.hash(data: payload).hexString
        let timestamp = String(timestampMilliseconds)
        let source = [prefix, path, nonce, timestamp, payloadHash, key]
            .joined(separator: "_")
        let signature = Insecure.MD5.hash(data: Data(source.utf8)).hexString
        return "nonce=\(nonce)&timestamp=\(timestamp)&sign=\(signature)"
    }

    /// Generates a fresh six-digit nonce and Unix-millisecond timestamp.
    public static func currentAuthxHeader(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        now: Date = Date(),
        prefix: String = defaultAuthxSigningPrefix,
        key: String = defaultAuthxClientKey
    ) -> String {
        authxHeader(
            method: method,
            path: path,
            queryItems: queryItems,
            bodyData: bodyData,
            nonce: String(format: "%06d", Int.random(in: 100_000...999_999)),
            timestampMilliseconds: Int64((now.timeIntervalSince1970 * 1_000).rounded(.down)),
            prefix: prefix,
            key: key
        )
    }

    /// Reverse proxies may expose the service below an arbitrary base path,
    /// while the service signer always evaluates the canonical API pathname.
    public static func authxPath(for url: URL) -> String {
        let path = url.path
        guard let range = path.range(of: apiPath, options: .backwards) else { return path }
        let suffix = path[range.upperBound...]
        guard suffix.isEmpty || suffix.first == "/" else { return path }
        return String(path[range.lowerBound...])
    }

    /// Signs the request's actual path, decoded query values, and body. Callers
    /// intentionally invoke this only for `/music/api/v1` requests.
    public static func applyAuthx(to request: inout URLRequest, bodyData: Data? = nil) {
        guard let url = request.url else { return }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        request.setValue(
            currentAuthxHeader(
                method: request.httpMethod ?? "GET",
                path: authxPath(for: url),
                queryItems: queryItems,
                bodyData: bodyData ?? request.httpBody
            ),
            forHTTPHeaderField: authxHeaderField
        )
    }

    public static func passwordHash(_ password: String) -> String {
        SHA256.hash(data: Data(password.utf8)).hexString
    }

    /// 这台设备的飞牛设备号，所有源、所有功能都用这一个，和网页端一个浏览器一个号一样。
    /// 飞牛同一个设备号只认最后一次登录，所以同一台设备上的会话必须共用，见 `SourceLoginSessionStore`。
    public static func deviceID(defaults: UserDefaults = .standard) -> String {
        deviceIDLock.lock()
        defer { deviceIDLock.unlock() }

        if let stored = defaults.string(forKey: deviceIDDefaultsKey), isValidDeviceID(stored) {
            return stored.lowercased()
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(generated, forKey: deviceIDDefaultsKey)
        return generated
    }

    public static func musicTokenCookie(_ token: String) -> String {
        let escaped = token
            .addingPercentEncoding(withAllowedCharacters: unreserved)?
            .replacingOccurrences(of: "%20", with: "+") ?? token
        return "music-token=\(escaped)"
    }

    public static func authenticationCookie(token: String?, usesRelay: Bool) -> String? {
        var values: [String] = []
        if let token, !token.isEmpty {
            values.append(musicTokenCookie(token))
        }
        if usesRelay {
            values.append("mode=relay")
        }
        return values.isEmpty ? nil : values.joined(separator: "; ")
    }

    public static func accessCodeHeaders(_ accessCode: String?) -> [String: String] {
        guard let accessCode, !accessCode.isEmpty else { return [:] }
        return [
            "x-access-code": Data(accessCode.utf8).base64EncodedString(),
            "x-access-source": "app",
        ]
    }

    public static func fnConnectAccessCodeAccount(sourceID: String) -> String {
        "fnconnect-access.\(sourceID)"
    }

    public static func isRouteFailure(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .internationalRoamingOff,
             .callIsActive,
             .dataNotAllowed,
             .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    public static func trackPath(guid: String, fileExtension: String) -> String {
        let suffix = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return "/fnmusic/tracks/\(guid).\(suffix.isEmpty ? "bin" : suffix.lowercased())"
    }

    public static func trackGUID(from path: String) -> String? {
        guard path.hasPrefix("/fnmusic/tracks/") else { return nil }
        let name = (path as NSString).lastPathComponent
        let guid = (name as NSString).deletingPathExtension
        return guid.isEmpty ? nil : guid.removingPercentEncoding ?? guid
    }

    // MARK: 删除曲目（网页端「文件夹」页）

    /// 飞牛音乐 1.1 起网页端「文件夹」页的删除：`POST /folder-view/delete`，正文
    /// `{folderPaths, trackGUIDs, isPermanent}`。`sys/config` 的 `capabilities.folderView`
    /// 明确为 true 才有这个页面和接口，只有管理员能删。`isPermanent: false` 只把曲目移出音乐库、
    /// 文件留在原处（网页端能恢复），`true` 连同音频文件一起删、恢复不了。
    /// 依据是 1.1.19 网页端代码与第三方客户端、飞牛音乐扩展代理里的同一份请求形状，没在真服务器上删过。
    public static let trackDeletionPath = "/folder-view/delete"

    /// 只认曲库扫描建出的曲目路径。删歌后按名字猜的歌词、封面 sidecar 是同一个 GUID 换了扩展名
    /// （`<guid>.lrc`、`<guid>-cover.jpg`），绝不能拿去再发一次删除。
    public static func deletableTrackGUID(from path: String) -> String? {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        guard !PrimuseConstants.sidecarFileExtensions.contains(fileExtension),
              let guid = trackGUID(from: path)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !guid.isEmpty else { return nil }
        return guid
    }

    /// 缺失、null、false 都算没有，不按版本号猜。
    public static func supportsTrackDeletion(systemConfig: Any) -> Bool {
        guard let config = systemConfig as? [String: Any],
              let capabilities = config["capabilities"] as? [String: Any] else { return false }
        return capabilities["folderView"] as? Bool == true
    }

    /// 官方客户端的角色只有 `admin` / `member`，认不出的一律不当管理员。
    public static func isAdministrator(currentUser: Any) -> Bool {
        guard let user = currentUser as? [String: Any],
              let role = user["role"] as? String else { return false }
        return role.trimmingCharacters(in: .whitespacesAndNewlines) == "admin"
    }

    /// 一次只删一首，永远不带目录：目录会被服务端整个递归处理。重复歌曲删的是多出来的那份文件，
    /// 所以连文件一起删，否则文件还在，曲目随时可能被重新加回音乐库。
    public static func trackDeletionBody(trackGUID: String) -> [String: Any]? {
        let guid = trackGUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !guid.isEmpty else { return nil }
        return [
            "folderPaths": [String](),
            "trackGUIDs": [guid],
            "isPermanent": true,
        ]
    }

    public static func coverReference(coverID: String, revision: Int? = nil) -> String {
        let reference = "fnmusic-cover/\(coverID)"
        guard let revision else { return reference }
        return "\(reference)?revision=\(revision)"
    }

    public static func coverID(from reference: String) -> String? {
        let prefix = "fnmusic-cover/"
        guard reference.hasPrefix(prefix) else { return nil }
        let value = reference
            .dropFirst(prefix.count)
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? ""
        return value.isEmpty ? nil : value
    }

    public static func coverRevision(from reference: String) -> Int? {
        guard reference.hasPrefix("fnmusic-cover/"),
              let components = URLComponents(string: reference),
              let value = components.queryItems?.first(where: { $0.name == "revision" })?.value,
              let revision = Int(value), revision > 0 else {
            return nil
        }
        return revision
    }

    static func canonicalQuery(_ items: [URLQueryItem]) -> String? {
        guard !items.isEmpty else { return nil }
        return items
            .enumerated()
            .sorted { lhs, rhs in
                if lhs.element.name != rhs.element.name {
                    return lhs.element.name < rhs.element.name
                }
                return lhs.offset < rhs.offset
            }
            .map { _, item in
                let name = item.name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? item.name
                let rawValue = item.value ?? ""
                let value = rawValue.addingPercentEncoding(withAllowedCharacters: unreserved) ?? rawValue
                return "\(name)=\(value)"
            }
            .joined(separator: "&")
    }

    private static func normalizedPrefix(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return "" }
        return "/" + trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func isIPv6Literal(_ value: String) -> Bool {
        let withoutBrackets = value.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return !value.contains("://")
            && withoutBrackets.filter({ $0 == ":" }).count >= 2
            && !withoutBrackets.contains("/")
    }

    private static func isValidDeviceID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0)
                || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
                || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains($0)
        }
    }
}

/// Resolves an FN ID through FN Connect, then verifies the exact Feiniu Music
/// service before returning a route. Address discovery and Music login remain
/// separate: callers still authenticate with the NAS-local Music account.
public struct FnConnectResolver: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias DiagnosticLogger = @Sendable (String) -> Void

    private static let lookupURL = URL(string: "https://5ddd.com/api/v1/fn/con")!
    private static let lookupPath = "/api/v1/fn/con"
    private static let lookupClientKey = "zIGtkc3dqZnJpd29qZXJqa2w7c"

    private let dataLoader: DataLoader
    private let lookupTimeout: TimeInterval
    private let probeTimeout: TimeInterval?
    private let relayProbeTimeout: TimeInterval
    private let uptime: @Sendable () -> TimeInterval
    private let diagnosticLogger: DiagnosticLogger?

    /// An explicit probeTimeout overrides both direct requests independently of the host class.
    public init(
        session: URLSession = .shared,
        lookupTimeout: TimeInterval = 10,
        probeTimeout: TimeInterval? = nil,
        relayProbeTimeout: TimeInterval = 10,
        diagnosticLogger: DiagnosticLogger? = nil
    ) {
        self.init(
            data: { try await StreamResolverHTTPTransport.data(for: $0, session: session, redirectMode: .fnMusic) },
            lookupTimeout: lookupTimeout, probeTimeout: probeTimeout, relayProbeTimeout: relayProbeTimeout,
            diagnosticLogger: diagnosticLogger
        )
    }

    public init(
        data: @escaping DataLoader,
        lookupTimeout: TimeInterval = 10,
        probeTimeout: TimeInterval? = nil,
        relayProbeTimeout: TimeInterval = 10,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        diagnosticLogger: DiagnosticLogger? = nil
    ) {
        self.dataLoader = data
        self.lookupTimeout = lookupTimeout
        self.probeTimeout = probeTimeout
        self.relayProbeTimeout = relayProbeTimeout
        self.uptime = uptime
        self.diagnosticLogger = diagnosticLogger
    }

    public static func fnID(from rawValue: String) -> String? {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        if !value.contains("://"), value.lowercased().hasSuffix(".5ddd.com") {
            value = String(value.dropLast(".5ddd.com".count))
        } else if let url = URL(string: value.contains("://") ? value : "https://\(value)"),
                  let host = url.host?.lowercased(),
                  host.hasSuffix(".5ddd.com"),
                  url.path.isEmpty || url.path == "/" {
            value = String(host.dropLast(".5ddd.com".count))
        }

        guard (6...63).contains(value.utf8.count),
              value.first != "-", value.last != "-",
              value.utf8.allSatisfy({ byte in
                  (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                      || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                      || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                      || byte == UInt8(ascii: "-")
              }) else {
            return nil
        }
        return value.lowercased()
    }

    public static func isValidFNID(_ rawValue: String) -> Bool {
        fnID(from: rawValue) != nil
    }

    /// - Parameter skipsLocalCandidates: the NAS's private addresses are
    ///   skipped while its private route is in a handshake cooldown on this
    ///   network path; each of them otherwise costs a full probe timeout
    ///   before the public addresses and the relay are tried.
    public func resolve(
        _ rawValue: String,
        accessCode: String? = nil,
        skipsLocalCandidates: Bool = false
    ) async throws -> FnMusicResolvedEndpoint {
        try Task.checkCancellation()
        guard let fnID = Self.fnID(from: rawValue) else {
            throw FnConnectError.invalidID
        }
        let parameters = try await lookup(fnID: fnID)
        try Task.checkCancellation()
        var groups = Self.candidateGroups(fnID: fnID, parameters: parameters)
        if skipsLocalCandidates {
            groups = groups.map { group in
                group.filter { candidate in
                    candidate.endpoint.usesRelay
                        || !InsecureHTTPHostPolicy.isLocalNetworkHost(candidate.endpoint.baseURL.host ?? "")
                }
            }
            diagnosticLogger?("FN Connect stage=candidates local=skipped reason=handshake-backoff")
        }
        guard groups.contains(where: { !$0.isEmpty }) else {
            diagnosticLogger?("FN Connect stage=candidates result=empty")
            throw FnConnectError.invalidResponse
        }
        var sawAccessCodeChallenge = false
        var sawMusicServiceFailure = false

        for group in groups where !group.isEmpty {
            let result = await probe(group, accessCode: accessCode)
            try Task.checkCancellation()
            if let endpoint = result.endpoint {
                diagnosticLogger?("FN Connect stage=resolved route=\(endpoint.route.rawValue)")
                return endpoint
            }
            sawAccessCodeChallenge = sawAccessCodeChallenge || result.sawAccessCodeChallenge
            sawMusicServiceFailure = sawMusicServiceFailure || result.sawMusicServiceFailure
        }

        if sawAccessCodeChallenge {
            if accessCode?.isEmpty == false {
                throw FnConnectError.accessCodeRejected
            }
            throw FnConnectError.accessCodeRequired
        }
        if sawMusicServiceFailure { throw FnConnectError.musicServiceUnavailable }
        throw FnConnectError.unreachable
    }

    private func lookup(fnID: String) async throws -> Parameters {
        let body = try JSONSerialization.data(
            withJSONObject: ["fnId": fnID],
            options: [.sortedKeys]
        )
        var request = URLRequest(url: Self.lookupURL)
        request.httpMethod = "POST"
        request.timeoutInterval = lookupTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.setValue(
            FnMusicAPIProtocol.currentAuthxHeader(
                method: "POST",
                path: Self.lookupPath,
                bodyData: body,
                key: Self.lookupClientKey
            ),
            forHTTPHeaderField: FnMusicAPIProtocol.authxHeaderField
        )

        let (data, response) = try await load(request, stage: "discovery")
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let code = Self.int(envelope["code"]) else {
            throw FnConnectError.invalidResponse
        }
        guard code == 0 else {
            if [404, 1001, 1004, 3_000_006, 3_000_037].contains(code) {
                throw FnConnectError.serverNotFound
            }
            if code == 3_000_009 { throw FnConnectError.discoveryUnavailable }
            throw FnConnectError.invalidResponse
        }
        guard let data = envelope["data"] as? [String: Any] else {
            throw FnConnectError.serverNotFound
        }
        return Parameters(json: data)
    }

    private func probe(
        _ candidates: [Candidate],
        accessCode: String?
    ) async -> (endpoint: FnMusicResolvedEndpoint?, sawAccessCodeChallenge: Bool, sawMusicServiceFailure: Bool) {
        await withTaskGroup(
            of: (Int, ProbeResult).self,
            returning: (FnMusicResolvedEndpoint?, Bool, Bool).self
        ) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    (index, await probe(candidate, accessCode: accessCode))
                }
            }

            var reachable = Set<Int>()
            var sawAccessCodeChallenge = false
            var sawMusicServiceFailure = false
            for await (index, result) in group {
                switch result {
                case .reachable:
                    reachable.insert(index)
                case .accessCodeChallenge:
                    sawAccessCodeChallenge = true
                case .musicServiceFailure:
                    sawMusicServiceFailure = true
                case .failed:
                    break
                }
            }
            let endpoint = candidates.indices
                .first(where: { reachable.contains($0) })
                .map { candidates[$0].endpoint }
            return (endpoint, sawAccessCodeChallenge, sawMusicServiceFailure)
        }
    }

    private func probe(_ candidate: Candidate, accessCode: String?) async -> ProbeResult {
        guard !Task.isCancelled else { return .failed }
        let started = uptime()
        let accessCodeResult = await probeAccessCode(candidate, accessCode: accessCode)
        guard accessCodeResult == .reachable else { return accessCodeResult }
        guard !Task.isCancelled else { return .failed }

        guard let url = FnMusicAPIProtocol.endpointURL(serverBaseURL: candidate.endpoint.baseURL, path: "/sys/config"),
              var request = probeRequest(url, endpoint: candidate.endpoint, accessCode: accessCode,
                                         elapsed: uptime() - started) else { return .failed }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        FnMusicAPIProtocol.applyAuthx(to: &request)

        do {
            let (data, response) = try await load(request, stage: "music-config", candidate: candidate)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let code = Self.int(envelope["code"]),
                  code == 0 || code == 200 else {
                return .musicServiceFailure
            }
            return .reachable
        } catch {
            return .failed
        }
    }

    private func probeAccessCode(_ candidate: Candidate, accessCode: String?) async -> ProbeResult {
        guard let url = URL(string: "/access_code_verify", relativeTo: candidate.endpoint.baseURL)?.absoluteURL,
              let request = probeRequest(url, endpoint: candidate.endpoint, accessCode: accessCode) else { return .failed }

        do {
            let (_, response) = try await load(request, stage: "access-code", candidate: candidate)
            guard let http = response as? HTTPURLResponse else { return .failed }
            switch http.statusCode {
            case 200...299, 404:
                // Older fnOS builds do not expose the verification endpoint;
                // the signed Music config probe below remains authoritative.
                return .reachable
            case 401, 403, 429:
                return .accessCodeChallenge
            default:
                return .failed
            }
        } catch {
            return .failed
        }
    }

    // A cold remote handshake can borrow from the Music check. Keep the previous
    // two-step allowance (2 + 2 seconds) for each remote candidate.
    private static func directProbeTimeout(host: String, elapsed: TimeInterval) -> TimeInterval {
        let step: TimeInterval = 2
        let remaining = max(0, 2 * step - elapsed)
        switch SourceAddressInputPolicy.hostClass(of: host) {
        case .loopback, .lan: return step
        case .overlay: return min(remaining, SourceRoutePathCondition.tunnelProbeTimeout)
        case .public: return min(remaining, SourceRoutePathCondition.remoteProbeTimeout)
        }
    }

    private func probeRequest(
        _ url: URL, endpoint: FnMusicResolvedEndpoint, accessCode: String?, elapsed: TimeInterval = 0
    ) -> URLRequest? {
        let timeout = endpoint.usesRelay ? relayProbeTimeout
            : probeTimeout ?? Self.directProbeTimeout(host: url.host ?? "", elapsed: elapsed)
        guard timeout > 0 else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let cookie = FnMusicAPIProtocol.authenticationCookie(token: nil, usesRelay: endpoint.usesRelay) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        for (name, value) in FnMusicAPIProtocol.accessCodeHeaders(accessCode) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// Keep connection evidence without exporting hosts, credentials, response
    /// bodies, or NSError descriptions that can contain authenticated URLs.
    private func load(
        _ request: URLRequest,
        stage: String,
        candidate: Candidate? = nil
    ) async throws -> (Data, URLResponse) {
        let started = uptime()
        let route = candidate?.diagnosticLabel ?? "discovery"
        do {
            let result = try await dataLoader(request)
            let status = (result.1 as? HTTPURLResponse).map { String($0.statusCode) } ?? "none"
            let envelope = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any]
            let code = Self.int(envelope?["code"]).map(String.init) ?? "none"
            let elapsed = Int((uptime() - started) * 1_000)
            diagnosticLogger?("FN Connect stage=\(stage) route=\(route) status=\(status) code=\(code) elapsed_ms=\(elapsed)")
            return result
        } catch {
            let nsError = error as NSError
            let elapsed = Int((uptime() - started) * 1_000)
            diagnosticLogger?("FN Connect stage=\(stage) route=\(route) error=\(nsError.domain)/\(nsError.code) cancelled=\(Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled) elapsed_ms=\(elapsed)")
            throw error
        }
    }

    private static func candidateGroups(fnID: String, parameters: Parameters) -> [[Candidate]] {
        let internalIPv4 = unique(parameters.internalIPv4
            .filter(InsecureHTTPHostPolicy.isLocalNetworkHost)
            .compactMap {
            candidate(host: $0, port: parameters.httpPort, scheme: "http", route: .direct)
        })
        let internalIPv6 = unique(parameters.internalIPv6
            .filter(InsecureHTTPHostPolicy.isLocalNetworkHost)
            .compactMap {
            candidate(host: $0, port: parameters.httpPort, scheme: "http", route: .direct)
        })
        let internalHTTPS = unique((parameters.internalIPv4 + parameters.internalIPv6).compactMap {
            candidate(host: $0, port: parameters.httpsPort, scheme: "https", route: .direct)
        })
        let publicIPv6 = unique(parameters.publicIPv6.compactMap {
            candidate(host: $0, port: parameters.httpsPort, scheme: "https", route: .direct)
        })
        let publicIPv4 = unique(parameters.publicIPv4.compactMap {
            candidate(host: $0, port: parameters.httpsPort, scheme: "https", route: .direct)
        })
        let ddns = unique(parameters.ddns.compactMap {
            ddnsCandidate(host: $0, port: parameters.ddnsHTTPSPort)
        })

        let relayValues = parameters.relayAddresses.isEmpty
            ? ["\(fnID).5ddd.com"]
            : parameters.relayAddresses
        let relay = unique(relayValues.compactMap { relayCandidate($0) })
        return [internalIPv4 + internalIPv6, internalHTTPS, publicIPv6, publicIPv4, ddns, relay]
    }

    private static func ddnsCandidate(host: String, port: Int?) -> Candidate? {
        // Discovery supplies bare DNS names. Reject URLs and path components
        // before adding access-code headers to a candidate request.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, !labels.isEmpty,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count)
                      && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { byte in
                          (48...57).contains(byte) || (65...90).contains(byte)
                              || (97...122).contains(byte) || byte == 45
                      }
              }) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host.lowercased()
        components.port = port == 443 ? nil : port
        guard let url = components.url else { return nil }
        return Candidate(endpoint: FnMusicResolvedEndpoint(baseURL: url, route: .direct))
    }

    private static func candidate(
        host rawHost: String,
        port: Int,
        scheme: String,
        route: FnMusicResolvedEndpoint.Route
    ) -> Candidate? {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...65_535).contains(port),
              IPv4Address(host) != nil || IPv6Address(host) != nil else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
            components.port = port
        }
        guard let url = components.url else { return nil }
        return Candidate(endpoint: FnMusicResolvedEndpoint(baseURL: url, route: route))
    }

    private static func relayCandidate(_ rawValue: String) -> Candidate? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = URL(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)")
        guard let host = url?.host?.lowercased(),
              ["5ddd.com", "fnos.net"].contains(where: { host.hasSuffix(".\($0)") }) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        guard let baseURL = components.url else { return nil }
        return Candidate(endpoint: FnMusicResolvedEndpoint(baseURL: baseURL, route: .relay))
    }

    private static func unique(_ candidates: [Candidate]) -> [Candidate] {
        var seen = Set<String>()
        return candidates.filter {
            seen.insert($0.endpoint.baseURL.absoluteString.lowercased()).inserted
        }
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private struct Parameters: Sendable {
        let internalIPv4: [String]
        let internalIPv6: [String]
        let publicIPv4: [String]
        let publicIPv6: [String]
        let httpsPort: Int
        let httpPort: Int
        let relayAddresses: [String]
        let ddns: [String]
        let ddnsHTTPSPort: Int?

        init(json: [String: Any]) {
            let port = json["port"] as? [String: Any] ?? [:]
            internalIPv4 = Self.strings(json["ipv4"])
            internalIPv6 = Self.strings(json["ipv6"])
            publicIPv4 = Self.strings(json["publicIpv4"])
            publicIPv6 = Self.strings(json["publicIpv6"])
            httpsPort = Self.validPort(FnConnectResolver.int(port["httpsPort"])) ?? 5667
            httpPort = Self.validPort(FnConnectResolver.int(port["httpPort"])) ?? 5666
            relayAddresses = Self.strings(json["fn"])
            ddns = Self.strings(json["ddns"])
            ddnsHTTPSPort = Self.validPort(FnConnectResolver.int(port["httpsPort"]))
        }

        private static func strings(_ value: Any?) -> [String] {
            (value as? [Any])?.compactMap { item in
                guard let string = item as? String else { return nil }
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            } ?? []
        }

        private static func validPort(_ value: Int?) -> Int? {
            guard let value, (1...65_535).contains(value) else { return nil }
            return value
        }
    }

    private struct Candidate: Sendable {
        let endpoint: FnMusicResolvedEndpoint

        var diagnosticLabel: String {
            if endpoint.usesRelay { return "relay-https" }
            let host = endpoint.baseURL.host ?? ""
            let kind = IPv4Address(host) != nil ? "ipv4" : IPv6Address(host) != nil ? "ipv6" : "ddns"
            let scope = InsecureHTTPHostPolicy.isLocalNetworkHost(host) ? "local" : "public"
            return "\(scope)-\(kind)-\(endpoint.baseURL.scheme ?? "unknown")"
        }
    }

    private enum ProbeResult: Sendable, Equatable {
        case reachable
        case accessCodeChallenge
        case musicServiceFailure
        case failed
    }
}

/// Per-client endpoint cache. FN Connect is re-resolved only after an explicit
/// route failure, while legacy address sources keep their exact stored URL.
public actor FnMusicEndpointProvider {
    private struct ResolutionOperation {
        let id: UUID
        let generation: UInt64
        let task: Task<FnMusicResolvedEndpoint, Error>
    }

    private let directEndpoint: FnMusicResolvedEndpoint?
    private let fnID: String?
    private let sourceID: String
    private let accessCode: String?
    private let resolver: FnConnectResolver
    private let runtime: SourceConnectionRuntime
    private let sharedResolutions: FnConnectResolutionMemory
    private var cachedEndpoint: FnMusicResolvedEndpoint?
    private var resolutionOperation: ResolutionOperation?
    private var resolutionGeneration: UInt64 = 0

    public init(
        source: MusicSource,
        accessCode: String? = nil,
        session: URLSession = .shared,
        dataLoader: FnConnectResolver.DataLoader? = nil,
        diagnosticLogger: FnConnectResolver.DiagnosticLogger? = nil,
        runtime: SourceConnectionRuntime = .shared,
        sharedResolutions: FnConnectResolutionMemory = .shared
    ) {
        self.accessCode = accessCode
        self.sourceID = source.id
        self.runtime = runtime
        self.sharedResolutions = sharedResolutions
        if let dataLoader {
            self.resolver = FnConnectResolver(data: dataLoader, diagnosticLogger: diagnosticLogger)
        } else {
            self.resolver = FnConnectResolver(session: session, diagnosticLogger: diagnosticLogger)
        }
        if source.type == .fnMusic, source.effectiveFnMusicConnectionMode == .fnConnect {
            self.fnID = source.host
            self.directEndpoint = nil
        } else {
            self.fnID = nil
            self.directEndpoint = FnMusicAPIProtocol.serverBaseURL(
                host: source.host ?? "",
                port: source.port,
                useSSL: source.useSsl,
                basePath: source.basePath
            ).map { FnMusicResolvedEndpoint(baseURL: $0, route: .direct) }
        }
    }

    public func endpoint(forceRefresh: Bool = false) async throws -> FnMusicResolvedEndpoint {
        try Task.checkCancellation()
        if let directEndpoint { return directEndpoint }
        guard let fnID else { throw FnConnectError.invalidID }
        if forceRefresh {
            await invalidate()
        }
        if let cachedEndpoint { return cachedEndpoint }
        let operation: ResolutionOperation
        if let existing = resolutionOperation {
            operation = existing
        } else {
            let key = FnConnectResolutionMemory.Key(fnID: fnID, accessCode: accessCode)
            let resolver = resolver
            let runtime = runtime
            let sharedResolutions = sharedResolutions
            let sourceID = sourceID
            let accessCode = accessCode
            operation = ResolutionOperation(
                id: UUID(),
                generation: resolutionGeneration,
                task: Task {
                    // Connectors are rebuilt often (source edits, a failed
                    // preflight, the write-back connector). A route resolved a
                    // moment ago on the same network path is still the answer;
                    // resolving again costs every private candidate's timeout.
                    let networkGeneration = await runtime.routeGeneration()
                    if let remembered = await sharedResolutions.endpoint(
                        for: key,
                        networkGeneration: networkGeneration
                    ) {
                        return remembered
                    }
                    let skipsLocal = await runtime.isLocalRouteBackedOff(for: sourceID)
                    let endpoint = try await resolver.resolve(
                        fnID,
                        accessCode: accessCode,
                        skipsLocalCandidates: skipsLocal
                    )
                    try Task.checkCancellation()
                    await sharedResolutions.remember(
                        endpoint,
                        for: key,
                        networkGeneration: networkGeneration
                    )
                    return endpoint
                }
            )
            resolutionOperation = operation
        }
        do {
            let endpoint = try await operation.task.value
            // Invalidation can start a new resolution while this await is suspended.
            // Neither late success nor late failure owns the replacement operation.
            guard resolutionGeneration == operation.generation else { throw CancellationError() }
            cachedEndpoint = endpoint
            if resolutionOperation?.id == operation.id { resolutionOperation = nil }
            try Task.checkCancellation()
            return endpoint
        } catch {
            if resolutionOperation?.id == operation.id {
                resolutionOperation = nil
            }
            throw error
        }
    }

    /// Forgets the resolved route after a route failure, including the copy
    /// shared with other connectors of this FN ID.
    public func invalidate() async {
        releaseSession()
        if let fnID {
            await sharedResolutions.forget(FnConnectResolutionMemory.Key(fnID: fnID, accessCode: accessCode))
        }
    }

    /// Drops this client's route without judging it: a logout or a cancelled
    /// login says nothing about whether the relay still works.
    public func releaseSession() {
        resolutionGeneration &+= 1
        resolutionOperation?.task.cancel()
        resolutionOperation = nil
        cachedEndpoint = nil
    }
}

/// FN Connect resolutions shared by every client of the same FN ID for as long
/// as the network path is unchanged (`SourceConnectionRuntime.routeGeneration`).
/// Memory only; nothing here is persisted.
public actor FnConnectResolutionMemory {
    public static let shared = FnConnectResolutionMemory()

    public struct Key: Hashable, Sendable {
        let fnID: String
        let accessCode: String?

        public init(fnID: String, accessCode: String?) {
            self.fnID = fnID
            self.accessCode = accessCode
        }
    }

    private var entries: [Key: (endpoint: FnMusicResolvedEndpoint, networkGeneration: UInt64)] = [:]

    public init() {}

    public func endpoint(for key: Key, networkGeneration: UInt64) -> FnMusicResolvedEndpoint? {
        guard let entry = entries[key] else { return nil }
        guard entry.networkGeneration == networkGeneration else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.endpoint
    }

    public func remember(_ endpoint: FnMusicResolvedEndpoint, for key: Key, networkGeneration: UInt64) {
        entries[key] = (endpoint, networkGeneration)
    }

    public func forget(_ key: Key) {
        entries.removeValue(forKey: key)
    }
}

/// Rebuilds an FN Music request after a same-host redirect. Authentication is
/// never forwarded cross-host or from HTTPS down to HTTP, and `authx` is
/// regenerated because its signature includes the final path and query.
public enum FnMusicRedirectPolicy {
    public static let maximumRedirects = 5

    public static func redirectedRequest(
        from original: URLRequest,
        to proposed: URLRequest
    ) -> URLRequest? {
        guard let originalURL = original.url,
              let proposedURL = proposed.url,
              let originalHost = originalURL.host?.lowercased(),
              let proposedHost = proposedURL.host?.lowercased(),
              originalHost == proposedHost else {
            return nil
        }
        let originalScheme = originalURL.scheme?.lowercased()
        let proposedScheme = proposedURL.scheme?.lowercased()
        guard proposedScheme == "https" || proposedScheme == "http",
              !(originalScheme == "https" && proposedScheme != "https"),
              effectivePort(for: originalURL) == effectivePort(for: proposedURL) else {
            return nil
        }

        var request = proposed
        request.httpMethod = original.httpMethod
        request.httpBody = original.httpBody
        for name in [
            "Cookie",
            "x-access-code",
            "x-access-source",
            "Accept",
            "Accept-Language",
            "Content-Type",
            "Range",
        ] {
            if let value = original.value(forHTTPHeaderField: name) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        request.setValue(nil, forHTTPHeaderField: FnMusicAPIProtocol.authxHeaderField)
        if proposedURL.path.contains(FnMusicAPIProtocol.apiPath) {
            FnMusicAPIProtocol.applyAuthx(to: &request)
        }
        return request
    }

    private static func effectivePort(for url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

private extension Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
