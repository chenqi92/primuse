#if os(tvOS)
import SwiftUI
import UIKit
import CryptoKit
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers

/// 从真实封面提取的双色主题及多色背景调色板。只保存 sRGB 分量，避免把 UIKit/CoreGraphics
/// 对象跨并发域传递；转换成 SwiftUI Color 始终发生在主线程的 TVStore 中。
struct TVArtworkPalette: Codable, Equatable, Sendable {
    struct RGB: Codable, Equatable, Sendable {
        let red: Double
        let green: Double
        let blue: Double

        @MainActor var color: Color {
            Color(.sRGB, red: red, green: green, blue: blue, opacity: 1)
        }

        var hex: String {
            String(
                format: "%02X%02X%02X",
                Int((min(max(red, 0), 1) * 255).rounded()),
                Int((min(max(green, 0), 1) * 255).rounded()),
                Int((min(max(blue, 0), 1) * 255).rounded())
            )
        }
    }

    let primary: RGB
    let secondary: RGB
    var ambient: [RGB]? = nil
}

/// 真实封面提色器。图片缩小、像素分析和落盘都在独立 actor / utility task 中完成，
/// UI 主线程只接收最终的几个 Double 分量。
actor TVArtworkPaletteLoader {
    static let shared = TVArtworkPaletteLoader()

    private struct CacheEntry: Codable, Sendable {
        let signature: String
        let palette: TVArtworkPalette
    }

    private struct BucketKey: Hashable, Sendable {
        let hue: Int
        let saturation: Int
        let brightness: Int
    }

    private struct Bucket: Sendable {
        var weight = 0.0
        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var saturation = 0.0

        mutating func add(red: Double, green: Double, blue: Double,
                          saturation: Double, weight: Double) {
            self.weight += weight
            self.red += red * weight
            self.green += green * weight
            self.blue += blue * weight
            self.saturation += saturation * weight
        }

        var average: TVArtworkPalette.RGB {
            let divisor = max(weight, .leastNonzeroMagnitude)
            return .init(red: red / divisor, green: green / divisor, blue: blue / divisor)
        }

        var score: Double {
            let divisor = max(weight, .leastNonzeroMagnitude)
            return weight * (0.55 + 0.65 * saturation / divisor)
        }
    }

    private var memoryCache: [String: CacheEntry] = [:]
    private var checkedDiskKeys: Set<String> = []
    private var latestSignature: [String: String] = [:]
    private var inFlight: [String: Task<TVArtworkPalette?, Never>] = [:]

    func clearMemoryCache() {
        memoryCache.removeAll(); checkedDiskKeys.removeAll(); latestSignature.removeAll()
    }

    private var cacheDir: URL {
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let dir = base.appendingPathComponent("PrimuseTVArtworkPalettes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func diskURL(for artworkKey: String) -> URL {
        let name = SHA256.hash(data: Data(artworkKey.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(name).json")
    }

    /// 同一封面只分析一次；封面内容变化时 signature 会改变并自动刷新缓存。
    /// 若旧请求晚于新请求结束，会因为 latestSignature 不匹配而返回 nil，不会回写旧颜色。
    func palette(for data: Data, artworkKey: String) async -> TVArtworkPalette? {
        guard !artworkKey.isEmpty, !data.isEmpty else { return nil }
        let signature = Self.signature(of: data)
        latestSignature[artworkKey] = signature

        if let cached = memoryCache[artworkKey], cached.signature == signature, cached.palette.ambient != nil {
            return cached.palette
        }

        if !checkedDiskKeys.contains(artworkKey) {
            checkedDiskKeys.insert(artworkKey)
            if let storedData = try? Data(contentsOf: diskURL(for: artworkKey)),
               let stored = try? JSONDecoder().decode(CacheEntry.self, from: storedData) {
                memoryCache[artworkKey] = stored
                if stored.signature == signature, stored.palette.ambient != nil { return stored.palette }
            }
        }

        let requestKey = "\(artworkKey)|\(signature)"
        let task: Task<TVArtworkPalette?, Never>
        if let running = inFlight[requestKey] {
            task = running
        } else {
            task = Task.detached(priority: .utility) {
                Self.extractPalette(from: data)
            }
            inFlight[requestKey] = task
        }

        let result = await task.value
        inFlight[requestKey] = nil

        // 同一 artwork key 已经开始处理更新的封面时，丢弃这次旧结果。
        guard latestSignature[artworkKey] == signature else { return nil }
        guard let result else { return nil }

        let entry = CacheEntry(signature: signature, palette: result)
        if memoryCache.count >= 512 { memoryCache.removeAll(keepingCapacity: true); checkedDiskKeys.removeAll(keepingCapacity: true); latestSignature.removeAll(keepingCapacity: true) }
        memoryCache[artworkKey] = entry
        if let encoded = try? JSONEncoder().encode(entry) {
            try? encoded.write(to: diskURL(for: artworkKey), options: .atomic)
        }
        return result
    }

    /// 末尾带取色算法的版本:背景色块的挑法改过后,盘上旧算法的结果对不上签名,按新算法重算一次。
    private nonisolated static func signature(of data: Data) -> String {
        SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined() + "-2"
    }

    /// 48px 缩略图足以获得稳定色场，同时把大封面解码和逐像素计算成本限制在常数级。
    private nonisolated static func extractPalette(from data: Data) -> TVArtworkPalette? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 48,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        var buckets: [BucketKey: Bucket] = [:]
        var ambientPixels: [(UInt8, UInt8, UInt8)] = []
        ambientPixels.reserveCapacity(width * height)
        let centerX = Double(width - 1) / 2
        let centerY = Double(height - 1) / 2
        let maxDistance = max(1, hypot(centerX, centerY))

        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let alpha = Double(pixels[offset + 3]) / 255
                guard alpha >= 0.45 else { continue }

                // CGContext 输出 premultiplied RGBA；恢复原始颜色后再聚类。
                let red = min(1, Double(pixels[offset]) / 255 / alpha)
                let green = min(1, Double(pixels[offset + 1]) / 255 / alpha)
                let blue = min(1, Double(pixels[offset + 2]) / 255 / alpha)
                if alpha > 0.78 {
                    ambientPixels.append((UInt8(red * 255), UInt8(green * 255), UInt8(blue * 255)))
                }
                let hsv = Self.rgbToHSV(red: red, green: green, blue: blue)

                let distance = hypot(Double(x) - centerX, Double(y) - centerY) / maxDistance
                let centerWeight = 1 - min(1, distance)
                var weight = alpha * (0.82 + 0.18 * centerWeight) * (0.35 + 0.65 * hsv.saturation)
                // 纯白边框和纯黑底常占很大面积，但通常不是最能代表封面的颜色。
                if hsv.saturation < 0.08 && (hsv.brightness > 0.92 || hsv.brightness < 0.07) {
                    weight *= 0.24
                }

                let key = BucketKey(
                    hue: min(23, Int(hsv.hue * 24)),
                    saturation: min(3, Int(hsv.saturation * 4)),
                    brightness: min(3, Int(hsv.brightness * 4))
                )
                var bucket = buckets[key, default: Bucket()]
                bucket.add(red: red, green: green, blue: blue,
                           saturation: hsv.saturation, weight: weight)
                buckets[key] = bucket
            }
        }

        let candidates = buckets.values.sorted { $0.score > $1.score }
        guard let first = candidates.first else { return nil }
        let firstRGB = first.average
        let secondRGB = candidates.dropFirst().max { lhs, rhs in
            Self.secondaryScore(lhs, from: firstRGB) < Self.secondaryScore(rhs, from: firstRGB)
        }?.average

        let primary = Self.normalized(firstRGB, minimumLuminance: 0.055, maximumLuminance: 0.22,
                                      minimumBrightness: 0.30, maximumBrightness: 0.68)
        var secondary = Self.normalized(secondRGB ?? firstRGB, minimumLuminance: 0.025,
                                        maximumLuminance: 0.12,
                                        minimumBrightness: 0.16, maximumBrightness: 0.48)
        if Self.distance(primary, secondary) < 0.09 {
            secondary = Self.darkerVariant(of: primary)
        }
        // 背景色块按面积排、往同一族靠(和手机播放页同一套);灰调不再被拉成彩色。
        let ambient = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: ambientPixels).map { color in
            Self.normalized(
                .init(red: color.red, green: color.green, blue: color.blue),
                minimumLuminance: 0.025, maximumLuminance: 0.22,
                minimumBrightness: 0.16, maximumBrightness: 0.68, liftsSaturation: false
            )
        }
        return TVArtworkPalette(primary: primary, secondary: secondary, ambient: ambient)
    }

    private nonisolated static func secondaryScore(_ bucket: Bucket,
                                                    from primary: TVArtworkPalette.RGB) -> Double {
        bucket.score * (0.35 + 1.65 * min(1, distance(primary, bucket.average) * 1.4))
    }

    private nonisolated static func normalized(_ rgb: TVArtworkPalette.RGB,
                                               minimumLuminance: Double,
                                               maximumLuminance: Double,
                                               minimumBrightness: Double,
                                               maximumBrightness: Double,
                                               liftsSaturation: Bool = true) -> TVArtworkPalette.RGB {
        var hsv = rgbToHSV(red: rgb.red, green: rgb.green, blue: rgb.blue)
        if hsv.saturation >= 0.08 {
            hsv.saturation = min(0.82, max(liftsSaturation ? 0.28 : 0, hsv.saturation * 1.08))
        }
        hsv.brightness = min(maximumBrightness, max(minimumBrightness, hsv.brightness))
        var output = hsvToRGB(hue: hsv.hue, saturation: hsv.saturation, brightness: hsv.brightness)

        // sRGB 相对亮度约束：避免亮黄色/白色封面让白色 tvOS 文本失去对比，
        // 也避免黑色封面退化成完全看不见的色场。
        for _ in 0..<12 where relativeLuminance(output) > maximumLuminance {
            output = scaled(output, by: 0.9)
        }
        for _ in 0..<12 where relativeLuminance(output) < minimumLuminance {
            output = scaled(output, by: 1.1)
        }
        return output
    }

    private nonisolated static func darkerVariant(of rgb: TVArtworkPalette.RGB) -> TVArtworkPalette.RGB {
        var hsv = rgbToHSV(red: rgb.red, green: rgb.green, blue: rgb.blue)
        hsv.saturation = min(0.85, hsv.saturation + (hsv.saturation < 0.08 ? 0 : 0.08))
        hsv.brightness = max(0.16, hsv.brightness * 0.55)
        return hsvToRGB(hue: hsv.hue, saturation: hsv.saturation, brightness: hsv.brightness)
    }

    private nonisolated static func distance(_ lhs: TVArtworkPalette.RGB,
                                             _ rhs: TVArtworkPalette.RGB) -> Double {
        hypot(hypot(lhs.red - rhs.red, lhs.green - rhs.green), lhs.blue - rhs.blue)
            / sqrt(3)
    }

    private nonisolated static func relativeLuminance(_ rgb: TVArtworkPalette.RGB) -> Double {
        func linear(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.red) + 0.7152 * linear(rgb.green) + 0.0722 * linear(rgb.blue)
    }

    private nonisolated static func scaled(_ rgb: TVArtworkPalette.RGB,
                                           by factor: Double) -> TVArtworkPalette.RGB {
        .init(red: min(1, rgb.red * factor),
              green: min(1, rgb.green * factor),
              blue: min(1, rgb.blue * factor))
    }

    private nonisolated static func rgbToHSV(red: Double, green: Double, blue: Double)
        -> (hue: Double, saturation: Double, brightness: Double) {
        let maximum = max(red, green, blue)
        let minimum = min(red, green, blue)
        let delta = maximum - minimum
        var hue = 0.0
        if delta > 0 {
            if maximum == red {
                hue = (green - blue) / delta
                if hue < 0 { hue += 6 }
            } else if maximum == green {
                hue = (blue - red) / delta + 2
            } else {
                hue = (red - green) / delta + 4
            }
            hue /= 6
        }
        let saturation = maximum == 0 ? 0 : delta / maximum
        return (hue, saturation, maximum)
    }

    private nonisolated static func hsvToRGB(hue: Double, saturation: Double, brightness: Double)
        -> TVArtworkPalette.RGB {
        guard saturation > 0 else {
            return .init(red: brightness, green: brightness, blue: brightness)
        }
        let position = (hue - floor(hue)) * 6
        let sector = Int(floor(position)) % 6
        let fraction = position - floor(position)
        let p = brightness * (1 - saturation)
        let q = brightness * (1 - saturation * fraction)
        let t = brightness * (1 - saturation * (1 - fraction))
        switch sector {
        case 0: return .init(red: brightness, green: t, blue: p)
        case 1: return .init(red: q, green: brightness, blue: p)
        case 2: return .init(red: p, green: brightness, blue: t)
        case 3: return .init(red: p, green: q, blue: brightness)
        case 4: return .init(red: t, green: p, blue: brightness)
        default: return .init(red: brightness, green: p, blue: q)
        }
    }
}

