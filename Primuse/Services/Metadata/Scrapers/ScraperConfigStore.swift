import Foundation
import PrimuseKit

/// Non-persistent review payload shown before a custom scraper is imported.
struct ScraperImportSummary: Sendable {
    let configs: [ScraperConfig]
    let sourceURL: URL?
    let sourceHost: String?
    /// 从文件导入时的文件名。
    let sourceFileName: String?
    let domains: [String]
    let sslTrustDomains: [String]
    let capabilities: [String]
    let methods: [String]
    let endpointCount: Int
    let ruleCount: Int
    let includesHeaders: Bool
    let includesCookie: Bool
    let includesSecrets: Bool
    let warnings: [String]

    var sourceDescription: String {
        if let sourceHost { return sourceHost }
        if let sourceFileName { return sourceFileName }
        return String(localized: "scraper_source_pasted_json")
    }
}

/// User-facing scraper import accepts either inline JSON or a remote manifest
/// URL in the same field. Keep classification here so every settings surface
/// follows exactly the same rules.
enum ScraperImportInput {
    case json(String)
    case remoteURL(URL)
}

/// Manages storage and retrieval of user-imported ScraperConfig JSON files.
/// Configs are stored as individual .json files in Application Support/Primuse/ScraperConfigs/.
final class ScraperConfigStore: @unchecked Sendable {
    static let shared = ScraperConfigStore()

    private static let maxRemoteImportBytes = 2 * 1024 * 1024
    private static let persistenceQueue = DispatchQueue(label: "com.primuse.ScraperConfigStore.persistence", qos: .utility)
    private static let pendingLock = NSLock()
    nonisolated(unsafe) private static var pendingWritesByDir: [String: Int] = [:]

    private let configDir: URL
    private var cache: [String: ScraperConfig] = [:]
    private let lock = NSLock()
    private struct Subscription: Codable, Equatable {
        let url: URL
        let generation: UUID
        var version: Int
        var nextCheck: Date
        var reviewVersion: Int?
    }
    private var subscriptions: [String: Subscription] = [:]
    private var updatingURLs: Set<URL> = []
    private let manifestLoader: (@Sendable (URL) async throws -> String)?
    private var subscriptionsURL: URL { configDir.appendingPathComponent("auto-update.subscriptions") }

    private static func flushPendingWrites(for directory: URL) {
        let key = directory.standardizedFileURL.path
        let hasPending = pendingLock.withLock { (pendingWritesByDir[key] ?? 0) > 0 }
        if hasPending { persistenceQueue.sync {} }
    }

    private convenience init() {
        #if os(tvOS)
        let appSupport = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let appSupport = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        self.init(configDirectory: appSupport.appendingPathComponent("Primuse/ScraperConfigs"))
    }

    init(configDirectory: URL, manifestLoader: (@Sendable (URL) async throws -> String)? = nil) {
        configDir = configDirectory
        self.manifestLoader = manifestLoader
        Self.flushPendingWrites(for: configDirectory)
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        loadAll()
        if let data = try? Data(contentsOf: subscriptionsURL),
           let saved = try? JSONDecoder().decode([String: Subscription].self, from: data) {
            subscriptions = saved.filter { id, _ in
                guard let config = cache[id] else { return false }
                return config.isDeleted != true
            }
        }
    }

    // MARK: - Public API

    /// Live (non-deleted) imported configs for normal UI use.
    var allConfigs: [ScraperConfig] {
        lock.withLock { cache.values.filter { $0.isDeleted != true }.sorted { $0.name < $1.name } }
    }

    /// Includes soft-deleted entries for CloudKit sync tombstones.
    var allConfigsIncludingDeleted: [ScraperConfig] {
        lock.withLock { Array(cache.values).sorted { $0.name < $1.name } }
    }

    /// Soft-deleted configs, newest deletion first.
    var recentlyDeletedConfigs: [ScraperConfig] {
        lock.withLock {
            cache.values.filter { $0.isDeleted == true }
                .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
        }
    }

    /// Get config by ID (including soft-deleted entries for cloud sync).
    func config(for id: String) -> ScraperConfig? {
        lock.withLock { ScraperConfig.builtInConfigs.first { $0.id == id } ?? cache[id] }
    }

    /// Import one or more configs from single object, array, concatenated objects, or bundle manifest JSON.
    @discardableResult
    func importFromJSON(_ jsonString: String) throws -> [ScraperConfig] {
        try importConfigs(parseConfigs(from: jsonString))
    }

    /// Parse and validate one or more configs without writing them to disk.
    /// `fileName` names the file the JSON was read from, for the review sheet.
    func previewImportFromJSON(_ jsonString: String, fileName: String? = nil) throws -> ScraperImportSummary {
        try makeImportSummary(configs: parseConfigs(from: jsonString), sourceURL: nil, fileName: fileName)
    }

