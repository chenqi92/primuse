import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Cache reclamation is optional work: leave CPU time for playback and stop
/// reclaiming while the application is inactive, including the lock screen.
nonisolated struct CacheCleanupPacer {
    var isPaused: @MainActor @Sendable () -> Bool = {
        #if canImport(UIKit)
        UIApplication.shared.applicationState != .active
        #else
        false
        #endif
    }
    private var processed = 0
    private var batchStarted: ContinuousClock.Instant?

    mutating func checkpoint() async throws {
        try Task.checkCancellation()
        if processed == 0 || processed >= 128 {
            if let batchStarted {
                try await Task.sleep(for: max(.milliseconds(5), batchStarted.duration(to: .now) * 3))
            }
            while await isPaused() {
                try await Task.sleep(for: .seconds(1))
            }
            batchStarted = .now
            processed = 0
        }
        processed += 1
    }
}

/// 存储管理里「封面与歌词空间上限」那一项(#346),每天的文件整理按它删旧封面。本机设置。
enum ArtworkStoreLimitSetting {
    static let key = "primuse.artworkStoreLimitBytes"

    static var currentBytes: Int64 {
        ArtworkStoreLimitPolicy.resolved(
            (UserDefaults.standard.object(forKey: key) as? NSNumber)?.int64Value
        )
    }
}