/// tvOS 封面加载:同步/本机缓存优先，飞牛音乐引用通过共享服务客户端读取，
/// 专辑可回退 iTunes Search，散曲可回退安全的 HTTP(S) 引用；取不到时回到程序化封面。
actor TVArtworkLoader {
    static let shared = TVArtworkLoader()
    private let assets: MetadataAssetStore

    init(assets: MetadataAssetStore = .shared) { self.assets = assets }

    private struct StaticArtworkPreparation: Sendable {
        let displayData: Data
        let mayContainAnimation: Bool
    }

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data?, Never>]
    }

    private struct CachedAnimationDescriptor {
        let generation: String
        let descriptor: ArtworkDescriptor
    }

    private var inFlight: [String: InFlightEntry] = [:]
    private var negativeUntil: [String: Date] = [:]
    private var animationDescriptors: [String: CachedAnimationDescriptor] = [:]
    private var animationDescriptorLRU: [String] = []
    static let negativeCacheTTL: TimeInterval = 5 * 60
    private static let maximumRemoteArtworkBytes = 8 * 1024 * 1024
    private static let maximumAnimatedArtworkBytes =
        ArtworkAnimationLimits.default.maximumCompressedBytes
    private static let maximumSearchResponseBytes = 1 * 1024 * 1024
    /// 矢量封面栅格化的长边,与静态首帧镜像(`staticFirstFrameJPEG`)的默认上限一致。
    private static let vectorArtworkPixelSize = 1_536
    private static let staticAnimationNegativeTTL: TimeInterval = 24 * 60 * 60
    private static let animationDiskCache: ArtworkAnimationDiskCache = {
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let directory = base
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("TVAnimatedArtwork", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        return ArtworkAnimationDiskCache(directory: directory)
    }()
    private static let remoteArtworkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpMaximumConnectionsPerHost = 2
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(
            configuration: config,
            delegate: TVInsecureTLSDelegate(),
            delegateQueue: nil
        )
    }()

    func clearMemoryCaches() {
        negativeUntil.removeAll()
        animationDescriptors.removeAll()
        animationDescriptorLRU.removeAll()
    }

    private var cacheDir: URL {
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        let dir = base.appendingPathComponent("PrimuseTVArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func diskURL(_ key: String) -> URL {
        let h = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(h).jpg")
    }

    /// 按 (artist, album) 取专辑封面 Data;key 用于缓存去重(一般传 albumID)。
    ///
    /// 这是按文本搜索的最后一档,搜到的候选必须对得上专辑名(两边都有歌手时还要
    /// 对上歌手)才会被采用;专辑名为空或是「未知专辑」这类占位值时根本不搜。
    func cover(key: String, artist: String, album: String) async -> Data? {
        guard !Task.isCancelled,
              !key.isEmpty,
              !(artist.isEmpty && album.isEmpty) else { return nil }
        // 旧版本不核对候选、直接收下目录第一条,缓存里可能是别人的专辑封面。
        // 换一个缓存名,旧文件顺手删掉,这些专辑按新规则重新搜一次。
        try? FileManager.default.removeItem(at: diskURL(key))
        let disk = diskURL("validated-album:\(key)")
        if let data = try? Data(contentsOf: disk) {
            let displayData = await preparedStaticArtwork(data)
            guard !Task.isCancelled else { return nil }
            if let displayData {
                if displayData != data {
                    try? displayData.write(to: disk, options: .atomic)
                }
                return displayData
            }
            // Old builds could persist an HTTP error body with a .jpg suffix.
            // It is disposable cache data, so remove it and recover online.
            try? FileManager.default.removeItem(at: disk)
        }
        if isTemporarilyNegative(key) { return nil }
        // 专辑名或歌手不明(空的、「未知」这类占位值)就不按文本搜:只凭一个专辑名,
        // 目录里同名的别人的专辑多得是。
        let placeholders = Self.placeholderNames
        guard let albumName = AlbumArtworkMatchPolicy.searchableName(album, placeholders: placeholders),
              let artistName = AlbumArtworkMatchPolicy.searchableName(artist, placeholders: placeholders) else {
            return nil
        }
        let requestKey = "static-album-search:\(key)"
        let fetched = await deduplicatedFetch(key: requestKey) {
            // 先按刮削设置里启用的封面源搜(与 iPhone 同一份设置和匹配规则),
            // 都没搜到再退回 iTunes 专辑搜索。
            if let scraped = await ArtworkFetchService.shared.searchAlbumCover(
                albumTitle: albumName,
                artistName: artistName
            ) {
                return scraped
            }
            return await Self.fetchITunes(album: albumName, artist: artistName)
        }
        guard !Task.isCancelled else { return nil }
        guard let fetched else {
            markTemporarilyNegative(key)
            return nil
        }
        let prepared = await preparedStaticArtwork(fetched)
        guard !Task.isCancelled else { return nil }
        guard let result = prepared else {
            markTemporarilyNegative(key)
            return nil
        }
        negativeUntil.removeValue(forKey: key)
        try? result.write(to: disk, options: .atomic)
        return result
    }

    func songCover(
        songID: String,
        coverRef: String?,
        fnMusicSourceID: String? = nil,
        fnMusicClient: FnMusicServiceClient? = nil,
        animationCacheKey: String? = nil,
        source: MusicSource? = nil,
        credential: SourceCredential? = nil,
        credentialProvider: (@Sendable () async -> SourceCredential?)? = nil,
        maximumPixels: Int = 480
    ) async -> Data? {
        guard !Task.isCancelled, !songID.isEmpty else { return nil }
        let assets = self.assets
        let ref = coverRef?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourceID = source?.id ?? fnMusicSourceID
        guard let cacheID = SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: ref, maximumPixels: maximumPixels) else {
            guard let data = assets.displayCoverData(songID: songID, reference: coverRef) else { return nil }
            return await preparedSongArtwork(data, songID: songID, animationCacheKey: animationCacheKey)
        }
        if let data = assets.cachedSourceCover(sourceID: sourceID, reference: ref, maximumPixels: maximumPixels, checksAge: false) {
            return await preparedSongArtwork(data, songID: songID, animationCacheKey: animationCacheKey)
        }
        let key = cacheID + "#fresh" + assets.artworkFreshnessToken(sourceID: sourceID)
        func fallback() async -> Data? {
            guard let data = assets.cachedSourceCover(sourceID: sourceID, reference: ref, maximumPixels: 480, allowsStale: true)
                ?? assets.displayCoverData(songID: songID, reference: ref) else { return nil }
            return await preparedSongArtwork(data, songID: songID, animationCacheKey: animationCacheKey)
        }
        if isTemporarilyNegative(key) { return await fallback() }
        let ticket = await assets.beginArtworkLoad(songID: songID, sourceID: sourceID, reference: ref)
        let result = await fetchSongArtwork(reference: ref, sourceID: sourceID, source: source,
            fnMusicClient: fnMusicClient, credential: credential, credentialProvider: credentialProvider,
            maximumPixels: maximumPixels)
        guard !Task.isCancelled, await assets.isCurrentArtworkLoad(ticket) else { return nil }
        guard let result,
              let prepared = await preparedSongArtwork(result, songID: songID, animationCacheKey: animationCacheKey) else {
            // A transfer the network cut off is asked again after a short pause.
            markTemporarilyNegative(key, for: SourceArtworkFailureRetention.shared.suppressionInterval(
                sourceID: sourceID, reference: ref
            ))
            return await fallback()
        }
        negativeUntil.removeValue(forKey: key)
        guard await assets.cacheSourceCover(prepared, songID: songID, sourceID: sourceID,
                                             reference: ref, maximumPixels: maximumPixels, ticket: ticket) else { return nil }
        return prepared
    }

    func refreshFocusedCover(songID: String, reference: String?, source: MusicSource?,
                             fnMusicClient: FnMusicServiceClient?,
                             credentialProvider: (@Sendable () async -> SourceCredential?)?) async {
        guard let reference else { return }
        await assets.refreshFocusedArtwork(songID: songID, sourceID: source?.id, reference: reference) {
            await self.fetchSongArtwork(reference: reference, sourceID: source?.id, source: source,
                fnMusicClient: fnMusicClient, credentialProvider: credentialProvider,
                maximumPixels: 1536, priority: .foreground)
        }
    }

    private func fetchSongArtwork(reference: String, sourceID: String?, source: MusicSource?,
                                  fnMusicClient: FnMusicServiceClient?, credential: SourceCredential? = nil,
                                  credentialProvider: (@Sendable () async -> SourceCredential?)?,
                                  maximumPixels: Int,
                                  priority: ArtworkRequestCoordinator.Priority = .background) async -> Data? {
        let identity = assets.artworkRequestIdentity(sourceID: sourceID, reference: reference,
                                                     maximumBytes: Self.maximumRemoteArtworkBytes)
        let requestPixels = maximumPixels > 480 ? 1536 : 480
        return await ArtworkRequestCoordinator.shared.request(identity: identity, maximumPixels: requestPixels,
                                                               priority: priority) { pixels in
            if let fnMusicClient, FnMusicAPIProtocol.coverID(from: reference) != nil {
                return try? await fnMusicClient.coverData(reference: reference, size: pixels,
                                                        maximumBytes: Self.maximumRemoteArtworkBytes)
            }
            if let source, TVSourceAssetReader.supports(source.type) {
                let resolved = credential != nil ? credential : await credentialProvider?()
                return await TVSourceAssetReader.shared.artworkData(reference: reference, source: source,
                    credential: resolved, maximumBytes: Self.maximumRemoteArtworkBytes, maximumPixels: pixels)
            }
            guard let url = URL(string: reference), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { return nil }
            return await Self.fetchRemoteArtwork(from: url, maximumBytes: Self.maximumRemoteArtworkBytes)
        }
    }

    /// Reads the exact source used by an animated hero without consulting the
    /// single-frame song cache. Direct remote references get the animation
    /// budget; ordinary artwork requests keep their smaller static budget.
    func originalAnimationCandidate(
        songID: String,
        coverRef: String?,
        fnMusicSourceID: String? = nil,
        fnMusicClient: FnMusicServiceClient? = nil,
        requestKey: String
    ) async -> Data? {
        guard !Task.isCancelled,
              !songID.isEmpty,
              !requestKey.isEmpty else { return nil }
        let ref = coverRef?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !ref.isEmpty else { return nil }

        if MetadataAssetStore.shared.isLegacyLocalRef(ref),
           let data = MetadataAssetStore.shared.readCoverData(named: ref),
           data.count <= Self.maximumAnimatedArtworkBytes,
           Self.isImageData(data) {
            return Task.isCancelled ? nil : data
        }

        if FnMusicAPIProtocol.coverID(from: ref) != nil {
            guard let fnMusicClient else { return nil }
            return await deduplicatedFetch(
                key: "hero-fnmusic:\(fnMusicSourceID ?? songID)|\(requestKey)"
            ) {
                guard !Task.isCancelled,
                      let data = try? await fnMusicClient.coverData(
                        reference: ref,
                        size: 2_048,
                        maximumBytes: Self.maximumAnimatedArtworkBytes
                      ),
                      !Task.isCancelled,
                      data.count <= Self.maximumAnimatedArtworkBytes,
                      Self.isImageData(data) else {
                    return nil
                }
                return data
            }
        }

        guard let url = URL(string: ref),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return await deduplicatedFetch(key: "hero-http:\(requestKey)") {
            await Self.fetchRemoteArtwork(
                from: url,
                maximumBytes: Self.maximumAnimatedArtworkBytes
            )
        }
    }

    func cachedAnimation(
        forKey key: String
    ) async -> ArtworkAnimationDiskCache.DetailedLookupResult? {
        guard !key.isEmpty else { return nil }
        return try? await Self.animationDiskCache.detailedLookup(forKey: key)
    }

    func cacheValidatedAnimation(_ data: Data, forKey key: String) async -> String? {
        guard !key.isEmpty else { return nil }
        removeAnimationDescriptor(forKey: key)
        return try? await Self.animationDiskCache.storeAsset(data, forKey: key)
    }

    func cachedAnimationDescriptor(
        forKey key: String,
        generation: String
    ) -> ArtworkDescriptor? {
        guard let cached = animationDescriptors[key],
              cached.generation == generation else { return nil }
        animationDescriptorLRU.removeAll(where: { $0 == key })
        animationDescriptorLRU.append(key)
        return cached.descriptor
    }

    func cacheAnimationDescriptor(
        _ descriptor: ArtworkDescriptor,
        forKey key: String,
        generation: String
    ) {
        guard !key.isEmpty, !generation.isEmpty else { return }
        animationDescriptors[key] = CachedAnimationDescriptor(
            generation: generation,
            descriptor: descriptor
        )
        animationDescriptorLRU.removeAll(where: { $0 == key })
        animationDescriptorLRU.append(key)
        while animationDescriptorLRU.count > 32 {
            let evictedKey = animationDescriptorLRU.removeFirst()
            animationDescriptors.removeValue(forKey: evictedKey)
        }
    }

    func recordStaticAnimationResult(
        forKey key: String,
        matchingGeneration generation: String? = nil
    ) async {
        guard !key.isEmpty else { return }
        let now = Date()
        let expiresAt = now.addingTimeInterval(Self.staticAnimationNegativeTTL)
        let stored: Bool
        if let generation {
            stored = (try? await Self.animationDiskCache.replaceAssetWithNegative(
                forKey: key,
                matchingGeneration: generation,
                expiresAt: expiresAt,
                now: now
            )) ?? false
        } else {
            stored = (try? await Self.animationDiskCache.storeNegativeIfAssetMissing(
                forKey: key,
                expiresAt: expiresAt,
                now: now
            )) ?? false
        }
        if stored,
           generation == nil || animationDescriptors[key]?.generation == generation {
            removeAnimationDescriptor(forKey: key)
        }
    }

    func removeAnimationEntry(forKey key: String) async {
        guard !key.isEmpty else { return }
        removeAnimationDescriptor(forKey: key)
        try? await Self.animationDiskCache.removeValue(forKey: key)
    }

    func preparedAlbumArtwork(
        _ data: Data,
        albumID: String,
        animationCacheKey: String?
    ) async -> Data? {
        guard let displayData = await preparedStaticArtwork(
            data,
            animationCacheKey: animationCacheKey
        ) else { return nil }
        if displayData != data {
            _ = await MetadataAssetStore.shared.storeAlbumCover(
                displayData,
                forAlbumID: albumID
            )
        }
        guard !Task.isCancelled else { return nil }
        return displayData
    }

    func preparedHeroFallback(_ data: Data) async -> Data? {
        await preparedStaticArtwork(data)
    }

    /// The ordinary artwork cache is deliberately single-frame. Static surfaces
    /// never inspect frame metadata; animation-capable containers are retained
    /// as bounded candidates for a hero surface and mirrored from frame zero.
    private func preparedStaticArtwork(
        _ data: Data,
        animationCacheKey: String? = nil
    ) async -> Data? {
        let preparationTask = Task.detached(priority: .utility) {
            Self.prepareStaticArtwork(data)
        }
        let preparation = await withTaskCancellationHandler {
            await preparationTask.value
        } onCancel: {
            preparationTask.cancel()
        }
        guard !Task.isCancelled, let preparation else { return nil }
        if preparation.mayContainAnimation,
           let animationCacheKey,
           !animationCacheKey.isEmpty {
            await preserveAnimationCandidate(data, forKey: animationCacheKey)
        }
        guard !Task.isCancelled else { return nil }
        return preparation.displayData
    }

    private nonisolated static func prepareStaticArtwork(
        _ data: Data
    ) -> StaticArtworkPreparation? {
        // 音乐源给的矢量封面(镜像电台的台标里有)ImageIO 解不了,先画成透明底 PNG,
        // 之后的缓存与显示都按位图走;iPhone / Mac 的 `CachedArtworkView` 解码时同样先栅格化。
        if SVGImageSupport.looksLikeSVG(data) {
            guard let rasterized = SVGArtworkRasterizer.pngData(
                from: data,
                maximumPixelSize: vectorArtworkPixelSize
            ), isImageData(rasterized) else { return nil }
            return StaticArtworkPreparation(displayData: rasterized, mayContainAnimation: false)
        }
        guard isImageData(data) else { return nil }
        let mayContainAnimation = isAnimationContainerCandidate(data)
        let displayData: Data
        if mayContainAnimation {
            guard let mirror = ArtworkImageCompatibility.staticFirstFrameJPEG(from: data) else {
                return nil
            }
            displayData = mirror
        } else {
            displayData = data
        }
        return StaticArtworkPreparation(
            displayData: displayData,
            mayContainAnimation: mayContainAnimation
        )
    }

    private func preparedSongArtwork(
        _ data: Data,
        songID: String,
        animationCacheKey: String?
    ) async -> Data? {
        guard let displayData = await preparedStaticArtwork(
            data,
            animationCacheKey: animationCacheKey
        ) else { return nil }
        guard !Task.isCancelled else { return nil }
        return displayData
    }

    private func preserveAnimationCandidate(_ data: Data, forKey key: String) async {
        do {
            _ = try await Self.animationDiskCache.storeAssetIfValueMissing(
                data,
                forKey: key
            )
        } catch {
            // A disposable animation cache failure must not hide static artwork.
        }
    }

    private func removeAnimationDescriptor(forKey key: String) {
        animationDescriptors.removeValue(forKey: key)
        animationDescriptorLRU.removeAll(where: { $0 == key })
    }

    private func deduplicatedFetch(
        key: String,
        operation: @Sendable @escaping () async -> Data?
    ) async -> Data? {
        let waiterID = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                registerWaiter(
                    waiterID,
                    for: key,
                    operation: operation,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, for: key) }
        }
        return Task.isCancelled ? nil : result
    }

    private func registerWaiter(
        _ waiterID: UUID,
        for key: String,
        operation: @Sendable @escaping () async -> Data?,
        continuation: CheckedContinuation<Data?, Never>
    ) {
        if var entry = inFlight[key] {
            entry.waiters[waiterID] = continuation
            inFlight[key] = entry
            return
        }

        let operationID = UUID()
        let task = Task<Void, Never> {
            let result = await ArtworkRequestCoordinator.shared.request(identity: "tv:" + key, maximumPixels: 1536) { _ in
                await operation()
            }
            self.completeFetch(result, for: key, operationID: operationID)
        }
        inFlight[key] = InFlightEntry(
            id: operationID,
            task: task,
            waiters: [waiterID: continuation]
        )
    }

    private func cancelWaiter(_ waiterID: UUID, for key: String) {
        guard var entry = inFlight[key],
              let continuation = entry.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(returning: nil)
        guard entry.waiters.isEmpty else {
            inFlight[key] = entry
            return
        }
        inFlight[key] = nil
        entry.task.cancel()
    }

    private func completeFetch(_ result: Data?, for key: String, operationID: UUID) {
        guard let entry = inFlight[key], entry.id == operationID else { return }
        inFlight[key] = nil
        for continuation in entry.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func isTemporarilyNegative(_ key: String) -> Bool {
        guard let expiry = negativeUntil[key] else { return false }
        if expiry > Date() { return true }
        negativeUntil.removeValue(forKey: key)
        return false
    }

    private func markTemporarilyNegative(_ key: String, for interval: TimeInterval = TVArtworkLoader.negativeCacheTTL) {
        negativeUntil[key] = Date().addingTimeInterval(interval)
    }

    /// 界面里显示成「未知艺术家」之类的占位名,拿去搜索前当作没有。
    private static let placeholderNames: Set<String> = ArtworkFetchService.albumSearchPlaceholders.union([
        PMString("ext.tv.unknownArtist"),
    ])

    /// iTunes 专辑搜索兜底。目录按相关度排序,搜不到时第一条往往是毫不相干的热门
    /// 专辑,所以多取几条,逐条核对专辑名与歌手,挑最可信的一条;一条都对不上就不要。
    private static func fetchITunes(album: String, artist: String) async -> Data? {
        let term = "\(artist) \(album)"
        guard !term.isEmpty,
              var comps = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "entity", value: "album"),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let url = comps.url else { return nil }
        do {
            let data = try await fetchSearchResponse(from: url)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let results = json?["results"] as? [[String: Any]] ?? []
            guard let index = AlbumArtworkMatchPolicy.bestMatchIndex(
                requestedAlbum: album,
                requestedArtist: artist,
                candidates: results.map { result -> (album: String?, artist: String?) in
                    (result["collectionName"] as? String, result["artistName"] as? String)
                }
            ),
                  let art = results[index]["artworkUrl100"] as? String else { return nil }
            plog("🖼️ TV album cover matched '\(album)' / '\(artist)' → '\(results[index]["collectionName"] as? String ?? "-")' / '\(results[index]["artistName"] as? String ?? "-")'")
            let hi = art.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            guard let imgURL = URL(string: hi),
                  let scheme = imgURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  imgURL.host?.isEmpty == false,
                  imgURL.user == nil,
                  imgURL.password == nil else { return nil }
            return await fetchRemoteArtwork(
                from: imgURL,
                maximumBytes: maximumRemoteArtworkBytes
            )
        } catch {
            return nil
        }
    }

    private nonisolated static func fetchSearchResponse(from url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 12
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // 和刮削、播客目录共用 Apple 目录的额度:那边正被限流时这里不再去撞。
        guard let quota = RequestQuota.appleCatalog(for: url) else { throw URLError(.badURL) }
        let session = remoteArtworkSession
        let maximumBytes = maximumSearchResponseBytes
        let (data, http) = try await RequestQuotaRegistry.shared.execute(
            for: quota, replay: .idempotent, timeout: request.timeoutInterval
        ) { [request] in
            try await StreamResolverHTTPTransport.data(
                for: request,
                session: session,
                maximumBytes: maximumBytes
            )
        }
        guard let finalURL = http.url,
              let scheme = finalURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              finalURL.host?.isEmpty == false,
              finalURL.user == nil,
              finalURL.password == nil else {
            throw URLError(.badServerResponse)
        }
        guard !data.isEmpty else { throw URLError(.zeroByteResource) }
        return data
    }

    private nonisolated static func fetchRemoteArtwork(
        from url: URL,
        maximumBytes: Int
    ) async -> Data? {
        guard maximumBytes > 0 else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 12
        request.httpShouldHandleCookies = false
        request.setValue("image/avif,image/webp,image/*,*/*;q=0.5", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await StreamResolverHTTPTransport.data(
                for: request,
                session: remoteArtworkSession,
                maximumBytes: maximumBytes
            )
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let finalURL = http.url,
                  let finalScheme = finalURL.scheme?.lowercased(),
                  finalScheme == "http" || finalScheme == "https",
                  finalURL.host?.isEmpty == false,
                  finalURL.user == nil,
                  finalURL.password == nil else {
                return nil
            }

            if let mime = response.mimeType?.lowercased(),
               !mime.hasPrefix("image/"),
               mime != "application/octet-stream" {
                return nil
            }

            return isImageData(data) ? data : nil
        } catch {
            return nil
        }
    }

    private nonisolated static func isImageData(_ data: Data) -> Bool {
        ArtworkImageCompatibility.isCompleteImage(data)
    }

    nonisolated static func isAnimationContainerCandidate(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier) else { return false }
        if type.conforms(to: .gif) { return true }
        if type.conforms(to: .png) {
            return pngContainsAnimationControl(data)
        }
        if type.conforms(to: .webP) {
            return webPContainsAnimationChunk(data)
        }
        return false
    }

    private nonisolated static func pngContainsAnimationControl(_ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress,
                  rawBuffer.count >= 20,
                  bytes[0] == 0x89,
                  bytes[1] == 0x50,
                  bytes[2] == 0x4E,
                  bytes[3] == 0x47,
                  bytes[4] == 0x0D,
                  bytes[5] == 0x0A,
                  bytes[6] == 0x1A,
                  bytes[7] == 0x0A else { return false }

            var offset = 8
            while offset <= rawBuffer.count - 12 {
                let payloadLength = Int(readUInt32BigEndian(bytes, at: offset))
                guard payloadLength <= rawBuffer.count - offset - 12 else { return false }
                let typeOffset = offset + 4
                if matchesFourCC(bytes, at: typeOffset, 0x61, 0x63, 0x54, 0x4C) {
                    return true // acTL
                }
                if matchesFourCC(bytes, at: typeOffset, 0x49, 0x44, 0x41, 0x54)
                    || matchesFourCC(bytes, at: typeOffset, 0x49, 0x45, 0x4E, 0x44) {
                    return false // APNG requires acTL before the first IDAT.
                }
                offset += payloadLength + 12
            }
            return false
        }
    }

    private nonisolated static func webPContainsAnimationChunk(_ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let bytes = rawBuffer.bindMemory(to: UInt8.self).baseAddress,
                  rawBuffer.count >= 20,
                  matchesFourCC(bytes, at: 0, 0x52, 0x49, 0x46, 0x46), // RIFF
                  matchesFourCC(bytes, at: 8, 0x57, 0x45, 0x42, 0x50) else { return false } // WEBP

            let declaredPayloadLength = Int(readUInt32LittleEndian(bytes, at: 4))
            guard declaredPayloadLength <= rawBuffer.count - 8 else { return false }
            let containerEnd = declaredPayloadLength + 8
            var offset = 12
            while offset <= containerEnd - 8 {
                if matchesFourCC(bytes, at: offset, 0x41, 0x4E, 0x49, 0x4D)
                    || matchesFourCC(bytes, at: offset, 0x41, 0x4E, 0x4D, 0x46) {
                    return true // ANIM / ANMF
                }
                let payloadLength = Int(readUInt32LittleEndian(bytes, at: offset + 4))
                guard payloadLength <= containerEnd - offset - 8 else { return false }
                offset += 8 + payloadLength + (payloadLength & 1)
            }
            return false
        }
    }

    private nonisolated static func matchesFourCC(
        _ bytes: UnsafePointer<UInt8>,
        at offset: Int,
        _ a: UInt8,
        _ b: UInt8,
        _ c: UInt8,
        _ d: UInt8
    ) -> Bool {
        bytes[offset] == a
            && bytes[offset + 1] == b
            && bytes[offset + 2] == c
            && bytes[offset + 3] == d
    }

    private nonisolated static func readUInt32BigEndian(
        _ bytes: UnsafePointer<UInt8>,
        at offset: Int
    ) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private nonisolated static func readUInt32LittleEndian(
        _ bytes: UnsafePointer<UInt8>,
        at offset: Int
    ) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// 缓存的封面被换掉之后(文件夹里的封面图原地换了内容),已经显示着的封面要重读。
