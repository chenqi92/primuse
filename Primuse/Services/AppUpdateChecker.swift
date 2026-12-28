import Foundation
import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 版本页读取最近一次有效的商店结果。稍后提醒和跳过只影响设置列表的提示。
@MainActor
@Observable
final class AppUpdateChecker {
    private(set) var latestUpdateInfo: UpdateInfo?
    private(set) var lastCheckedAt: Date?
    private(set) var lastErrorMessage: String?
    private(set) var isChecking = false
    private(set) var reminderHidden = false
    private let cacheKey: String
    private let bundleID: String
    private let currentVersion: String
    private let explicitAppStoreID: String?
    private let defaults: UserDefaults
    private let session: URLSession
    private let quotaRegistry: RequestQuotaRegistry
    private let regionIdentifier: String?
    private let automaticCheckIsAllowed: @MainActor () async -> Bool
    /// 自动检查失败后, 这之前不再自动查。只记在内存里: 下次启动照常查一次。
    private var automaticRetryNotBefore: Date?

    init(defaults: UserDefaults = .standard, session: URLSession = .shared,
         quotaRegistry: RequestQuotaRegistry = .shared,
         bundleInfo: [String: Any]? = nil,
         regionIdentifier: String? = Locale.current.region?.identifier,
         automaticCheckIsAllowed: @escaping @MainActor () async -> Bool = AppUpdateChecker.networkAllowsAutomaticCheck) {
        let info = bundleInfo ?? Bundle.main.infoDictionary
        self.bundleID = info?["CFBundleIdentifier"] as? String ?? "com.welape.yuanyin"
        #if DEBUG
        // 调试构建用 `PRIMUSE_DEBUG_INSTALLED_VERSION=1.9.7` 冒充旧版,在模拟器上走一遍
        // 真实的 App Store 查询和更新页面。
        self.currentVersion = (bundleInfo == nil ? ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_INSTALLED_VERSION"] : nil)
            ?? info?["CFBundleShortVersionString"] as? String ?? "0"
        #else
        self.currentVersion = info?["CFBundleShortVersionString"] as? String ?? "0"
        #endif
        #if os(macOS)
        self.explicitAppStoreID = Self.cleanInfoString(info?["PrimuseMacAppStoreID"] as? String)
            ?? Self.cleanInfoString(info?["PrimuseAppStoreID"] as? String)
        #else
        self.explicitAppStoreID = Self.cleanInfoString(info?["PrimuseIOSAppStoreID"] as? String)
            ?? Self.cleanInfoString(info?["PrimuseAppStoreID"] as? String)
        #endif
        self.defaults = defaults
        self.session = session
        self.quotaRegistry = quotaRegistry
        self.regionIdentifier = regionIdentifier
        self.automaticCheckIsAllowed = automaticCheckIsAllowed
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        let region = regionIdentifier ?? ""
        let buildNumber = Self.cleanInfoString(info?["CFBundleVersion"] as? String) ?? Bundle.main.appBuildNumber
        let key = ["primuse.store", bundleID, explicitAppStoreID ?? "", language, region, currentVersion,
                   buildNumber].joined(separator: ".")
        self.cacheKey = key
        if let data = defaults.data(forKey: Self.cacheStorageKey),
           let cached = try? JSONDecoder().decode(CachedLookup.self, from: data),
           cached.key == key, Date().timeIntervalSince(cached.checkedAt) < Self.throttleInterval,
           Self.isStoreURL(cached.info.storeURL) {
            lastCheckedAt = cached.checkedAt
            latestUpdateInfo = cached.info
            refreshReminder()
        }
    }
}

extension AppUpdateChecker {
    struct UpdateInfo: Sendable, Equatable, Codable {
        let version: String
        let storeURL: URL
        let releaseNotes: String?
        let releaseDate: Date?
        let minimumOSVersion: String?
        let trackName: String?
    }

    private static let skippedVersionKey = "primuse.update.skippedVersion"
    private static let snoozeUntilKey = "primuse.update.snoozeUntil"
    private static let snoozeDuration: TimeInterval = 7 * 24 * 3600
    private static let throttleInterval: TimeInterval = 24 * 3600
    private static let automaticRetryInterval: TimeInterval = 3600

    private static let cacheStorageKey = "primuse.update.storeLookup"

    private struct CachedLookup: Codable {
        let key: String
        let info: UpdateInfo
        let checkedAt: Date
    }

    var newerVersion: UpdateInfo? {
        guard lastErrorMessage == nil, let info = latestUpdateInfo,
              isVersion(info.version, newerThan: currentVersion) else { return nil }
        return info
    }