actor MetadataAssetStore {
    static let shared = MetadataAssetStore()

    private let artworkDirectory: URL
    private let lyricsDirectory: URL
    private let albumArtworkDirectory: URL
    private let artistArtworkDirectory: URL
    private let customArtworkDirectory: URL
    /// 内容寻址的封面物理存储位置 — 同一图片只存一份, 用 SHA256 内容哈希命名,
    /// 上层(per-song / per-album / per-artist 目录)只存指向这里的 redirect
    /// 引导文件。50 首同专辑歌从前各存一份 200KB JPEG 共 10MB,现在共用一份。
    private let artworkContentDirectory: URL
    let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    var lyricsMutationReservations: [String: UUID] = [:]
    private let lyricsPreferencesDirectory: URL
    private var lyricsPreferenceNames: Set<String>?
    private var loadedLyricsPreferences: [String: LyricsVersionPreferences] = [:]
    private var artworkSelections: [String: String] = [:]
    nonisolated private let artworkRefreshClock = ArtworkRefreshClock()
    nonisolated private let contentMutationLock = NSLock()
    nonisolated private let artworkDisplayRevisions = ArtworkDisplayRevisions()
    private var focusedArtworkChecks: [String: Date] = [:]

    /// Public directory URLs for external consumers (CachedArtworkView, ThemeService, etc.)
    nonisolated let artworkDirectoryURL: URL
    nonisolated let lyricsDirectoryURL: URL
    nonisolated let artworkContentDirectoryURL: URL
    nonisolated let customArtworkDirectoryURL: URL
    nonisolated let portableArtworkDirectoryURL: URL
    nonisolated let publishesUserLyricsSync: Bool

    /// Redirect 文件前缀:`REDIRECT:` + 64 位 hex SHA。共 73 字节。
    /// JPEG magic 是 `0xFF 0xD8 0xFF`,绝不会以 ASCII `R` 开头,
    /// 所以读取时一字节就能区分新旧两种格式。
    private static let redirectPrefixData = Data("REDIRECT:".utf8)

    init(storageDirectory: URL? = nil, fileManager: FileManager = .default) {
        // tvOS 只允许写 Caches / tmp;Application Support 不可写(歌词/封面落不了盘)。
        #if os(tvOS)
        let appSupport = fileManager.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let appSupport = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        let rootDirectory = storageDirectory ?? appSupport.appendingPathComponent("Primuse/MetadataAssets", isDirectory: true)
        artworkDirectory = rootDirectory.appendingPathComponent("artwork", isDirectory: true)
        lyricsDirectory = rootDirectory.appendingPathComponent("lyrics", isDirectory: true)
        lyricsPreferencesDirectory = rootDirectory.appendingPathComponent("lyrics-choices", isDirectory: true)
        albumArtworkDirectory = rootDirectory.appendingPathComponent("artwork/album", isDirectory: true)
        artistArtworkDirectory = rootDirectory.appendingPathComponent("artwork/artist", isDirectory: true)
        // User uploads are durable data, not a disposable cache. Keep them in
        // their own content-addressed directory so cache eviction/clear and
        // redirect GC can never remove an active custom cover.
        customArtworkDirectory = rootDirectory.appendingPathComponent("custom", isDirectory: true)
        // content/ 放在 root 下,与 artwork/ 平级 —— 不要嵌在 artwork/ 里,
        // 否则 contentsOfDirectory(artwork) 会把它当成普通子目录处理。
        artworkContentDirectory = rootDirectory.appendingPathComponent("content", isDirectory: true)
        artworkDirectoryURL = artworkDirectory
        lyricsDirectoryURL = lyricsDirectory
        artworkContentDirectoryURL = artworkContentDirectory
        customArtworkDirectoryURL = customArtworkDirectory
        portableArtworkDirectoryURL = rootDirectory.appendingPathComponent("portable-artwork-v1", isDirectory: true)
        publishesUserLyricsSync = storageDirectory == nil

        try? fileManager.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: lyricsDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: albumArtworkDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: artistArtworkDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: customArtworkDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: artworkContentDirectory, withIntermediateDirectories: true)

        // One-time migration from old Caches location
        let oldRoot = fileManager.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("primuse_metadata", isDirectory: true)
        if storageDirectory == nil { migrateIfNeeded(from: oldRoot, fileManager: fileManager) }
        if storageDirectory == nil {
            discardSongCoverArtistImagesOnce(fileManager: fileManager)
            discardStoredCatalogArtistPhotosOnce(fileManager: fileManager)
        }

        // Dedup/GC can traverse every artwork reference. It is deliberately
        // started by the scene's scheduled file-maintenance window instead of
        // actor initialization, so merely opening the app never launches an
        // unbounded directory walk.
    }

    /// Migrate files from old Caches path to new Application Support path.
    private nonisolated func migrateIfNeeded(from oldRoot: URL, fileManager: FileManager) {
        guard fileManager.fileExists(atPath: oldRoot.path) else { return }
        let oldArtwork = oldRoot.appendingPathComponent("artwork")
        let oldLyrics = oldRoot.appendingPathComponent("lyrics")

        for (src, dst) in [(oldArtwork, artworkDirectory), (oldLyrics, lyricsDirectory)] {
            guard let files = try? fileManager.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) else { continue }
            for file in files {
                let target = dst.appendingPathComponent(file.lastPathComponent)
                if !fileManager.fileExists(atPath: target.path) {
                    try? fileManager.moveItem(at: file, to: target)
                }
            }
        }
        // Remove old directory after migration
        try? fileManager.removeItem(at: oldRoot)
    }

    /// 以前在线补的艺人图是按艺人名搜歌、拿某首歌的专辑封面充数, 名字互相包含就算
    /// 对上, 不少配到了别人。现在只认 Apple Music 的艺人照片, 旧的一次清掉: 卡片先
    /// 借自己一首歌的封面, 补全艺人图时再换成照片。服务端给的艺人图下次显示时从服务端
    /// 重新取回; 用户自己选的图存在 custom/, 不受影响。
    private nonisolated func discardSongCoverArtistImagesOnce(fileManager: FileManager) {
        let key = "primuse.artistArtwork.photoOnly.v1"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: key) else { return }
        if let files = try? fileManager.contentsOfDirectory(
            at: artistArtworkDirectory,
            includingPropertiesForKeys: nil
        ) {
            for file in files { try? fileManager.removeItem(at: file) }
            if !files.isEmpty {
                plog("MetadataAssetStore: discarded \(files.count) artist images found by song covers")
            }
        }
        defaults.set(true, forKey: key)
    }

    /// Apple 目录里的歌手照片以前存在这个目录里（连同按歌手 id 的副本），现在只在内存里用。
    /// 分不出哪张是哪来的，整个目录清一次：音乐源给的头像下次显示时从源重新取回，
    /// 用户自己选的图在 custom/，不受影响。
    private nonisolated func discardStoredCatalogArtistPhotosOnce(fileManager: FileManager) {
        let key = "primuse.artistArtwork.catalogPhotosNotStored.v1"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: key) else { return }
        if let files = try? fileManager.contentsOfDirectory(
            at: artistArtworkDirectory,
            includingPropertiesForKeys: nil
        ) {
            for file in files { try? fileManager.removeItem(at: file) }
            if !files.isEmpty {
                plog("MetadataAssetStore: discarded \(files.count) stored artist images")
            }
        }
        defaults.set(true, forKey: key)
    }

    // MARK: - Content-addressed storage helpers

    /// 写一份封面到 content/ 物理存储, 在 `refURL` 留下 redirect 指针。
    /// 多首歌(或同一专辑下的多首)拿到同一张封面时,content 文件只写一次,
    /// 各自的 ref 文件都指向它。
    /// 返回存下的内容是否和原来不一样；同一张图再存一次只更新时间。
    @discardableResult
    nonisolated private func writeContentAddressed(_ data: Data, refURL: URL) throws -> Bool {
        try contentMutationLock.withLock {
            let sha = Self.sha256Hex(data)
            let contentURL = artworkContentDirectoryURL.appendingPathComponent("\(sha).jpg")
            let hadContent = FileManager.default.fileExists(atPath: contentURL.path)
            if !hadContent { try data.write(to: contentURL, options: .atomic) } else {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: contentURL.path)
            }
            try? FileManager.default.removeItem(at: artworkContentDirectoryURL.appendingPathComponent("\(sha).evicted"))
            let redirect = Self.redirectPrefixData + Data(sha.utf8)
            let isUnchanged = hadContent && (try? Data(contentsOf: refURL)) == redirect
            try redirect.write(to: refURL, options: .atomic)
            return !isUnchanged
        }
    }

    /// 读 ref 文件:redirect 就转向 content/<sha>.jpg, 老格式直接返回原 JPEG。
    /// nil = 文件不存在 / 内容损坏 / content 文件缺失。
    nonisolated private func readContentAddressed(refURL: URL) -> Data? {
        guard let raw = try? Data(contentsOf: refURL), !raw.isEmpty else { return nil }
        if raw.starts(with: Self.redirectPrefixData) {
            let shaSlice = raw.dropFirst(Self.redirectPrefixData.count)
            guard let sha = String(data: Data(shaSlice), encoding: .utf8),
                  !sha.isEmpty else { return nil }
            let contentURL = artworkContentDirectoryURL.appendingPathComponent("\(sha).jpg")
            return try? Data(contentsOf: contentURL)
        }
        return raw  // legacy: 还没迁移过的旧 raw JPEG
    }

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(32).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - User-selected library artwork

    /// Stores static JPEGs or the original animation in the content-addressed pool.
    /// The legacy .jpg suffix is an opaque storage key; ImageIO detects the format.
    func storeCustomArtwork(_ data: Data) -> String? {
        storeCustomArtworkSync(data)
    }

    /// Synchronous counterpart used while restoring a CloudKit or portable
    /// library snapshot. The expected ID prevents corrupted or mismatched
    /// remote bytes from being installed under a trusted reference.
    @discardableResult
    nonisolated func storeCustomArtworkSync(
        _ data: Data,
        expectedContentID: String? = nil
    ) -> String? {
        guard LibraryArtworkImageProcessor.isValidStoredArtwork(data, validateAnimation: true) else {
            return nil
        }
        let contentID = Self.sha256Hex(data)
        if let expectedContentID, expectedContentID != contentID { return nil }
        let contentURL = customArtworkDirectoryURL.appendingPathComponent("\(contentID).jpg")
        do {
            try FileManager.default.createDirectory(
                at: customArtworkDirectoryURL,
                withIntermediateDirectories: true
            )
            if !FileManager.default.fileExists(atPath: contentURL.path) {
                try data.write(to: contentURL, options: .atomic)
            }
            Self.postCustomArtworkCached(contentID: contentID)
            return contentID
        } catch {
            return nil
        }
    }

    nonisolated func customArtworkData(contentID: String) -> Data? {
        guard LibraryArtworkContentIDPolicy.isValid(contentID) else { return nil }
        let contentURL = customArtworkDirectoryURL.appendingPathComponent("\(contentID).jpg")
        guard let data = try? Data(contentsOf: contentURL),
              LibraryArtworkImageProcessor.isValidStoredArtwork(data) else {
            return nil
        }
        return data
    }

    nonisolated func hasCustomArtwork(contentID: String) -> Bool {
        customArtworkData(contentID: contentID) != nil
    }

    private nonisolated static func postCustomArtworkCached(contentID: String) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .primuseArtworkDidCache,
                object: contentID,
                userInfo: ["tokens": [contentID]]
            )
        }
    }

    /// 公共封面读取入口 — 透明处理 content-addressed redirect 与历史遗留的
    /// raw JPEG 两种格式。`ThemeService` / `AudioPlayerService` 等不便走
    /// actor 的同步路径用这个,而不是直接
    /// `Data(contentsOf:)` —— 直读会拿到 41 字节 "REDIRECT:..." 字符串,
    /// `UIImage(data:)` 当然会返回 nil。
    nonisolated func readCoverData(named filename: String) -> Data? {
        if StoredArtworkOrigin.resolve(filename) == .selected,
           let id = StoredArtworkOrigin.contentID(filename) { return customArtworkData(contentID: id) }
        return readContentAddressed(refURL: artworkDirectoryURL.appendingPathComponent(filename))
    }

    /// Returns a cheap, stable identity for a cover without decoding or loading
    /// the image into memory. Content-addressed redirects expose their SHA
    /// directly; legacy raw files fall back to size + modification time so an
    /// in-place artwork replacement still invalidates derived thumbnails.
    nonisolated func coverContentIdentifier(named filename: String) -> String? {
        guard !filename.isEmpty else { return nil }
        if StoredArtworkOrigin.resolve(filename) == .selected,
           let id = StoredArtworkOrigin.contentID(filename), hasCustomArtwork(contentID: id) {
            return "sha256:" + id
        }
        let refURL = artworkDirectoryURL.appendingPathComponent(filename)
        guard let handle = try? FileHandle(forReadingFrom: refURL) else { return nil }
        defer { try? handle.close() }

        let header: Data
        do {
            header = try handle.read(upToCount: Self.redirectPrefixData.count + 64) ?? Data()
        } catch {
            return nil
        }
        if header.starts(with: Self.redirectPrefixData) {
            let hashData = header.dropFirst(Self.redirectPrefixData.count)
            if let hash = String(data: hashData, encoding: .utf8), !hash.isEmpty {
                return "sha256:\(hash)"
            }
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: refURL.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else {
            return nil
        }
        return "legacy:\(size):\(modified.timeIntervalSinceReferenceDate.bitPattern)"
    }

    /// 封面库自己起的文件名(歌曲 ID 的哈希 + `.jpg`), 不是音乐源里的路径、网址或
    /// 服务端的封面 ID。
    nonisolated static func isLocalCoverFileName(_ reference: String) -> Bool {
        if StoredArtworkOrigin.resolve(reference) != nil { return true }
        guard reference.hasSuffix(".jpg") else { return false }
        let stem = reference.utf8.dropLast(4)
        return stem.count == 32
            && stem.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// 这个封面文件本机现在读得到: 文件在, 是 redirect 指针的话它指向的内容也在。
    /// 只读文件头和查目录, 不读整张图。
    nonisolated func hasReadableCoverFile(named filename: String) -> Bool {
        if StoredArtworkOrigin.resolve(filename) == .selected,
           let id = StoredArtworkOrigin.contentID(filename) { return hasCustomArtwork(contentID: id) }
        guard let identifier = coverContentIdentifier(named: filename) else { return false }
        guard identifier.hasPrefix("sha256:") else { return !identifier.hasPrefix("legacy:0:") }
        let sha = identifier.dropFirst("sha256:".count)
        return FileManager.default.fileExists(
            atPath: artworkContentDirectoryURL.appendingPathComponent("\(sha).jpg").path
        )
    }

    /// Capacity eviction keeps the reference and inspection result. A missing
    /// cache object is recovered on demand, not by rereading the entire library.
    nonisolated func isCoverContentEvicted(named filename: String) -> Bool {
        guard Self.isLocalCoverFileName(filename),
              let identifier = coverContentIdentifier(named: filename),
              identifier.hasPrefix("sha256:") else { return false }
        let hash = String(identifier.dropFirst("sha256:".count))
        let content = artworkContentDirectoryURL.appendingPathComponent("\(hash).jpg")
        let marker = artworkContentDirectoryURL.appendingPathComponent("\(hash).evicted")
        return !FileManager.default.fileExists(atPath: content.path)
            && FileManager.default.fileExists(atPath: marker.path)
    }

    struct PortableCover: Sendable {
        let data: Data
        let requiredProcessing: Bool
    }

    /// Snapshot retries reuse the same transport image across launches. The
    /// source identity changes when either a redirect or a legacy file changes.
    nonisolated func preparePortableCover(named filename: String, contentIdentifier: String) -> PortableCover? {
        let key = Self.sha256Hex(Data(contentIdentifier.utf8))
        let url = portableArtworkDirectoryURL.appendingPathComponent("\(key).jpg")
        if let cached = try? Data(contentsOf: url),
           LibraryArtworkImageProcessor.isReusablePortableJPEG(cached) {
            return PortableCover(data: cached, requiredProcessing: false)
        }
        guard !Self.currentTaskIsCancelled(),
              let original = readCoverData(named: filename) else { return nil }
        if LibraryArtworkImageProcessor.isReusablePortableJPEG(original)
            || LibraryArtworkImageProcessor.isAnimatedUpload(original) {
            return PortableCover(data: original, requiredProcessing: false)
        }
        let processed = autoreleasepool {
            LibraryArtworkImageProcessor.process(original)
        }
        guard !Self.currentTaskIsCancelled(), let processed else { return nil }
        try? FileManager.default.createDirectory(at: portableArtworkDirectoryURL, withIntermediateDirectories: true)
        try? processed.write(to: url, options: .atomic)
        return PortableCover(data: processed, requiredProcessing: true)
    }

    // MARK: - Cover (per-song key)

    func storeCover(_ data: Data, for key: String) -> String? {
        let fileName = hashedFileName(for: key, pathExtension: "jpg")
        let fileURL = artworkDirectory.appendingPathComponent(fileName)
        do {
            try writeContentAddressed(data, refURL: fileURL)
            return fileName
        } catch {
            return nil
        }
    }

    func coverData(named fileName: String?) -> Data? {
        guard let fileName, !fileName.isEmpty else { return nil }
        if let data = readCoverData(named: fileName) { return data }
        plog("MetadataAssetStore: cover '\(fileName)' miss")
        return nil
    }

    /// 写歌词到本地缓存。
    ///
    /// - parameter force: 用户动作 (刮削) 传 true, **任何级别都覆盖**;
    ///                    后台自动 (扫描 USLT / Tier3 stale-while-revalidate)
    ///                    传 false, **拒绝把已有的字级降级成行级**, 但允许
    ///                    同级别刷新内容 (字→字 / 行→行)。
    ///
    /// 语义: 用户刮削结果 = 最高权威, 自动路径不能擅自降级用户的字级数据。
    /// 但允许用户手动改 NAS .lrc 后被自动路径同步 (字→字 / 行→行 都允许)。
    func storeLyrics(_ lines: [LyricLine], for key: String, force: Bool = false) -> String? {
        guard lyricsMutationReservations[key] == nil else { return nil }
        let fileName = hashedFileName(for: key, pathExtension: "json")
        let fileURL = lyricsDirectory.appendingPathComponent(fileName)
        // 读标签、扫描时存下的就是文件自己带的歌词：按「从源读到的」过用户的决定。
        if cacheLyrics(lines, forSongID: key, force: force, origin: .sourceDocument) { return fileName }
        // Automatic scans deliberately retain an existing local override,
        // authored translation, or stronger word-level cache. Keep its stable
        // reference instead of making the caller clear a document we preserved.
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileName : nil
    }

    /// 「会不会让现存的字级缓存被降级成行级」—— true 表示该跳过本次写入。
    /// 同级别写入 (字→字 / 行→行) 永远允许 (能刷新内容)。
    nonisolated private func wouldDowngrade(at url: URL, against incoming: [LyricLine]) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let existing = try? JSONDecoder().decode([LyricLine].self, from: data) else {
            return false
        }
        let existingHasSyllables = existing.contains(where: \.containsWordLevelContent)
        let incomingHasSyllables = incoming.contains(where: \.containsWordLevelContent)
        return existingHasSyllables && !incomingHasSyllables
    }

    func lyrics(named fileName: String?) -> [LyricLine]? {
        // Legacy local references are JSON basenames. Remote sidecar paths
        // belong to the source connector, not this cache directory.
        guard let fileName, !fileName.isEmpty,
              !fileName.contains("/"), !fileName.contains("\\"),
              (fileName as NSString).pathExtension.lowercased() == "json" else { return nil }
        do {
            let data = try Data(contentsOf: lyricsDirectory.appendingPathComponent(fileName))
            let lines = try decoder.decode([LyricLine].self, from: data)
            guard !LossyDecodedLyricsRepair.isDamaged(lines) else { return nil }
            return Self.normalizedCachedLyrics(lines)
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileReadNoSuchFileError { return nil }
            plog("MetadataAssetStore: failed to read lyrics '\(fileName)': \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Song ID-based cache (new architecture: source ref + local cache)

    /// Cache cover art data using song ID as the cache key.
    /// 返回这次是否真的存下了。存不下(图不完整、写盘失败)时调用方不能把歌的封面
    /// 引用指到 `expectedCoverFileName` 上: 引用不空, 刮削缺失就不会再补这首。
    @discardableResult
    func cacheCover(_ data: Data, forSongID songID: String) -> Bool {
        guard ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else {
            plog("MetadataAssetStore: rejected incomplete cover for song '\(songID.prefix(8))' \(ArtworkImageCompatibility.diagnosticSummary(data))")
            return false
        }
        let fileURL = artworkDirectory.appendingPathComponent(hashedFileName(for: songID, pathExtension: "jpg"))
        do {
            // 同一张图再存一次不发通知：封面视图、主题色和锁屏封面听到它都会重新取图。
            if try writeContentAddressed(data, refURL: fileURL) { Self.postCoverCached(songID: songID) }
            return true
        } catch {
            plog("MetadataAssetStore: failed to cache cover for song '\(songID.prefix(8))': \(error.localizedDescription)")
            return false
        }
    }

    private nonisolated static func postCoverCached(songID: String) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .primuseArtworkDidCache, object: songID)
        }
    }

    /// Read cached cover art by song ID.
    func cachedCoverData(forSongID songID: String) -> Data? {
        let fileName = hashedFileName(for: songID, pathExtension: "jpg")
        return readContentAddressed(refURL: artworkDirectory.appendingPathComponent(fileName))
    }

    struct ArtworkLoadTicket: Sendable {
        let songID: String?
        let sourceID: String?
        let reference: String
        let identity: String
        let epoch: String
    }

    private struct ArtworkMirror: Codable {
        var reference: String
        var sourceID: String?
        var cacheID: String
    }

    nonisolated private func mirrorURL(_ songID: String) -> URL {
        artworkDirectoryURL.appendingPathComponent("receipts", isDirectory: true)
            .appendingPathComponent(expectedCoverFileName(for: songID) + ".json")
    }

    nonisolated private func refreshURL(_ sourceID: String?) -> URL {
        artworkDirectoryURL.deletingLastPathComponent().appendingPathComponent("artwork-refresh", isDirectory: true)
            .appendingPathComponent(expectedCoverFileName(for: sourceID ?? "public"))
    }

    nonisolated func artworkFreshnessToken(sourceID: String?, reference: String? = nil) -> String {
        let date = artworkRefreshClock.date(for: sourceID, at: refreshURL(sourceID))
        return "\(date.timeIntervalSince1970):\(artworkDisplayRevisions.value(sourceID: sourceID, reference: reference))"
    }

    nonisolated func artworkRequestIdentity(sourceID: String?, reference: String, maximumBytes: Int, original: Bool = false) -> String {
        let key = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: 480)
            ?? Self.sha256Hex(Data("\(sourceID ?? "")|\(reference)".utf8))
        return "\(key)|\(artworkFreshnessToken(sourceID: sourceID))|\(maximumBytes)|\(original)"
    }

    /// Playback and single-song inspection opt in. Browsing and scans never
    /// expire a library's artwork merely because time has passed.
    @discardableResult
    func refreshFocusedArtwork(songID: String, sourceID: String?, reference: String?,
                               fetch: @Sendable () async -> Data?) async -> Bool {
        guard !Task.isCancelled, let reference,
              let key = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: 1536) else { return false }
        let started = Date()
        if let previous = focusedArtworkChecks[key], started.timeIntervalSince(previous) < 60 { return false }
        if let fetchedAt = coverCacheDate(forSongID: key), started.timeIntervalSince(fetchedAt) < 60,
           cachedSourceCover(sourceID: sourceID, reference: reference, maximumPixels: 1536, checksAge: false) != nil {
            return false
        }
        let ticket = beginArtworkLoad(songID: songID, sourceID: sourceID, reference: reference)
        let fetched = await fetch()
        guard !Task.isCancelled, isCurrentArtworkLoad(ticket) else { return false }
        focusedArtworkChecks[key] = Date()
        if focusedArtworkChecks.count > 512 {
            focusedArtworkChecks = focusedArtworkChecks.filter { started.timeIntervalSince($0.value) < 60 }
        }
        guard let fetched, ArtworkImageCompatibility.isCompleteImage(fetched) else { return false }
        let data: Data
        if let image = CGImageSourceCreateWithData(fetched as CFData, nil), CGImageSourceGetCount(image) > 1 {
            guard let still = ArtworkImageCompatibility.staticFirstFrameJPEG(from: fetched) else { return false }
            data = still
        } else { data = fetched }
        let old = cachedSourceCover(sourceID: sourceID, reference: reference, maximumPixels: 1536, allowsStale: true)
        let usable = cachedSourceCover(sourceID: sourceID, reference: reference, maximumPixels: 1536, checksAge: false)
        if old == data, usable != nil { return false }
        guard cacheSourceCover(data, songID: songID, sourceID: sourceID, reference: reference,
                               maximumPixels: 1536, ticket: ticket) else { return false }
        artworkDisplayRevisions.advance(sourceID: sourceID, reference: reference)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .primuseArtworkDidInvalidate, object: nil,
                                            userInfo: ["songIDs": [songID], "tokens": [reference]])
        }
        return true
    }

    nonisolated func revalidateArtwork(sourceID: String) {
        artworkRefreshClock.advance(for: sourceID, at: refreshURL(sourceID))
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .primuseArtworkDidInvalidate, object: nil,
                                            userInfo: ["sourceID": sourceID])
        }
    }

    func beginArtworkLoad(songID: String?, sourceID: String?, reference: String) -> ArtworkLoadTicket {
        let epoch = artworkFreshnessToken(sourceID: sourceID)
        let identity = "\(sourceID ?? "")|\(reference)|\(epoch)"
        if let songID { artworkSelections[songID] = identity }
        return ArtworkLoadTicket(songID: songID, sourceID: sourceID, reference: reference,
                                 identity: identity, epoch: epoch)
    }

    func isCurrentArtworkLoad(_ ticket: ArtworkLoadTicket) -> Bool {
        ticket.epoch == artworkFreshnessToken(sourceID: ticket.sourceID)
            && ticket.songID.map { artworkSelections[$0] == ticket.identity } != false
    }

    /// Source requests may populate their own namespace, but must not publish a
    /// late result after source configuration or an explicit local selection changed.
    @discardableResult
    func cacheSourceCover(_ data: Data, songID: String?, sourceID: String?, reference: String?,
                          maximumPixels: Int, ticket: ArtworkLoadTicket? = nil) -> Bool {
        if let ticket, !isCurrentArtworkLoad(ticket) { return false }
        guard let reference, let key = SourceArtworkPolicy.cacheID(
            sourceID: sourceID, reference: reference, maximumPixels: maximumPixels
        ), cacheCover(data, forSongID: key) else { return false }
        // Keep an owner receipt even for album/book artwork without a song.
        // A source ID cannot be recovered from the hashed cache filename.
        storeArtworkMirror(songID: key, sourceID: sourceID, reference: reference, cacheID: key)
        guard let songID else { return true }
        if ticket == nil, artworkSelections[songID]?.hasPrefix("local:") == true { return true }
        let fullKey = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: 1536)
        let bestKey = fullKey.flatMap { freshSourceData(cacheID: $0, sourceID: sourceID, checksAge: false) != nil ? $0 : nil } ?? key
        let best = cachedCoverData(forSongID: bestKey) ?? data
        guard cacheCover(best, forSongID: songID) else { return false }
        storeArtworkMirror(songID: songID, sourceID: sourceID, reference: reference, cacheID: bestKey)
        return true
    }

    /// 音乐源上 `reference` 那个封面文件刚被改写成 `data`：按它存的封面缓存换成新的，缩略图那一档删掉等下次重取。
    /// 不然缓存还算新，指着这个文件的歌会接着显示它原来的样子。
    func replaceCachedSourceCover(_ data: Data, sourceID: String, reference: String) {
        let fullKey = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: 1536)
        if let fullKey, cacheCover(data, forSongID: fullKey) {
            storeArtworkMirror(songID: fullKey, sourceID: sourceID, reference: reference, cacheID: fullKey)
        }
        if let thumbnailKey = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: 480),
           thumbnailKey != fullKey {
            invalidateCoverCache(forSongID: thumbnailKey)
        }
    }

    private func storeArtworkMirror(songID: String, sourceID: String?, reference: String, cacheID: String) {
        let url = mirrorURL(songID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(ArtworkMirror(reference: Self.sha256Hex(Data(reference.utf8)), sourceID: sourceID, cacheID: cacheID)) {
            try? encoded.write(to: url, options: .atomic)
        }
    }

    /// Embedded bytes are a usable offline fallback, not a successful fetch of
    /// the server's current cover. Keep them outside both server quality slots.
    @discardableResult
    func cacheEmbeddedSourceCover(_ data: Data, songID: String, sourceID: String,
                                  reference: String, ticket: ArtworkLoadTicket? = nil) -> Bool {
        if let ticket, !isCurrentArtworkLoad(ticket) { return false }
        let key = "embedded-source-v1\u{1F}" + sourceID + "\u{1F}" + reference + "\u{1F}" + songID
        guard cacheCover(data, forSongID: key), cacheCover(data, forSongID: songID) else { return false }
        storeArtworkMirror(songID: key, sourceID: sourceID, reference: reference, cacheID: key)
        storeArtworkMirror(songID: songID, sourceID: sourceID, reference: reference, cacheID: key)
        return true
    }

    nonisolated func hasEmbeddedSourceCover(songID: String, sourceID: String, reference: String) -> Bool {
        guard let data = try? Data(contentsOf: mirrorURL(songID)),
              let mirror = try? JSONDecoder().decode(ArtworkMirror.self, from: data),
              mirror.sourceID == sourceID,
              mirror.reference == Self.sha256Hex(Data(reference.utf8)),
              mirror.cacheID.hasPrefix("embedded-source-v1\u{1F}") else { return false }
        return freshSourceData(cacheID: mirror.cacheID, sourceID: sourceID, checksAge: false) != nil
    }

    nonisolated private func freshSourceData(cacheID: String, sourceID: String?, checksAge: Bool = true) -> Data? {
        guard let date = coverCacheDate(forSongID: cacheID),
              date.timeIntervalSinceReferenceDate >= artworkRefreshClock.date(for: sourceID, at: refreshURL(sourceID)).timeIntervalSinceReferenceDate,
              !checksAge || Date().timeIntervalSince(date) < SourceArtworkPolicy.maximumAge else { return nil }
        return readCoverData(named: expectedCoverFileName(for: cacheID))
    }

    nonisolated func cachedSourceCover(sourceID: String?, reference: String?, maximumPixels: Int,
                                      allowsStale: Bool = false, checksAge: Bool = true) -> Data? {
        let sizes = maximumPixels <= 480 ? [1536, 480] : [1536]
        for size in sizes {
            guard let key = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: size) else { return nil }
            let data = allowsStale ? readCoverData(named: expectedCoverFileName(for: key))
                : freshSourceData(cacheID: key, sourceID: sourceID, checksAge: checksAge)
            if let data { return data }
        }
        return nil
    }

    nonisolated func freshSourceCoverFileName(sourceID: String?, reference: String?, maximumPixels: Int, checksAge: Bool = true) -> String? {
        for pixels in maximumPixels <= 480 ? [1536, 480] : [1536] {
            guard let key = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: reference, maximumPixels: pixels),
                  let date = coverCacheDate(forSongID: key),
                  date.timeIntervalSinceReferenceDate >= artworkRefreshClock.date(for: sourceID, at: refreshURL(sourceID)).timeIntervalSinceReferenceDate,
                  !checksAge || Date().timeIntervalSince(date) < SourceArtworkPolicy.maximumAge else { continue }
            let name = expectedCoverFileName(for: key)
            if hasReadableCoverFile(named: name) { return name }
        }
        return nil
    }

    nonisolated func hasFreshSourceCover(sourceID: String?, reference: String?, maximumPixels: Int, checksAge: Bool = true) -> Bool {
        freshSourceCoverFileName(sourceID: sourceID, reference: reference, maximumPixels: maximumPixels, checksAge: checksAge) != nil
    }

    nonisolated func displayCoverIdentity(songID: String?, reference: String?) -> String? {
        if let reference, !reference.isEmpty, !reference.contains("/"),
           !SourceArtworkPolicy.isOpaqueCoverReference(reference) {
            return coverContentIdentifier(named: reference)
        }
        guard let songID else { return nil }
        if let reference, !reference.isEmpty {
            guard let data = try? Data(contentsOf: mirrorURL(songID)),
                  let mirror = try? JSONDecoder().decode(ArtworkMirror.self, from: data),
                  mirror.reference == Self.sha256Hex(Data(reference.utf8)) else { return nil }
            return coverContentIdentifier(named: expectedCoverFileName(for: mirror.cacheID))
        }
        return coverContentIdentifier(named: expectedCoverFileName(for: songID))
    }

    /// Derived thumbnails must also notice content eviction: redirects retain
    /// their hash after the backing image is removed and when it is restored.
    nonisolated func readableDisplayCoverIdentity(songID: String?, reference: String?) -> String? {
        guard let identity = displayCoverIdentity(songID: songID, reference: reference) else { return nil }
        guard identity.hasPrefix("sha256:"),
              StoredArtworkOrigin.resolve(reference) != .selected else { return identity }
        let hash = String(identity.dropFirst("sha256:".count))
        let content = artworkContentDirectoryURL.appendingPathComponent("\(hash).jpg")
        return FileManager.default.fileExists(atPath: content.path) ? identity : nil
    }

    /// Read-only consumers use the chosen reference, not whichever writer most
    /// recently populated the historical song mirror.
    nonisolated func displayCoverData(songID: String?, reference: String?, allowsStale: Bool = true) -> Data? {
        if let reference, !reference.isEmpty, !reference.contains("/"),
           !SourceArtworkPolicy.isOpaqueCoverReference(reference) {
            return readCoverData(named: reference)
        }
        guard let songID else { return nil }
        if let reference, !reference.isEmpty {
            guard let data = try? Data(contentsOf: mirrorURL(songID)),
                  let mirror = try? JSONDecoder().decode(ArtworkMirror.self, from: data),
                  mirror.reference == Self.sha256Hex(Data(reference.utf8)) else { return nil }
            return allowsStale ? readCoverData(named: expectedCoverFileName(for: mirror.cacheID))
                : freshSourceData(cacheID: mirror.cacheID, sourceID: mirror.sourceID)
        }
        return readCoverData(named: expectedCoverFileName(for: songID))
    }

    func storeAttributedCover(_ data: Data, songID: String?, origin: StoredArtworkOrigin) -> String? {
        let prepared = (origin == .selected && !LibraryArtworkImageProcessor.isValidStoredArtwork(data, validateAnimation: true))
            ? LibraryArtworkImageProcessor.processUpload(data) : data
        guard let prepared, ArtworkImageCompatibility.isCompleteImage(prepared),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(prepared) else { return nil }
        let contentID = Self.sha256Hex(prepared)
        let reference = origin.rawValue + "-" + contentID + ".jpg"
        if origin == .selected {
            guard storeCustomArtwork(prepared) != nil else { return nil }
        } else {
            do { try writeContentAddressed(prepared, refURL: artworkDirectoryURL.appendingPathComponent(reference)) }
            catch { return nil }
        }
        if let songID { artworkSelections[songID] = "local:" + reference; cacheCover(prepared, forSongID: songID) }
        return reference
    }

    func cachedSubsonicCover(sourceID: String?, reference: String?, maximumPixels: Int) -> Data? {
        cachedSourceCover(sourceID: sourceID, reference: reference, maximumPixels: maximumPixels)
    }

    func cacheSubsonicCover(_ data: Data, songID: String?, sourceID: String?, reference: String?, maximumPixels: Int) {
        cacheSourceCover(data, songID: songID, sourceID: sourceID, reference: reference, maximumPixels: maximumPixels)
    }

    /// Cache lyrics using song ID as the cache key.
    ///
    /// - parameter force: 用户动作 (刮削 sidecar 镜像回写) 传 true; 自动路径
    ///                    (Tier3 stale-while-revalidate) 传 false 拒绝降级。
    /// - returns: true 表示写入了 / false 跳过 (downgrade 或编码失败)。调用
    ///   方根据返回值决定要不要更新 UI —— skip 了就 UI 保持现状。
    /// - parameter origin: 是不是用户对这首歌的明确动作。`.automatic` 的写入要先过用户的决定
    ///   （保存了哪一份、清空了、隐藏了哪几份，见 `LyricsUserChoicePolicy`）；`.user` 写成功后
    ///   记成用户保存的那一份，自动路径从此不能把它换掉。
    /// - parameter previousVersion: 缓存里原来那份在来源候选里怎么记（替换 / 另存为新版本）。
    /// - parameter editedVersion: 编辑期间自动缓存换了版本时，替换或保留的是编辑器打开的原文。
    /// - parameter preservingSelection: 自动路径的覆盖写入，哪怕带 `force` 也不动用户保存的那份。
    @discardableResult
    func cacheLyrics(
        _ lines: [LyricLine],
        forSongID songID: String,
        force: Bool = false,
        origin: LyricsCacheWriteOrigin = .automatic,
        previousVersion: LyricsPreviousVersionHandling = .remember,
        preservingSelection: Bool = false,
        replacingEditedVersion editedVersion: [LyricLine]? = nil
    ) -> Bool {
        if origin != .user, let preferences = lyricsVersionPreferences(forSongID: songID) {
            guard preferences.permits(lines) else { return false }
            if preferences.selectedID != nil,
               !force || LyricsVersionPreferences.documentKey(preferences.selectedLines) != LyricsVersionPreferences.documentKey(lines) {
                return false
            }
        }
        guard lyricsMutationReservations[songID] == nil else { return false }
        if !force, lyricsSourceCollection(forSongID: songID).selected != nil { return false }
        guard admitsLyricsWrite(
            lines,
            forSongID: songID,
            force: force,
            origin: origin,
            preservingSelection: preservingSelection
        ) else { return false }
        if !lines.isEmpty { clearSourceLyricsAbsence(songID: songID) }
        // 上游按 UTF-8 解坏了的 GBK / Big5 歌词(`LossyDecodedLyricsRepair`)一律不进缓存:
        // 进去了播放就一直先读到它。
        guard !LossyDecodedLyricsRepair.isDamaged(lines) else {
            plog("📝 cacheLyrics reject lossily decoded lyrics songID=\(songID.prefix(8))")
            return false
        }
        let fileName = hashedFileName(for: songID, pathExtension: "json")
        let fileURL = lyricsDirectory.appendingPathComponent(fileName)
        let stored = force ? nil : cachedLyrics(forSongID: songID)
        // A SYLT document the old reader collapsed into one word-timed line is
        // not a stronger version worth keeping; let the re-read replace it.
        let replacesMergedDocument = stored.map(
            MergedSynchronizedLyricsRepairPolicy.isMergedDocument
        ) ?? false
        if !force,
           !replacesMergedDocument,
           let stored,
           !stored.isEmpty {
            if stored.first?.documentIsLocalOverride == true {
                plog("📝 cacheLyrics keep local override songID=\(songID.prefix(8))")
                return false
            }
            guard let reconciled = LyricManualTranslationPolicy
                .preservingStoredTranslations(from: stored, in: lines) else {
                plog("📝 cacheLyrics preserve authored translation songID=\(songID.prefix(8))")
                return false
            }
            if LyricsDocumentFingerprint(lines: reconciled)
                != LyricsDocumentFingerprint(lines: lines) {
                // Automatic callers only receive a Bool and would otherwise
                // put the unmerged source document straight into the UI. Keep
                // the complete cached document until a coordinator capable of
                // returning the reconciled lines performs an explicit update.
                plog("📝 cacheLyrics keep structured cache songID=\(songID.prefix(8))")
                return false
            }
        }
        if !force && !replacesMergedDocument && wouldDowngrade(at: fileURL, against: lines) {
            plog("📝 cacheLyrics skip downgrade songID=\(songID.prefix(8))")
            return false
        }
        guard let data = try? encoder.encode(lines) else { return false }
        let previousSources = lyricsSourceCollection(forSongID: songID)
        var sources = previousSources
        let previousDocument = editedVersion ?? cachedLyrics(forSongID: songID)
        sources.record(
            lines,
            replacing: previousDocument,
            handling: previousVersion,
            normalize: Self.normalizedCachedLyrics
        )
        guard storeLyricsSourceCollection(sources, forSongID: songID) else { return false }
        var previousPreferences: LyricsVersionPreferences?
        do {
            if origin == .user, !preservingSelection, let current = lyricsVersionPreferences(forSongID: songID) {
                var updated = current
                updated.cleared = false
                updated.selectedID = nil
                updated.selectedLines = []
                updated.removedDocuments.remove(LyricsVersionPreferences.documentKey(lines))
                if updated != current {
                    try setLyricsVersionPreferences(updated, forSongID: songID)
                    previousPreferences = current
                }
            }
            try data.write(to: fileURL, options: .atomic)
            if origin == .user, !lines.isEmpty {
                recordUserLyricsSave(forSongID: songID, replacing: previousDocument)
            }
            Self.postLyricsCached(songID: songID, lines: lines)
            return true
        } catch {
            if let previousPreferences { try? setLyricsVersionPreferences(previousPreferences, forSongID: songID) }
            _ = storeLyricsSourceCollection(previousSources, forSongID: songID)
            return false
        }
    }

    /// Atomically replaces the editable cache only if it is still the document
    /// the editor opened. `nil` means the editor opened with no cache; it is not
    /// a wildcard.
    func replaceLyricsIfUnchanged(
        _ lines: [LyricLine],
        forSongID songID: String,
        expectedFingerprint: LyricsDocumentFingerprint?,
        force: Bool = true,
        preservingSelection: Bool = false,
        origin: LyricsCacheWriteOrigin = .automatic,
        previousVersion: LyricsPreviousVersionHandling = .remember,
        replacingEditedVersion editedVersion: [LyricLine]? = nil,
        userEdit: Bool = false
    ) -> Bool {
        guard lyricsMutationReservations[songID] == nil else { return false }
        if preservingSelection, let choices = lyricsVersionPreferences(forSongID: songID),
           choices.cleared || choices.selectedID != nil { return false }
        if preservingSelection, lyricsSourceCollection(forSongID: songID).selected != nil { return false }
        let currentFingerprint = cachedLyrics(forSongID: songID)
            .map(LyricsDocumentFingerprint.init(lines:))
        guard currentFingerprint == expectedFingerprint else { return false }
        return cacheLyrics(
            lines,
            forSongID: songID,
            force: force,
            origin: userEdit ? .user : origin,
            previousVersion: previousVersion,
            preservingSelection: preservingSelection,
            replacingEditedVersion: editedVersion
        )
    }

    // MARK: - 用户对歌词的决定（保存了哪一份、清空了、隐藏了哪几份）

    nonisolated private func userLyricsChoiceURL(songID: String) -> URL {
        lyricsDirectoryURL.appendingPathComponent(hashedFileName(for: songID, pathExtension: "choice.json"))
    }

    /// 读过的决定留在内存里（没有决定的歌也记一个 nil），每次加载歌词不用再读文件。
    private var userChoiceCache: [String: LyricsUserChoice?] = [:]

    /// 用户对这首歌歌词的明确决定，没有为 nil。
    func userLyricsChoice(forSongID songID: String) -> LyricsUserChoice? {
        if let cached = userChoiceCache[songID] { return cached }
        var choice: LyricsUserChoice?
        if let data = try? Data(contentsOf: userLyricsChoiceURL(songID: songID)),
           let decoded = try? decoder.decode(LyricsUserChoice.self, from: data),
           !decoded.isEmpty {
            choice = decoded
        }
        if userChoiceCache.count > 2_000 { userChoiceCache.removeAll(keepingCapacity: true) }
        userChoiceCache[songID] = .some(choice)
        return choice
    }

    @discardableResult
    func storeUserLyricsChoice(_ choice: LyricsUserChoice?, forSongID songID: String) -> Bool {
        let url = userLyricsChoiceURL(songID: songID)
        guard let choice, !choice.isEmpty else {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            userChoiceCache[songID] = .some(nil)
            return true
        }
        do {
            try encoder.encode(choice).write(to: url, options: .atomic)
            userChoiceCache[songID] = .some(choice)
            return true
        } catch {
            plog("⚠️ failed to store lyrics choice songID=\(songID.prefix(8)): \(error.localizedDescription)")
            userChoiceCache[songID] = nil
            return false
        }
    }

    /// 用户清空了这首歌的歌词，之后还没有对它做过新的明确动作。期间各处都显示没有歌词，
    /// 不自动在线取词、不从备用内嵌歌词恢复、不被后台补全和旁路复查填回。
    func hasUserClearedLyrics(forSongID songID: String) -> Bool {
        userLyricsChoice(forSongID: songID)?.isCleared == true || lyricsVersionPreferences(forSongID: songID)?.cleared == true
    }

    /// 用户清空了歌词（或者把版本删到一份不剩）。
    func markLyricsCleared(forSongID songID: String) {
        if var version = lyricsVersionPreferences(forSongID: songID) {
            version.cleared = true
            version.selectedID = nil
            version.selectedLines = []
            try? setLyricsVersionPreferences(version, forSongID: songID)
        }
        storeUserLyricsChoice(LyricsUserChoicePolicy.choice(afterUserClear: userLyricsChoice(forSongID: songID)), forSongID: songID)
        publishUserLyricsSyncIfNeeded(forSongID: songID)
        plog("📝 lyrics cleared by the listener songID=\(songID.prefix(8))")
    }

    /// 用户对这首歌做了明确的动作，但这次不经过 `cacheLyrics(origin: .user)`（比如点了「刮削数据」、「获取歌词」）：先解除清空。
    func liftUserLyricsClear(forSongID songID: String) {
        if var version = lyricsVersionPreferences(forSongID: songID), version.cleared {
            version.cleared = false
            try? setLyricsVersionPreferences(version, forSongID: songID)
        }
        guard var choice = userLyricsChoice(forSongID: songID), choice.isCleared else { return }
        choice.isCleared = false
        choice.updatedAt = Date()
        storeUserLyricsChoice(choice, forSongID: songID)
        publishUserLyricsSyncIfNeeded(forSongID: songID)
        plog("📝 lyrics clear lifted by the listener songID=\(songID.prefix(8))")
    }

    /// 缓存里还是用户保存的那一份：不读源的自动路径不该再去换它。
    func isUserPinned(forSongID songID: String) -> Bool {
        guard let choice = userLyricsChoice(forSongID: songID), choice.savedFingerprint != nil else { return false }
        let current = cachedLyrics(forSongID: songID).map { LyricsDocumentFingerprint(lines: $0).rawValue }
        return LyricsUserChoicePolicy.pins(choice, currentFingerprint: current)
    }

    /// 保存时写进源（歌词文件、服务器、音频文件）的那份：之后从源读回它不算「别处更新」。
    func noteSavedSourceDocument(_ lines: [LyricLine], forSongID songID: String) {
        guard !lines.isEmpty, var choice = userLyricsChoice(forSongID: songID),
              LyricsUserChoicePolicy.pins(
                choice,
                currentFingerprint: cachedLyrics(forSongID: songID).map { LyricsDocumentFingerprint(lines: $0).rawValue }
              ) else { return }
        choice.savedSourceFingerprint = Self.lyricsFingerprint(lines)
        storeUserLyricsChoice(choice, forSongID: songID)
        publishUserLyricsSyncIfNeeded(forSongID: songID)
    }

    /// 文件里的一份原文连同文件里的译文拼成的歌词，和读标签时选中它会得到的那份一样。
    nonisolated static func embeddedLyricsDocument(
        for variant: EmbeddedLyricsVariant,
        in alternatives: EmbeddedLyricsAlternatives
    ) -> [LyricLine]? {
        var single = alternatives
        single.variants = [variant]
        guard let metadata = FileMetadataReader.Metadata.embeddedLyrics(
            from: single,
            priority: .firstInFile
        ) else { return nil }
        let lines = FileMetadataReader.parsedEmbeddedLyrics(from: metadata)
        return lines?.isEmpty == false ? lines : nil
    }

    /// 和用户的决定比较时用的指纹：先按缓存读出来的样子规整一遍，两边口径一致。
    nonisolated static func lyricsFingerprint(_ lines: [LyricLine]) -> String {
        LyricsDocumentFingerprint(lines: normalizedCachedLyrics(lines)).rawValue
    }

    private func recordUserLyricsSave(forSongID songID: String, replacing previous: [LyricLine]?) {
        // 按读回来的那份记：缓存读出来时会规整一遍（双语配对、实体解码），指纹要和之后比的一致。
        guard let stored = cachedLyrics(forSongID: songID), !stored.isEmpty else { return }
        let fingerprint = LyricsDocumentFingerprint(lines: stored).rawValue
        let previousFingerprint = previous.flatMap { $0.isEmpty ? nil : Self.lyricsFingerprint($0) }
        storeUserLyricsChoice(
            LyricsUserChoicePolicy.choice(
                afterUserWriteOf: fingerprint,
                replacing: previousFingerprint == fingerprint ? nil : previousFingerprint,
                previous: userLyricsChoice(forSongID: songID)
            ),
            forSongID: songID
        )
        publishUserLyricsSyncIfNeeded(forSongID: songID)
    }

    private func admitsLyricsWrite(
        _ lines: [LyricLine],
        forSongID songID: String,
        force: Bool,
        origin: LyricsCacheWriteOrigin,
        preservingSelection: Bool
    ) -> Bool {
        guard origin != .user, let choice = userLyricsChoice(forSongID: songID) else { return true }
        if choice.isCleared {
            plog("📝 cacheLyrics keep user choice=cleared songID=\(songID.prefix(8)) lines=\(lines.count)")
            return false
        }
        let current: String? = choice.savedFingerprint == nil
            ? nil
            : cachedLyrics(forSongID: songID).map { LyricsDocumentFingerprint(lines: $0).rawValue }
        let incoming = Self.lyricsFingerprint(lines)
        let admitted = LyricsUserChoicePolicy.admitsWrite(
            origin: origin,
            force: force,
            preservingSelection: preservingSelection,
            choice: choice,
            currentFingerprint: current,
            incomingFingerprint: incoming
        )
        if !admitted {
            let reason = choice.hiddenFingerprints.contains(incoming) ? "hidden" : "saved"
            plog("📝 cacheLyrics keep user choice=\(reason) origin=\(origin.rawValue) songID=\(songID.prefix(8)) lines=\(lines.count)")
        } else if origin == .sourceDocument, LyricsUserChoicePolicy.pins(choice, currentFingerprint: current) {
            plog("📝 cacheLyrics source changed elsewhere; replacing the saved version songID=\(songID.prefix(8))")
        }
        return admitted
    }

    /// 这一份是不是用户在 Primuse 里隐藏的。
    func isHiddenLyricsVersion(_ lines: [LyricLine], forSongID songID: String) -> Bool {
        guard !lines.isEmpty,
              let hidden = userLyricsChoice(forSongID: songID)?.hiddenFingerprints,
              !hidden.isEmpty else { return false }
        return hidden.contains(Self.lyricsFingerprint(lines))
    }

    /// 候选里被用户隐藏的那几份。
    func hiddenCandidateIDs(forSongID songID: String) -> Set<String> {
        guard let hidden = userLyricsChoice(forSongID: songID)?.hiddenFingerprints, !hidden.isEmpty else {
            return []
        }
        let hiddenSet = Set(hidden)
        return Set(lyricsSourceCollection(forSongID: songID).candidates
            .filter { hiddenSet.contains(Self.lyricsFingerprint($0.lines)) }
            .map(\.id))
    }

    /// 音频文件里现在还记着的几份原文（备用内嵌歌词和读标签时记下的几份），规整后的指纹。
    /// 自动换上剩下的版本时，内嵌候选只认这里还有的。
    func embeddedDocumentFingerprints(forSongID songID: String) -> Set<String> {
        var result = Set<String>()
        if let fallback = embeddedFallbackLyrics(forSongID: songID) {
            result.insert(Self.lyricsFingerprint(fallback))
        }
        if let alternatives = embeddedLyricsAlternatives(forSongID: songID) {
            for variant in alternatives.variants {
                if let document = Self.embeddedLyricsDocument(for: variant, in: alternatives) {
                    result.insert(Self.lyricsFingerprint(document))
                }
            }
        }
        return result
    }

    /// 按字段改写音频文件成功后，记下的「文件里有几份原文」和备用内嵌歌词跟着改，只按写入器回报的实际结果：
    /// - 换掉了那一份：记录里内容完全相同的那份换成新内容，并记下正在用的是它；
    /// - 只写了默认字段、删光了原文：记录作废，下次读标签时重新记；
    /// - 删掉了一份：记录里内容完全相同的那份去掉。
    func updateEmbeddedLyricsRecords(
        forSongID songID: String,
        result: EmbeddedLyricsFieldEditor.Result,
        anchor: String?,
        text: String?
    ) {
        let fallbackURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "embedded.json")
        )
        func dropRecords() {
            storeEmbeddedLyricsAlternatives(nil, forSongID: songID)
            try? FileManager.default.removeItem(at: fallbackURL)
        }
        switch result {
        case .wroteDefaultField, .removedOriginals:
            dropRecords()
        case .replacedField:
            guard let text else { return dropRecords() }
            if var alternatives = embeddedLyricsAlternatives(forSongID: songID) {
                let matched = anchor.map { anchor in
                    alternatives.variants.indices.filter {
                        EmbeddedLyricsFieldEditor.sameLyrics(alternatives.variants[$0].text, anchor)
                    }
                } ?? []
                guard let first = matched.first else { return dropRecords() }
                for index in matched.dropFirst().reversed() { alternatives.variants.remove(at: index) }
                if let anchor, let index = alternatives.fields?.firstIndex(where: {
                    $0.role == .original && EmbeddedLyricsFieldEditor.sameLyrics($0.text, anchor)
                }) { alternatives.fields?[index].text = text }
                alternatives.variants[first].text = text
                let moved = alternatives.variants.remove(at: first)
                alternatives.variants.removeAll { EmbeddedLyricsFieldEditor.sameLyrics($0.text, text) }
                alternatives.variants.insert(moved, at: 0)
                alternatives.inUseText = text
                storeEmbeddedLyricsAlternatives(alternatives, forSongID: songID)
            }
            if embeddedFallbackLyrics(forSongID: songID) != nil {
                let lines = LyricsDocumentSource.embedded.stamped(LyricsContentParser.parseText(text))
                if lines.isEmpty {
                    try? FileManager.default.removeItem(at: fallbackURL)
                } else {
                    storeEmbeddedFallbackLyrics(lines, forSongID: songID)
                }
            }
        case .removedField:
            if var alternatives = embeddedLyricsAlternatives(forSongID: songID) {
                guard let anchor else { return dropRecords() }
                let before = alternatives.variants.count
                alternatives.variants.removeAll { EmbeddedLyricsFieldEditor.sameLyrics($0.text, anchor) }
                if alternatives.variants.count == before { return dropRecords() }
                if let index = alternatives.fields?.firstIndex(where: {
                    $0.role == .original && EmbeddedLyricsFieldEditor.sameLyrics($0.text, anchor)
                }) { alternatives.fields?.remove(at: index) }
                if let inUse = alternatives.inUseText, EmbeddedLyricsFieldEditor.sameLyrics(inUse, anchor) {
                    alternatives.inUseText = nil
                }
                storeEmbeddedLyricsAlternatives(alternatives, forSongID: songID)
            } else {
                // 文件里只有一份原文、删掉的就是它。
                try? FileManager.default.removeItem(at: fallbackURL)
            }
        }
    }

    /// Reserves a song's cache mutation across an external compare/write/read
    /// transaction. Every ordinary cache writer is rejected until the holder
    /// commits or cancels, so a stale editor cannot discover a cache race only
    /// after it has already changed the source document.
    func beginLyricsMutation(
        forSongID songID: String,
        expectedFingerprint: LyricsDocumentFingerprint?
    ) -> UUID? {
        guard lyricsMutationReservations[songID] == nil else { return nil }
        let currentFingerprint = cachedLyrics(forSongID: songID)
            .map(LyricsDocumentFingerprint.init(lines:))
        guard currentFingerprint == expectedFingerprint else { return nil }
        let token = UUID()
        lyricsMutationReservations[songID] = token
        return token
    }

    func commitLyricsMutation(
        _ lines: [LyricLine],
        forSongID songID: String,
        token: UUID,
        origin: LyricsCacheWriteOrigin = .automatic,
        previousVersion: LyricsPreviousVersionHandling = .remember,
        replacingEditedVersion editedVersion: [LyricLine]? = nil
    ) -> Bool {
        guard lyricsMutationReservations[songID] == token else { return false }
        lyricsMutationReservations[songID] = nil
        return cacheLyrics(
            lines,
            forSongID: songID,
            force: true,
            origin: origin,
            previousVersion: previousVersion,
            replacingEditedVersion: editedVersion
        )
    }

    /// 用户清空歌词的事务收尾：删缓存，并记下「用户清空了」，之后自动路径不能再把歌词填回来。
    func commitLyricsRemoval(forSongID songID: String, token: UUID) -> Bool {
        guard lyricsMutationReservations[songID] == token else { return false }
        lyricsMutationReservations[songID] = nil
        guard invalidateLyricsCache(forSongID: songID) else { return false }
        markLyricsCleared(forSongID: songID)
        return true
    }

    func cancelLyricsMutation(forSongID songID: String, token: UUID) {
        guard lyricsMutationReservations[songID] == token else { return }
        lyricsMutationReservations[songID] = nil
    }

    /// 通知 MusicLibrary 把这首歌的 lyricsText 同步到库里, 让 FTS5 全文
    /// 歌词搜索覆盖新写入的歌。LyricsTextBackfillService 是一次性的, 之后
    /// 的歌只能靠这条路。lines flatten 成纯文本 + 拼接, 单首歌词大小 1-2KB
    /// 量级, post 一次 notification 成本可忽略。
    nonisolated static func postLyricsCached(songID: String, lines: [LyricLine]) {
        let text = LyricVoiceTimelinePolicy.flattenedLines(lines)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !text.isEmpty else { return }
        let userInfo = ["songID": songID, "lyricsText": text]
        // The library observes this on the main queue. Posted from a loader
        // thread, NotificationCenter would block that thread until the main
        // thread got round to the observer — for seconds while it is busy.
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .primuseLyricsDidCache, object: nil, userInfo: userInfo)
            }
            return
        }
        NotificationCenter.default.post(name: .primuseLyricsDidCache, object: nil, userInfo: userInfo)
    }

    /// A verified source read can retire automatic snapshots of a field replaced on another device.
    func reconcileEmbeddedSource(_ lines: [LyricLine], alternatives: EmbeddedLyricsAlternatives?,
                                 forSongID id: String, expected: LyricsDocumentFingerprint) {
        guard lyricsMutationReservations[id] == nil, let cached = cachedLyrics(forSongID: id),
              LyricsDocumentFingerprint(lines: cached) == expected,
              LyricsDocumentSource.of(cached)?.kind == .embedded,
              cached.first?.documentIsLocalOverride != true,
              LyricsDocumentSource.of(lines)?.kind == .embedded, !lines.isEmpty,
              !hasUserClearedLyrics(forSongID: id), !isHiddenLyricsVersion(lines, forSongID: id) else { return }
        let collection = lyricsSourceCollection(forSongID: id)
        guard collection.selected == nil else { return }
        let preferences = lyricsVersionPreferences(forSongID: id)
        if let preferences, !preferences.permits(lines) { return }
        let originals = [lines] + (alternatives.map { record in
            record.variants.compactMap { Self.embeddedLyricsDocument(for: $0, in: record) }
        } ?? [])
        func stillInFile(_ candidate: [LyricLine]) -> Bool {
            originals.contains { EmbeddedLyricsPrecedencePolicy.sameDocument($0, candidate) }
        }
        let matching = originals.first { EmbeddedLyricsPrecedencePolicy.sameDocument($0, cached) }
        func hasLocalTranslation(_ line: LyricLine) -> Bool {
            line.allManualTranslations.contains { $0.source == .localEditor }
                || line.background?.contains(where: hasLocalTranslation) == true
        }
        if let matching, alternatives?.fields != nil,
           Self.lyricsFingerprint(matching) != expected.rawValue, !cached.contains(where: hasLocalTranslation) {
            if var selection = preferences, let idInFile = selection.selectedID {
                guard (idInFile.hasPrefix("embedded:") || idInFile.hasPrefix("embedded-snapshot:")),
                      selection.edits[idInFile] == nil else { return }
                selection.selectedLines = matching
                try? chooseLyricsVersion(selection, lines: matching, forSongID: id)
            } else if !isUserPinned(forSongID: id) {
                _ = replaceLyricsIfUnchanged(matching, forSongID: id, expectedFingerprint: expected,
                                             preservingSelection: true, origin: .sourceDocument)
            }
        } else if let preferences, let selected = preferences.selectedID {
            // A physical field ID includes its bytes. Follow its sole successor after an external replacement.
            guard selected.hasPrefix("embedded:"), preferences.edits[selected] == nil,
                  alternatives?.offersChoice != true, !stillInFile(cached),
                  let merged = LyricManualTranslationPolicy.preservingStoredTranslations(from: cached, in: lines),
                  admitsLyricsWrite(merged, forSongID: id, force: true, origin: .sourceDocument,
                                    preservingSelection: true) else { return }
            var automatic = preferences
            automatic.selectedID = nil
            automatic.selectedLines = []
            do {
                try setLyricsVersionPreferences(automatic, forSongID: id)
                guard cacheLyrics(merged, forSongID: id, force: true, origin: .sourceDocument, preservingSelection: true) else {
                    try setLyricsVersionPreferences(preferences, forSongID: id)
                    return
                }
            } catch { return }
        } else if !stillInFile(cached) {
            guard let merged = LyricManualTranslationPolicy.preservingStoredTranslations(from: cached, in: lines),
                  replaceLyricsIfUnchanged(merged, forSongID: id, expectedFingerprint: expected,
                                           preservingSelection: true, origin: .sourceDocument) else { return }
        }
        if let fallback = embeddedFallbackLyrics(forSongID: id) {
            let refreshed = originals.first { EmbeddedLyricsPrecedencePolicy.sameDocument($0, fallback) } ?? lines
            if Self.lyricsFingerprint(refreshed) != Self.lyricsFingerprint(fallback) {
                storeEmbeddedFallbackLyrics(refreshed, forSongID: id)
            }
        }
        if embeddedLyricsAlternatives(forSongID: id) != alternatives {
            storeEmbeddedLyricsAlternatives(alternatives, forSongID: id)
        }
        let previousSources = lyricsSourceCollection(forSongID: id)
        var sources = previousSources
        for candidate in previousSources.candidates where candidate.source?.kind == .embedded
            && candidate.lines.first?.documentIsLocalOverride != true && !sources.isKept(candidate.id)
            && candidate.id != sources.selectedID && !stillInFile(candidate.lines) {
            sources.remove(id: candidate.id)
        }
        if sources != previousSources {
            _ = storeLyricsSourceCollection(sources, forSongID: id)
        }
    }

    /// 音频文件里内嵌的歌词。歌旁边有歌词文件时它不进歌词缓存(播放先读缓存, 进去就会
    /// 盖住那份文件), 单独放在这里; 歌词文件不在了才拿出来用。
    func storeEmbeddedFallbackLyrics(_ lines: [LyricLine], forSongID songID: String) {
        guard !lines.isEmpty, !LossyDecodedLyricsRepair.isDamaged(lines),
              let data = try? encoder.encode(lines) else { return }
        let fileURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "embedded.json")
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 保留物理字段及其顺序，供离线列出和按偏好重选。
    func storeEmbeddedLyricsAlternatives(_ alternatives: EmbeddedLyricsAlternatives?, forSongID songID: String) {
        let fileURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "embedded-variants.json")
        )
        guard let alternatives, alternatives.hasSourceFields,
              let data = try? encoder.encode(alternatives) else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        try? data.write(to: fileURL, options: .atomic)
    }

    func embeddedLyricsAlternatives(forSongID songID: String) -> EmbeddedLyricsAlternatives? {
        let fileURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "embedded-variants.json")
        )
        guard let data = try? Data(contentsOf: fileURL),
              let alternatives = try? decoder.decode(EmbeddedLyricsAlternatives.self, from: data),
              alternatives.hasSourceFields else { return nil }
        return alternatives
    }

    func embeddedFallbackLyrics(forSongID songID: String) -> [LyricLine]? {
        let fileURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "embedded.json")
        )
        guard let data = try? Data(contentsOf: fileURL),
              let lines = try? decoder.decode([LyricLine].self, from: data),
              !lines.isEmpty else { return nil }
        guard !LossyDecodedLyricsRepair.isDamaged(lines) else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        // 这份备用只存读标签时的内嵌歌词;早先存下的没有来源记号,读出来补上(#357)。
        let stamped = LyricsDocumentSource.embedded.stamped(Self.normalizedCachedLyrics(lines))
        return lyricsVersionPreferences(forSongID: songID)?.permits(stamped) == false ? nil : stamped
    }

    /// 缓存命中后回源核对过歌词文件时, 歌上记的歌词引用是什么。引用没变(扫描没发现
    /// 歌旁边的歌词文件有变化)就不必再列一次目录。
    func sourceRecheckReference(forSongID songID: String) -> String? {
        let fileURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "recheck")
        )
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let record = String(decoding: data, as: UTF8.self)
        // 1.11.3(100) 只核对过没有时间轴的缓存, 还会在换掉之前就记下; 那时的记录不算数。
        guard record.hasPrefix(Self.sourceRecheckRecordVersion) else { return nil }
        return String(record.dropFirst(Self.sourceRecheckRecordVersion.count))
    }

    func recordSourceRecheck(reference: String, forSongID songID: String) {
        let fileURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: songID, pathExtension: "recheck")
        )
        try? Data((Self.sourceRecheckRecordVersion + reference).utf8).write(to: fileURL, options: .atomic)
    }

    private static let sourceRecheckRecordVersion = "2\u{1F}"

    /// Read cached lyrics by song ID.
    func cachedLyrics(forSongID songID: String) -> [LyricLine]? {
        if let choices = lyricsVersionPreferences(forSongID: songID) {
            if choices.cleared { return nil }
            if choices.selectedID != nil, !choices.selectedLines.isEmpty { return choices.selectedLines }
        }
        let fileName = hashedFileName(for: songID, pathExtension: "json")
        let fileURL = lyricsDirectory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        guard let lines = try? decoder.decode([LyricLine].self, from: data) else { return nil }
        // 旧版本把有声书整章音频的开头当成歌词存了进来(#304),认出来就丢掉。
        if let first = lines.first(where: { !$0.text.isEmpty }),
           MediaFileSignature.matchesDecodedText(first.text) {
            plog("MetadataAssetStore: dropped lyrics cache decoded from audio bytes for song '\(songID.prefix(8))'")
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        // 旧版本照收了服务端按 UTF-8 解坏的 GBK / Big5 歌词, 丢掉后下次加载会重新取、能还原就还原。
        if LossyDecodedLyricsRepair.isDamaged(lines) {
            plog("MetadataAssetStore: dropped lossily decoded lyrics cache for song '\(songID.prefix(8))'")
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        let normalized = Self.normalizedCachedLyrics(lines)
        return lyricsVersionPreferences(forSongID: songID)?.permits(normalized) == false ? nil : normalized
    }

    func lyricsVersionPreferences(forSongID id: String) -> LyricsVersionPreferences? {
        if let cached = loadedLyricsPreferences[id] { return cached }
        if lyricsPreferenceNames == nil {
            lyricsPreferenceNames = Set((try? FileManager.default.contentsOfDirectory(atPath: lyricsPreferencesDirectory.path)) ?? [])
        }
        guard lyricsPreferenceNames?.isEmpty == false else { return nil }
        let name = hashedFileName(for: id, pathExtension: "json")
        guard lyricsPreferenceNames?.contains(name) == true,
              let data = try? Data(contentsOf: lyricsPreferencesDirectory.appendingPathComponent(name)),
              let preferences = try? decoder.decode(LyricsVersionPreferences.self, from: data) else { return nil }
        loadedLyricsPreferences[id] = preferences
        return preferences
    }

    func setLyricsVersionPreferences(_ choices: LyricsVersionPreferences, forSongID id: String) throws {
        _ = lyricsVersionPreferences(forSongID: id)
        let name = hashedFileName(for: id, pathExtension: "json")
        try FileManager.default.createDirectory(at: lyricsPreferencesDirectory, withIntermediateDirectories: true)
        try encoder.encode(choices).write(to: lyricsPreferencesDirectory.appendingPathComponent(name), options: .atomic)
        loadedLyricsPreferences[id] = choices
        lyricsPreferenceNames?.insert(name)
    }

    func chooseLyricsVersion(_ choices: LyricsVersionPreferences, lines: [LyricLine],
                             candidateID: String? = nil, forSongID id: String) throws {
        guard lyricsMutationReservations[id] == nil else { throw CocoaError(.fileLocking) }
        let previous = lyricsVersionPreferences(forSongID: id) ?? .init()
        try setLyricsVersionPreferences(choices, forSongID: id)
        let saved = candidateID.map { selectLyricsCandidate($0, forSongID: id) }
            ?? cacheLyrics(lines, forSongID: id, force: true, origin: .user, preservingSelection: true)
        guard saved else {
            try setLyricsVersionPreferences(previous, forSongID: id)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Older caches may have merged a translation or normalized a voice group. Retire the
    /// copies of the removed source document without discarding another source's version.
    func discardLyricsVersionCopies(_ lines: [LyricLine], forSongID id: String) throws -> Set<String> {
        guard !lines.isEmpty else { return [] }
        let kind = LyricsDocumentSource.of(lines)
        var keys = Set([LyricsVersionPreferences.documentKey(lines)])
        var sources = lyricsSourceCollection(forSongID: id)
        sources.forget { candidate in
            guard candidate.source == kind,
                  candidate.lines.first?.documentIsLocalOverride == lines.first?.documentIsLocalOverride,
                  EmbeddedLyricsPrecedencePolicy.sameDocument(candidate.lines, lines) else { return false }
            keys.insert(LyricsVersionPreferences.documentKey(candidate.lines))
            return true
        }
        guard storeLyricsSourceCollection(sources, forSongID: id) else { throw CocoaError(.fileWriteUnknown) }
        if kind?.kind == .embedded {
            if let fallback = embeddedFallbackLyrics(forSongID: id),
               EmbeddedLyricsPrecedencePolicy.sameDocument(lines, fallback) {
                keys.insert(LyricsVersionPreferences.documentKey(fallback))
                let url = lyricsDirectory.appendingPathComponent(hashedFileName(for: id, pathExtension: "embedded.json"))
                try FileManager.default.removeItem(at: url)
            }
            if var alternatives = embeddedLyricsAlternatives(forSongID: id) {
                func matches(_ text: String) -> Bool {
                    EmbeddedLyricsPrecedencePolicy.sameDocument(LyricsContentParser.parseText(text), lines)
                }
                alternatives.variants.removeAll { matches($0.text) }
                alternatives.fields?.removeAll { matches($0.text) }
                if alternatives.translatedLyricsText.map(matches) == true { alternatives.translatedLyricsText = nil }
                alternatives.languageTaggedLyrics = alternatives.languageTaggedLyrics.filter { !matches($0.value) }
                alternatives.languageTaggedTranslations = alternatives.languageTaggedTranslations.filter { !matches($0.value) }
                storeEmbeddedLyricsAlternatives(alternatives, forSongID: id)
            }
        }
        return keys
    }

    nonisolated static func normalizedCachedLyrics(_ lines: [LyricLine]) -> [LyricLine] {
        LyricVoiceTimelinePolicy.separatingLegacyOverlapGroups(
            in: LyricBilingualPairingPolicy.normalizingCachedLines(
                lines.map { LyricTextEntityPolicy.decoded($0) }
            )
        )
    }

    func lyricsSourceCollection(forSongID songID: String) -> LyricsSourceCollection {
        let url = lyricsDirectory.appendingPathComponent(hashedFileName(for: songID, pathExtension: "sources.json"))
        guard let data = try? Data(contentsOf: url),
              let sources = try? decoder.decode(LyricsSourceCollection.self, from: data) else {
            return LyricsSourceCollection()
        }
        return sources
    }

    func storeLyricsSourceCollection(_ sources: LyricsSourceCollection, forSongID songID: String) -> Bool {
        let url = lyricsDirectory.appendingPathComponent(hashedFileName(for: songID, pathExtension: "sources.json"))
        do {
            try encoder.encode(sources).write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    @discardableResult
    func rememberLyricsCandidate(_ lines: [LyricLine], forSongID songID: String) -> LyricsSourceCollection.Candidate? {
        rememberLyricsCandidate(lines, forSongID: songID, keepingVersion: false)
    }

    func rememberLyricsCandidate(_ lines: [LyricLine], forSongID songID: String,
                                 keepingVersion: Bool) -> LyricsSourceCollection.Candidate? {
        guard keepingVersion || lyricsVersionPreferences(forSongID: songID)?.permits(lines) != false else { return nil }
        var sources = lyricsSourceCollection(forSongID: songID)
        guard let candidate = sources.remember(lines) else { return nil }
        if keepingVersion { sources.keep(id: candidate.id) }
        guard storeLyricsSourceCollection(sources, forSongID: songID) else { return nil }
        return candidate
    }

    /// 来源页「删除此版本」：从 App 记着的候选里去掉这一份。
    @discardableResult
    func removeLyricsCandidate(_ id: String, forSongID songID: String) -> LyricsSourceCollection.Candidate? {
        guard lyricsMutationReservations[songID] == nil else { return nil }
        var sources = lyricsSourceCollection(forSongID: songID)
        guard let removed = sources.remove(id: id),
              storeLyricsSourceCollection(sources, forSongID: songID) else { return nil }
        return removed
    }

    /// 从候选里去掉内容和这份相同的（规整后比）。删掉一个歌词文件之后用，免得它又被列回来。
    func forgetLyricsVersion(_ lines: [LyricLine], forSongID songID: String) {
        var sources = lyricsSourceCollection(forSongID: songID)
        if sources.forget(lines, normalize: Self.normalizedCachedLyrics) > 0 {
            _ = storeLyricsSourceCollection(sources, forSongID: songID)
        }
    }

    /// 文件里删不掉的一份，用户选了在 Primuse 里隐藏：记进隐藏的版本，候选里也去掉。
    /// 之后自动路径不会再把它写回缓存，来源页也不再列出它；用户选用同样内容的一份时自动取消隐藏。
    func hideLyricsVersion(_ lines: [LyricLine], forSongID songID: String) {
        guard !lines.isEmpty else { return }
        let fingerprint = Self.lyricsFingerprint(lines)
        storeUserLyricsChoice(
            LyricsUserChoicePolicy.choice(hiding: fingerprint, previous: userLyricsChoice(forSongID: songID)),
            forSongID: songID
        )
        forgetLyricsVersion(lines, forSongID: songID)
        plog("📝 lyrics version hidden by the listener songID=\(songID.prefix(8)) fp=\(fingerprint.prefix(8))")
    }

    func selectLyricsCandidate(_ id: String, forSongID songID: String) -> Bool {
        guard lyricsMutationReservations[songID] == nil else { return false }
        var sources = lyricsSourceCollection(forSongID: songID)
        guard let candidate = sources.candidates.first(where: { $0.id == id }) else { return false }
        sources.selectedID = candidate.id
        let previous = cachedLyrics(forSongID: songID)
        if let previous { sources.remember(previous) }
        let cacheURL = lyricsDirectory.appendingPathComponent(hashedFileName(for: songID, pathExtension: "json"))
        let previousData = try? Data(contentsOf: cacheURL)
        do { try encoder.encode(candidate.lines).write(to: cacheURL, options: .atomic) }
        catch { return false }
        guard storeLyricsSourceCollection(sources, forSongID: songID) else {
            if let previousData { try? previousData.write(to: cacheURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: cacheURL) }
            return false
        }
        // 用户在来源页选用了这一份：解除清空，记成用户选定的版本。
        recordUserLyricsSave(forSongID: songID, replacing: previous)
        Self.postLyricsCached(songID: songID, lines: candidate.lines)
        return true
    }

    /// Preserve lyrics written while MusicKit exposed a catalog-derived song
    /// ID under the canonical Apple Music user-library ID. The alias is kept
    /// for backwards compatibility; the canonical copy becomes the source of
    /// truth after the next launch.
    @discardableResult
    func preserveLyricsAlias(fromSongID aliasSongID: String, toSongID canonicalSongID: String) -> Bool {
        guard aliasSongID != canonicalSongID else { return false }
        guard lyricsMutationReservations[aliasSongID] == nil,
              lyricsMutationReservations[canonicalSongID] == nil else { return false }
        let aliasURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: aliasSongID, pathExtension: "json")
        )
        guard let aliasData = try? Data(contentsOf: aliasURL),
              let aliasLines = try? decoder.decode([LyricLine].self, from: aliasData),
              !aliasLines.isEmpty else { return false }

        let canonicalURL = lyricsDirectory.appendingPathComponent(
            hashedFileName(for: canonicalSongID, pathExtension: "json")
        )
        var linesToWrite = aliasLines
        if let canonicalData = try? Data(contentsOf: canonicalURL),
           let canonicalLines = try? decoder.decode([LyricLine].self, from: canonicalData),
           !canonicalLines.isEmpty {
            guard canonicalLines.first?.documentIsLocalOverride != true else { return false }
            let aliasIsWordLevel = aliasLines.contains(where: \.containsWordLevelContent)
            let canonicalIsWordLevel = canonicalLines.contains(where: \.containsWordLevelContent)
            guard aliasIsWordLevel && !canonicalIsWordLevel else { return false }
            guard let reconciled = LyricManualTranslationPolicy.preservingStoredTranslations(
                from: canonicalLines,
                in: aliasLines
            ) else { return false }
            linesToWrite = reconciled
        }

        do {
            let data = try encoder.encode(linesToWrite)
            try data.write(to: canonicalURL, options: .atomic)
            Self.postLyricsCached(songID: canonicalSongID, lines: linesToWrite)
            plog("📝 preserved Apple Music lyrics alias \(aliasSongID.prefix(8)) → \(canonicalSongID.prefix(8))")
            return true
        } catch {
            plog("⚠️failed to preserve Apple Music lyrics alias: \(error.localizedDescription)")
            return false
        }
    }

    /// Synchronous lyrics lookup for local search. Only reads Primuse's local
    /// JSON lyric cache; it deliberately avoids network/source reads while the
    /// user is typing.
    nonisolated func cachedLyricsForSearch(songID: String, lyricsFileName: String?) -> [LyricLine]? {
        for url in lyricsSearchCandidateURLs(songID: songID, lyricsFileName: lyricsFileName) {
            guard let data = try? Data(contentsOf: url),
                  let lines = try? JSONDecoder().decode([LyricLine].self, from: data),
                  !LossyDecodedLyricsRepair.isDamaged(lines) else { continue }
            return LyricVoiceTimelinePolicy.separatingLegacyOverlapGroups(
                in: lines.map { LyricTextEntityPolicy.decoded($0) }
            )
        }
        return nil
    }

    nonisolated func lyricsSearchFileNames() -> Set<String>? {
        (try? FileManager.default.contentsOfDirectory(atPath: lyricsDirectoryURL.path))
            .map { Set($0.filter { $0.hasSuffix(".json") }) }
    }

    /// A cheap, persistent signature for the local lyrics file. The search
    /// index compares this before decoding/transliterating a lyric, so normal
    /// launches only stat cached files and never rebuild unchanged pinyin.
    nonisolated func cachedLyricsSearchSignature(
        songID: String, lyricsFileName: String?, availableFileNames: Set<String>? = nil
    ) -> String? {
        for url in lyricsSearchCandidateURLs(songID: songID, lyricsFileName: lyricsFileName,
                                             availableFileNames: availableFileNames) {
            guard let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey
            ]), values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            let modified = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            return "\(url.lastPathComponent)|\(size)|\(modified)"
        }
        return nil
    }

    nonisolated private func lyricsSearchCandidateURLs(
        songID: String, lyricsFileName: String?, availableFileNames: Set<String>? = nil
    ) -> [URL] {
        guard availableFileNames?.isEmpty != true else { return [] }
        var candidates: [String] = []
        if let lyricsFileName,
           !lyricsFileName.isEmpty,
           isLegacyLocalRef(lyricsFileName),
           lyricsFileName.hasSuffix(".json") {
            candidates.append(lyricsFileName)
        }
        let expected = expectedLyricsFileName(for: songID)
        if candidates.last != expected { candidates.append(expected) }
        return candidates.compactMap { name in
            guard availableFileNames?.contains(name) != false else { return nil }
            return lyricsDirectoryURL.appendingPathComponent(name)
        }
    }

    /// Remove cached cover art for a specific song (e.g., after scraping updates it).
    /// 只删 ref 文件;content/ 里的物理 jpeg 留给 GC 处理(可能还被其他歌
    /// 引用)。
    func invalidateCoverCache(forSongID songID: String) {
        let fileName = hashedFileName(for: songID, pathExtension: "jpg")
        try? FileManager.default.removeItem(at: artworkDirectory.appendingPathComponent(fileName))
    }

    /// Remove cached lyrics for a specific song.
    @discardableResult
    func invalidateLyricsCache(forSongID songID: String) -> Bool {
        guard lyricsMutationReservations[songID] == nil else { return false }
        guard storeLyricsSourceCollection(LyricsSourceCollection(), forSongID: songID) else { return false }
        clearSourceLyricsAbsence(songID: songID)
        if var choice = userLyricsChoice(forSongID: songID), choice.savedFingerprint != nil || choice.isCleared {
            // 缓存没了，「保存的就是这一份」不再算数。这里的调用方都是用户对这首歌的动作
            // （导入了歌词文件、删歌、清空歌词的事务里先删后记），清空标记一并解除，清空时由调用方重新记上。
            choice.savedFingerprint = nil
            choice.isCleared = false
            storeUserLyricsChoice(choice, forSongID: songID)
        }
        let fileName = hashedFileName(for: songID, pathExtension: "json")
        let fileURL = lyricsDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return true }
        do {
            try FileManager.default.removeItem(at: fileURL)
            return true
        } catch {
            return false
        }
    }

    /// Compare-and-delete counterpart used by the editor. This prevents a
    /// stale window from removing lyrics saved by a newer window.
    /// - Parameter marksCleared: 这是用户清空歌词：删掉之后记下「用户清空了」。
    func invalidateLyricsCacheIfUnchanged(
        forSongID songID: String,
        expectedFingerprint: LyricsDocumentFingerprint?,
        marksCleared: Bool = false
    ) -> Bool {
        let currentFingerprint = cachedLyrics(forSongID: songID)
            .map(LyricsDocumentFingerprint.init(lines:))
        guard currentFingerprint == expectedFingerprint else { return false }
        guard invalidateLyricsCache(forSongID: songID) else { return false }
        if marksCleared { markLyricsCleared(forSongID: songID) }
        return true
    }

    /// Shared legacy directories cannot be dropped with a source's cache tree.
    /// Inventory real files once instead of issuing four failed deletes per
    /// uncached song, and release the actor between bounded cleanup batches.
    func invalidateCaches(
        forSongIDs songIDs: [String], lastWrittenBefore cleanupStartedAt: Date = Date(),
        preservingCoverNames: Set<String> = [], preservingLyricsNames: Set<String> = []
    ) async {
        guard !songIDs.isEmpty else { return }
        var pacer = CacheCleanupPacer()
        let fm = FileManager.default
        do {
            try await pacer.checkpoint()
            var artworkNames = Set((try? fm.contentsOfDirectory(atPath: artworkDirectory.path)) ?? [])
                .filter { $0.hasSuffix(".jpg") }
            var lyricsNames = Set((try? fm.contentsOfDirectory(atPath: lyricsDirectory.path)) ?? [])
                .filter { $0.hasSuffix(".json") || $0.hasSuffix(".recheck") }
            for songID in songIDs {
                guard !artworkNames.isEmpty || !lyricsNames.isEmpty else { return }
                try await pacer.checkpoint()
                userChoiceCache[songID] = nil
                autoreleasepool {
                    let base = hashedBaseName(for: songID)
                    let cover = base + ".jpg"
                    if artworkNames.remove(cover) != nil, !preservingCoverNames.contains(cover) {
                        removeCacheAsset(artworkDirectory.appendingPathComponent(cover, isDirectory: false),
                                         lastWrittenBefore: cleanupStartedAt)
                    }
                    for suffix in [".json", ".sources.json", ".embedded.json", ".embedded-variants.json",
                                   ".choice.json", ".recheck"] {
                        let name = base + suffix
                        guard lyricsNames.remove(name) != nil, !preservingLyricsNames.contains(name) else { continue }
                        if (suffix == ".json" || suffix == ".sources.json"), lyricsMutationReservations[songID] != nil { continue }
                        removeCacheAsset(lyricsDirectory.appendingPathComponent(name, isDirectory: false),
                                         lastWrittenBefore: cleanupStartedAt)
                    }
                }
            }
        } catch is CancellationError { return }
        catch { plog("Metadata cache cleanup deferred: \(error.localizedDescription)") }
    }

    /// Song IDs change when a connection is added again. Remove their aliases
    /// and local metadata references, but keep artwork shared by surviving rows.
    func invalidateRemovedSongCaches(
        songs: [Song], songIDs: Set<String>, retainingSongs: [Song], lastWrittenBefore cutoff: Date
    ) async {
        var pacer = CacheCleanupPacer()
        do {
            try await pacer.checkpoint()
            let fm = FileManager.default
            let hasCovers = ((try? fm.contentsOfDirectory(atPath: artworkDirectory.path)) ?? []).contains { $0.hasSuffix(".jpg") }
            let hasLyrics = ((try? fm.contentsOfDirectory(atPath: lyricsDirectory.path)) ?? []).contains {
                $0.hasSuffix(".json") || $0.hasSuffix(".recheck")
            }
            guard hasCovers || hasLyrics else { return }
            var retainedIDs = Set<String>()
            var protectedCovers = Set<String>()
            var protectedLyrics = Set<String>()
            for song in retainingSongs {
                try await pacer.checkpoint()
                retainedIDs.insert(song.id)
                let base = hashedBaseName(for: song.id)
                protectedCovers.insert(base + ".jpg")
                protectedLyrics.insert(base + ".json")
                if let name = Self.localAssetName(song.coverArtFileName, extension: "jpg") {
                    protectedCovers.insert(name)
                }
                if let name = Self.localAssetName(song.lyricsFileName, extension: "json") {
                    protectedLyrics.insert(name)
                }
            }
            await invalidateCaches(forSongIDs: Array(songIDs.subtracting(retainedIDs)), lastWrittenBefore: cutoff,
                                   preservingCoverNames: protectedCovers, preservingLyricsNames: protectedLyrics)
            var coverNames = Set<String>()
            var lyricOwners: [String: Set<String>] = [:]
            var sourceReferences: [String: Set<String>] = [:]
            for song in songs where !retainedIDs.contains(song.id) {
                try await pacer.checkpoint()
                if let name = Self.localAssetName(song.coverArtFileName, extension: "jpg"),
                   StoredArtworkOrigin.resolve(name) != .selected {
                    coverNames.insert(name)
                }
                if hasCovers, let reference = song.coverArtFileName,
                   sourceReferences[song.sourceID, default: []].insert(reference).inserted {
                    for pixels in [480, 1536] {
                        if let key = SourceArtworkPolicy.cacheID(sourceID: song.sourceID,
                                                                reference: reference,
                                                                maximumPixels: pixels) {
                            coverNames.insert(expectedCoverFileName(for: key))
                        }
                    }
                }
                if let name = Self.localAssetName(song.lyricsFileName, extension: "json") {
                    lyricOwners[name, default: []].insert(song.id)
                }
            }
            for name in coverNames.subtracting(protectedCovers) {
                try await pacer.checkpoint()
                removeCacheAsset(artworkDirectory.appendingPathComponent(name), lastWrittenBefore: cutoff)
            }
            for (name, owners) in lyricOwners where !protectedLyrics.contains(name) {
                try await pacer.checkpoint()
                guard owners.allSatisfy({ lyricsMutationReservations[$0] == nil }) else { continue }
                removeCacheAsset(lyricsDirectory.appendingPathComponent(name), lastWrittenBefore: cutoff)
            }
        } catch is CancellationError { return }
        catch { plog("Removed metadata cleanup deferred: \(error.localizedDescription)") }
    }

    /// Source receipts cover remote images which have no library song row.
    /// Album/artist identity caches and custom uploads remain reusable.
    func invalidateSourceArtworkCaches(
        forSourceIDs sourceIDs: Set<String>, retainingSongs: [Song] = [], lastWrittenBefore cutoff: Date
    ) async {
        guard !sourceIDs.isEmpty else { return }
        let fm = FileManager.default
        var pacer = CacheCleanupPacer()
        do {
            try await pacer.checkpoint()
            let receipts = (try? fm.contentsOfDirectory(at: artworkDirectory.appendingPathComponent("receipts"),
                                                       includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            var protectedCovers = Set<String>()
            if !receipts.isEmpty {
                for song in retainingSongs {
                    try await pacer.checkpoint()
                    if let name = Self.localAssetName(song.coverArtFileName, extension: "jpg") {
                        protectedCovers.insert(name)
                    }
                }
            }
            for url in receipts where url.pathExtension == "json" {
                try await pacer.checkpoint()
                guard let modified = Self.modificationDate(of: url),
                      modified.timeIntervalSinceReferenceDate <= cutoff.timeIntervalSinceReferenceDate,
                      let data = try? Data(contentsOf: url),
                      let mirror = try? decoder.decode(ArtworkMirror.self, from: data),
                      let sourceID = mirror.sourceID, sourceIDs.contains(sourceID) else { continue }
                // Older receipts were written only for the song alias.
                let names = [expectedCoverFileName(for: mirror.cacheID), url.deletingPathExtension().lastPathComponent]
                for name in names where !protectedCovers.contains(name) {
                    removeCacheAsset(artworkDirectory.appendingPathComponent(name), lastWrittenBefore: cutoff)
                }
                removeCacheAsset(url, lastWrittenBefore: cutoff)
            }
            try await collectUnreferencedArtwork(lastWrittenBefore: cutoff, pacer: &pacer)
        } catch is CancellationError { return }
        catch { plog("Source artwork cleanup deferred: \(error.localizedDescription)") }
    }

    private static func localAssetName(_ reference: String?, extension pathExtension: String) -> String? {
        guard let reference, !reference.contains("/"), !reference.contains("\\"),
              (reference as NSString).pathExtension == pathExtension else { return nil }
        return reference
    }

    private func collectUnreferencedArtwork(lastWrittenBefore cutoff: Date, pacer: inout CacheCleanupPacer) async throws {
        let fm = FileManager.default
        var referenced = Set<String>()
        let contents = (try? fm.contentsOfDirectory(at: artworkContentDirectory, includingPropertiesForKeys: nil)) ?? []
        guard contents.contains(where: { $0.pathExtension == "jpg" || $0.pathExtension == "evicted" }) else { return }
        // Walk artwork once, including its album/artist subdirectories. Read
        // only redirect headers; legacy JPEGs need no decoding or full read.
        guard let files = fm.enumerator(at: artworkDirectory, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        while let url = files.nextObject() as? URL {
            try await pacer.checkpoint()
            guard url.pathExtension == "jpg" else { continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let handle = try? FileHandle(forReadingFrom: url) else { continue }
            let header = try? handle.read(upToCount: Self.redirectPrefixData.count + 64)
            try? handle.close()
            if let header, header.starts(with: Self.redirectPrefixData),
               let key = String(data: header.dropFirst(Self.redirectPrefixData.count), encoding: .utf8) {
                referenced.insert(key)
            }
        }
        for url in contents where url.pathExtension == "jpg" || url.pathExtension == "evicted" {
            try await pacer.checkpoint()
            guard !referenced.contains(url.deletingPathExtension().lastPathComponent) else { continue }
            // All writers touch content before publishing a new redirect, under
            // the same lock. A reference added during this walk survives it.
            removeCacheAsset(url, lastWrittenBefore: cutoff)
        }
    }

    private func removeCacheAsset(_ url: URL, lastWrittenBefore cutoff: Date) {
        contentMutationLock.withLock {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  modified.timeIntervalSinceReferenceDate <= cutoff.timeIntervalSinceReferenceDate else { return }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// A content-change scan may already have written fresh embedded/sidecar
    /// assets under the deterministic song ID before it publishes the change
    /// notification. Preserve those fresh files and invalidate only asset
    /// kinds that the new authoritative Song explicitly does not reference.
    func invalidateMissingCaches(for songs: [Song]) {
        for song in songs {
            autoreleasepool {
                if song.coverArtFileName == nil {
                    let cover = hashedFileName(for: song.id, pathExtension: "jpg")
                    try? FileManager.default.removeItem(at: artworkDirectory.appendingPathComponent(cover))
                }
                if song.lyricsFileName == nil,
                   lyricsMutationReservations[song.id] == nil {
                    if cachedLyrics(forSongID: song.id)?.first?.documentIsLocalOverride == true {
                        return
                    }
                    let lyrics = hashedFileName(for: song.id, pathExtension: "json")
                    try? FileManager.default.removeItem(at: lyricsDirectory.appendingPathComponent(lyrics))
                }
            }
        }
    }

    /// Check if a reference is an old-style local hashed filename (for migration).
    nonisolated func isLegacyLocalRef(_ ref: String) -> Bool {
        !ref.contains("/") && !ref.contains("://")
            && (ref.hasSuffix(".jpg") || ref.hasSuffix(".json"))
    }

    // MARK: - Album artwork

    func storeAlbumCover(_ data: Data, forAlbumID albumID: String) -> String? {
        let fileName = hashedFileName(for: "album_\(albumID)", pathExtension: "jpg")
        let fileURL = albumArtworkDirectory.appendingPathComponent(fileName)
        do {
            try writeContentAddressed(data, refURL: fileURL)
            return fileName
        } catch { return nil }
    }

    func cachedAlbumCover(forAlbumID albumID: String) -> Data? {
        let fileName = hashedFileName(for: "album_\(albumID)", pathExtension: "jpg")
        return readContentAddressed(refURL: albumArtworkDirectory.appendingPathComponent(fileName))
    }

    nonisolated func hasAlbumCover(forAlbumID albumID: String) -> Bool {
        let fileName = hashedFileName(for: "album_\(albumID)", pathExtension: "jpg")
        return FileManager.default.fileExists(atPath: albumArtworkDirectory.appendingPathComponent(fileName).path)
    }

    // MARK: - Artist artwork

    func storeArtistImage(_ data: Data, forArtistID artistID: String) -> String? {
        let fileName = hashedFileName(for: "artist_\(artistID)", pathExtension: "jpg")
        let fileURL = artistArtworkDirectory.appendingPathComponent(fileName)
        do {
            try writeContentAddressed(data, refURL: fileURL)
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            return fileName
        } catch { return nil }
    }

    nonisolated func cachedArtistImage(forArtistID artistID: String, maximumAge: TimeInterval? = nil) -> Data? {
        let fileName = hashedFileName(for: "artist_\(artistID)", pathExtension: "jpg")
        let url = artistArtworkDirectory.appendingPathComponent(fileName)
        if let maximumAge {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  Date().timeIntervalSince(modified) < maximumAge else { return nil }
        }
        return readContentAddressed(refURL: url)
    }

    nonisolated func hasArtistImage(forArtistID artistID: String) -> Bool {
        let fileName = hashedFileName(for: "artist_\(artistID)", pathExtension: "jpg")
        return FileManager.default.fileExists(atPath: artistArtworkDirectory.appendingPathComponent(fileName).path)
    }

    nonisolated func hasReadableArtistImage(forArtistID artistID: String) -> Bool {
        let fileName = hashedFileName(for: "artist_\(artistID)", pathExtension: "jpg")
        return hasReadableCoverFile(named: "artist/" + fileName)
    }

    // These receipts only suppress repeated batch checks. Opening or explicitly
    // refreshing lyrics still asks the server, and a receipt expires after a day.
    private struct SourceLyricsAbsence: Codable {
        let identity: String
        let checkedAt: Date
    }

    nonisolated private func sourceLyricsAbsenceURL(songID: String) -> URL {
        lyricsDirectoryURL.appendingPathComponent("source-absence", isDirectory: true)
            .appendingPathComponent(hashedFileName(for: songID, pathExtension: "json"))
    }

    nonisolated private func sourceLyricsIdentity(_ song: Song) -> String {
        Self.sha256Hex(Data([song.sourceID, song.filePath, song.revision ?? "",
            String(song.fileSize), song.lastModified.map { String($0.timeIntervalSinceReferenceDate) } ?? "",
            song.lyricsFileName ?? ""].joined(separator: "\u{1F}").utf8))
    }

    func recordSourceLyricsAbsence(for song: Song, now: Date = Date()) {
        let url = sourceLyricsAbsenceURL(songID: song.id)
        let receipt = SourceLyricsAbsence(identity: sourceLyricsIdentity(song), checkedAt: now)
        guard let data = try? JSONEncoder().encode(receipt) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    nonisolated func hasConfirmedSourceLyricsAbsence(for song: Song, now: Date = Date()) -> Bool {
        guard let data = try? Data(contentsOf: sourceLyricsAbsenceURL(songID: song.id)),
              let receipt = try? JSONDecoder().decode(SourceLyricsAbsence.self, from: data),
              receipt.identity == sourceLyricsIdentity(song) else { return false }
        let age = now.timeIntervalSince(receipt.checkedAt)
        return age >= 0 && age < 24 * 60 * 60
    }

    func clearSourceLyricsAbsence(songID: String) {
        try? FileManager.default.removeItem(at: sourceLyricsAbsenceURL(songID: songID))
    }

    // MARK: - hashedFileName needs to be nonisolated for sync callers

    nonisolated func hashedFileName(for key: String, pathExtension ext: String) -> String {
        "\(hashedBaseName(for: key)).\(ext)"
    }

    nonisolated private func hashedBaseName(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(32)
        for byte in digest.prefix(16) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func clearAll() {
        userChoiceCache.removeAll()
        // 注意: artwork/ 下还有 album / artist 子目录, 父目录 contentsOf 会
        // 把它们当文件 entry 一并 removeItem (递归删整棵), 子调用 clear()
        // 时再补建即可。content/ 是 root-level 兄弟目录, 必须显式清。
        let removedArtworkEntries = clear(directory: artworkDirectory)
        if lyricsMutationReservations.isEmpty {
            clear(directory: lyricsDirectory)
        }
        clear(directory: albumArtworkDirectory)
        clear(directory: artistArtworkDirectory)
        clear(directory: artworkContentDirectory)
        clear(directory: portableArtworkDirectoryURL)
        // 重建被父目录 clear 抹掉的子目录, 让后续 write 不需要再 mkdir。
        let fm = FileManager.default
        try? fm.createDirectory(at: albumArtworkDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: artistArtworkDirectory, withIntermediateDirectories: true)

        // 手动清空和容量驱逐留下的是同一种残局, 所以走同一条善后链路:
        // ref 和 content 都没了, 而 `Song.coverArtFileName` 还留着 —— 回填
        // 队列的判据就是它, 非空就认定"这首歌已经有封面", 于是谁也不会再去
        // 读一次, 界面上就是封面凭空消失且再也回不来 (远端源尤其: 内嵌封面
        // 没有别的地方可以回源)。整批一次性播出去, 观察者那边是一次
        // `replaceSongs` 发布; 拆成小批反而会把 O(整库) 的发布成本乘上批数。
        let clearedCoverRefs = Self.songCoverReferenceNames(in: removedArtworkEntries)
        if !clearedCoverRefs.isEmpty {
            Self.postArtworkContentEvicted(refs: clearedCoverRefs)
        }
    }

    /// `artwork/` 顶层的 `<hash>.jpg` 才是挂在 `Song.coverArtFileName` 上的
    /// 引用; album/ 与 artist/ 两个子目录是另一套键、也不进歌曲记录, 按扩展名
    /// 就能把它们排除掉 (目录 entry 没有 `jpg` 扩展名)。
    nonisolated private static func songCoverReferenceNames(in removed: [URL]) -> Set<String> {
        var names: Set<String> = []
        names.reserveCapacity(removed.count)
        for url in removed where url.pathExtension == "jpg" {
            names.insert(url.lastPathComponent)
        }
        return names
    }

    func cacheSize() -> Int64 {
        // directorySize 现在用 enumerator 递归, artwork/ 已经包含 album/ 和
        // artist/ 子目录, 不能再单独加, 否则双倍计数。
        directorySize(artworkDirectory)
            + directorySize(lyricsDirectory)
            + directorySize(artworkContentDirectory)
            + directorySize(portableArtworkDirectoryURL)
    }

    /// 返回**确实删掉了**的那些 entry。删失败的不能报出去: 调用方会据此让
    /// 资料库把对应的 `coverArtFileName` 摘掉, 而那个文件其实还在。
    @discardableResult
    private func clear(directory: URL) -> [URL] {
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }

        var removed: [URL] = []
        removed.reserveCapacity(contents.count)
        for fileURL in contents {
            guard (try? fileManager.removeItem(at: fileURL)) != nil else { continue }
            removed.append(fileURL)
        }
        return removed
    }

    private func directorySize(_ directory: URL) -> Int64 {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Synchronous helpers (nonisolated, for use from non-async contexts)

    nonisolated func expectedCoverFileName(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let base = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(base).jpg"
    }

    nonisolated func expectedLyricsFileName(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        for byte in digest.prefix(16) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self) + ".json"
    }

    /// The song-ID mirror is read before the song's reference, so a server
    /// that replaced its artwork must lose the mirror before the library
    /// publishes the new reference and mounted covers reload.
    nonisolated func invalidateCoverCacheSync(forSongID songID: String) {
        let fileURL = artworkDirectoryURL.appendingPathComponent(expectedCoverFileName(for: songID))
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Folder cover revisions

    /// 这首歌的封面缓存最后一次写入的时间;没有缓存时为 nil。
    nonisolated func coverCacheDate(forSongID songID: String) -> Date? {
        let fileURL = artworkDirectoryURL.appendingPathComponent(expectedCoverFileName(for: songID))
        return Self.modificationDate(of: fileURL)
    }

    nonisolated func albumCoverCacheDate(forAlbumID albumID: String) -> Date? {
        let fileName = hashedFileName(for: "album_\(albumID)", pathExtension: "jpg")
        return Self.modificationDate(of: albumArtworkDirectory.appendingPathComponent(fileName))
    }

    /// 专辑封面是从文件夹里的图读来的、那张图又换了的时候丢掉,下次读到新图再存。
    nonisolated func removeAlbumCoverSync(forAlbumID albumID: String) {
        let fileName = hashedFileName(for: "album_\(albumID)", pathExtension: "jpg")
        try? FileManager.default.removeItem(at: albumArtworkDirectory.appendingPathComponent(fileName))
    }

    /// 一个音乐源里文件夹封面图的版本账本(`SidecarCoverRevisionTracker`)。
    nonisolated func sidecarCoverRevisions(sourceID: String) -> [String: String] {
        guard let data = try? Data(contentsOf: sidecarCoverRevisionURL(sourceID: sourceID)) else { return [:] }
        return SidecarCoverRevisionLedger.decode(data)
    }

    nonisolated func storeSidecarCoverRevisions(_ signatures: [String: String], sourceID: String) {
        let url = sidecarCoverRevisionURL(sourceID: sourceID)
        guard let data = SidecarCoverRevisionLedger.encode(signatures) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    nonisolated private func sidecarCoverRevisionURL(sourceID: String) -> URL {
        artworkDirectoryURL.deletingLastPathComponent()
            .appendingPathComponent("sidecar-cover-revisions", isDirectory: true)
            .appendingPathComponent(hashedFileName(for: sourceID, pathExtension: "json"))
    }

    nonisolated private static func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// 本机已经存着这份封面内容(同一张内嵌封面别的歌读到过)时,让 `songID` 的封面
    /// 直接指过去,不必再读这首歌的文件。返回封面引用名;本机没有这份内容就返回 nil。
    nonisolated func linkCoverContentIfPresent(_ contentKey: String, forSongID songID: String, origin: StoredArtworkOrigin? = nil) -> String? {
        guard origin != .selected, PeerScanSeedPolicy.isContentKey(contentKey) else { return nil }
        return contentMutationLock.withLock {
            let contentURL = artworkContentDirectoryURL.appendingPathComponent("\(contentKey).jpg")
            guard FileManager.default.fileExists(atPath: contentURL.path) else { return nil }
            let fileName = origin.map { $0.rawValue + "-" + contentKey + ".jpg" } ?? expectedCoverFileName(for: songID)
            let refURL = artworkDirectoryURL.appendingPathComponent(fileName)
            do {
                try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: contentURL.path)
                try (Self.redirectPrefixData + Data(contentKey.utf8)).write(to: refURL, options: .atomic)
                return fileName
            } catch { return nil }
        }
    }

    /// 歌曲记着的那份歌词(`Song.lyricsFileName`)本机还在不在。
    nonisolated func hasLyricsFile(named fileName: String) -> Bool {
        guard !fileName.isEmpty else { return false }
        return FileManager.default.fileExists(
            atPath: lyricsDirectoryURL.appendingPathComponent(fileName).path
        )
    }

    /// 封面内容现在有几张、一共多大(按内容去重后的,和空间上限比的就是它)。只查目录。
    nonisolated func artworkContentUsage() throws -> (count: Int, bytes: Int64) {
        try Task.checkCancellation()
        guard let contents = FileManager.default.enumerator(at: artworkContentDirectoryURL,
            includingPropertiesForKeys: [.fileSizeKey], options: [.skipsSubdirectoryDescendants]) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let url as URL in contents {
            try Task.checkCancellation()
            guard url.pathExtension == "jpg" else { continue }
            count += 1
            bytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return (count, bytes)
    }

    /// 本机有没有这首歌的歌词缓存。
    nonisolated func hasCachedLyricsFile(forSongID songID: String) -> Bool {
        FileManager.default.fileExists(
            atPath: lyricsDirectoryURL.appendingPathComponent(expectedLyricsFileName(for: songID)).path
        )
    }

    nonisolated func storeCoverSync(_ data: Data, for key: String) {
        let fileName = expectedCoverFileName(for: key)
        let fileURL = artworkDirectoryURL.appendingPathComponent(fileName)
        try? writeContentAddressed(data, refURL: fileURL)
    }

    /// Installs only cache filenames and the `chosenReferences` tied to receiving songs, never a user's selection.
    /// Check and write are one step under the store's lock, so an original a concurrent refresh just stored is kept.
    @discardableResult
    nonisolated func installPortableCachedArtwork(_ data: Data, contentID: String, referenceFileNames: [String], chosenReferences: Set<String> = []) -> Bool {
        guard LibraryArtworkImageProcessor.isValidStoredArtwork(data, validateAnimation: true), Self.sha256Hex(data) == contentID,
              ArtworkImageCompatibility.isCompleteImage(data) else { return false }
        let contentURL = artworkContentDirectoryURL.appendingPathComponent("\(contentID).jpg")
        var installed = false
        for reference in referenceFileNames + chosenReferences {
            let name = String(reference.dropFirst(["album/", "artist/"].first(where: reference.hasPrefix)?.count ?? 0))
            let isChosen = chosenReferences.contains(reference), origin = StoredArtworkOrigin.resolve(isChosen ? reference : name)
            guard Self.isLocalCoverFileName(name), origin != .selected, (origin != nil) == isChosen else { continue }
            installed = (try? contentMutationLock.withLock { () throws -> Bool in
                if let existing = readCoverData(named: reference) {
                    if existing == data { return installed }
                    #if os(tvOS)
                    let originalID = isChosen || chosenReferences.isEmpty ? "" : Self.sha256Hex(existing)
                    let keeps = isChosen ? ArtworkImageCompatibility.isCompleteImage(existing) : StoredArtworkOrigin.allCases.contains { chosenReferences.contains($0.rawValue + "-" + originalID + ".jpg") }
                    #else
                    let keeps = CGImageSourceCreateWithData(existing as CFData, nil) != nil // A TV-sized transport image must not replace the sender's original.
                    #endif
                    if keeps { return installed }
                }
                if (try? Data(contentsOf: contentURL)) == data {
                    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: contentURL.path)
                } else { try data.write(to: contentURL, options: .atomic) }
                try? FileManager.default.removeItem(at: artworkContentDirectoryURL.appendingPathComponent("\(contentID).evicted"))
                try (Self.redirectPrefixData + Data(contentID.utf8)).write(to: artworkDirectoryURL.appendingPathComponent(reference), options: .atomic)
                return true
            }) ?? installed
        }
        return installed
    }

    // MARK: - One-time dedup migration

    /// 把 `targetDirs` 下的 raw JPEG 文件全部转成 redirect, 物理内容按
    /// SHA 收拢到 `contentDir`。靠 marker 文件保证只跑一次, 但单文件检查
    /// (`starts(with: prefix)`) 让中途被杀也能下次接着跑。
    @discardableResult
    nonisolated private static func runDedupMigrationIfNeeded(
        targetDirs: [URL],
        contentDir: URL
    ) -> Bool {
        let fm = FileManager.default
        let marker = contentDir.appendingPathComponent(".dedup_v1_done")
        if fm.fileExists(atPath: marker.path) { return true }

        let prefix = MetadataAssetStore.redirectPrefixData
        var migrated = 0
        var skipped = 0

        for dir in targetDirs {
            guard !currentTaskIsCancelled() else { return false }
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for file in files {
                guard !currentTaskIsCancelled() else { return false }
                let isRegular = (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isRegular, file.pathExtension == "jpg" else { continue }
                guard let data = try? Data(contentsOf: file), !data.isEmpty else { continue }
                if data.starts(with: prefix) { skipped += 1; continue }

                let sha = sha256Hex(data)
                let contentURL = contentDir.appendingPathComponent("\(sha).jpg")
                if !fm.fileExists(atPath: contentURL.path) {
                    do { try data.write(to: contentURL, options: .atomic) }
                    catch { continue }  // 写不进 content 就别动 ref, 下次重试
                } else {
                    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: contentURL.path)
                }
                let redirect = prefix + Data(sha.utf8)
                if (try? redirect.write(to: file, options: .atomic)) != nil {
                    migrated += 1
                }
            }
        }

        try? Data().write(to: marker, options: .atomic)
        plog("📦 MetadataAssetStore dedup v1: migrated=\(migrated) alreadyDone=\(skipped)")
        return true
    }

    /// `writeContentAddressed` 先写 content 字节、后写 redirect ref, 两步之间
    /// 有窗口。比这个年龄新的 content 文件一律不碰 —— 它的 ref 可能正在路上,
    /// 删掉就会留下一个指向已删内容的引用。孤儿 GC 与容量驱逐共用。
    nonisolated private static let inFlightWriteGrace: TimeInterval = 5 * 60

    /// 扫一遍所有 redirect ref, 建立 sha → 引用它的 ref 文件。孤儿 GC 只用
    /// 它的 key 集合; 容量驱逐还要用它在删 content 的同时清掉悬空 ref。
    /// nil = 中途被取消。
    nonisolated private static func contentReferenceMap(
        targetDirs: [URL]
    ) -> [String: [URL]]? {
        let fm = FileManager.default
        let prefix = MetadataAssetStore.redirectPrefixData
        var map: [String: [URL]] = [:]
        for dir in targetDirs {
            guard !currentTaskIsCancelled() else { return nil }
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { continue }
            for case let fileURL as URL in enumerator {
                guard !currentTaskIsCancelled() else { return nil }
                guard fileURL.pathExtension == "jpg" else { continue }
                guard let raw = try? Data(contentsOf: fileURL), raw.starts(with: prefix) else { continue }
                let shaBytes = raw.dropFirst(prefix.count)
                if let sha = String(data: Data(shaBytes), encoding: .utf8), !sha.isEmpty {
                    map[sha, default: []].append(fileURL)
                }
            }
        }
        return map
    }

    /// 删掉 content/ 下没人引用的 jpeg。在 dedup 跑完后调一次, 用户清缓存
    /// 也会调到。开销 O(redirects + content), 都是 32 字节读, 很轻。
    ///
    /// 竞态保护: 建引用表与扫 content/ 之间存在窗口, 期间并发的
    /// writeContentAddressed 可能先写 content/<sha>.jpg、后写 redirect ref ——
    /// 若新 content 文件在建表之后才落盘, 它不会出现在引用表里, 会被误判成
    /// 孤儿删掉, 随后写下的 redirect 就指向已删内容。所以只删 mtime 早于
    /// `inFlightWriteGrace` 的孤儿, 给"内容已写、ref 待写"的在途写入留足
    /// 缓冲, 永不碰新近写入的 content 文件。
    @discardableResult
    nonisolated private static func collectOrphanedContent(
        references: [String: [URL]],
        contentDir: URL
    ) -> Bool {
        let fm = FileManager.default
        // 早于这个时刻写入的 content 文件才允许被当孤儿删除。
        let cutoff = Date().addingTimeInterval(-inFlightWriteGrace)

        // 扫 content/, 没在 referenced 集合里、且写入时间早于 cutoff 的才是孤儿
        guard let contents = try? fm.contentsOfDirectory(
            at: contentDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return true }
        var removed = 0
        for file in contents where file.pathExtension == "jpg" || file.pathExtension == "evicted" {
            guard !currentTaskIsCancelled() else { return false }
            let sha = file.deletingPathExtension().lastPathComponent
            if file.pathExtension == "evicted" {
                if references[sha] == nil || fm.fileExists(atPath: contentDir.appendingPathComponent("\(sha).jpg").path) {
                    try? fm.removeItem(at: file)
                }
                continue
            }
            guard references[sha] == nil else { continue }
            let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard mtime < cutoff else { continue }  // 新近写入的, 可能 ref 还在途, 留着
            if (try? fm.removeItem(at: file)) != nil { removed += 1 }
        }
        if removed > 0 {
            plog("🧹 MetadataAssetStore content GC: removed \(removed) orphan(s)")
        }
        return true
    }

    // MARK: - Size cap / eviction

    /// content/ 总大小超 `maxBytes` 时, 按 mtime 倒序(最老优先)删掉 content
    /// 文件直到回到上限以下。
    ///
    /// Retain redirects and a durable eviction marker. Removing song references
    /// would reopen every inspected track sharing the image and refill the cache
    /// immediately. Explicit cache clearing still announces removed references.
    ///
    /// `protectedRefs` 引用到的 content 直接跳过: 本地源的内嵌封面要重新解析
    /// 音频文件才能重建, 代价远高于它占的那点空间。
    @discardableResult
    private func evictArtworkContentIfNeeded(
        maxBytes: Int64,
        references: [String: [URL]],
        protectedRefs: Set<String>
    ) -> Bool {
        // 存储管理里选了「不限」。
        guard maxBytes > ArtworkStoreLimitPolicy.unlimitedBytes else { return true }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: artworkContentDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return true }

        struct Entry {
            let url: URL
            let sha: String
            let size: Int64
            let mtime: Date
            let isProtected: Bool
        }
        var entries: [Entry] = []
        var total: Int64 = 0
        var protectedBytes: Int64 = 0
        // 和孤儿 GC 同一条理由: 刚落盘的 content 可能还有一个 ref 在路上。
        let cutoff = Date().addingTimeInterval(-Self.inFlightWriteGrace)
        for url in contents where url.pathExtension == "jpg" {
            guard !Self.currentTaskIsCancelled() else { return false }
            let sha = url.deletingPathExtension().lastPathComponent
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(v?.fileSize ?? 0)
            let mtime = v?.contentModificationDate ?? .distantPast
            let isProtected = mtime.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate || (references[sha]?.contains {
                protectedRefs.contains($0.lastPathComponent)
            } ?? false)
            entries.append(Entry(url: url, sha: sha, size: size, mtime: mtime, isProtected: isProtected))
            total += size
            if isProtected { protectedBytes += size }
        }
        guard total > maxBytes else { return true }

        entries.sort { $0.mtime < $1.mtime }  // 老的在前
        var freed: Int64 = 0
        var evictedContent = 0
        var skippedProtected = 0
        var deferredRefs = 0
        for e in entries {
            guard !Self.currentTaskIsCancelled() else { return false }
            if total - freed <= maxBytes { break }
            if e.isProtected {
                skippedProtected += 1
                continue
            }
            let evicted = contentMutationLock.withLock {
                let modified = try? e.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                guard let modified, modified < cutoff else { return false }
                let marker = artworkContentDirectory.appendingPathComponent("\(e.sha).evicted")
                guard (try? Data().write(to: marker, options: .atomic)) != nil else { return false }
                return (try? FileManager.default.removeItem(at: e.url)) != nil
            }
            guard evicted else { continue }
            freed += e.size
            evictedContent += 1
            deferredRefs += references[e.sha]?.count ?? 0
        }
        plog(
            "🧹 artwork content evict: freed=\(freed / 1024 / 1024)MB "
                + "total=\(total / 1024 / 1024)MB cap=\(maxBytes / 1024 / 1024)MB "
                + "content=\(evictedContent) deferredRefs=\(deferredRefs) "
                + "protectedSkipped=\(skippedProtected) protected=\(protectedBytes / 1024 / 1024)MB"
        )
        if total - freed > maxBytes {
            plog(
                "⚠️ artwork content evict: still \((total - freed) / 1024 / 1024)MB over cap "
                    + "after skipping \(skippedProtected) protected item(s)"
            )
        }
        return true
    }

    /// 让资料库把这些 ref 从 `Song.coverArtFileName` 上摘掉, 回填队列才会重新
    /// 认得出「这首歌缺封面」。
    nonisolated private static func postArtworkContentEvicted(refs: Set<String>) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .primuseArtworkContentEvicted,
                object: nil,
                userInfo: ["refs": refs]
            )
        }
    }

    /// 派生缓存的纯容量驱逐 —— 目录里放的是可以随时重算的副本, 没有别处
    /// 指向它们, 所以不需要连带清理引用。
    private func evictArtworkDirectoryIfNeeded(_ directory: URL, maxBytes: Int64) -> Bool {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return true }

        struct Entry { let url: URL; let size: Int64; let mtime: Date }
        var entries: [Entry] = []
        var total: Int64 = 0
        for url in contents where url.pathExtension == "jpg" {
            guard !Self.currentTaskIsCancelled() else { return false }
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(v?.fileSize ?? 0)
            let mtime = v?.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, size: size, mtime: mtime))
            total += size
        }
        guard total > maxBytes else { return true }

        entries.sort { $0.mtime < $1.mtime }  // 老的在前
        var freed: Int64 = 0
        for e in entries {
            guard !Self.currentTaskIsCancelled() else { return false }
            if total - freed <= maxBytes { break }
            if (try? fm.removeItem(at: e.url)) != nil { freed += e.size }
        }
        plog("🧹 artwork cache evict: directory=\(directory.lastPathComponent) freed=\(freed / 1024 / 1024)MB total=\(total / 1024 / 1024)MB cap=\(maxBytes / 1024 / 1024)MB")
        return true
    }

    /// Runs all artwork migrations and cleanup in one cancellable maintenance
    /// pass. The caller records cadence only when this returns true.
    ///
    /// `protectedCoverRefs` 是调用方交来的「不要为了腾空间删掉」的封面引用,
    /// 目前是本地源的内嵌封面 —— 它们没有远端可以回源。
    func performScheduledContentMaintenance(
        protectedCoverRefs: Set<String> = [],
        maximumArtworkBytes: Int64 = ArtworkStoreLimitSetting.currentBytes
    ) -> Bool {
        let targetDirs = [artworkDirectory, albumArtworkDirectory, artistArtworkDirectory]
        guard Self.runDedupMigrationIfNeeded(
            targetDirs: targetDirs,
            contentDir: artworkContentDirectory
        ) else { return false }
        // dedup 会重写 ref, 所以引用表要在它之后建, 孤儿 GC 与容量驱逐共用。
        guard let references = Self.contentReferenceMap(targetDirs: targetDirs) else {
            return false
        }
        guard Self.collectOrphanedContent(
            references: references,
            contentDir: artworkContentDirectory
        ) else { return false }
        return evictArtworkContentIfNeeded(
            maxBytes: maximumArtworkBytes,
            references: references,
            protectedRefs: protectedCoverRefs
        ) && evictArtworkDirectoryIfNeeded(portableArtworkDirectoryURL, maxBytes: 48 * 1024 * 1024)
    }

    nonisolated private static func currentTaskIsCancelled() -> Bool {
        withUnsafeCurrentTask { $0?.isCancelled ?? false }
    }
}

enum LibraryArtworkImageProcessor {
    nonisolated static let maximumInputBytes = 32 * 1024 * 1024
    private static let targetLongSides = [1200, 1024, 896, 768, 640]
    private static let qualities: [Double] = [0.86, 0.78, 0.70, 0.62, 0.54, 0.46]

    nonisolated static func isAnimatedUpload(_ data: Data) -> Bool {
        guard data.count <= LibraryArtworkContentIDPolicy.maximumAnimatedArtworkBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 1,
              let type = CGImageSourceGetType(source),
              [UTType.gif.identifier, UTType.png.identifier, UTType.webP.identifier].contains(type as String) else { return false }
        return ArtworkImageCompatibility.inspect(data)?.isAnimated == true
    }

    nonisolated static func isValidStoredArtwork(_ data: Data, validateAnimation: Bool = false) -> Bool {
        guard !data.isEmpty,
              data.count <= LibraryArtworkContentIDPolicy.maximumAnimatedArtworkBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        let animated = CGImageSourceGetCount(source) > 1
            && CGImageSourceGetType(source).map { [UTType.gif.identifier, UTType.png.identifier, UTType.webP.identifier].contains($0 as String) } == true
        if animated {
            return !validateAnimation || ArtworkImageCompatibility.inspect(data)?.isAnimated == true
        }
        return data.count <= LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes
    }

    /// User uploads retain animation frames and timing. Portable song/tag covers
    /// continue to use process(_:) for a bounded, broadly compatible still image.
    nonisolated static func processUpload(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if CGImageSourceGetType(source) == UTType.gif.identifier as CFString,
           !ArtworkImageCompatibility.isCompleteImage(data) { return nil }
        if CGImageSourceGetCount(source) > 1,
           let type = CGImageSourceGetType(source),
           [UTType.gif.identifier, UTType.png.identifier, UTType.webP.identifier].contains(type as String) {
            guard data.count <= LibraryArtworkContentIDPolicy.maximumAnimatedArtworkBytes,
                  ArtworkImageCompatibility.inspect(data)?.isAnimated == true else { return nil }
            return data
        }
        return process(data)
    }

    /// Inspect the encoded header only. Library caches commonly already hold
    /// a bounded JPEG, so decoding and recompressing it adds no transport value.
    nonisolated static func isReusablePortableJPEG(_ data: Data) -> Bool {
        guard !data.isEmpty,
              data.count <= LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes,
              ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data),
              let source = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              max(width, height) <= targetLongSides[0] else { return false }
        return (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1
    }

    /// Decodes arbitrary picker input, applies orientation, bounds dimensions,
    /// and emits a JPEG small enough to fit inside the existing CloudKit Data
    /// envelope after JSON/base64 overhead.
    nonisolated static func process(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= maximumInputBytes,
              !withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }),
              let original = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
              ) else {
            return nil
        }
        let input = DecodeInput(original: original, data: data)

        for longSide in targetLongSides {
            guard !withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) else { return nil }
            guard let decoded = encodableImage(from: input, longSide: longSide) else { continue }
            for quality in qualities {
                guard !withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) else { return nil }
                guard let encoded = encodeJPEG(decoded.image, quality: quality) else { continue }
                if encoded.count <= LibraryArtworkContentIDPolicy.maximumSyncedArtworkBytes {
                    // 同步快照也走这里、一次成百张，只在缩略图被换掉时记一笔。
                    if decoded.thumbnailRejection != nil {
                        plog("🖼️ artwork processed: type=\(input.typeIdentifier) in=\(data.count)B \(input.sizeDescription) orientation=\(input.orientation) stripped=\(input.strippedByteCount.map { "\($0)B" } ?? "no") path=\(decoded.path) thumbRejected=\(decoded.thumbnailRejection ?? "no") out=\(decoded.image.width)x\(decoded.image.height) \(encoded.count)B q=\(quality)")
                    }
                    return encoded
                }
            }
        }
        plog("🖼️ artwork processing failed: type=\(input.typeIdentifier) in=\(data.count)B \(input.sizeDescription) stripped=\(input.strippedByteCount.map { "\($0)B" } ?? "no")")
        return nil
    }

    /// 解码用的来源，以及剥掉元数据后还需要自己补做的摆正。
    private struct DecodeInput {
        /// JPEG 剥掉元数据后的来源；其它格式、或者没东西可剥时就是原图。
        let source: CGImageSource
        /// 摆正要用的 EXIF 方向（1…8），从原图读，剥掉之后来源里就没有了。
        let orientation: Int
        /// 缩略图接口还没替我们做、要自己补的方向：剥过的来源里没有方向信息，
        /// `WithTransform` 不会转，得自己转；没剥时由它处理，这里是 1。
        let pendingThumbnailOrientation: Int
        /// SOF 给出的真实像素尺寸（未摆正）。
        let pixelSize: (width: Int, height: Int)?
        let typeIdentifier: String
        let strippedByteCount: Int?

        init(original: CGImageSource, data: Data) {
            let properties = CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any] ?? [:]
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let typeIdentifier = CGImageSourceGetType(original) as String? ?? "unknown"
            // 真机的缩略图接口会参考 EXIF 里的尺寸和内嵌缩略图；这些信息和真实
            // 像素对不上时，出来的是整张一块纯色（#104）。JPEG 先剥掉再解。
            if typeIdentifier == UTType.jpeg.identifier,
               let stripped = ArtworkImageNormalizationPolicy.strippingJPEGMetadata(data),
               let strippedSource = CGImageSourceCreateWithData(
                stripped as CFData, [kCGImageSourceShouldCache: false] as CFDictionary
               ),
               CGImageSourceGetCount(strippedSource) > 0 {
                source = strippedSource
                pendingThumbnailOrientation = orientation
                strippedByteCount = stripped.count
            } else {
                source = original
                pendingThumbnailOrientation = 1
                strippedByteCount = nil
            }
            self.orientation = orientation
            self.typeIdentifier = typeIdentifier
            let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
            if let width = sourceProperties[kCGImagePropertyPixelWidth] as? Int,
               let height = sourceProperties[kCGImagePropertyPixelHeight] as? Int,
               width > 0, height > 0 {
                pixelSize = (width, height)
            } else {
                pixelSize = nil
            }
        }

        /// 摆正并收进 `longSide` 之后应该得到的尺寸。
        func expectedSize(longSide: Int) -> (width: Int, height: Int)? {
            guard let pixelSize else { return nil }
            let swaps = ArtworkImageNormalizationPolicy.swapsDimensions(forExif: orientation)
            return ArtworkImageNormalizationPolicy.boundedPixelSize(
                width: swaps ? pixelSize.height : pixelSize.width,
                height: swaps ? pixelSize.width : pixelSize.height,
                longSide: longSide
            )
        }

        var sizeDescription: String {
            pixelSize.map { "\($0.width)x\($0.height)" } ?? "?x?"
        }
    }

    private struct DecodedArtwork {
        let image: CGImage
        let path: String
        let thumbnailRejection: String?
    }

    /// 取一张长边不超过 `longSide`、且 JPEG 编码器一定收得下的位图。
    ///
    /// 缩略图接口省内存，先用它；但它的结果要过两道检查：尺寸得和真实像素算出
    /// 来的一致，画面不能是一块纯色。任一不过就改走整张解码自己缩 —— 整张解码
    /// 只认像素数据。整张解码也不理想时，按「尺寸对且不是纯色 > 不是纯色 > 能出图」
    /// 挑一张：RAW 之类裁切后尺寸本就和属性不同的图照样能用，真正的纯色图也照收。
    private nonisolated static func encodableImage(
        from input: DecodeInput,
        longSide: Int
    ) -> DecodedArtwork? {
        // 读不到像素尺寸的来源没法核对大小，只看是不是纯色。
        let expected = input.expectedSize(longSide: longSide)
        func assess(_ image: CGImage) -> (sizeMatches: Bool, uniform: Bool) {
            let sizeMatches = expected.map {
                ArtworkImageNormalizationPolicy.matchesExpectedSize(
                    width: image.width,
                    height: image.height,
                    expected: $0
                )
            } ?? true
            return (sizeMatches, isUniform(image))
        }

        var rejection = "nil"
        var thumbnailCandidate: (image: CGImage, uniform: Bool)?
        if let thumbnail = thumbnailImage(from: input, longSide: longSide) {
            let quality = assess(thumbnail)
            if quality.sizeMatches && !quality.uniform {
                return DecodedArtwork(image: thumbnail, path: "thumbnail", thumbnailRejection: nil)
            }
            rejection = quality.sizeMatches
                ? "uniform"
                : "size \(thumbnail.width)x\(thumbnail.height)≠\(expected.map { "\($0.width)x\($0.height)" } ?? "?")"
                    + (quality.uniform ? " uniform" : "")
            thumbnailCandidate = (thumbnail, quality.uniform)
        }

        if let full = fullyDecodedImage(from: input, longSide: longSide) {
            let quality = assess(full)
            if !quality.uniform || thumbnailCandidate == nil || thumbnailCandidate?.uniform == true {
                return DecodedArtwork(image: full, path: "full", thumbnailRejection: rejection)
            }
        }
        return thumbnailCandidate.map {
            DecodedArtwork(image: $0.image, path: "thumbnail", thumbnailRejection: rejection)
        }
    }

    private nonisolated static func thumbnailImage(
        from input: DecodeInput,
        longSide: Int
    ) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(
            input.source,
            0,
            options as CFDictionary
        ) else { return nil }
        let pending = input.pendingThumbnailOrientation
        guard pending != 1 else {
            // 缩略图路径带 `WithTransform`，出来就是摆正的。
            return jpegReadyImage(thumbnail, exifOrientation: 1)
        }
        // 剥过元数据的来源不带方向，缩略图没转，这里补上。
        let swaps = ArtworkImageNormalizationPolicy.swapsDimensions(forExif: pending)
        return redrawOpaque(
            thumbnail,
            width: swaps ? thumbnail.height : thumbnail.width,
            height: swaps ? thumbnail.width : thumbnail.height,
            exifOrientation: pending
        )
    }

    /// 缩成 8×8 抽亮度，看是不是整张一个颜色。
    private nonisolated static func isUniform(_ image: CGImage) -> Bool {
        let side = 8
        guard let context = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return false }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        var minimum = Int.max
        var maximum = Int.min
        for index in 0..<(side * side) {
            let offset = index * 4
            let luma = (Int(pixels[offset]) * 299 + Int(pixels[offset + 1]) * 587
                + Int(pixels[offset + 2]) * 114) / 1000
            minimum = min(minimum, luma)
            maximum = max(maximum, luma)
        }
        return ArtworkImageNormalizationPolicy.looksUniform(minimumLuma: minimum, maximumLuma: maximum)
    }

    /// 缩略图不可用时的兜底：整张解出来自己缩。
    ///
    /// `CGImageSourceCreateThumbnailAtIndex` 并不是对每张能解码的图都成功，
    /// 也不总是只看像素数据；`CGImageSourceCreateImageAtIndex` 走的是完整解码器，
    /// 代价是要自己按 EXIF 摆正并缩放。
    private nonisolated static func fullyDecodedImage(
        from input: DecodeInput,
        longSide: Int
    ) -> CGImage? {
        guard let image = CGImageSourceCreateImageAtIndex(
            input.source,
            0,
            [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        ) else { return nil }

        let orientation = input.orientation
        let swapsDimensions = ArtworkImageNormalizationPolicy.swapsDimensions(forExif: orientation)
        guard let bounded = ArtworkImageNormalizationPolicy.boundedPixelSize(
            width: swapsDimensions ? image.height : image.width,
            height: swapsDimensions ? image.width : image.height,
            longSide: longSide
        ) else { return nil }

        return redrawOpaque(
            image,
            width: bounded.width,
            height: bounded.height,
            exifOrientation: orientation
        )
    }

    /// 本来就是 8 bit 不透明 RGB/灰度的位图原样返回，其余的重画一遍。
    private nonisolated static func jpegReadyImage(
        _ image: CGImage,
        exifOrientation: Int
    ) -> CGImage? {
        let alpha = image.alphaInfo
        let opaqueLayouts: Set<CGImageAlphaInfo> = [.none, .noneSkipFirst, .noneSkipLast]
        let hasAlpha = !opaqueLayouts.contains(alpha)
        let model = image.colorSpace?.model
        guard ArtworkImageNormalizationPolicy.requiresOpaqueRedraw(
            hasAlpha: hasAlpha,
            bitsPerComponent: image.bitsPerComponent,
            usesFloatComponents: image.bitmapInfo.contains(.floatComponents),
            isJPEGCompatibleColorModel: model == .rgb || model == .monochrome
        ) else { return image }
        return redrawOpaque(
            image,
            width: image.width,
            height: image.height,
            exifOrientation: exifOrientation
        )
    }

    /// 重画成不透明的 8 bit sRGB 位图，顺带按 EXIF 摆正。
    ///
    /// 透明区域铺白而不是留黑：这一类图多半是深色线条配透明底，压到黑底上
    /// 整张就糊成一片，而那正是 ImageIO 自己写 JPEG 时的默认行为。
    private nonisolated static func redrawOpaque(
        _ image: CGImage,
        width: Int,
        height: Int,
        exifOrientation: Int
    ) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))

        let steps = ArtworkImageNormalizationPolicy.orientationSteps(forExif: exifOrientation)
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        // CGContext 的正角度是逆时针，steps 说的是顺时针。
        context.rotate(by: -CGFloat(steps.quarterTurnsClockwise) * .pi / 2)
        // 后写的变换先作用到图上，所以镜像写在旋转之后，语义仍是「先镜像再旋转」。
        if steps.mirroredHorizontally {
            context.scaleBy(x: -1, y: 1)
        }

        let drawsRotated = steps.quarterTurnsClockwise % 2 == 1
        let drawWidth = drawsRotated ? height : width
        let drawHeight = drawsRotated ? width : height
        context.draw(image, in: CGRect(
            x: -CGFloat(drawWidth) / 2,
            y: -CGFloat(drawHeight) / 2,
            width: CGFloat(drawWidth),
            height: CGFloat(drawHeight)
        ))
        return context.makeImage()
    }

    private nonisolated static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }
}