/// 按歌曲 id / 专辑 id 记次数,只有点到的格子身份变了、重新取图。
@MainActor
@Observable
final class TVArtworkRefresh {
    static let shared = TVArtworkRefresh()

    private(set) var revision = 0
    @ObservationIgnored private var counts: [String: Int] = [:]

    func count(for id: String?) -> Int {
        _ = revision
        guard let id, !id.isEmpty else { return 0 }
        return counts[id] ?? 0
    }

    func refresh(_ ids: some Sequence<String>) {
        var touched = false
        for id in ids where !id.isEmpty {
            counts[id, default: 0] &+= 1
            touched = true
        }
        if touched { revision &+= 1 }
    }
}

/// 封面视图:加载到真实封面就显示,否则用程序化封面占位/兜底。
struct TVArtworkView: View {
    @Environment(\.tvAlbumPagePixels) private var pagePixels
    @Environment(\.tvHomeMainCover) private var homeMainCover
    @Environment(TVStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityPlayAnimatedImages) private var playAnimatedImages
    @AppStorage(PlayerAppearancePreferences.animatedArtworkEnabledKey)
    private var animatedArtworkEnabled = PlayerAppearancePreferences.animatedArtworkEnabledByDefault

    var coverKey: String          // 缓存键(专辑 id)
    private var requestedSongID: String? = nil
    private var requestedCoverRef: String? = nil
    @State private var albumSong: TVArtworkOwner?

