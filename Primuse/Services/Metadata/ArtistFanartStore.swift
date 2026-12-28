import CryptoKit
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Stores user-supplied Fanart.tv BYOK keys exclusively in KeychainService.
/// Zero developer keys are embedded anywhere in the app.
enum FanartCredentialsStore {
    struct Credentials: Equatable, Sendable {
        let apiKey: String
        let clientKey: String?
    }

    enum ConnectionTestResult: Equatable, Sendable {
        case connected
        case unauthorized
        case networkFailed
        case missingKey
    }

    static func current() -> Credentials? {
        guard case .found(let rawAPI) = KeychainService.passwordLookup(for: ArtistFanartPolicy.apiKeyAccount) else {
            return nil
        }
        let apiKey = rawAPI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return nil }
        let clientKey: String?
        if case .found(let rawClient) = KeychainService.passwordLookup(for: ArtistFanartPolicy.clientKeyAccount) {
            let trimmed = rawClient.trimmingCharacters(in: .whitespacesAndNewlines)
            clientKey = trimmed.isEmpty ? nil : trimmed
        } else {
            clientKey = nil
        }
        return Credentials(apiKey: apiKey, clientKey: clientKey)
    }

    static var isConfigured: Bool { current() != nil }

    @discardableResult
    static func save(apiKey: String, clientKey: String?) -> Bool {
        let trimmedAPI = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPI.isEmpty else { return false }
        guard KeychainService.setPassword(trimmedAPI, for: ArtistFanartPolicy.apiKeyAccount) else { return false }
        let trimmedClient = clientKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedClient.isEmpty {
            _ = KeychainService.deletePassword(for: ArtistFanartPolicy.clientKeyAccount)
        } else {
            _ = KeychainService.setPassword(trimmedClient, for: ArtistFanartPolicy.clientKeyAccount)
        }
        return true
    }

    static func clear() {
        _ = KeychainService.deletePassword(for: ArtistFanartPolicy.apiKeyAccount)
        _ = KeychainService.deletePassword(for: ArtistFanartPolicy.clientKeyAccount)
    }

    static func testConnection(apiKey: String, clientKey: String?) async -> ConnectionTestResult {
        let trimmedAPI = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAPI.isEmpty else { return .missingKey }
        guard let url = ArtistFanartPolicy.endpointURL(mbid: ArtistFanartPolicy.connectionTestMBID) else {
            return .networkFailed
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(trimmedAPI, forHTTPHeaderField: "api-key")
        let trimmedClient = clientKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedClient.isEmpty {
            request.setValue(trimmedClient, forHTTPHeaderField: "client-key")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .networkFailed }
            if http.statusCode == 401 || http.statusCode == 403 { return .unauthorized }
            if (200...299).contains(http.statusCode),
               ArtistFanartPolicy.parseAssets(from: data) != nil {
                return .connected
            }
            return .networkFailed
        } catch {
            return .networkFailed
        }
    }
}