    /// 读用户在文件选择器里挑的配置文件（.json 或纯文本）。选择器给的是沙箱外的 URL，
    /// 要开安全作用域才读得到；大小上限与在线下载相同，内容按 UTF-8 读（去掉 BOM）。
    func readImportFile(at url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > Self.maxRemoteImportBytes {
            throw ScraperConfigError.importFileTooLarge
        }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxRemoteImportBytes else {
            throw ScraperConfigError.importFileTooLarge
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ScraperConfigError.importFileUnreadable
        }
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    /// Recognize inline JSON and HTTPS manifest URLs without requiring the
    /// user to select an import mode first. JSON-looking input stays classified
    /// as JSON even when malformed so the decoder can return the useful parse
    /// error. Remote manifest URLs are HTTPS-only and cannot carry credentials.
    func classifyImportInput(_ input: String) throws -> ScraperImportInput {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ScraperConfigError.invalidInput("Empty input")
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return .json(trimmed)
        }
        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           components.host?.isEmpty == false {
            guard scheme == "https" else {
                if scheme == "http" {
                    throw ScraperConfigError.downloadFailed("Only HTTPS URLs are supported")
                }
                throw ScraperConfigError.invalidInput("Paste scraper JSON or an HTTPS manifest URL")
            }
            guard components.user == nil, components.password == nil, let url = components.url else {
                throw ScraperConfigError.invalidInput("Manifest URLs cannot contain credentials")
            }
            return .remoteURL(url)
        }
        throw ScraperConfigError.invalidInput("Paste scraper JSON or an HTTPS manifest URL")
    }

    /// Persist configs that have already been parsed/reviewed.
    @discardableResult
    func importConfigs(_ configs: [ScraperConfig]) throws -> [ScraperConfig] {
        try persistAll(configs)
    }

    @discardableResult
    func confirmImport(_ preview: ScraperImportSummary, automaticallyUpdates: Bool = false) throws -> [ScraperConfig] {
        let url = automaticallyUpdates ? preview.sourceURL : nil
        if let url { _ = try classifyImportInput(url.absoluteString) }
        return try persistAll(preview.configs, subscriptionURL: url)
    }

    func automaticallyUpdates(id: String) -> Bool {
        lock.withLock { subscriptions[id] != nil }
    }

    func updateNeedsReview(id: String) -> Bool {
        lock.withLock { subscriptions[id]?.reviewVersion != nil }
    }

    /// Each URL is fetched once per batch; only sources explicitly imported with consent can change.
    func refreshSubscriptionsIfDue(now: Date = Date()) async -> [ScraperConfig] {
        let batches = beginSubscriptionRefresh(now: now)
        var updated: [ScraperConfig] = []
        for (url, snapshots) in batches {
            do {
                try Task.checkCancellation()
                let preview = try await previewImportFromURL(url)
                try Task.checkCancellation()
                updated += try applySubscriptionRefresh(preview.configs, url: url, snapshots: snapshots, now: now)
            } catch ScraperConfigError.legacyScriptUnsupported {
                Self.flushPendingWrites(for: configDir)
                lock.withLock {
                    var next = subscriptions
                    for (id, snapshot) in snapshots where next[id]?.generation == snapshot.subscription.generation {
                        next[id]?.reviewVersion = snapshot.version
                        next[id]?.nextCheck = now.addingTimeInterval(86400)
                    }
                    try? saveSubscriptionsUnlocked(next)
                }
            } catch {
                plog("Scraper subscription refresh failed; keeping installed configs")
            }
            _ = lock.withLock { updatingURLs.remove(url) }
        }
        if !updated.isEmpty {
            NotificationCenter.default.post(name: .primuseScraperConfigDidChange, object: nil,
                                            userInfo: ["ids": updated.map(\.id)])
        }
        return updated
    }

    private struct SubscriptionSnapshot {
        let subscription: Subscription
        let modifiedAt: Date?
        let version: Int
    }

    private func beginSubscriptionRefresh(now: Date) -> [URL: [String: SubscriptionSnapshot]] {
        Self.flushPendingWrites(for: configDir)
        return lock.withLock {
            var batches: [URL: [String: SubscriptionSnapshot]] = [:]
            var next = subscriptions
            for (id, subscription) in subscriptions {
                guard subscription.nextCheck.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate,
                      !updatingURLs.contains(subscription.url),
                      let config = cache[id], config.isDeleted != true,
                      !ScraperConfig.builtInConfigs.contains(where: { $0.id == id }) else { continue }
                batches[subscription.url, default: [:]][id] = SubscriptionSnapshot(
                    subscription: subscription, modifiedAt: config.modifiedAt, version: config.version)
                next[id]?.nextCheck = now.addingTimeInterval(3600)
            }
            guard !batches.isEmpty else { return [:] }
            do { try saveSubscriptionsUnlocked(next) } catch { return [:] }
            updatingURLs.formUnion(batches.keys)
            return batches
        }
    }