    private var sourceArtworkSong: Song? {
        if let id = requestedSongID, !id.isEmpty { return store.playableSong(id: id) }
        if albumSong?.id == coverKey { return albumSong?.song }
        if case .resolved(let memoized) = TVAlbumArtworkSongs.cachedPreferredSongResolution(forAlbumID: coverKey, in: store.library) {
            return memoized
        }
        return nil
    }

    private var songID: String? { requestedSongID ?? sourceArtworkSong?.id }
    private var coverRef: String? { requestedCoverRef ?? sourceArtworkSong?.coverArtFileName }
    var artist: String
    var album: String
    // 程序化兜底参数
    var tint: Color
    var tint2: Color
    var glyph: String
    var placeholderKind: TVArtworkPlaceholderKind = .music
    var size: CGFloat
    var height: CGFloat? = nil
    var radius: CGFloat = 0
    var maxSampleSide: CGFloat? = nil
    var presentationRole: ArtworkPresentationRole = .staticFirstFrame
    var animationRequiresPlayback = false
    var isPlaying = true
    var isAnimationVisible = true
    var onResolutionChange: (Bool) -> Void = { _ in }
    /// 书籍封面位,见 `bookCoverLayout(_:)`。
    private var fitsWholeArtwork = false

    @State private var image: UIImage? = nil
    @State private var animatedArtworkData: Data? = nil
    @State private var animatedArtworkDescriptor: ArtworkDescriptor? = nil
    @State private var animatedArtworkContentKey: String? = nil
    @State private var animatedArtworkDiskKey: String? = nil
    @State private var loadedArtworkAnimationDiskKey: String? = nil
    @State private var loadedIdentity: String? = nil
    @State private var activeIdentity: String? = nil
    @State private var paletteAppliedIdentity: String? = nil
    @State private var retryRevision = 0
    @State private var animationPolicyRevision = 0

