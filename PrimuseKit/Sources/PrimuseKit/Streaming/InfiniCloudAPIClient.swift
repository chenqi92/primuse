import CryptoKit
import Foundation

/// REST discovers the account's node once; file operations use the existing WebDAV transport.
public enum InfiniCloudAPIClient {
    public static let apiKeyInfoKey = "PrimuseInfiniCloudAPIKey"
    public static let apiKeyHeaderField = "X-TeraCLOUD-API-KEY"
    public static let keepaliveInterval: TimeInterval = 24 * 60 * 60
    public static let keepaliveFailureCooldown: TimeInterval = 60 * 60
    static let userURL = URL(string: "https://api.infini-cloud.net/v2/api/ba/user")!
    private static let keepaliveDefaultsPrefix = "PrimuseInfiniCloudLastLogin."
    private static let keepaliveCoordinator = KeepaliveCoordinator()

    public struct Account: Sendable, Equatable {
        public let webDAVURL: URL
        public let username: String?
        public let capacity: Int64?
    }

    public enum Failure: Error, LocalizedError, Sendable, Equatable {
        case missingAPIKey, authenticationFailed, invalidResponse
        case http(Int)

        public var errorDescription: String? {
            switch self {
            case .missingAPIKey: PMString("infinicloud_missing_api_key")
            case .authenticationFailed: PMString("ext.tv.test.authFailed")
            case .invalidResponse: URLError(.badServerResponse).localizedDescription
            case .http(let status): PMString("ext.tv.playback.httpError", status)
            }
        }
    }

    public static func bundledAPIKey(bundle: Bundle = .main) -> String? {
        normalizedAPIKey(bundle.object(forInfoDictionaryKey: apiKeyInfoKey) as? String)
    }

    static func normalizedAPIKey(_ value: String?) -> String? {
        guard let key = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              key.utf8.count == 32,
              key.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
        return key
    }

    public static func needsDiscovery(source: MusicSource?, username: String, hasNewPassword: Bool) -> Bool {
        guard let source, source.type == .infiniCloud,
              source.username == username.trimmingCharacters(in: .whitespacesAndNewlines),
              !hasNewPassword, source.useSsl else { return true }
        var components = URLComponents()
        components.scheme = "https"
        components.host = source.host
        components.port = source.port
        components.path = source.basePath ?? ""
        guard let url = components.url else { return true }
        return validWebDAVURL(url) == nil
    }