    private func applySubscriptionRefresh(
        _ configs: [ScraperConfig], url: URL, snapshots: [String: SubscriptionSnapshot], now: Date
    ) throws -> [ScraperConfig] {
        guard Set(configs.map(\.id)).count == configs.count else {
            throw ScraperConfigError.validationFailed("Duplicate source IDs")
        }
        Self.flushPendingWrites(for: configDir)
        return try lock.withLock {
            var next = subscriptions
            var updated: [ScraperConfig] = []
            for (id, snapshot) in snapshots {
                guard next[id]?.generation == snapshot.subscription.generation,
                      next[id]?.url == url, let current = cache[id], current.isDeleted != true,
                      current.version == snapshot.version, current.modifiedAt == snapshot.modifiedAt else { continue }
                next[id]?.nextCheck = now.addingTimeInterval(86400)
                guard var incoming = configs.first(where: { $0.id == id }),
                      incoming.isDeleted != true, incoming.version > current.version else { continue }
                guard ScraperNetworkScope.permitsAutomaticUpdate(from: current, to: incoming) else {
                    next[id]?.reviewVersion = incoming.version
                    continue
                }
                next[id]?.reviewVersion = nil
                // 已有参数保留本机的值；新版本新加的参数键补进来，否则需要新参数的规则更新后会一直失败。
                let addedSecrets = (incoming.secrets ?? [:]).filter { current.secrets?[$0.key] == nil }
                incoming.secrets = addedSecrets.isEmpty
                    ? current.secrets
                    : (current.secrets ?? [:]).merging(addedSecrets) { kept, _ in kept }
                incoming.cookie = current.cookie
                for (key, value) in current.headers ?? [:]
                    where !ScraperNetworkScope.isPublicHeader(key) {
                    var headers = incoming.headers ?? [:]
                    headers = headers.filter { $0.key.lowercased() != key.lowercased() }
                    headers[key] = value
                    incoming.headers = headers
                }
                // Endpoint credentials follow the already-approved endpoint, not the remote publisher.
                func preserved(_ nextEndpoint: EndpointConfig?, _ oldEndpoint: EndpointConfig?) -> EndpointConfig? {
                    guard var endpoint = nextEndpoint else { return nil }
                    for (key, value) in oldEndpoint?.headers ?? [:] where !ScraperNetworkScope.isPublicHeader(key) {
                        var headers = endpoint.headers ?? [:]
                        headers = headers.filter { $0.key.lowercased() != key.lowercased() }
                        headers[key] = value
                        endpoint.headers = headers
                    }
                    return endpoint
                }
                incoming.search = preserved(incoming.search, current.search)
                incoming.detail = preserved(incoming.detail, current.detail)
                incoming.cover = preserved(incoming.cover, current.cover)
                incoming.lyrics = preserved(incoming.lyrics, current.lyrics)
                incoming.dynamicCover = preserved(incoming.dynamicCover, current.dynamicCover)
                incoming.artist = preserved(incoming.artist, current.artist)
                incoming.isDeleted = false
                incoming.deletedAt = nil
                incoming.modifiedAt = now
                do {
                    try writeToDiskUnlocked(incoming)
                    if !addedSecrets.isEmpty, let secrets = incoming.secrets {
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                        try encoder.encode(secrets).write(to: secretsFileURL(for: id), options: .atomic)
                    }
                } catch {
                    next[id]?.nextCheck = now.addingTimeInterval(3600)
                    continue
                }
                cache[id] = incoming
                next[id]?.version = incoming.version
                updated.append(incoming)
            }
            do { try saveSubscriptionsUnlocked(next) }
            catch { plog("Scraper subscription schedule could not be saved") }
            return updated
        }
    }