/// Disk-backed bounded cache for Fanart.tv BYOK and custom artist scraper portraits (`artist-fanart-v1`)
/// and raw transparent PNG wordmarks (`artist-fanart-logo-v1`, skipping JPEG recompression to preserve alpha).
actor ArtistFanartAssetLoader {
    static let shared = ArtistFanartAssetLoader()

    struct CachedResult: Sendable {
        let portraitSource: ArtistPortraitSource?
        let hasWordmark: Bool
    }

    private let portraitDir: URL
    private let wordmarkDir: URL
    private let maxCachedImages: Int

    init(
        baseDirectory: URL = FileManager.default
            .primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true),
        maxCachedImages: Int = ArtistFanartPolicy.maxCachedImages
    ) {
        self.portraitDir = baseDirectory.appendingPathComponent(ArtistFanartPolicy.portraitCacheDirectoryName, isDirectory: true)
        self.wordmarkDir = baseDirectory.appendingPathComponent(ArtistFanartPolicy.wordmarkCacheDirectoryName, isDirectory: true)
        self.maxCachedImages = max(1, maxCachedImages)
    }

    func fetchFanartAssets(mbid: String, languageCode: String) async -> FanartArtistAssets? {
        guard let credentials = FanartCredentialsStore.current(),
              let url = ArtistFanartPolicy.endpointURL(mbid: mbid) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(credentials.apiKey, forHTTPHeaderField: "api-key")
        if let clientKey = credentials.clientKey {
            request.setValue(clientKey, forHTTPHeaderField: "client-key")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= ArtistFanartPolicy.maxResponseBytes else {
            return nil
        }
        return ArtistFanartPolicy.parseAssets(from: data, preferredLanguage: languageCode)
    }

    /// Resolves and caches portrait + transparent PNG wordmark for an artist using
    /// priority-ordered custom artist scrapers first, then Fanart.tv BYOK when configured.
    @discardableResult
    func fetchAndCache(
        artistKey: String,
        artistName: String,
        mbid: String?,
        album: String?,
        languageCode: String,
        customResult: ArtistCustomScrapeResult? = nil
    ) async -> CachedResult {
        var portraitSource: ArtistPortraitSource?
        var hasWordmark = hasCachedWordmark(forArtistKey: artistKey)

        if let portraitURL = customResult?.portraitURL,
           await downloadAndCachePortrait(from: portraitURL, artistKey: artistKey) {
            portraitSource = .customScraper
        }
        if let wordmarkURL = customResult?.wordmarkURL,
           await downloadAndCacheWordmark(from: wordmarkURL, artistKey: artistKey) {
            hasWordmark = true
        }

        if let mbid, !mbid.isEmpty, FanartCredentialsStore.isConfigured {
            if let fanart = await fetchFanartAssets(mbid: mbid, languageCode: languageCode) {
                if portraitSource == nil, let portraitURL = fanart.portraitURL,
                   await downloadAndCachePortrait(from: portraitURL, artistKey: artistKey) {
                    portraitSource = .fanartTV
                }
                if !hasWordmark, let wordmarkURL = fanart.wordmarkURL,
                   await downloadAndCacheWordmark(from: wordmarkURL, artistKey: artistKey) {
                    hasWordmark = true
                }
            }
        }
        return CachedResult(portraitSource: portraitSource, hasWordmark: hasWordmark)
    }

    func downloadPortraitData(from url: URL) async -> Data? {
        guard MotionArtworkServiceResolver.isSafeRemoteURL(url) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= ArtistFanartPolicy.maxImageBytes else {
            return nil
        }
        return data
    }

    func hasCachedPortrait(forArtistKey artistKey: String) -> Bool {
        FileManager.default.fileExists(atPath: cacheFileURL(in: portraitDir, artistKey: artistKey).path)
    }

    func hasCachedWordmark(forArtistKey artistKey: String) -> Bool {
        FileManager.default.fileExists(atPath: cacheFileURL(in: wordmarkDir, artistKey: artistKey).path)
    }

    func cachedPortraitData(forArtistKey artistKey: String) -> Data? {
        let file = cacheFileURL(in: portraitDir, artistKey: artistKey)
        guard let data = try? Data(contentsOf: file), data.count <= ArtistFanartPolicy.maxImageBytes else {
            return nil
        }
        return data
    }

    func cachedWordmarkData(forArtistKey artistKey: String) -> Data? {
        let file = cacheFileURL(in: wordmarkDir, artistKey: artistKey)
        guard let data = try? Data(contentsOf: file), data.count <= ArtistFanartPolicy.maxImageBytes else {
            return nil
        }
        return data
    }

    #if os(iOS)
    func cachedWordmarkImage(forArtistKey artistKey: String) -> UIImage? {
        guard ArtistFanartPolicy.isWordmarkEnabled(),
              let data = cachedWordmarkData(forArtistKey: artistKey) else {
            return nil
        }
        return UIImage(data: data)
    }
    #endif

    @discardableResult
    private func downloadAndCachePortrait(from url: URL, artistKey: String) async -> Bool {
        guard let data = await downloadPortraitData(from: url),
              let cgImage = ArtistCommonsPortraitLoader.downsampledImage(from: data),
              let encoded = Self.encodePortrait(cgImage) else {
            return false
        }
        return writeCache(encoded, to: portraitDir, artistKey: artistKey)
    }

    /// Preserves raw transparent PNG bytes without JPEG recompression so alpha stays crisp.
    @discardableResult
    private func downloadAndCacheWordmark(from url: URL, artistKey: String) async -> Bool {
        guard let data = await downloadPortraitData(from: url),
              ArtistFanartPolicy.isPNGData(data),
              CGImageSourceCreateWithData(data as CFData, nil) != nil else {
            return false
        }
        return writeCache(data, to: wordmarkDir, artistKey: artistKey)
    }

    private func writeCache(_ data: Data, to dir: URL, artistKey: String) -> Bool {
        let file = cacheFileURL(in: dir, artistKey: artistKey)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            trim(dir)
            return true
        } catch {
            return false
        }
    }

    private func cacheFileURL(in dir: URL, artistKey: String) -> URL {
        let normalized = artistKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return dir.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
    }

    private func trim(_ dir: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), files.count > maxCachedImages else { return }
        let byAge = files.map { url -> (URL, TimeInterval) in
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (url, date?.timeIntervalSinceReferenceDate ?? 0)
        }.sorted { $0.1 < $1.1 }
        for (url, _) in byAge.prefix(files.count - maxCachedImages) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func encodePortrait(_ image: CGImage) -> Data? {
        let isOpaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, (isOpaque ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