// MARK: - 只在 Primuse 里、还没写进音乐源的封面和歌词

extension MetadataAssetStore {
    /// 每首歌最多两个小文件：`.cover-pending` 记刮到后只存进本机的那张封面（内容 ID），
    /// `.lyrics-in-source` 记写进过音乐源的那份歌词（指纹）。
    nonisolated private var sourceCopyDirectoryURL: URL {
        lyricsDirectoryURL.deletingLastPathComponent().appendingPathComponent("source-copy", isDirectory: true)
    }

    nonisolated private func sourceCopyURL(songID: String, kind: String) -> URL {
        sourceCopyDirectoryURL.appendingPathComponent(hashedFileName(for: songID, pathExtension: kind))
    }

    nonisolated private func writeSourceCopyRecord(_ value: String, songID: String, kind: String) {
        try? FileManager.default.createDirectory(at: sourceCopyDirectoryURL, withIntermediateDirectories: true)
        try? Data(value.utf8).write(to: sourceCopyURL(songID: songID, kind: kind), options: .atomic)
    }

    nonisolated private func sourceCopyRecord(songID: String, kind: String) -> String? {
        guard let data = try? Data(contentsOf: sourceCopyURL(songID: songID, kind: kind)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 刮到的封面只存进了本机（写回开关关着、源不能写、后台补全、写回失败）：记下这一张。
    /// 之后只补缺失、又能写回的那一轮把它写进音乐源。
    func noteCoverOnlyInApp(reference: String, songID: String) {
        guard let contentID = StoredArtworkOrigin.contentID(reference) else { return }
        writeSourceCopyRecord(contentID, songID: songID, kind: "cover-pending")
    }

    /// 封面写进了音乐源（或者文件里本来就有一张、只补缺失没换）：不再算只在 Primuse 里。
    func noteCoverInSource(songID: String) {
        try? FileManager.default.removeItem(at: sourceCopyURL(songID: songID, kind: "cover-pending"))
    }

    /// 歌曲现在指着的封面是不是只在 Primuse 里。只读一个小文件，调用方放在后台。
    nonisolated func coverLivesOnlyInApp(_ song: Song) -> Bool {
        guard let reference = song.coverArtFileName, StoredArtworkOrigin.resolve(reference) != nil else { return false }
        return ScrapeAssetPresencePolicy.coverLivesOnlyInApp(
            reference: reference,
            pendingContentID: sourceCopyRecord(songID: song.id, kind: "cover-pending")
        )
    }

    /// 这份歌词写进了音乐源（歌词文件或音频文件）。缓存的来源标记通常会跟着改成文件或内嵌；
    /// 用户在来源页选定了一份时缓存不改，靠这条记录认出它已经在源里了。
    func noteLyricsInSource(_ lines: [LyricLine], songID: String) {
        guard !lines.isEmpty else { return }
        writeSourceCopyRecord(LyricsDocumentFingerprint(lines: lines).rawValue, songID: songID, kind: "lyrics-in-source")
    }

    /// 只看本机歌词缓存文件记着的来源，不规整、不过用户的决定、不占 actor：整库补全时先拿它筛掉不是
    /// 在线来的，每首只多一次轻量解码。调用方放在后台。
    nonisolated func cachedLyricsSourceKind(forSongID songID: String) -> LyricsDocumentSource.Kind? {
        let url = lyricsDirectoryURL.appendingPathComponent(expectedLyricsFileName(for: songID))
        guard let data = try? Data(contentsOf: url),
              let probes = try? JSONDecoder().decode([LyricsSourceProbe].self, from: data) else { return nil }
        // 和 `LyricsDocumentSource.of` 一样：记在第一行上，规整时可能挪进后面几行或和声里。
        for probe in probes.prefix(4) {
            if let source = probe.documentSource { return source.kind }
            if let source = probe.background?.lazy.compactMap(\.documentSource).first { return source.kind }
        }
        return nil
    }

    /// 本机正在用的那份歌词只在 Primuse 里时交回它（见 `ScrapeAssetPresencePolicy.lyricsLiveOnlyInApp`），否则 nil。
    /// 便宜的先查：指着源上歌词文件的、缓存不是在线来的，都不用再读候选和内嵌记录。
    func lyricsLivingOnlyInApp(for song: Song) -> [LyricLine]? {
        if let reference = song.lyricsFileName, reference.contains("/") { return nil }
        guard let cached = cachedLyrics(forSongID: song.id), !cached.isEmpty,
              LyricsDocumentSource.of(cached)?.kind == .online else { return nil }
        if let copied = sourceCopyRecord(songID: song.id, kind: "lyrics-in-source"),
           copied == LyricsDocumentFingerprint(lines: cached).rawValue {
            return nil
        }
        let retained = lyricsSourceCollection(forSongID: song.id).candidates.compactMap { $0.source?.kind }
        let hasEmbeddedRecord = embeddedFallbackLyrics(forSongID: song.id) != nil
            || embeddedLyricsAlternatives(forSongID: song.id) != nil
        guard ScrapeAssetPresencePolicy.lyricsLiveOnlyInApp(
            cachedKind: LyricsDocumentSource.of(cached)?.kind,
            retainedKinds: retained,
            reference: song.lyricsFileName,
            hasEmbeddedRecord: hasEmbeddedRecord
        ) else { return nil }
        return cached
    }
}

/// 只解码一份歌词缓存记着的来源（`LyricLine` 的 `documentSource`、`background` 两个键），其余字段跳过。
private struct LyricsSourceProbe: Decodable {
    let documentSource: LyricsDocumentSource?
    let background: [LyricsSourceProbe]?
}

/// Bounds network work across artwork views, palette extraction and playback.
/// A reserved foreground slot prevents a wall of thumbnails from delaying the
/// current song. A queued thumbnail can be upgraded before its request starts.
actor ArtworkRequestCoordinator {
    static let shared = ArtworkRequestCoordinator()
    enum Priority: Int, Sendable { case background, foreground }
    private struct Job {
        let id: UUID
        let identity: String
        var pixels: Int
        var priority: Priority
        var operation: @Sendable (Int) async -> Data?
        var waiters: [UUID: CheckedContinuation<Data?, Never>]
        var task: Task<Void, Never>?
        var cancelling = false
    }
    private var jobs: [UUID: Job] = [:]
    private var order: [UUID] = []
    var waitingConsumerCount: Int { jobs.values.reduce(0) { $0 + $1.waiters.count } }

    func request(identity: String, maximumPixels: Int, priority: Priority = .background,
                 operation: @escaping @Sendable (Int) async -> Data?) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            let result: Data? = await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                register(waiter, identity: identity, pixels: maximumPixels, priority: priority,
                         operation: operation, continuation: continuation)
            }
            return Task.isCancelled ? nil : result
        } onCancel: {
            Task { await self.cancel(waiter) }
        }
    }

    private func register(_ waiter: UUID, identity: String, pixels: Int, priority: Priority,
                          operation: @escaping @Sendable (Int) async -> Data?,
                          continuation: CheckedContinuation<Data?, Never>) {
        if let id = order.first(where: {
            guard let job = jobs[$0], job.identity == identity, !job.cancelling else { return false }
            return job.task == nil || job.pixels >= pixels
        }), var job = jobs[id] {
            if job.task == nil, pixels > job.pixels { job.pixels = pixels; job.operation = operation }
            if priority.rawValue > job.priority.rawValue { job.priority = priority }
            job.waiters[waiter] = continuation
            jobs[id] = job
        } else {
            let id = UUID()
            jobs[id] = Job(id: id, identity: identity, pixels: pixels, priority: priority,
                           operation: operation, waiters: [waiter: continuation])
            order.append(id)
        }
        startAvailable()
    }

    private func startAvailable() {
        while true {
            let running = jobs.values.filter { $0.task != nil }
            guard running.count < 3 else { return }
            let backgroundCount = running.filter { $0.priority == .background }.count
            let identities = Set(running.map(\.identity))
            let eligible = order.filter {
                guard let job = jobs[$0], job.task == nil, !identities.contains(job.identity) else { return false }
                return job.priority == .foreground || backgroundCount < 2
            }
            guard let id = eligible.first(where: { jobs[$0]?.priority == .foreground }) ?? eligible.first,
                  var job = jobs[id] else { return }
            let operation = job.operation
            let pixels = job.pixels
            job.task = Task {
                let result = Task.isCancelled ? nil : await operation(pixels)
                self.complete(id, result: result)
            }
            jobs[id] = job
        }
    }

    private func cancel(_ waiter: UUID) {
        guard let id = order.first(where: { jobs[$0]?.waiters[waiter] != nil }),
              var job = jobs[id], let continuation = job.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if job.waiters.isEmpty {
            if let task = job.task {
                job.cancelling = true
                jobs[id] = job
                task.cancel()
            } else {
                jobs[id] = nil
                order.removeAll { $0 == id }
            }
        } else { jobs[id] = job }
        startAvailable()
    }

    private func complete(_ id: UUID, result: Data?) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        for continuation in job.waiters.values { continuation.resume(returning: result) }
        startAvailable()
    }
}