    var reminder: UpdateInfo? { reminderHidden ? nil : newerVersion }

    private func refreshReminder() {
        let until = defaults.object(forKey: Self.snoozeUntilKey) as? Date
        reminderHidden = defaults.string(forKey: Self.skippedVersionKey) == latestUpdateInfo?.version
            || (until ?? .distantPast) > Date()
    }

    var latestStoreVersion: String? { latestUpdateInfo?.version }
    var storeURL: URL? { latestUpdateInfo?.storeURL }
    var installedVersion: String { currentVersion }
    var appStoreBundleID: String { bundleID }
    var appStoreLookupTarget: String {
        if let explicitAppStoreID {
            return "\(platformName) · App Store ID \(explicitAppStoreID)"
        }
        return "\(platformName) · Bundle ID \(bundleID)"
    }

    var versionPolicyDescription: String {
        #if os(macOS)
        if explicitAppStoreID == nil {
            return String(localized: "update_policy_macos_bundle_id")
        }
        return String(localized: "update_policy_macos_app_store_id")
        #else
        return String(localized: "update_policy_ios")
        #endif
    }

    var platformName: String {
        #if os(macOS)
        return "macOS"
        #else
        return "iOS"
        #endif
    }

    func checkForUpdate(force: Bool = false, userInitiated: Bool = false) async {
        guard !isChecking else { return }
        refreshReminder()
        if !force && !userInitiated {
            if latestUpdateInfo != nil, let lastCheckedAt,
               Date().timeIntervalSince(lastCheckedAt) < Self.throttleInterval { return }
            if let retry = automaticRetryNotBefore, Date() < retry { return }
            let lastCheck = lastCheckedAt
            guard await automaticCheckIsAllowed(), !Task.isCancelled, !isChecking,
                  lastCheckedAt == lastCheck,
                  (automaticRetryNotBefore ?? .distantPast).timeIntervalSinceReferenceDate <= Date().timeIntervalSinceReferenceDate else { return }
        }
        isChecking = true
        defer { isChecking = false }
        do {
            guard let info = try await fetchLatest() else { throw URLError(.resourceUnavailable) }
            let checkedAt = Date()
            lastCheckedAt = checkedAt
            latestUpdateInfo = info
            lastErrorMessage = nil
            automaticRetryNotBefore = nil
            refreshReminder()
            let cached = CachedLookup(key: cacheKey, info: info, checkedAt: checkedAt)
            defaults.set(try? JSONEncoder().encode(cached), forKey: Self.cacheStorageKey)
        } catch {
            guard !Task.isCancelled else { return }
            lastErrorMessage = error.localizedDescription
            latestUpdateInfo = nil
            defaults.removeObject(forKey: Self.cacheStorageKey)
            automaticRetryNotBefore = Date().addingTimeInterval(Self.automaticRetryInterval)
        }
    }

    /// 自动检查(启动、回到前台)在网络确定不通时不查: 用户不让这个 App 联网时,
    /// 每查一次系统就弹一次「已关闭无线数据」。设置里手动点「检查更新」照常查。
    static func networkAllowsAutomaticCheck() async -> Bool {
        await NetworkMonitor.shared.waitForInitialPath()
        return NetworkMonitor.shared.allowsAutomaticInternetRequests
    }

    func skipCurrentVersion() {
        guard let v = newerVersion?.version else { return }
        defaults.set(v, forKey: Self.skippedVersionKey)
        refreshReminder()
    }

    func snooze() {
        defaults.set(Date().addingTimeInterval(Self.snoozeDuration), forKey: Self.snoozeUntilKey)
        refreshReminder()
    }

    /// Open App Store at the app's listing.
    func openAppStore() {
        guard let url = latestUpdateInfo?.storeURL else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #elseif os(macOS)
        NSWorkspace.shared.open(url)
        #endif
    }

    // MARK: - Private

    private struct LookupResponse: Decodable {
        struct Result: Decodable {
            let version: String
            let trackViewUrl: String
            let kind: String?
            let bundleId: String?
            let trackId: Int?
            let releaseNotes: String?
            let currentVersionReleaseDate: String?
            let releaseDate: String?
            let minimumOsVersion: String?
            let trackName: String?
        }
        let results: [Result]
    }