    private var thumbnailPixels: Int {
        if homeMainCover { return SubsonicArtworkPolicy.fullResolutionPixels }
        let base = max(size, height ?? size)
        let side = min(base, maxSampleSide.flatMap { $0 > 0 ? $0 : nil } ?? base)
        return min(pagePixels ?? 1_536, max(1, Int((side * 2).rounded(.up))))
    }

    private var artworkIdentity: String { resolvedArtworkIdentity(song: sourceArtworkSong, override: albumArtworkOverride) }

    private func resolvedArtworkIdentity(song: Song?, override: LibraryArtworkOverrideResolution?) -> String {
        let resolvedSongID = requestedSongID ?? song?.id
        let resolvedCoverRef = requestedCoverRef ?? song?.coverArtFileName
        let overrideSuffix = albumArtworkOverrideIdentity(for: override).map { "|override:\($0)" } ?? ""
        let refreshSuffix = self.refreshSuffix(songID: resolvedSongID) + "|fresh:" + MetadataAssetStore.shared.artworkFreshnessToken(
            sourceID: song?.sourceID, reference: resolvedCoverRef
        ) + "|pixels:\(thumbnailPixels)" + (homeMainCover ? "|home" : "")
        if !coverKey.isEmpty {
            guard let resolvedSongID, !resolvedSongID.isEmpty else { return "album:\(coverKey)\(overrideSuffix)\(refreshSuffix)" }
            return "album:\(coverKey)|song:\(resolvedSongID)|\(resolvedCoverRef ?? "")\(overrideSuffix)\(refreshSuffix)"
        }
        guard let resolvedSongID, !resolvedSongID.isEmpty else { return "" }
        return "song:\(resolvedSongID)|\(resolvedCoverRef ?? "")\(refreshSuffix)"
    }

    private func refreshSuffix(songID: String?) -> String {
        let refresh = TVArtworkRefresh.shared
        let count = refresh.count(for: songID) &+ refresh.count(for: coverKey)
        return count == 0 ? "" : "|refresh:\(count)"
    }

    private var animationPlaybackPolicy: ArtworkAnimationPolicy {
        ArtworkAnimationPolicy(
            isEnabled: animatedArtworkEnabled, presentationRole: presentationRole,
            isVisible: isAnimationVisible, isSceneActive: scenePhase == .active,
            requiresPlayback: animationRequiresPlayback, isPlaying: isPlaying,
            reduceMotion: reduceMotion, playAnimatedImages: playAnimatedImages,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalCondition: Self.thermalCondition(ProcessInfo.processInfo.thermalState)
        )
    }

    private var artworkTaskIdentity: String { resolvedTaskIdentity(song: sourceArtworkSong, override: albumArtworkOverride) }

    private func resolvedTaskIdentity(song: Song?, override: LibraryArtworkOverrideResolution?) -> String {
        let songKey = resolvedSongSourceAnimationDiskKey(song: song)
        let albumKey = resolvedAlbumSourceAnimationDiskKey(override: override)
        let preferredKey = resolvedPreferredAnimationDiskKey(song: song, override: override, songKey: songKey, albumKey: albumKey)
        var components = [
            resolvedArtworkIdentity(song: song, override: override),
            String(store.sourcesRevision), String(retryRevision), presentationRole.rawValue,
            songKey, albumKey, preferredKey,
        ]
        guard presentationRole == .animatedHero else { return components.joined(separator: "|") }
        components.append(contentsOf: [
            String(animatedArtworkEnabled), String(isAnimationVisible), String(animationRequiresPlayback),
            String(isPlaying), String(scenePhase == .active), String(reduceMotion), String(playAnimatedImages),
            String(ProcessInfo.processInfo.isLowPowerModeEnabled),
            Self.thermalCondition(ProcessInfo.processInfo.thermalState).rawValue, String(animationPolicyRevision),
        ])
        return components.joined(separator: "|")
    }

    private var songSourceAnimationDiskKey: String { resolvedSongSourceAnimationDiskKey(song: sourceArtworkSong) }

    private func resolvedSongSourceAnimationDiskKey(song: Song?) -> String {
        songAnimationDiskKey(
            songID: requestedSongID ?? song?.id, sourceID: song?.sourceID,
            coverRef: requestedCoverRef ?? song?.coverArtFileName, sourceRevision: song?.revision
        )
    }

    private var albumSourceAnimationDiskKey: String { resolvedAlbumSourceAnimationDiskKey(override: albumArtworkOverride) }

    private func resolvedAlbumSourceAnimationDiskKey(override: LibraryArtworkOverrideResolution?) -> String {
        guard !coverKey.isEmpty else { return "" }
        return ["tv-source-v3", "album", coverKey, albumArtworkOverrideIdentity(for: override) ?? "automatic"].joined(separator: "\u{1F}")
    }

    private var hasServerCoverReference: Bool { resolvedHasServerCoverReference(song: sourceArtworkSong) }

    private func resolvedHasServerCoverReference(song: Song?) -> Bool {
        SourceArtworkPolicy.hasReference(sourceID: song?.sourceID, reference: requestedCoverRef ?? song?.coverArtFileName)
    }

    private var preferredAnimationDiskKey: String {
        let song = sourceArtworkSong
        let override = albumArtworkOverride
        return resolvedPreferredAnimationDiskKey(
            song: song, override: override,
            songKey: resolvedSongSourceAnimationDiskKey(song: song),
            albumKey: resolvedAlbumSourceAnimationDiskKey(override: override)
        )
    }

    private func resolvedPreferredAnimationDiskKey(
        song: Song?, override: LibraryArtworkOverrideResolution?, songKey: String, albumKey: String
    ) -> String {
        if let override, case .uploaded(let contentID) = override { return uploadedAnimationDiskKey(contentID: contentID) }
        if let override, case .selectedSong(let selectedSongID) = override,
           let selectedSong = store.library.song(id: selectedSongID) {
            return songAnimationDiskKey(for: selectedSong)
        }
        if TVAlbumCoverFallbackPolicy.prefersCachedAlbumCoverBeforeSongSource(
            presentationRole: presentationRole, coverKey: albumKey, sourceID: song?.sourceID, coverRef: requestedCoverRef ?? song?.coverArtFileName
        ) {
            return albumKey
        }
        return !songKey.isEmpty ? songKey : albumKey
    }

    private func songAnimationDiskKey(for song: Song) -> String {
        songAnimationDiskKey(
            songID: song.id,
            sourceID: song.sourceID,
            coverRef: song.coverArtFileName,
            sourceRevision: song.revision
        )
    }