private final class ArtworkDisplayRevisions: @unchecked Sendable {
    private let lock = NSLock()
    private var revisions: [String: UInt64] = [:]
    func value(sourceID: String?, reference: String?) -> UInt64 {
        guard let reference else { return 0 }
        return lock.withLock { revisions["\(sourceID ?? "")|\(reference)"] ?? 0 }
    }
    func advance(sourceID: String?, reference: String) {
        lock.withLock { revisions["\(sourceID ?? "")|\(reference)", default: 0] &+= 1 }
    }
}

final class ArtworkRefreshClock: @unchecked Sendable {
    private let lock = NSLock()
    private var dates: [String: Date] = [:]

    func date(for sourceID: String?, at url: @autoclosure () -> URL) -> Date {
        lock.lock()
        defer { lock.unlock() }
        let key = sourceID ?? "public"
        if let date = dates[key] { return date }
        // 封面每次读取缓存键都会走这里；命中后不再计算文件名哈希或构造 URL。
        let value = (try? String(contentsOf: url(), encoding: .utf8)).flatMap(TimeInterval.init)
        let date = value.map(Date.init(timeIntervalSince1970:)) ?? .distantPast
        dates[key] = date
        return date
    }

    func advance(for sourceID: String?, at url: URL) {
        lock.lock()
        defer { lock.unlock() }
        let date = Date()
        dates[sourceID ?? "public"] = date
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? String(date.timeIntervalSince1970).write(to: url, atomically: true, encoding: .utf8)
    }
}