    private func saveSubscriptionsUnlocked(_ value: [String: Subscription]) throws {
        guard value != subscriptions else { return }
        try JSONEncoder().encode(value).write(to: subscriptionsURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        subscriptions = value
    }

    private func parseConfigs(from jsonString: String) throws -> [ScraperConfig] {
        guard jsonString.utf8.count <= Self.maxRemoteImportBytes else { throw ScraperConfigError.importFileTooLarge }
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ScraperConfigError.invalidJSON("Empty input")
        }

        let decoder = JSONDecoder()
        let configs: [ScraperConfig]

        if trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8) else {
                throw ScraperConfigError.invalidJSON("Cannot encode string as UTF-8")
            }
            configs = try decoder.decode([ScraperConfig].self, from: data)
        } else if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8) else {
                throw ScraperConfigError.invalidJSON("Cannot encode string as UTF-8")
            }
            if let bundle = try? decoder.decode(BundleManifest.self, from: data),
               !bundle.sources.isEmpty {
                configs = bundle.sources
            } else {
                let chunks = try extractTopLevelObjects(trimmed)
                configs = try chunks.map { try decoder.decode(ScraperConfig.self, from: $0) }
            }
        } else {
            throw ScraperConfigError.invalidJSON("Expected '{' or '[' at start")
        }

        for config in configs { try validate(config) }
        return configs
    }

    private struct BundleManifest: Decodable {
        let sources: [ScraperConfig]
    }

    /// Import one or more configs from a URL — downloads the JSON and imports it.
    func importFromURL(_ url: URL) async throws -> [ScraperConfig] {
        try importConfigs((try await previewImportFromURL(url)).configs)
    }

    /// Download, parse and validate a remote config without writing it to disk.
    func previewImportFromURL(_ url: URL) async throws -> ScraperImportSummary {
        _ = try classifyImportInput(url.absoluteString)
        let jsonString: String
        if let manifestLoader { jsonString = try await manifestLoader(url) }
        else { jsonString = try await downloadConfigJSON(from: url) }
        return try makeImportSummary(configs: parseConfigs(from: jsonString), sourceURL: url, fileName: nil)
    }

    private func downloadConfigJSON(from url: URL) async throws -> String {
        guard url.scheme?.lowercased() == "https" else {
            throw ScraperConfigError.downloadFailed("Only HTTPS URLs are supported")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: ScraperManifestRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ScraperConfigError.downloadFailed("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let declaredLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
        if let declaredLength,
           declaredLength < 0 || declaredLength > Self.maxRemoteImportBytes {
            throw ScraperConfigError.downloadFailed("Invalid response size")
        }

        var data = Data()
        data.reserveCapacity(min(declaredLength ?? 0, Self.maxRemoteImportBytes))
        for try await byte in bytes {
            if data.count >= Self.maxRemoteImportBytes {
                throw ScraperConfigError.downloadFailed("Response too large")
            }
            data.append(byte)
        }
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw ScraperConfigError.invalidJSON("Response is not valid UTF-8")
        }
        return jsonString
    }

    private func makeImportSummary(
        configs: [ScraperConfig],
        sourceURL: URL?,
        fileName: String?
    ) throws -> ScraperImportSummary {
        guard !configs.isEmpty else {
            throw ScraperConfigError.invalidJSON("No config object found")
        }
        for config in configs { try validate(config) }

        let endpoints = configs.flatMap { Self.endpoints(in: $0) }
        let fallbacks = configs.compactMap { LegacyScraperCompatibility.lyricsFallback(for: $0) }
        let endpointDomains = fallbacks.flatMap { Self.hosts(in: $0.url) } + endpoints.compactMap(\.assetHosts).flatMap { $0 } + endpoints.flatMap { endpoint in
            Self.hosts(in: endpoint.url)
                + Self.hosts(in: endpoint.bodyTemplate ?? "")
                + [endpoint.script, endpoint.requestScript, endpoint.responseScript, endpoint.playlistScript]
                    .compactMap { $0 }.flatMap { Self.hosts(in: $0) }
        }
        let sslTrustDomains = configs
            .flatMap { $0.sslTrustDomains ?? [] }
            .compactMap(Self.normalizedHost)
        let capabilities = configs
            .flatMap(\.capabilities)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let methods = (fallbacks.isEmpty ? [] : ["GET"]) + endpoints
            .map { $0.method.uppercased() }
            .filter { !$0.isEmpty }
        let includesHeaders = configs.contains { $0.headers?.isEmpty == false }
            || endpoints.contains { $0.headers?.isEmpty == false }
        let includesCookie = configs.contains { config in
            config.cookie?.isEmpty == false
                || config.headers?.keys.contains(where: { $0.caseInsensitiveCompare("cookie") == .orderedSame }) == true
                || Self.endpoints(in: config).contains {
                    $0.headers?.keys.contains(where: { $0.caseInsensitiveCompare("cookie") == .orderedSame }) == true
                }
        }
        let includesSecrets = configs.contains { $0.secrets?.isEmpty == false }
        let scripts = endpoints.flatMap { [$0.script, $0.requestScript, $0.responseScript, $0.playlistScript].compactMap { $0 } }
        let ruleCount = endpoints.filter { $0.rule != nil }.count

        var warnings: [String] = []
        if Set(endpointDomains).isEmpty {
            warnings.append(String(localized: "scraper_warn_no_fixed_domain"))
        }
        if includesCookie {
            warnings.append(String(localized: "scraper_warn_includes_cookie"))
        } else if includesHeaders {
            warnings.append(String(localized: "scraper_warn_custom_headers"))
        }
        if includesSecrets {
            warnings.append(String(localized: "scraper_warn_includes_secrets"))
        }
        if !sslTrustDomains.isEmpty {
            warnings.append(String(localized: "scraper_warn_tls_trust_domains"))
        }
        if endpoints.contains(where: { !["GET", "LOCAL"].contains($0.method.uppercased()) }) {
            warnings.append(String(localized: "scraper_warn_non_get_requests"))
        }
        if scripts.contains(where: { $0.count > 200_000 }) {
            warnings.append(String(localized: "scraper_warn_script_too_large"))
        }

        return ScraperImportSummary(
            configs: configs,
            sourceURL: sourceURL,
            sourceHost: sourceURL?.host?.lowercased(),
            sourceFileName: fileName,
            domains: Array(Set(endpointDomains)).sorted(),
            sslTrustDomains: Array(Set(sslTrustDomains)).sorted(),
            capabilities: Array(Set(capabilities)).sorted(),
            methods: Array(Set(methods)).sorted(),
            endpointCount: endpoints.count + fallbacks.count,
            ruleCount: ruleCount,
            includesHeaders: includesHeaders,
            includesCookie: includesCookie,
            includesSecrets: includesSecrets,
            warnings: warnings
        )
    }

    private static func endpoints(in config: ScraperConfig) -> [EndpointConfig] {
        [config.search, config.detail, config.cover, config.lyrics, config.dynamicCover, config.artist].compactMap { $0 }
    }

    private static func hosts(in text: String) -> [String] {
        guard !text.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"(?i)\bhttps?://[^\s"'<>)}\]]+"#) else {
            return []
        }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        return regex.matches(in: text, range: range).compactMap { match in
            let candidate = nsText.substring(with: match.range)
            return URL(string: candidate).flatMap { normalizedHost($0.host) }
        }
    }

    private static func normalizedHost(_ host: String?) -> String? {
        guard let host else { return nil }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        guard !trimmed.isEmpty, !trimmed.contains("{"), !trimmed.contains("}") else { return nil }
        return trimmed
    }

    /// Soft-delete a config — flag and persist, propagated to other devices as an update.
    func delete(id: String) {
        Self.flushPendingWrites(for: configDir)
        lock.lock()
        guard var config = cache[id] else { lock.unlock(); return }
        config.isDeleted = true
        config.deletedAt = Date()
        config.modifiedAt = Date()
        do {
            try saveSubscriptionsUnlocked(subscriptions.filter { $0.key != id })
            try writeToDiskUnlocked(config)
            cache[id] = config
        } catch {
            lock.unlock()
            plog("ScraperConfigStore delete failed id=\(id): \(error.localizedDescription)")
            return
        }
        lock.unlock()
        NotificationCenter.default.post(name: .primuseScraperConfigDidChange, object: nil, userInfo: ["ids": [id]])
    }

    /// Restore a soft-deleted config.
    func restore(id: String) {
        Self.flushPendingWrites(for: configDir)
        lock.lock()
        guard var config = cache[id] else { lock.unlock(); return }
        config.isDeleted = false
        config.deletedAt = nil
        config.modifiedAt = Date()
        do {
            try writeToDiskUnlocked(config)
            cache[id] = config
        } catch {
            lock.unlock()
            plog("ScraperConfigStore restore failed id=\(id): \(error.localizedDescription)")
            return
        }
        lock.unlock()
        NotificationCenter.default.post(name: .primuseScraperConfigDidChange, object: nil, userInfo: ["ids": [id]])
    }

    /// Permanently remove a config and its sibling `<id>.secrets.json` if present.
    func permanentlyDelete(id: String) {
        permanentlyDelete(ids: [id])
    }

    @discardableResult
    func permanentlyDelete(ids: Set<String>) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        Self.flushPendingWrites(for: configDir)
        var deletedIDs: Set<String> = []
        lock.lock()
        for id in ids.sorted() {
            do {
                try saveSubscriptionsUnlocked(subscriptions.filter { $0.key != id })
                let fileURL = try configFileURL(for: id)
                let secretsURL = try secretsFileURL(for: id)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    try FileManager.default.removeItem(at: fileURL)
                }
                if FileManager.default.fileExists(atPath: secretsURL.path) {
                    try FileManager.default.removeItem(at: secretsURL)
                }
                cache.removeValue(forKey: id)
                deletedIDs.insert(id)
            } catch {
                plog("ScraperConfigStore permanent delete failed id=\(id): \(error.localizedDescription)")
            }
        }
        lock.unlock()
        for id in deletedIDs {
            NotificationCenter.default.post(name: .primuseScraperConfigDidDelete, object: nil, userInfo: ["id": id])
        }
        return deletedIDs
    }

    /// Sweep configs whose `deletedAt` is older than `threshold`. Called on
    /// launch with a 30-day threshold.
    func pruneConfigs(deletedBefore threshold: Date) {
        let toPrune: [String] = {
            lock.lock()
            defer { lock.unlock() }
            return cache.values
                .filter { $0.isDeleted == true && ($0.deletedAt ?? .distantFuture) < threshold }
                .map(\.id)
        }()
        for id in toPrune {
            permanentlyDelete(id: id)
        }
    }

    /// Caller holds `lock`, keeping disk and cache ordering consistent across
    /// imports, local edits, CloudKit applies, and deletions.
    private func writeToDiskUnlocked(_ config: ScraperConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        let fileURL = try configFileURL(for: config.id)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Apply a config pulled from CloudKit (skips notification; `modifiedAt` last-writer-wins).
    func applyRemoteConfig(_ config: ScraperConfig) {
        do {
            try validate(config)
        } catch {
            plog("📦 ScraperConfigStore applyRemoteConfig skipped invalid id=\(config.id): \(error.localizedDescription)")
            return
        }
        Self.flushPendingWrites(for: configDir)
        var resolved = config
        injectSecrets(into: &resolved, context: "applyRemoteConfig")

        lock.lock()
        if let existing = cache[resolved.id],
           let localTS = existing.modifiedAt,
           let remoteTS = resolved.modifiedAt,
           localTS > remoteTS {
            lock.unlock()
            return
        }
        do {
            try writeToDiskUnlocked(resolved)
            cache[resolved.id] = resolved
        } catch {
            lock.unlock()
            plog("ScraperConfigStore remote apply failed id=\(resolved.id): \(error.localizedDescription)")
            return
        }
        lock.unlock()
    }

    /// 本机旁路文件里的 secrets(不含 `AppSecrets` 内置兜底)。扫码直传随配置带给 Apple TV。
    func sideFileSecrets(for id: String) -> [String: String]? {
        Self.flushPendingWrites(for: configDir)
        guard let url = try? secretsFileURL(for: id),
              let data = try? Data(contentsOf: url),
              let secrets = try? JSONDecoder().decode([String: String].self, from: data),
              !secrets.isEmpty else { return nil }
        return secrets
    }

    /// Explicit offline restore replaces selected configs, preserving local credentials.
    func restoreOfflineConfigs(_ configs: [ScraperConfig], additionalFiles: [URL: Data]) throws {
        for config in configs { try validate(config) }
        Self.flushPendingWrites(for: configDir)
        lock.lock()
        defer { lock.unlock() }
        var files = additionalFiles
        var restored: [ScraperConfig] = []
        for var config in configs {
            if let local = cache[config.id] {
                let incoming = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config))
                let existing = try JSONSerialization.jsonObject(with: JSONEncoder().encode(local))
                let merged = OfflineSettingsRedaction.preservingLocalCredentials(in: incoming, from: existing)
                config = try JSONDecoder().decode(ScraperConfig.self, from: JSONSerialization.data(withJSONObject: merged))
            }
            config.modifiedAt = Date()
            config.secrets = nil
            files[try configFileURL(for: config.id)] = try JSONEncoder().encode(config)
            injectSecrets(into: &config, context: "offlineRestore")
            restored.append(config)
        }
        try OfflineSettingsFileWriter.apply(files)
        for config in restored { cache[config.id] = config }
    }

    /// 局域网扫码直传来的配置:校验、按 `modifiedAt` 后写者胜、不发变更通知,带来的 secrets 写进旁路文件。
    @discardableResult
    func applyTransferredConfig(_ config: ScraperConfig, secrets: [String: String]?) -> Bool {
        do {
            try validate(config)
        } catch {
            plog("📦 ScraperConfigStore applyTransferredConfig skipped invalid id=\(config.id): \(error.localizedDescription)")
            return false
        }
        Self.flushPendingWrites(for: configDir)
        lock.lock()
        defer { lock.unlock() }
        if let secrets, !secrets.isEmpty {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(secrets).write(to: secretsFileURL(for: config.id), options: .atomic)
            } catch {
                plog("ScraperConfigStore transferred secrets write failed id=\(config.id): \(error.localizedDescription)")
            }
        }
        var resolved = config
        injectSecrets(into: &resolved, context: "applyTransferredConfig")
        if var existing = cache[resolved.id],
           let localTS = existing.modifiedAt,
           let remoteTS = resolved.modifiedAt,
           localTS > remoteTS {
            if let injected = resolved.secrets {
                existing.secrets = injected
                cache[resolved.id] = existing
            }
            return true
        }
        do {
            try writeToDiskUnlocked(resolved)
            cache[resolved.id] = resolved
            return true
        } catch {
            plog("ScraperConfigStore transferred apply failed id=\(resolved.id): \(error.localizedDescription)")
            return false
        }
    }

    /// Delete a config in response to a remote deletion. Skips notification.
    func deleteFromRemote(id: String) {
        Self.flushPendingWrites(for: configDir)
        lock.lock()
        do {
            let fileURL = try configFileURL(for: id)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            cache.removeValue(forKey: id)
        } catch {
            lock.unlock()
            plog("ScraperConfigStore remote delete failed id=\(id): \(error.localizedDescription)")
            return
        }
        lock.unlock()
    }

    /// Check if a config exists
    func exists(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cache[id] != nil || ScraperConfig.builtInConfigs.contains { $0.id == id }
    }

    // MARK: - Private

    private func loadAll() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: configDir, includingPropertiesForKeys: nil) else {
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        for file in files where file.pathExtension == "json" && !file.lastPathComponent.contains(".secrets.") {
            guard let data = try? Data(contentsOf: file),
                  var config = try? JSONDecoder().decode(ScraperConfig.self, from: data) else { continue }
            do {
                try validate(config, allowStoredLegacy: true)
            } catch {
                plog("📦 ScraperConfigStore loadAll skipped invalid file=\(file.lastPathComponent): \(error.localizedDescription)")
                continue
            }

            // 主 JSON 里如果不小心带了 secrets（一次性导入流程），自动剥离到旁路文件 +
            // 重写主 JSON。保证主 JSON 始终干净，不会因后续编辑误传 secrets。
            if let inlineSecrets = config.secrets, !inlineSecrets.isEmpty {
                if let secretsURL = try? secretsFileURL(for: config.id),
                   let secretsData = try? encoder.encode(inlineSecrets) {
                    try? secretsData.write(to: secretsURL, options: .atomic)
                }
                if let cleanedData = try? encoder.encode(config) {
                    try? cleanedData.write(to: file, options: .atomic)
                }
            }

            // 旁路加载 <id>.secrets.json — 不进同步、不进仓库、不参与 Codable
            injectSecrets(into: &config, context: "loadAll")

            cache[config.id] = config
        }
    }

    /// 给一个 config 注入旁路 secrets：优先读磁盘 `<id>.secrets.json`，否则
    /// 回退到 `AppSecrets.scraperSecrets` 内置参数。`loadAll` 与
    /// `applyRemoteConfig` 共用——因为 `ScraperConfig.encode(to:)` 故意不输出
    /// secrets，CloudKit 拉回的 config 必然 `secrets == nil`，必须在写入 cache
    /// 前补回，否则加密歌词源在本会话内会因 secrets 缺失而静默失效。
    private func injectSecrets(into config: inout ScraperConfig, context: String) {
        guard let secretsURL = try? secretsFileURL(for: config.id) else { return }
        let secretsExists = FileManager.default.fileExists(atPath: secretsURL.path)
        if let secretsData = try? Data(contentsOf: secretsURL),
           let secrets = try? JSONDecoder().decode([String: String].self, from: secretsData) {
            config.secrets = secrets
            plog("📦 ScraperConfigStore \(context): \(config.id) v\(config.version) + secrets file keys=\(Array(secrets.keys))")
        } else if let bundled = AppSecrets.scraperSecrets[config.id] {
            // Fallback: 用户没手动放 secrets 文件, 但 AppSecrets 内置了
            // 一份解密参数, 自动注入让用户开箱即用。
            config.secrets = bundled
            plog("📦 ScraperConfigStore \(context): \(config.id) v\(config.version) + secrets builtin keys=\(Array(bundled.keys))")
        } else {
            plog("📦 ScraperConfigStore \(context): \(config.id) v\(config.version) NO secrets (file exists=\(secretsExists))")
        }
    }

    private func validate(_ config: ScraperConfig, allowStoredLegacy: Bool = false) throws {
        guard Self.isSafeConfigID(config.id) else {
            throw ScraperConfigError.validationFailed("Config ID must be 1-64 chars: letters, numbers, '.', '_' or '-'")
        }
        guard !config.name.isEmpty else {
            throw ScraperConfigError.validationFailed("Config name is empty")
        }
        guard !config.capabilities.isEmpty else {
            throw ScraperConfigError.validationFailed("Config has no capabilities")
        }
        // At least one endpoint must be defined
        guard config.search != nil || config.detail != nil || config.cover != nil || config.lyrics != nil || config.dynamicCover != nil || config.artist != nil else {
            throw ScraperConfigError.validationFailed("Config has no endpoints defined")
        }
        for endpoint in Self.endpoints(in: config) {
            if !allowStoredLegacy { try endpoint.validateRules() }
            guard ["GET", "POST", "LOCAL"].contains(endpoint.method.uppercased()),
                  endpoint.method.uppercased() == "LOCAL" || ScraperNetworkScope.origin(template: endpoint.url, trustDomains: config.sslTrustDomains ?? []) != nil else {
                throw ScraperConfigError.validationFailed("Invalid endpoint")
            }
        }
    }

    /// Validate synchronously, update memory atomically, and encode/persist on the background serial queue.
    private func persistAll(_ configs: [ScraperConfig], subscriptionURL: URL? = nil) throws -> [ScraperConfig] {
        guard !configs.isEmpty else {
            throw ScraperConfigError.invalidJSON("No config object found")
        }
        for config in configs { try validate(config) }
        let filePairs = try configs.map { (try configFileURL(for: $0.id), try secretsFileURL(for: $0.id)) }
        let now = Date()
        let dirKey = configDir.standardizedFileURL.path
        let subsURL = subscriptionsURL

        struct PendingDiskItem: Sendable {
            let config: ScraperConfig
            let fileURL: URL
            let secretsURL: URL
            let inlineSecrets: [String: String]?
        }
        var diskItems: [PendingDiskItem] = []
        var stamped: [ScraperConfig] = []
        let subscriptionsSnapshot: [String: Subscription]?

        lock.lock()
        var next = subscriptions
        for (index, var config) in configs.enumerated() {
            config.modifiedAt = now
            let inlineSecrets = (config.secrets?.isEmpty == false) ? config.secrets : nil
            if inlineSecrets == nil {
                if let cached = cache[config.id]?.secrets, !cached.isEmpty {
                    config.secrets = cached
                } else {
                    injectSecrets(into: &config, context: "import")
                }
            }
            cache[config.id] = config
            stamped.append(config)
            diskItems.append(PendingDiskItem(
                config: config, fileURL: filePairs[index].0,
                secretsURL: filePairs[index].1, inlineSecrets: inlineSecrets
            ))
            if let subscriptionURL, config.isDeleted != true,
               !ScraperConfig.builtInConfigs.contains(where: { $0.id == config.id }) {
                next[config.id] = Subscription(url: subscriptionURL, generation: UUID(),
                    version: config.version, nextCheck: now.addingTimeInterval(86400))
            } else {
                next.removeValue(forKey: config.id)
            }
        }
        subscriptionsSnapshot = (next != subscriptions) ? next : nil
        subscriptions = next
        Self.pendingLock.withLock { Self.pendingWritesByDir[dirKey, default: 0] += 1 }
        lock.unlock()

        Self.persistenceQueue.async {
            defer {
                Self.pendingLock.withLock {
                    let left = (Self.pendingWritesByDir[dirKey] ?? 1) - 1
                    if left <= 0 { Self.pendingWritesByDir.removeValue(forKey: dirKey) }
                    else { Self.pendingWritesByDir[dirKey] = left }
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            for item in diskItems {
                do {
                    try encoder.encode(item.config).write(to: item.fileURL, options: .atomic)
                    if let inlineSecrets = item.inlineSecrets {
                        try encoder.encode(inlineSecrets).write(to: item.secretsURL, options: .atomic)
                    }
                } catch {
                    plog("ScraperConfigStore async import write failed id=\(item.config.id): \(error.localizedDescription)")
                }
            }
            if let subscriptionsSnapshot {
                do {
                    try JSONEncoder().encode(subscriptionsSnapshot)
                        .write(to: subsURL, options: [.atomic, .completeFileProtectionUnlessOpen])
                } catch {
                    plog("ScraperConfigStore async subscription write failed: \(error.localizedDescription)")
                }
            }
        }

        NotificationCenter.default.post(name: .primuseScraperConfigDidChange, object: nil, userInfo: ["ids": stamped.map(\.id)])
        return stamped
    }

    private static func isSafeConfigID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64, id.range(of: ".secrets.", options: [.caseInsensitive]) == nil else {
            return false
        }
        return id.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil
    }

    private func configFileURL(for id: String) throws -> URL {
        try safeChildURL(fileName: "\(id).json")
    }

    private func secretsFileURL(for id: String) throws -> URL {
        try safeChildURL(fileName: "\(id).secrets.json")
    }

    private func safeChildURL(fileName: String) throws -> URL {
        let base = configDir.standardizedFileURL
        let url = configDir.appendingPathComponent(fileName, isDirectory: false).standardizedFileURL
        let basePrefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard url.path.hasPrefix(basePrefix), url.deletingLastPathComponent().standardizedFileURL.path == base.path else {
            throw ScraperConfigError.validationFailed("Unsafe config file path")
        }
        return url
    }

    /// Split a buffer of one-or-more concatenated top-level `{...}` JSON objects.
    /// Tolerates whitespace/newlines between objects; rejects any other stray characters.
    /// String contents and `\"` escapes are respected so braces inside strings don't fool the scanner.
    private func extractTopLevelObjects(_ text: String) throws -> [Data] {
        var results: [Data] = []
        var depth = 0
        var inString = false
        var escape = false
        var startIdx: String.Index? = nil

        for idx in text.indices {
            let c = text[idx]
            if escape { escape = false; continue }
            if inString {
                if c == "\\" { escape = true }
                else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"":
                inString = true
            case "{":
                if depth == 0 { startIdx = idx }
                depth += 1
            case "}":
                depth -= 1
                if depth < 0 {
                    throw ScraperConfigError.invalidJSON("Unbalanced '}'")
                }
                if depth == 0, let s = startIdx {
                    let slice = text[s...idx]
                    guard let data = String(slice).data(using: .utf8) else {
                        throw ScraperConfigError.invalidJSON("Cannot encode chunk as UTF-8")
                    }
                    results.append(data)
                    startIdx = nil
                }
            default:
                if depth == 0 && !c.isWhitespace && !c.isNewline {
                    throw ScraperConfigError.invalidJSON("Unexpected '\(c)' between objects")
                }
            }
        }
        guard depth == 0, !inString else {
            throw ScraperConfigError.invalidJSON("Unclosed JSON object")
        }
        return results
    }
}

