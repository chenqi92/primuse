import Foundation
import Observation
import PrimuseKit

struct OpenSubsonicScraperServer: Codable, Sendable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    var address: String
    var username: String
    /// 仅在内存中用于界面编辑与请求；`OpenSubsonicScraperSettings.save` 落盘前一律抹掉，
    /// 密码单独保存在 `OpenSubsonicScraperCredentialStore` 钥匙串。
    var password: String?

    init(
        id: String = UUID().uuidString,
        name: String = "",
        address: String,
        username: String,
        password: String? = nil
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.username = username
        self.password = password
    }
}

struct OpenSubsonicScraperSettings: Codable, Sendable, Equatable {
    static let defaultsKey = "primuse_opensubsonic_scrapers_v1"

    /// 默认复用已启用的 Subsonic / OpenSubsonic / Navidrome 音乐源，零重复配置即可刮削。
    var reusesMusicSources: Bool
    var servers: [OpenSubsonicScraperServer]

    init(reusesMusicSources: Bool = true, servers: [OpenSubsonicScraperServer] = []) {
        self.reusesMusicSources = reusesMusicSources
        self.servers = servers
    }

    static func load(defaults: UserDefaults = .standard) -> OpenSubsonicScraperSettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(OpenSubsonicScraperSettings.self, from: data)
        else {
            return OpenSubsonicScraperSettings()
        }
        return decoded
    }

    func save(defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(strippingCredentials()) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    var carriesLegacyCredentials: Bool {
        servers.contains { !($0.password ?? "").isEmpty }
    }

    func strippingCredentials() -> OpenSubsonicScraperSettings {
        var copy = self
        for index in copy.servers.indices {
            copy.servers[index].password = nil
        }
        return copy
    }

    func hydratingCredentials() -> OpenSubsonicScraperSettings {
        var copy = self
        for index in copy.servers.indices where (copy.servers[index].password ?? "").isEmpty {
            copy.servers[index].password = OpenSubsonicScraperCredentialStore.password(for: copy.servers[index].id)
        }
        return copy
    }

    var fingerprint: String {
        let serverPart = servers
            .map { [$0.id, $0.address, $0.username].joined(separator: "\u{1F}") }
            .joined(separator: "\u{1E}")
        return "\(reusesMusicSources ? "1" : "0")|\(serverPart)"
    }

    static func normalizedBaseURL(from rawAddress: String) -> URL? {
        var trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "http://" + trimmed
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.lowercased().hasSuffix("/rest") {
            trimmed = String(trimmed.dropLast(5))
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              let url = components.url
        else { return nil }
        return url
    }
}

enum OpenSubsonicScraperCredentialStore {
    static func account(for serverID: String) -> String {
        "scraper.opensubsonic.\(serverID).password"
    }

    static func password(for serverID: String) -> String? {
        KeychainService.getPassword(for: account(for: serverID))
    }

    @discardableResult
    static func save(_ password: String?, for serverID: String) -> Bool {
        let key = account(for: serverID)
        guard let trimmed = password, !trimmed.isEmpty else {
            return KeychainService.deletePassword(for: key)
        }
        return KeychainService.setPassword(trimmed, for: key)
    }

    @discardableResult
    static func remove(for serverID: String) -> Bool {
        KeychainService.deletePassword(for: account(for: serverID))
    }
}

struct OpenSubsonicScraperTarget: Sendable, Equatable {
    let id: String
    let displayName: String
    let baseURL: URL
    let username: String
    let password: String
    let apiVersion: String
    let prefersEncodedPassword: Bool
    let alternateTLSValidationHostname: String?
}

enum OpenSubsonicScraperTargetResolver {
    static func defaultSourcesFileURL(fileManager: FileManager = .default) -> URL {
        #if os(tvOS)
        let root = fileManager.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let root = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return root
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("sources.json")
    }

    static func sourcesModificationStamp(sourcesFileURL: URL? = nil) -> String {
        let url = sourcesFileURL ?? defaultSourcesFileURL()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else {
            return "0"
        }
        return String(date.timeIntervalSince1970)
    }

    static func activeSubsonicMusicSourceCount(sourcesFileURL: URL? = nil) -> Int {
        loadEnabledSubsonicMusicSources(sourcesFileURL: sourcesFileURL).count
    }

    static func hasUsableTargets(
        settings: OpenSubsonicScraperSettings = .load(),
        sourcesFileURL: URL? = nil
    ) -> Bool {
        if !settings.servers.isEmpty { return true }
        guard settings.reusesMusicSources else { return false }
        return activeSubsonicMusicSourceCount(sourcesFileURL: sourcesFileURL) > 0
    }

    static func resolveTargets(
        settings: OpenSubsonicScraperSettings = .load(),
        sourcesFileURL: URL? = nil,
        passwordProvider: (String) -> String? = { KeychainService.getPassword(for: $0) }
    ) -> [OpenSubsonicScraperTarget] {
        var targets: [OpenSubsonicScraperTarget] = []
        var seenEndpoints = Set<String>()

        func appendIfUnique(_ target: OpenSubsonicScraperTarget) {
            let endpointKey = "\(target.baseURL.absoluteString.lowercased())|\(target.username.lowercased())"
            guard seenEndpoints.insert(endpointKey).inserted else { return }
            targets.append(target)
        }

        let hydrated = settings.hydratingCredentials()
        for server in hydrated.servers {
            let username = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let password = server.password ?? passwordProvider(OpenSubsonicScraperCredentialStore.account(for: server.id)) ?? ""
            guard !username.isEmpty, !password.isEmpty,
                  let baseURL = OpenSubsonicScraperSettings.normalizedBaseURL(from: server.address)
            else { continue }
            let name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
            appendIfUnique(
                OpenSubsonicScraperTarget(
                    id: "standalone-\(server.id)",
                    displayName: name.isEmpty ? (baseURL.host ?? "OpenSubsonic") : name,
                    baseURL: baseURL,
                    username: username,
                    password: password,
                    apiVersion: "1.16.1",
                    prefersEncodedPassword: false,
                    alternateTLSValidationHostname: nil
                )
            )
        }

        if settings.reusesMusicSources {
            for source in loadEnabledSubsonicMusicSources(sourcesFileURL: sourcesFileURL) {
                let username = (source.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let password = passwordProvider(source.id) ?? ""
                guard !username.isEmpty, !password.isEmpty,
                      let baseURL = makeBaseURL(for: source)
                else { continue }
                appendIfUnique(
                    OpenSubsonicScraperTarget(
                        id: "source-\(source.id)",
                        displayName: source.name,
                        baseURL: baseURL,
                        username: username,
                        password: password,
                        apiVersion: source.type == .airsonic ? "1.15.0" : "1.16.1",
                        prefersEncodedPassword: source.type == .airsonic,
                        alternateTLSValidationHostname: nil
                    )
                )
            }
        }

        return targets
    }

    private static func loadEnabledSubsonicMusicSources(sourcesFileURL: URL?) -> [MusicSource] {
        let url = sourcesFileURL ?? defaultSourcesFileURL()
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let sources = try? decoder.decode([MusicSource].self, from: data) else { return [] }
        return sources.filter { $0.isEnabled && !$0.isDeleted && $0.type.isSubsonicFamily }
    }

    private static func makeBaseURL(for source: MusicSource) -> URL? {
        let rawHost = (source.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawHost.isEmpty else { return nil }
        let scheme = source.useSsl ? "https" : "http"
        let port = source.port ?? source.type.defaultPort(useSsl: source.useSsl)
        guard let root = NetworkURLBuilder.baseURL(host: rawHost, scheme: scheme, port: port) else {
            return nil
        }
        return ProxyPrefixedBasePathPolicy.appending(source.basePath, to: root)
    }
}

@MainActor
@Observable
final class OpenSubsonicScraperStore {
    var reusesMusicSources: Bool { didSet { persist() } }
    var servers: [OpenSubsonicScraperServer] { didSet { persist() } }

    private let defaults: UserDefaults
    @ObservationIgnored private var suppressPersist = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loaded = Self.loadMigratingLegacyCredentials(defaults: defaults)
        self.reusesMusicSources = loaded.reusesMusicSources
        self.servers = loaded.servers

        CloudKVSSync.shared.register(key: OpenSubsonicScraperSettings.defaultsKey) { [weak self] in
            self?.reloadFromDefaults()
        }
    }
}

extension OpenSubsonicScraperStore {
    static let shared = OpenSubsonicScraperStore()

    private func reloadFromDefaults() {
        let loaded = Self.loadMigratingLegacyCredentials(defaults: defaults)
        guard loaded.reusesMusicSources != reusesMusicSources || loaded.servers != servers else { return }
        suppressPersist = true
        defer { suppressPersist = false }
        reusesMusicSources = loaded.reusesMusicSources
        servers = loaded.servers
    }

    private static func loadMigratingLegacyCredentials(defaults: UserDefaults) -> OpenSubsonicScraperSettings {
        let stored = OpenSubsonicScraperSettings.load(defaults: defaults)
        if stored.carriesLegacyCredentials {
            var allSaved = true
            for server in stored.servers {
                guard let password = server.password, !password.isEmpty else { continue }
                if !OpenSubsonicScraperCredentialStore.save(password, for: server.id) {
                    allSaved = false
                }
            }
            if allSaved {
                stored.save(defaults: defaults)
            }
        }
        return stored.hydratingCredentials()
    }

    @discardableResult
    func add(name: String, address: String, username: String, password: String) -> Bool {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty,
              let normalizedURL = OpenSubsonicScraperSettings.normalizedBaseURL(from: address)
        else { return false }
        let server = OpenSubsonicScraperServer(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            address: normalizedURL.absoluteString,
            username: trimmedUser,
            password: password
        )
        _ = OpenSubsonicScraperCredentialStore.save(password, for: server.id)
        servers.append(server)
        return true
    }

    @discardableResult
    func update(id: String, name: String, address: String, username: String, password: String?) -> Bool {
        guard let index = servers.firstIndex(where: { $0.id == id }),
              let normalizedURL = OpenSubsonicScraperSettings.normalizedBaseURL(from: address)
        else { return false }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty else { return false }
        var updated = servers[index]
        if let password, !password.isEmpty, password != updated.password {
            _ = OpenSubsonicScraperCredentialStore.save(password, for: id)
            updated.password = password
        }
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.address = normalizedURL.absoluteString
        updated.username = trimmedUser
        servers[index] = updated
        return true
    }

    func remove(id: String) {
        OpenSubsonicScraperCredentialStore.remove(for: id)
        servers.removeAll { $0.id == id }
    }

    private func persist() {
        guard !suppressPersist else { return }
        OpenSubsonicScraperSettings(
            reusesMusicSources: reusesMusicSources,
            servers: servers
        ).save(defaults: defaults)
        CloudKVSSync.shared.markChanged(key: OpenSubsonicScraperSettings.defaultsKey)
    }
}