    public static func fetchAccount(
        username: String,
        password: String,
        apiKey: String? = bundledAPIKey(),
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> Account {
        let request = try userRequest(username: username, password: password, apiKey: apiKey)
        // Neither the app key nor Basic credentials may follow a redirect to another server.
        sessionConfiguration.urlCache = nil
        sessionConfiguration.urlCredentialStorage = nil
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: sessionConfiguration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        let (data, response) = try await StreamResolverHTTPTransport.data(
            for: request, session: session, maximumBytes: 1_048_576
        )
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        let resolved = try account(from: data, statusCode: http.statusCode)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
           let accountKey = keepaliveAccountKey(for: username) {
            await keepaliveCoordinator.recordSuccess(
                accountKey: accountKey,
                now: Date().timeIntervalSince1970,
                store: .live
            )
        }
        return resolved
    }

    /// Refreshes InfiniCLOUD's daily last-login timestamp in the background when a source
    /// is accessed over WebDAV, preventing account inactivity expiration without blocking I/O.
    public static func noteSourceAccess(source: MusicSource, username: String?, password: String?) {
        guard source.type == .infiniCloud,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              let apiKey = bundledAPIKey(),
              let username, let password, !password.isEmpty,
              keepaliveAccountKey(for: username) != nil else { return }
        Task(priority: .utility) {
            await refreshLastLoginIfNeeded(username: username, password: password, apiKey: apiKey)
        }
    }

    static func refreshLastLoginIfNeeded(
        username: String,
        password: String,
        apiKey: String?,
        coordinator: KeepaliveCoordinator? = nil,
        store: KeepaliveStore = .live,
        now: @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        send: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async {
        let activeCoordinator = coordinator ?? keepaliveCoordinator
        guard let accountKey = keepaliveAccountKey(for: username),
              let request = try? userRequest(username: username, password: password, apiKey: apiKey),
              await activeCoordinator.beginIfDue(accountKey: accountKey, now: now(), store: store) else { return }
        do {
            let (data, response): (Data, URLResponse)
            if let send {
                (data, response) = try await send(request)
            } else {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.urlCache = nil
                configuration.urlCredentialStorage = nil
                configuration.httpCookieStorage = nil
                configuration.timeoutIntervalForResource = 30
                let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                (data, response) = try await StreamResolverHTTPTransport.data(
                    for: request, session: session, maximumBytes: 1_048_576
                )
            }
            guard let http = response as? HTTPURLResponse else {
                await activeCoordinator.completeFailure(accountKey: accountKey, now: now())
                return
            }
            _ = try account(from: data, statusCode: http.statusCode)
            await activeCoordinator.completeSuccess(accountKey: accountKey, now: now(), store: store)
        } catch {
            await activeCoordinator.completeFailure(accountKey: accountKey, now: now())
        }
    }

    static func keepaliveAccountKey(for username: String) -> String? {
        let normalized = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, !normalized.contains(":") else { return nil }
        let digest = SHA256.hash(data: Data(normalized.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return keepaliveDefaultsPrefix + digest
    }

    static func userRequest(username: String, password: String, apiKey: String?) throws -> URLRequest {
        guard let key = normalizedAPIKey(apiKey) else { throw Failure.missingAPIKey }
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty, !username.contains(":"), !password.isEmpty else {
            throw Failure.authenticationFailed
        }
        var request = URLRequest(url: userURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(key, forHTTPHeaderField: apiKeyHeaderField)
        request.setValue("Basic " + Data("\(username):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        request.setValue("Primuse/\(version) (com.welape.yuanyin; Apple platforms)", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func account(from data: Data, statusCode: Int) throws -> Account {
        if statusCode == 401 { throw Failure.authenticationFailed }
        guard (200...299).contains(statusCode) else { throw Failure.http(statusCode) }
        struct Response: Decodable {
            let result: Int
            let webdav_url: String?
            let user: String?
            let capacity: Int64?

            private enum CodingKeys: String, CodingKey {
                case result, webdav_url, user, capacity
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                result = try container.decode(Int.self, forKey: .result)
                webdav_url = try container.decodeIfPresent(String.self, forKey: .webdav_url)
                user = try container.decodeIfPresent(String.self, forKey: .user)
                if let exact = try? container.decodeIfPresent(Int64.self, forKey: .capacity) {
                    capacity = exact
                } else if let floating = try? container.decodeIfPresent(Double.self, forKey: .capacity),
                          floating.isFinite,
                          floating >= Double(Int64.min),
                          floating < Double(Int64.max) {
                    capacity = Int64(floating)
                } else {
                    capacity = nil
                }
            }
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data), response.result == 0,
              let rawURL = response.webdav_url, let url = URL(string: rawURL),
              let webDAVURL = validWebDAVURL(url) else { throw Failure.invalidResponse }
        return Account(webDAVURL: webDAVURL, username: response.user, capacity: response.capacity)
    }

    private static func validWebDAVURL(_ url: URL) -> URL? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https", let host = components.host?.lowercased(),
              host.hasSuffix(".infini-cloud.net") || host.hasSuffix(".teracloud.jp"),
              components.port == nil || components.port == 443,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path == "/dav" || components.path == "/dav/" else { return nil }
        return url
    }

    struct KeepaliveStore: Sendable {
        let load: @Sendable (String) -> TimeInterval?
        let save: @Sendable (String, TimeInterval) -> Void

        static let live = KeepaliveStore(
            load: { UserDefaults.standard.object(forKey: $0) as? Double },
            save: { UserDefaults.standard.set($1, forKey: $0) }
        )
    }

    actor KeepaliveCoordinator {
        private var inFlight: Set<String> = []
        private var nextRetryAt: [String: TimeInterval] = [:]

        func beginIfDue(accountKey: String, now: TimeInterval, store: KeepaliveStore) -> Bool {
            guard !inFlight.contains(accountKey) else { return false }
            if let retryAt = nextRetryAt[accountKey], now < retryAt {
                return false
            }
            if let lastSuccess = store.load(accountKey),
               now >= lastSuccess,
               now - lastSuccess < InfiniCloudAPIClient.keepaliveInterval {
                return false
            }
            inFlight.insert(accountKey)
            return true
        }

        func recordSuccess(accountKey: String, now: TimeInterval, store: KeepaliveStore) {
            nextRetryAt.removeValue(forKey: accountKey)
            store.save(accountKey, now)
        }

        func completeSuccess(accountKey: String, now: TimeInterval, store: KeepaliveStore) {
            inFlight.remove(accountKey)
            recordSuccess(accountKey: accountKey, now: now, store: store)
        }

        func completeFailure(accountKey: String, now: TimeInterval) {
            inFlight.remove(accountKey)
            if nextRetryAt.count >= 32 {
                nextRetryAt.removeAll()
            }
            nextRetryAt[accountKey] = now + InfiniCloudAPIClient.keepaliveFailureCooldown
        }
    }
}