    private func songAnimationDiskKey(
        songID: String?,
        sourceID: String?,
        coverRef: String?,
        sourceRevision: String?
    ) -> String {
        guard let songID, !songID.isEmpty else { return "" }
        let components = [
            "tv-source-v3",
            "song",
            sourceID ?? "",
            songID,
            coverRef ?? "",
            sourceRevision ?? "",
            MetadataAssetStore.shared.artworkFreshnessToken(sourceID: sourceID, reference: coverRef),
        ]
        return components.joined(separator: "\u{1F}")
    }

    private func uploadedAnimationDiskKey(contentID: String) -> String {
        ["tv-source-v3", "upload", contentID].joined(separator: "\u{1F}")
    }

    private var paletteKey: String {
        !coverKey.isEmpty ? coverKey : "song:\(songID ?? "")"
    }

    private var albumArtworkOverride: LibraryArtworkOverrideResolution? {
        guard !coverKey.isEmpty else { return nil }
        return store.library.artworkPresentation(
            for: LibraryArtworkOwner(kind: .album, id: coverKey)
        ).resolution
    }

    private var albumArtworkOverrideIdentity: String? { albumArtworkOverrideIdentity(for: albumArtworkOverride) }

    private func albumArtworkOverrideIdentity(for override: LibraryArtworkOverrideResolution?) -> String? {
        guard let override else { return nil }
        switch override {
        case .automatic: return "automatic:\(store.library.artworkOverrideRevision)"
        case .selectedSong(let songID): return "song:\(songID):\(store.library.artworkOverrideRevision)"
        case .uploaded(let contentID): return "upload:\(contentID):\(store.library.artworkOverrideRevision)"
        }
    }

    static func isSongScopedPalette(coverKey: String, requestedSongID: String?, resolvedSongID: String?, override: LibraryArtworkOverrideResolution?) -> Bool {
        let usesAlbumOverride = switch override { case .uploaded, .selectedSong: true; case .automatic, nil: false }
        return !usesAlbumOverride && (coverKey.isEmpty || requestedSongID?.isEmpty == false) && resolvedSongID?.isEmpty == false
    }

    private func hasCachedPalette(resolvedSongID: String?, override: LibraryArtworkOverrideResolution?) -> Bool {
        if Self.isSongScopedPalette(coverKey: coverKey, requestedSongID: requestedSongID, resolvedSongID: resolvedSongID, override: override), let resolvedSongID { return store.artworkColors(forSongID: resolvedSongID) != nil }
        return !coverKey.isEmpty ? store.artworkPalettes[coverKey] != nil : (resolvedSongID.map { !$0.isEmpty && store.artworkColors(forSongID: $0) != nil } ?? false)
    }

