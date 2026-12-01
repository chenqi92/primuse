import Foundation
import Observation
import PrimuseKit

extension Notification.Name {
    static let primuseArtistWordmarkDidCache = Notification.Name("primuseArtistWordmarkDidCache")
}

enum FanartTvError: Error, Equatable, Sendable {
    case invalidMBID
    case notConfigured
    case unauthorized
    case rateLimited
    case unreachable
    case httpError(Int)
    case invalidResponse
}

/// Fanart.tv v3 Music API 客户端：按 MusicBrainz 艺人 ID 获取高清肖像与透明文字 Logo。
/// 仅在用户自行配置 API Key 时调用，不内置任何开发者密钥。
actor FanartTvClient {
    typealias RequestLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let shared = FanartTvClient()

    private static let maximumResponseBytes = 4 * 1024 * 1024
    private static let notFoundCooldown: TimeInterval = 6 * 3_600

    private static let apiSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    private let load: RequestLoader
    private var inFlight: [String: Task<Result<FanartTvArtistArtwork?, Error>, Never>] = [:]
    private var notFoundUntil: [String: Date] = [:]

    init(load: RequestLoader? = nil) {
        self.load = load ?? { request in
            try await TrustedHTTPTransport.data(
                for: request,
                session: Self.apiSession,
                maxBytes: Self.maximumResponseBytes
            )
        }
    }

    func fetchArtistArtwork(
        mbid: String,
        credentials: FanartTvCredentials,
        languageCode: String = "en",
        bypassCooldown: Bool = false
    ) async throws -> FanartTvArtistArtwork? {
        guard credentials.isConfigured else { throw FanartTvError.notConfigured }
        guard let url = FanartTvPolicy.artistEndpointURL(mbid: mbid) else {
            throw FanartTvError.invalidMBID
        }
        if !bypassCooldown, let until = notFoundUntil[mbid], until > Date() {
            return nil
        }

        if !bypassCooldown, let existing = inFlight[mbid] {
            return try await existing.value.get()
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(credentials.apiKey, forHTTPHeaderField: "api-key")
        if let clientKey = credentials.clientKey, !clientKey.isEmpty {
            request.setValue(clientKey, forHTTPHeaderField: "client-key")
        }
        request.setValue(WikipediaInsightPolicy.userAgent, forHTTPHeaderField: "User-Agent")

        let loader = self.load
        let task = Task<Result<FanartTvArtistArtwork?, Error>, Never> {
            do {
                let (data, response) = try await loader(request)
                guard let http = response as? HTTPURLResponse else {
                    return .failure(FanartTvError.invalidResponse)
                }
                switch http.statusCode {
                case 200...299:
                    let artwork = FanartTvPolicy.parseArtistArtwork(
                        from: data,
                        expectedMBID: mbid,
                        preferredLanguage: languageCode
                    )
                    return .success(artwork)
                case 404:
                    return .success(nil)
                case 401, 403:
                    return .failure(FanartTvError.unauthorized)
                case 429:
                    return .failure(FanartTvError.rateLimited)
                default:
                    return .failure(FanartTvError.httpError(http.statusCode))
                }
            } catch is CancellationError {
                return .failure(CancellationError())
            } catch let error as FanartTvError {
                return .failure(error)
            } catch {
                return .failure(FanartTvError.unreachable)
            }
        }

        if !bypassCooldown {
            inFlight[mbid] = task
        }
        let outcome = await task.value
        if !bypassCooldown {
            inFlight[mbid] = nil
        }

        switch outcome {
        case .success(let artwork):
            if artwork == nil {
                if !bypassCooldown {
                    notFoundUntil[mbid] = Date().addingTimeInterval(Self.notFoundCooldown)
                }
            } else {
                notFoundUntil[mbid] = nil
            }
            return artwork
        case .failure(let error):
            throw error
        }
    }
}

/// Fanart.tv 用户自备密钥（BYOK）与显示开关：密钥存入 Keychain（随 iCloud 钥匙串同步），开关存入 UserDefaults。
@MainActor
@Observable
final class FanartTvSettingsStore {
    private(set) var maskedAPIKey: String?
    private(set) var maskedClientKey: String?
    private(set) var isEnabled: Bool
    private(set) var showsWordmarkLogo: Bool
    private(set) var revision: UInt = 0
    private(set) var lastError: String?

    @ObservationIgnored private let storage: KeychainStorage
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let client: FanartTvClient

    init(
        storage: KeychainStorage = .live,
        defaults: UserDefaults = .standard,
        client: FanartTvClient = .shared
    ) {
        self.storage = storage
        self.defaults = defaults
        self.client = client
        self.isEnabled = defaults.object(forKey: FanartTvPolicy.enabledDefaultsKey) as? Bool ?? true
        self.showsWordmarkLogo = defaults.object(forKey: FanartTvPolicy.showWordmarkLogoDefaultsKey) as? Bool ?? true
        reload()
    }
}

extension FanartTvSettingsStore {
    static let shared = FanartTvSettingsStore()

    struct KeychainStorage: Sendable {
        let read: @Sendable (String) -> String?
        let write: @Sendable (String, String) -> Bool
        let delete: @Sendable (String) -> Bool

        static let live = KeychainStorage(
            read: { KeychainService.getPassword(for: $0) },
            write: { KeychainService.setPassword($0, for: $1) },
            delete: { KeychainService.deletePassword(for: $0) }
        )
    }

    enum TestOutcome: Equatable, Sendable {
        case success
        case failure(String)
    }

    var isConfigured: Bool { maskedAPIKey != nil }

    var isActive: Bool { isConfigured && isEnabled }

    func currentCredentials() -> FanartTvCredentials? {
        guard let rawAPI = storage.read(FanartTvPolicy.apiKeyKeychainAccount),
              let apiKey = FanartTvPolicy.validatedAPIKey(rawAPI) else {
            return nil
        }
        let clientKey = storage.read(FanartTvPolicy.clientKeyKeychainAccount)
            .flatMap { FanartTvPolicy.validatedAPIKey($0) }
        return FanartTvCredentials(apiKey: apiKey, clientKey: clientKey)
    }

    func reload() {
        let credentials = currentCredentials()
        let nextAPI = credentials.map { FanartTvPolicy.maskedKey($0.apiKey) }
        let nextClient = credentials?.clientKey.map { FanartTvPolicy.maskedKey($0) }
        let nextEnabled = defaults.object(forKey: FanartTvPolicy.enabledDefaultsKey) as? Bool ?? true
        let nextWordmark = defaults.object(forKey: FanartTvPolicy.showWordmarkLogoDefaultsKey) as? Bool ?? true
        let changed = nextAPI != maskedAPIKey
            || nextClient != maskedClientKey
            || nextEnabled != isEnabled
            || nextWordmark != showsWordmarkLogo
        maskedAPIKey = nextAPI
        maskedClientKey = nextClient
        isEnabled = nextEnabled
        showsWordmarkLogo = nextWordmark
        if changed {
            revision &+= 1
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: FanartTvPolicy.enabledDefaultsKey)
        revision &+= 1
    }

    func setShowsWordmarkLogo(_ shows: Bool) {
        guard showsWordmarkLogo != shows else { return }
        showsWordmarkLogo = shows
        defaults.set(shows, forKey: FanartTvPolicy.showWordmarkLogoDefaultsKey)
        revision &+= 1
    }

    @discardableResult
    func save(apiKey: String, clientKey: String) -> Bool {
        let trimmedAPI = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAPI: String
        if trimmedAPI.isEmpty {
            guard let existing = currentCredentials()?.apiKey else { return false }
            resolvedAPI = existing
        } else {
            guard let validAPI = FanartTvPolicy.validatedAPIKey(trimmedAPI) else { return false }
            resolvedAPI = validAPI
        }

        let trimmedClient = clientKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedClient: String?
        if trimmedClient.isEmpty {
            resolvedClient = currentCredentials()?.clientKey
        } else {
            guard let validClient = FanartTvPolicy.validatedAPIKey(trimmedClient) else { return false }
            resolvedClient = validClient
        }

        guard storage.write(resolvedAPI, FanartTvPolicy.apiKeyKeychainAccount) else { return false }
        if let resolvedClient {
            guard storage.write(resolvedClient, FanartTvPolicy.clientKeyKeychainAccount) else { return false }
        } else {
            _ = storage.delete(FanartTvPolicy.clientKeyKeychainAccount)
        }

        lastError = nil
        maskedAPIKey = FanartTvPolicy.maskedKey(resolvedAPI)
        maskedClientKey = resolvedClient.map { FanartTvPolicy.maskedKey($0) }
        revision &+= 1
        return true
    }

    func removeClientKey() {
        _ = storage.delete(FanartTvPolicy.clientKeyKeychainAccount)
        maskedClientKey = nil
        revision &+= 1
    }

    func remove() {
        _ = storage.delete(FanartTvPolicy.apiKeyKeychainAccount)
        _ = storage.delete(FanartTvPolicy.clientKeyKeychainAccount)
        lastError = nil
        maskedAPIKey = nil
        maskedClientKey = nil
        revision &+= 1
    }

    func testConnection(credentials: FanartTvCredentials? = nil) async -> TestOutcome {
        guard let active = credentials ?? currentCredentials() else {
            let msg = Self.message(for: .notConfigured)
            lastError = msg
            return .failure(msg)
        }
        do {
            let artwork = try await client.fetchArtistArtwork(
                mbid: FanartTvPolicy.connectionTestMBID,
                credentials: active,
                languageCode: "en",
                bypassCooldown: true
            )
            guard artwork != nil else {
                let msg = Self.message(for: .invalidResponse)
                lastError = msg
                return .failure(msg)
            }
            lastError = nil
            return .success
        } catch let error as FanartTvError {
            let msg = Self.message(for: error)
            lastError = msg
            return .failure(msg)
        } catch {
            let msg = Self.message(for: .unreachable)
            lastError = msg
            return .failure(msg)
        }
    }

    static func message(for error: FanartTvError) -> String {
        switch error {
        case .notConfigured:
            return String(localized: "fanart_tv_error_not_configured")
        case .unauthorized:
            return String(localized: "fanart_tv_error_unauthorized")
        case .rateLimited:
            return String(localized: "fanart_tv_error_rate_limited")
        case .unreachable:
            return String(localized: "fanart_tv_error_unreachable")
        case .invalidMBID, .httpError, .invalidResponse:
            return String(localized: "fanart_tv_error_failed")
        }
    }
}