    /// 当前地区与默认 storefront 两边都查,取版本号更新的那条。App 也可能尚未在
    /// 当前地区上架,那时只剩默认 storefront 的结果。
    ///
    /// lookup 接口前面挂着 Akamai,按完整查询串缓存,max-age 可达数小时;新版上架
    /// 当天各 storefront 的缓存各自过期 —— 2026-09-25 实测 1.9.8 已发布,
    /// `country=CN` 与 `country=US` 仍返回 1.9.7,只有不带地区的查询是 1.9.8。
    /// 只信地区结果就会把「已是最新」报给还停在旧版的用户。
    private func fetchLatest() async throws -> UpdateInfo? {
        let countryCode = regionIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var regional: UpdateInfo?
        var fallback: UpdateInfo?
        var firstError: Error?
        if let countryCode, !countryCode.isEmpty {
            async let regionalFetch: Result<UpdateInfo?, Error> = {
                do { return .success(try await self.fetchLatest(countryCode: countryCode)) }
                catch { return .failure(error) }
            }()
            async let fallbackFetch: Result<UpdateInfo?, Error> = {
                do { return .success(try await self.fetchLatest(countryCode: nil)) }
                catch { return .failure(error) }
            }()
            let (regionalOutcome, fallbackOutcome) = await (regionalFetch, fallbackFetch)
            switch regionalOutcome {
            case .success(let info): regional = info
            case .failure(let error): firstError = error
            }
            switch fallbackOutcome {
            case .success(let info): fallback = info
            case .failure(let error): firstError = firstError ?? error
            }
        } else {
            do {
                fallback = try await fetchLatest(countryCode: nil)
            } catch {
                firstError = error
            }
        }

        guard let regional else {
            if let fallback { return fallback }
            if let firstError { throw firstError }
            return nil
        }
        guard let fallback, isVersion(fallback.version, newerThan: regional.version) else {
            return regional
        }
        // 版本信息取更新的那条,商店链接仍用本地区的,免得跳到别国商店页。
        return UpdateInfo(
            version: fallback.version,
            storeURL: regional.storeURL,
            releaseNotes: fallback.releaseNotes,
            releaseDate: fallback.releaseDate,
            minimumOSVersion: fallback.minimumOSVersion,
            trackName: regional.trackName ?? fallback.trackName
        )
    }

    private func fetchLatest(countryCode: String?) async throws -> UpdateInfo? {
        guard let url = lookupURL(countryCode: countryCode) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 10
        guard let quota = RequestQuota.appleCatalog(for: url) else { throw URLError(.badURL) }
        let (data, response) = try await quotaRegistry.execute(for: quota, replay: .idempotent, timeout: req.timeoutInterval) { [session, req] in
            try await session.data(for: req)
        }
        guard (200...299).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let lookup = try JSONDecoder().decode(LookupResponse.self, from: data)
        guard let r = lookup.results.first(where: isResultForCurrentPlatform),
              Self.cleanInfoString(r.version) != nil,
              let storeURL = URL(string: r.trackViewUrl), Self.isStoreURL(storeURL) else { return nil }
        return UpdateInfo(
            version: r.version,
            storeURL: storeURL,
            releaseNotes: Self.cleanInfoString(r.releaseNotes),
            releaseDate: Self.parseAppStoreDate(r.currentVersionReleaseDate ?? r.releaseDate),
            minimumOSVersion: Self.cleanInfoString(r.minimumOsVersion),
            trackName: Self.cleanInfoString(r.trackName)
        )
    }

    private static func isStoreURL(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "apps.apple.com" || url.host == "itunes.apple.com")
    }