    var body: some View {
        let h = height ?? size
        let maxPixels = thumbnailPixels
        let resolvedSong = sourceArtworkSong
        let resolvedOverride = albumArtworkOverride
        let ownerKnown: Bool = if albumSong?.id == coverKey { true }
        else if !coverKey.isEmpty, (requestedSongID ?? "").isEmpty,
                case .resolved = TVAlbumArtworkSongs.cachedPreferredSongResolution(forAlbumID: coverKey, in: store.library) { true }
        else { false }
        let waitingForOwner = !coverKey.isEmpty && (requestedSongID ?? "").isEmpty
            && resolvedOverride == .automatic && !ownerKnown
        let resolvedSongID = requestedSongID ?? resolvedSong?.id
        let resolvedCoverRef = requestedCoverRef ?? resolvedSong?.coverArtFileName
        let currentIdentity = resolvedArtworkIdentity(song: resolvedSong, override: resolvedOverride)
        let currentTaskIdentity = resolvedTaskIdentity(song: resolvedSong, override: resolvedOverride)
        let decodedKey = TVDecodedArtworkCache.shared.songDecodedKey(identity: currentIdentity, songID: resolvedSongID, coverRef: resolvedCoverRef, coverKey: coverKey, override: resolvedOverride, maxPixels: maxPixels)
        let displayed = image ?? TVDecodedArtworkCache.shared.image(forKey: decodedKey)
        ZStack {
            if let displayed, fitsWholeArtwork {
                Color.clear.overlay { Image(uiImage: displayed).resizable().scaledToFill() }.clipped()
                    .blur(radius: max(10, size * 0.08), opaque: true).overlay(Color.black.opacity(0.18))
                Image(uiImage: displayed).resizable().scaledToFit().shadow(color: .black.opacity(0.3), radius: 6, y: 2)
            } else if let displayed {
                if let animatedArtworkData, let animatedArtworkDescriptor {
                    AnimatedArtworkDataView(
                        data: animatedArtworkData, descriptor: animatedArtworkDescriptor,
                        cacheKey: animatedArtworkContentKey ?? currentIdentity,
                        presentationRole: presentationRole, isVisible: isAnimationVisible,
                        requiresPlayback: animationRequiresPlayback, isPlaying: isPlaying,
                        maximumPixelSize: maxPixels
                    ) { Image(uiImage: displayed).resizable().scaledToFill() }
                } else {
                    Image(uiImage: displayed).resizable().scaledToFill()
                }
            } else {
                TVMusicPlaceholder(tint: tint, tint2: tint2, kind: placeholderKind, size: size, height: h)
            }
        }
        .frame(width: size, height: h)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(TVColor.cardBorder, lineWidth: 1) }
        .tvArtworkOwner(requestedSongID?.isEmpty == false ? nil : .album(coverKey), in: store.library, into: $albumSong)
        .task(id: waitingForOwner ? nil : currentTaskIdentity) {
            guard !waitingForOwner, scenePhase != .background else { return }
            let taskIdentity = currentTaskIdentity
            let identity = currentIdentity
            let songKey = resolvedSongSourceAnimationDiskKey(song: resolvedSong)
            let albumKey = resolvedAlbumSourceAnimationDiskKey(override: resolvedOverride)
            let currentAnimationKey = resolvedPreferredAnimationDiskKey(song: resolvedSong, override: resolvedOverride, songKey: songKey, albumKey: albumKey)
            if !animationPlaybackPolicy.displayMode.preservesDynamicArtwork { clearAnimatedArtworkState() }
            guard !identity.isEmpty else {
                activeIdentity = nil; loadedIdentity = nil; paletteAppliedIdentity = nil
                image = nil; loadedArtworkAnimationDiskKey = nil; clearAnimatedArtworkState(); onResolutionChange(false)
                return
            }
            if !animationPlaybackPolicy.shouldAnimate, presentationRole == .staticFirstFrame,
               (pagePixels != nil || maxSampleSide != nil || size < 220 || hasCachedPalette(resolvedSongID: resolvedSongID, override: resolvedOverride)),
               let cached = TVDecodedArtworkCache.shared.image(forKey: decodedKey) {
                activeIdentity = identity; loadedIdentity = identity; paletteAppliedIdentity = identity
                image = cached; onResolutionChange(true)
                return
            }
            if !animationPlaybackPolicy.shouldAnimate, presentationRole == .staticFirstFrame,
               image == nil, let remaining = TVArtworkMissMemo.remainingTTL(for: taskIdentity) {
                activeIdentity = identity; loadedIdentity = identity; onResolutionChange(false)
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard activeIdentity == identity, artworkTaskIdentity == taskIdentity, image == nil, !Task.isCancelled else { return }
                retryRevision &+= 1
                return
            }
            if loadedIdentity == identity, image != nil, paletteAppliedIdentity == identity,
               loadedArtworkAnimationDiskKey == currentAnimationKey {
                guard animationPlaybackPolicy.shouldAnimate else { return }
                if await resolveAnimatedArtwork(candidateData: nil, identity: identity, taskIdentity: taskIdentity, diskKey: currentAnimationKey) {
                    return
                }
            }
            // 身份变了:先清掉上一张封面,回到程序化占位再取新图。
            let identityChanged = activeIdentity != identity
            activeIdentity = identity
            if identityChanged {
                paletteAppliedIdentity = nil; image = nil; loadedArtworkAnimationDiskKey = nil
                clearAnimatedArtworkState()
            }

            if await acceptOriginalHeroArtwork(identity: identity, taskIdentity: taskIdentity, diskKey: currentAnimationKey) {
                return
            }

            if let resolvedOverride {
                switch resolvedOverride {
                case .uploaded(let contentID):
                    if let data = await MetadataAssetStore.tvCustomArtworkData(contentID: contentID),
                       await accept(data, identity: identity, taskIdentity: taskIdentity, paletteKey: paletteKey,
                                    animationDiskKey: uploadedAnimationDiskKey(contentID: contentID), animationCandidateIsOriginal: true) {
                        return
                    }
                case .selectedSong(let selectedSongID):
                    if let selectedSong = store.library.song(id: selectedSongID) {
                        let selKey = songAnimationDiskKey(for: selectedSong)
                        if let data = await store.songArtworkData(
                            songID: selectedSong.id, coverRef: selectedSong.coverArtFileName,
                            animationCacheKey: selKey, maximumPixels: maxPixels
                        ), await accept(data, identity: identity, taskIdentity: taskIdentity, paletteKey: paletteKey, animationDiskKey: selKey) {
                            return
                        }
                    }
                case .automatic:
                    break
                }
            }

            let targetPixels = TVAlbumArtworkSongs.targetPixels(
                pagePixels: pagePixels, role: presentationRole, maxPixels: maxPixels
            )
            if TVAlbumCoverFallbackPolicy.prefersCachedAlbumCoverBeforeSongSource(
                presentationRole: presentationRole, coverKey: coverKey, sourceID: resolvedSong?.sourceID, coverRef: coverRef
               ),
               let cached = await MetadataAssetStore.shared.cachedAlbumCover(forAlbumID: coverKey),
               let data = await TVArtworkLoader.shared.preparedAlbumArtwork(cached, albumID: coverKey, animationCacheKey: albumSourceAnimationDiskKey),
               await accept(data, identity: identity, taskIdentity: taskIdentity, paletteKey: paletteKey, animationDiskKey: albumSourceAnimationDiskKey) {
                return
            }
            if let songID, !songID.isEmpty {
                // ② 再查歌曲自身缓存/安全远程引用，避免准确散曲封面被模糊专辑搜索覆盖。
                let songAnimationKey = songSourceAnimationDiskKey
                let isSongScoped = Self.isSongScopedPalette(coverKey: coverKey, requestedSongID: requestedSongID, resolvedSongID: songID, override: resolvedOverride)
                let targetPaletteKey = isSongScoped ? "song:\(songID)" : paletteKey
                if let data = await store.songArtworkData(
                    songID: songID, coverRef: coverRef, animationCacheKey: songAnimationKey,
                    sourceID: resolvedSong?.sourceID, maximumPixels: targetPixels
                ), await accept(data, identity: identity, taskIdentity: taskIdentity,
                                paletteKey: targetPaletteKey, animationDiskKey: songAnimationKey, songScoped: isSongScoped) {
                    return
                }
                // 借来兜底的那首读不出封面时换专辑里另一首有封面的歌,
                // 不让一首歌拖累整张专辑(与 iPhone、Mac 的专辑卡片一致)。整张专辑的行在主线程外读(`TVAlbumArtworkSongs`)。
                if requestedSongID == nil, !coverKey.isEmpty, let preferred = sourceArtworkSong {
                    var attempts = ArtworkFallbackAttempts()
                    attempts.recordFailure(songID: preferred.id, reference: preferred.coverArtFileName, identity: preferred.id)
                    while attempts.canTryAnother, activeIdentity == identity, !Task.isCancelled,
                          let alternate = await TVAlbumArtworkSongs.alternate(forAlbumID: coverKey, after: attempts, in: store.library),
                          activeIdentity == identity, !Task.isCancelled {
                        let alternateAnimationKey = songAnimationDiskKey(for: alternate)
                        if let data = await store.songArtworkData(
                            songID: alternate.id, coverRef: alternate.coverArtFileName,
                            animationCacheKey: alternateAnimationKey, sourceID: alternate.sourceID, maximumPixels: targetPixels
                        ), await accept(data, identity: identity, taskIdentity: taskIdentity,
                                        paletteKey: paletteKey, animationDiskKey: alternateAnimationKey) {
                            return
                        }
                        attempts.recordFailure(songID: alternate.id, reference: alternate.coverArtFileName, identity: alternate.id)
                    }
                }
            }
            // ③ 源内封面缺失或读取失败时，回退本机专辑封面缓存与在线 (艺术家, 专辑) 搜索兜底。
            if let data = await TVAlbumCoverFallbackPolicy.resolveAfterSongCoverMiss(
                coverKey: coverKey, artist: artist, album: album, animationCacheKey: albumSourceAnimationDiskKey
            ), await accept(data, identity: identity, taskIdentity: taskIdentity,
                            paletteKey: paletteKey, animationDiskKey: albumSourceAnimationDiskKey) {
                return
            }
            guard activeIdentity == identity,
                  artworkTaskIdentity == taskIdentity,
                  !Task.isCancelled else { return }
            loadedIdentity = identity
            TVArtworkMissMemo.recordMiss(for: taskIdentity, ttl: TVArtworkLoader.negativeCacheTTL)
            onResolutionChange(false)
            // A timeout or offline response is only a short-lived negative.
            // Keep a visible card recoverable even when its identity does not
            // change and no external cache notification arrives.
            try? await Task.sleep(
                nanoseconds: UInt64(TVArtworkLoader.negativeCacheTTL * 1_000_000_000)
            )
            guard activeIdentity == identity,
                  artworkTaskIdentity == taskIdentity,
                  image == nil,
                  !Task.isCancelled else { return }
            retryRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            guard notificationMatchesCurrentArtwork(note) else { return }
            forceArtworkReload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            let sourceChanged = (note.userInfo?["sourceID"] as? String).map { id in
                songID.flatMap { store.library.song(id: $0)?.sourceID } == id
            } == true
            guard sourceChanged || notificationMatchesCurrentArtwork(note) else { return }
            forceArtworkReload(removingAnimationEntry: true)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name.NSProcessInfoPowerStateDidChange
        )) { _ in
            animationPolicyRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(
            for: ProcessInfo.thermalStateDidChangeNotification
        )) { _ in
            animationPolicyRevision &+= 1
        }
        .onChange(of: image != nil) { _, isResolved in
            if isResolved { onResolutionChange(true) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                releaseCachedImageState()
            } else if phase == .active, image == nil, !currentIdentity.isEmpty {
                retryRevision &+= 1
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseMemoryPressure)) { _ in
            guard scenePhase != .active else { return }
            releaseCachedImageState()
        }
    }

    private func forceArtworkReload(removingAnimationEntry: Bool = false) {
        let candidateDiskKeys: [String?] = [
            animatedArtworkDiskKey,
            loadedArtworkAnimationDiskKey,
            preferredAnimationDiskKey,
            songSourceAnimationDiskKey,
            albumSourceAnimationDiskKey,
        ]
        let diskKeys = Set<String>(candidateDiskKeys.compactMap { key in
            guard let key, !key.isEmpty else { return nil }
            return key
        })
        let invalidatedIdentity = artworkIdentity
        TVArtworkMissMemo.invalidateAll()
        loadedIdentity = nil
        activeIdentity = nil
        paletteAppliedIdentity = nil
        image = nil
        loadedArtworkAnimationDiskKey = nil
        clearAnimatedArtworkState()
        if removingAnimationEntry, !diskKeys.isEmpty {
            Task { @MainActor in
                for diskKey in diskKeys {
                    await TVArtworkLoader.shared.removeAnimationEntry(forKey: diskKey)
                }
                guard artworkIdentity == invalidatedIdentity else { return }
                retryRevision &+= 1
            }
        } else {
            retryRevision &+= 1
        }
    }

    private func notificationMatchesCurrentArtwork(_ note: Notification) -> Bool {
        if note.userInfo?["all"] as? Bool == true { return true }
        var relevantSongIDs = Set<String>()
        if let songID, !songID.isEmpty {
            relevantSongIDs.insert(songID)
        }
        if let albumArtworkOverride,
           case .selectedSong(let selectedSongID) = albumArtworkOverride {
            relevantSongIDs.insert(selectedSongID)
        }
        if let batch = ArtworkInvalidationBatch.from(note) {
            if relevantSongIDs.contains(where: batch.songIDs.contains) { return true }
            if !coverKey.isEmpty, batch.references.contains(coverKey) { return true }
            if let coverRef, !coverRef.isEmpty, batch.references.contains(coverRef) { return true }
            return false
        }
        if let notifiedSongID = note.object as? String,
           relevantSongIDs.contains(notifiedSongID) {
            return true
        }
        if let notifiedSongID = note.userInfo?["songID"] as? String,
           relevantSongIDs.contains(notifiedSongID) {
            return true
        }
        if let notifiedSongIDs = note.userInfo?["songIDs"] as? [String],
           !relevantSongIDs.isDisjoint(with: notifiedSongIDs) {
            return true
        }
        let tokens = note.userInfo?["tokens"] as? [String] ?? []
        if !coverKey.isEmpty, tokens.contains(coverKey) { return true }
        if let coverRef, !coverRef.isEmpty {
            if note.object as? String == coverRef || tokens.contains(coverRef) { return true }
        }
        return false
    }

    /// UIImage 成功创建后再提色；图片与颜色两次回填都校验共享的 activeIdentity，
    /// 避免滚动复用或快速切歌时慢请求把上一张封面写到当前页面。
    @MainActor
    private func accept(
        _ data: Data,
        identity: String,
        taskIdentity: String,
        paletteKey: String,
        animationDiskKey: String,
        animationCandidateIsOriginal: Bool = false,
        songScoped: Bool = false
    ) async -> Bool {
        let maximumPixelSize = thumbnailPixels
        let decoded = await TVArtworkLoader.decodeThumbnail(
            data, maximumPixelSize: maximumPixelSize, homeMainCover: homeMainCover)
        guard let decoded, activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else { return false }
        let rendered = UIImage(cgImage: decoded)
        TVDecodedArtworkCache.shared.store(rendered, forKey: TVDecodedArtworkCache.shared.songDecodedKey(identity: identity, songID: songID, coverRef: coverRef, coverKey: coverKey, override: albumArtworkOverride, maxPixels: maximumPixelSize))
        image = rendered
        loadedIdentity = identity
        loadedArtworkAnimationDiskKey = animationDiskKey
        _ = await resolveAnimatedArtwork(
            candidateData: data,
            candidateIsOriginal: animationCandidateIsOriginal,
            identity: identity,
            taskIdentity: taskIdentity,
            diskKey: animationDiskKey
        )

        guard activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else { return false }
        guard (pagePixels == nil && maxSampleSide == nil && size >= 220) || presentationRole != .staticFirstFrame else {
            paletteAppliedIdentity = identity
            return true
        }
        guard let palette = await TVArtworkPaletteLoader.shared.palette(
            for: data,
            artworkKey: paletteKey
        ), activeIdentity == identity,
           artworkTaskIdentity == taskIdentity,
           !Task.isCancelled else { return true }
        if songScoped, let songID, !songID.isEmpty {
            store.applyArtworkPalette(palette, forSongID: songID)
        } else if !coverKey.isEmpty {
            store.applyArtworkPalette(palette, forAlbumID: coverKey)
        } else if let songID, !songID.isEmpty {
            store.applyArtworkPalette(palette, forSongID: songID)
        }
        paletteAppliedIdentity = identity
        return true
    }

    @MainActor
    private func acceptOriginalHeroArtwork(
        identity: String,
        taskIdentity: String,
        diskKey: String
    ) async -> Bool {
        guard presentationRole == .animatedHero,
              animationPlaybackPolicy.shouldAnimate,
              !diskKey.isEmpty else { return false }

        let cacheWasConclusive = await resolveAnimatedArtwork(
            candidateData: nil,
            identity: identity,
            taskIdentity: taskIdentity,
            diskKey: diskKey
        )
        guard animationPlaybackPolicy.shouldAnimate,
              activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else { return false }

        let data: Data
        let candidateIsOriginal: Bool
        if cacheWasConclusive {
            guard let cachedData = animatedArtworkData else { return false }
            data = cachedData
            candidateIsOriginal = false
        } else {
            guard let originalData = await originalHeroArtworkData(diskKey: diskKey),
                  animationPlaybackPolicy.shouldAnimate,
                  activeIdentity == identity,
                  artworkTaskIdentity == taskIdentity,
                  !Task.isCancelled else { return false }
            data = originalData
            candidateIsOriginal = true
        }

        if candidateIsOriginal {
            _ = await resolveAnimatedArtwork(
                candidateData: data,
                candidateIsOriginal: true,
                identity: identity,
                taskIdentity: taskIdentity,
                diskKey: diskKey
            )
        }
        guard let displayData = await TVArtworkLoader.shared.preparedHeroFallback(data),
              animationPlaybackPolicy.shouldAnimate,
              activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else { return false }

        let isSongScoped = Self.isSongScopedPalette(coverKey: coverKey, requestedSongID: requestedSongID, resolvedSongID: songID, override: albumArtworkOverride)
        let targetPaletteKey = isSongScoped ? "song:\(songID ?? "")" : paletteKey
        return await accept(
            displayData,
            identity: identity,
            taskIdentity: taskIdentity,
            paletteKey: targetPaletteKey,
            animationDiskKey: diskKey,
            songScoped: isSongScoped
        )
    }

    @MainActor
    private func originalHeroArtworkData(diskKey: String) async -> Data? {
        if let albumArtworkOverride {
            switch albumArtworkOverride {
            case .uploaded(let contentID):
                return await MetadataAssetStore.tvCustomArtworkData(contentID: contentID)
            case .selectedSong(let selectedSongID):
                guard let selectedSong = store.library.song(id: selectedSongID) else {
                    return nil
                }
                return await TVArtworkLoader.shared.originalAnimationCandidate(
                    songID: selectedSong.id,
                    coverRef: selectedSong.coverArtFileName,
                    fnMusicSourceID: selectedSong.sourceID,
                    fnMusicClient: store.fnMusicClient(for: selectedSong.sourceID),
                    requestKey: diskKey
                )
            case .automatic:
                break
            }
        }

        guard let songID, !songID.isEmpty else { return nil }
        let sourceID = store.playableSong(id: songID)?.sourceID
        return await TVArtworkLoader.shared.originalAnimationCandidate(
            songID: songID,
            coverRef: coverRef,
            fnMusicSourceID: sourceID,
            fnMusicClient: sourceID.flatMap(store.fnMusicClient(for:)),
            requestKey: diskKey
        )
    }

    /// Returns true when the animation cache had a conclusive positive or
    /// negative result. A false result asks the caller to reload the base data,
    /// which is needed for durable user artwork that has not been inspected yet.
    @MainActor
    private func resolveAnimatedArtwork(
        candidateData: Data?,
        candidateIsOriginal: Bool = false,
        identity: String,
        taskIdentity: String,
        diskKey: String
    ) async -> Bool {
        guard animationPlaybackPolicy.shouldAnimate,
              !diskKey.isEmpty,
              activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else {
            clearAnimatedArtworkState()
            return true
        }
        if animatedArtworkDiskKey == diskKey,
           animatedArtworkData != nil,
           animatedArtworkDescriptor != nil {
            return true
        }

        let cached = await TVArtworkLoader.shared.cachedAnimation(forKey: diskKey)
        guard animationPlaybackPolicy.shouldAnimate,
              activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else {
            clearAnimatedArtworkState()
            return true
        }

        let data: Data
        let cameFromDisk: Bool
        var assetGeneration: String?
        switch cached {
        case .asset(let record):
            data = record.data
            cameFromDisk = true
            assetGeneration = record.generation
        case .negative:
            clearAnimatedArtworkState()
            return true
        case nil:
            guard let candidateData else { return false }
            guard TVArtworkLoader.isAnimationContainerCandidate(candidateData) else {
                guard candidateIsOriginal else {
                    clearAnimatedArtworkState()
                    return false
                }
                await TVArtworkLoader.shared.recordStaticAnimationResult(forKey: diskKey)
                clearAnimatedArtworkState()
                return true
            }
            data = candidateData
            cameFromDisk = false
        }

        if cameFromDisk,
           let assetGeneration,
           let descriptor = await TVArtworkLoader.shared.cachedAnimationDescriptor(
            forKey: diskKey,
            generation: assetGeneration
           ) {
            guard animationPlaybackPolicy.shouldAnimate,
                  activeIdentity == identity,
                  artworkTaskIdentity == taskIdentity,
                  !Task.isCancelled else {
                clearAnimatedArtworkState()
                return true
            }
            animatedArtworkData = data
            animatedArtworkDescriptor = descriptor
            animatedArtworkDiskKey = diskKey
            animatedArtworkContentKey = "\(diskKey)|\(data.count)|\(data.hashValue)"
            return true
        }

        guard animationPlaybackPolicy.shouldAnimate else {
            clearAnimatedArtworkState()
            return true
        }
        let inspectionTask = Task.detached(priority: .utility) {
            ArtworkImageCompatibility.inspect(data)
        }
        let descriptor = await withTaskCancellationHandler {
            await inspectionTask.value
        } onCancel: {
            inspectionTask.cancel()
        }
        guard animationPlaybackPolicy.shouldAnimate,
              activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else {
            clearAnimatedArtworkState()
            return true
        }
        guard let descriptor, descriptor.isAnimated else {
            await TVArtworkLoader.shared.recordStaticAnimationResult(
                forKey: diskKey,
                matchingGeneration: assetGeneration
            )
            clearAnimatedArtworkState()
            return true
        }

        if !cameFromDisk {
            assetGeneration = await TVArtworkLoader.shared.cacheValidatedAnimation(
                data,
                forKey: diskKey
            )
        }
        if let assetGeneration {
            await TVArtworkLoader.shared.cacheAnimationDescriptor(
                descriptor,
                forKey: diskKey,
                generation: assetGeneration
            )
        }
        guard animationPlaybackPolicy.shouldAnimate,
              activeIdentity == identity,
              artworkTaskIdentity == taskIdentity,
              !Task.isCancelled else {
            clearAnimatedArtworkState()
            return true
        }
        animatedArtworkData = data
        animatedArtworkDescriptor = descriptor
        animatedArtworkDiskKey = diskKey
        animatedArtworkContentKey = "\(diskKey)|\(data.count)|\(data.hashValue)"
        return true
    }

    private func releaseCachedImageState() {
        image = nil
        loadedIdentity = nil
        loadedArtworkAnimationDiskKey = nil
        clearAnimatedArtworkState()
    }

    private func clearAnimatedArtworkState() {
        animatedArtworkData = nil
        animatedArtworkDescriptor = nil
        animatedArtworkContentKey = nil
        animatedArtworkDiskKey = nil
    }

    private nonisolated static func thermalCondition(
        _ state: ProcessInfo.ThermalState
    ) -> ArtworkThermalCondition {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .critical
        }
    }

    init(
        album a: TVAlbum,
        size: CGFloat,
        height: CGFloat? = nil,
        radius: CGFloat = 0,
        maxSampleSide: CGFloat? = nil,
        presentationRole: ArtworkPresentationRole = .staticFirstFrame,
        animationRequiresPlayback: Bool = false,
        isPlaying: Bool = true,
        isAnimationVisible: Bool = true,
        onResolutionChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.coverKey = a.id; self.artist = a.artist; self.album = a.title
        self.tint = a.tint; self.tint2 = a.tint2; self.glyph = a.glyph
        self.size = size; self.height = height; self.radius = radius; self.maxSampleSide = maxSampleSide
        self.presentationRole = presentationRole
        self.animationRequiresPlayback = animationRequiresPlayback
        self.isPlaying = isPlaying
        self.isAnimationVisible = isAnimationVisible
        self.onResolutionChange = onResolutionChange
    }
    /// 书籍封面:外层给 size × height 的书框,封面按原比例整张显示,不裁不拉伸。
    /// 只取静态帧。
    func bookCoverLayout(_ enabled: Bool = true) -> TVArtworkView {
        var copy = self
        copy.fitsWholeArtwork = enabled
        return copy
    }

    init(coverKey: String, artist: String, album: String,
         songID: String? = nil, coverRef: String? = nil,
         tint: Color, tint2: Color,
         glyph: String, placeholderKind: TVArtworkPlaceholderKind = .music,
         size: CGFloat, height: CGFloat? = nil, radius: CGFloat = 0,
         maxSampleSide: CGFloat? = nil,
         presentationRole: ArtworkPresentationRole = .staticFirstFrame,
         animationRequiresPlayback: Bool = false,
         isPlaying: Bool = true,
         isAnimationVisible: Bool = true,
         onResolutionChange: @escaping (Bool) -> Void = { _ in }) {
        self.coverKey = coverKey; self.artist = artist; self.album = album
        self.requestedSongID = songID; self.requestedCoverRef = coverRef
        self.tint = tint; self.tint2 = tint2; self.glyph = glyph
        self.placeholderKind = placeholderKind
        self.size = size; self.height = height; self.radius = radius; self.maxSampleSide = maxSampleSide
        self.presentationRole = presentationRole
        self.animationRequiresPlayback = animationRequiresPlayback
        self.isPlaying = isPlaying
        self.isAnimationVisible = isAnimationVisible
        self.onResolutionChange = onResolutionChange
    }
}
#endif