private final class ScraperManifestRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let count = Int(task.taskDescription ?? "0") ?? 0
        guard count < 5, let source = response.url, let target = request.url,
              target.scheme?.lowercased() == "https", ScraperNetworkScope.origin(source) != nil,
              ScraperNetworkScope.origin(source) == ScraperNetworkScope.origin(target) else { completionHandler(nil); return }
        task.taskDescription = String(count + 1)
        completionHandler(request)
    }
}

enum ScraperConfigError: Error, LocalizedError {
    case legacyScriptUnsupported
    case invalidInput(String)
    case invalidJSON(String)
    case downloadFailed(String)
    case validationFailed(String)
    case importFileUnreadable
    case importFileTooLarge

    var errorDescription: String? {
        switch self {
        case .legacyScriptUnsupported:
            String(localized: "scraper_legacy_update_required")
        case .invalidInput(let message):
            String(format: String(localized: "error_scraper_invalid_import %@"), message)
        case .invalidJSON(let message):
            String(format: String(localized: "error_scraper_invalid_json %@"), message)
        case .downloadFailed(let message):
            String(format: String(localized: "error_download_failed %@"), message)
        case .validationFailed(let message):
            String(format: String(localized: "error_validation_failed %@"), message)
        case .importFileUnreadable:
            String(localized: "scraper_import_file_unreadable")
        case .importFileTooLarge:
            String(localized: "scraper_import_file_too_large")
        }
    }
}