    private func lookupURL(countryCode: String?) -> URL? {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")
        var queryItems: [URLQueryItem]
        if let explicitAppStoreID {
            queryItems = [
                URLQueryItem(name: "id", value: explicitAppStoreID),
                URLQueryItem(name: "entity", value: lookupEntity),
            ]
        } else {
            queryItems = [
                URLQueryItem(name: "bundleId", value: bundleID),
                URLQueryItem(name: "entity", value: lookupEntity),
            ]
        }
        if let countryCode {
            queryItems.append(URLQueryItem(name: "country", value: countryCode))
        }
        // CDN 的缓存键包含整条查询串;带一个一次性参数直接回源。自动检查一天只有
        // 一次,手动检查本来就要当前结果,都不该吃到几小时前的缓存。
        queryItems.append(URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970))))
        components?.queryItems = queryItems
        return components?.url
    }

    private var lookupEntity: String {
        #if os(macOS)
        return "macSoftware"
        #else
        return "software"
        #endif
    }

    private func isResultForCurrentPlatform(_ result: LookupResponse.Result) -> Bool {
        if let id = explicitAppStoreID, let storeID = result.trackId {
            guard String(storeID) == id else { return false }
        } else if let bundle = result.bundleId, bundle != bundleID {
            return false
        }
        #if os(macOS)
        // Apple's lookup can return an iOS app that is installable on Mac
        // (`kind=software`, supportedDevices contains MacDesktop) even when
        // `entity=macSoftware` is present. The native macOS build must only
        // compare against true Mac App Store records.
        return result.kind == "mac-software"
        #else
        return result.kind == nil || result.kind == "software"
        #endif
    }

    private static func cleanInfoString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }

    private static func parseAppStoreDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return ISO8601DateFormatter().date(from: value)
    }

    func acceptsLookupResult(
        version: String = "1.0.0",
        trackViewUrl: String = "https://apps.apple.com/app/id1",
        kind: String?,
        bundleId: String?,
        trackId: Int? = nil
    ) -> Bool {
        isResultForCurrentPlatform(LookupResponse.Result(
            version: version,
            trackViewUrl: trackViewUrl,
            kind: kind,
            bundleId: bundleId,
            trackId: trackId,
            releaseNotes: nil,
            currentVersionReleaseDate: nil,
            releaseDate: nil,
            minimumOsVersion: nil,
            trackName: nil
        ))
    }

    /// Segmented SemVer 2.0.0 comparison:
    /// - `"1.10.0" > "1.2.0"`
    /// - `"1.15.0" == "1.15"` (missing trailing core segments normalize to `0`)
    /// - `"2.0.0-beta.1" < "2.0.0"` (pre-release precedes its normal release)
    /// - `"2.0.0-alpha.10" > "2.0.0-alpha.2"` and build metadata `+...` is ignored.
    func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        Self.isVersion(candidate, newerThan: current)
    }

    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        compareSemanticVersions(candidate, current) == .orderedDescending
    }

    private nonisolated static func compareSemanticVersions(_ lhsRaw: String, _ rhsRaw: String) -> ComparisonResult {
        let lhs = parseSemanticVersion(lhsRaw)
        let rhs = parseSemanticVersion(rhsRaw)
        let coreCount = max(lhs.core.count, rhs.core.count)
        for index in 0..<coreCount {
            let lSeg = index < lhs.core.count ? lhs.core[index] : "0"
            let rSeg = index < rhs.core.count ? rhs.core[index] : "0"
            let cmp = compareIdentifier(lSeg, rSeg, normalizeEmptyToZero: true)
            if cmp != .orderedSame { return cmp }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedDescending
        case (.some, nil):
            return .orderedAscending
        case let (lPre?, rPre?):
            let count = min(lPre.count, rPre.count)
            for index in 0..<count {
                let cmp = compareIdentifier(lPre[index], rPre[index], normalizeEmptyToZero: false)
                if cmp != .orderedSame { return cmp }
            }
            if lPre.count == rPre.count { return .orderedSame }
            return lPre.count < rPre.count ? .orderedAscending : .orderedDescending
        }
    }

    private nonisolated static func parseSemanticVersion(_ raw: String) -> (core: [String], prerelease: [String]?) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.first == "v" || cleaned.first == "V" {
            cleaned.removeFirst()
        }
        if let plusIndex = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIndex])
        }
        let corePart: Substring
        let prerelease: [String]?
        if let dashIndex = cleaned.firstIndex(of: "-") {
            corePart = cleaned[..<dashIndex]
            let prePart = cleaned[cleaned.index(after: dashIndex)...]
            prerelease = prePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        } else {
            corePart = Substring(cleaned)
            prerelease = nil
        }
        let core = corePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        return (core.isEmpty ? ["0"] : core, prerelease)
    }

    private nonisolated static func compareIdentifier(
        _ lhs: String,
        _ rhs: String,
        normalizeEmptyToZero: Bool
    ) -> ComparisonResult {
        let l = (normalizeEmptyToZero && lhs.isEmpty) ? "0" : lhs
        let r = (normalizeEmptyToZero && rhs.isEmpty) ? "0" : rhs
        let lNumeric = !l.isEmpty && l.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        let rNumeric = !r.isEmpty && r.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        if lNumeric && rNumeric {
            let lDigits = l.drop { $0 == "0" }
            let rDigits = r.drop { $0 == "0" }
            if lDigits.count != rDigits.count {
                return lDigits.count < rDigits.count ? .orderedAscending : .orderedDescending
            }
            if lDigits == rDigits { return .orderedSame }
            return lDigits < rDigits ? .orderedAscending : .orderedDescending
        }
        if !normalizeEmptyToZero && lNumeric != rNumeric {
            // SemVer 2.0.0 §11.4.3: Numeric pre-release identifiers have lower precedence than non-numeric.
            return lNumeric ? .orderedAscending : .orderedDescending
        }
        if l == r { return .orderedSame }
        return l < r ? .orderedAscending : .orderedDescending
    }
}
