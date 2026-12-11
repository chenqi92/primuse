import CoreGraphics
import Foundation
import ImageIO

extension MusicSourceType {
    /// 来源厂商的真实图标（`Resources/SourceBrandIcons/brand-<key>.png`，256 px、不透明、满版方图，
    /// 界面自己裁成连续圆角方块）。协议类与本机来源没有厂商图标，返回 nil，界面照旧画 SF Symbol。
    /// 键与 Viozi、Lineby 共用同一套文件名，改键要三个 App 一起改。
    /// 刻意不写 default：新加的来源类型必须在这里决定有没有图标。
    public var brandIconKey: String? {
        switch self {
        // NAS
        case .synology: "synology"
        case .qnap: "qnap"
        case .ugreen: "ugreen"
        case .fnos: "fnos"

        // 协议：没有厂商，留着符号
        case .webdav, .smb, .ftp, .sftp, .nfs, .upnp, .s3: nil
        // OpenList 的图标是 CC BY-NC-SA（不许商用）授权，拿到许可前先画符号。
        case .openList: nil

        // 媒体服务器与服务端曲库
        case .jellyfin: "jellyfin"
        case .emby: "emby"
        case .plex: "plex"
        case .subsonic: "subsonic"
        case .navidrome: "navidrome"
        case .airsonic: "airsonic"
        case .gonic: "gonic"
        case .zspace: "zspace"
        case .fnMusic: "fnmusic"
        case .daoliyu: "daoliyu"
        case .songloft: "songloft"
        case .audiobookshelf: "audiobookshelf"
        case .synologyAudioStation: "synologyaudio"
        case .tingReader: "tingreader"

        // 网盘
        case .baiduPan: "baidupan"
        case .aliyunDrive: "aliyundrive"
        case .googleDrive: "googledrive"
        case .oneDrive: "onedrive"
        case .dropbox: "dropbox"
        case .drime: "drime"
        case .infiniCloud: "infinicloud"
        case .pan115: "pan115"
        case .pan123: "pan123"
        case .guangya: "guangya"
        case .pcloud: "pcloud"

        // Apple 与本机
        case .appleMusic, .appleMusicLibrary, .local: nil
        }
    }
}

/// 读包里的来源品牌图标。每个文件只解码一次，结果（连同「没有这个文件」）缓存到进程结束：
/// 来源列表、卡片每次重绘都会来要，不能每次都读盘解 PNG。
/// 只交出 `CGImage`，各端自己包成 SwiftUI 图像 —— Kit 不碰界面框架。
public enum SourceBrandIconCatalog {
    public static let resourceDirectory = "SourceBrandIcons"

    public static func resourceName(forKey key: String) -> String {
        "brand-" + key
    }

    /// Swift 包按目录原样拷（`.copy`），Xcode 的框架目标把资源摊平到包的根上，两处都找。
    public static func url(forKey key: String) -> URL? {
        url(forKey: key, in: .primuseKit)
    }

    static func url(forKey key: String, in bundle: Bundle) -> URL? {
        let name = resourceName(forKey: key)
        return bundle.url(forResource: name, withExtension: "png", subdirectory: resourceDirectory)
            ?? bundle.url(forResource: name, withExtension: "png")
    }

    /// 这个来源类型的品牌图标；没有厂商图标或包里缺文件时为 nil，调用方画原来的符号。
    public static func image(for type: MusicSourceType) -> CGImage? {
        guard let key = type.brandIconKey else { return nil }
        return image(forKey: key)
    }

    public static func image(forKey key: String) -> CGImage? {
        cache.image(forKey: key) { decode(url(forKey: key)) }
    }

    static func decode(_ url: URL?) -> CGImage? {
        guard let url,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        )
    }

    private static let cache = DecodedImageCache()
}

/// 键 → 解码结果。`.some(nil)` 记住「包里没有」，免得每次重绘都再查一遍包。
/// 品牌图标三十来个，常驻内存也就几 MB 以内的位图，不设淘汰。
private final class DecodedImageCache: @unchecked Sendable {
    private let lock = NSLock()
    private var images: [String: CGImage?] = [:]

    func image(forKey key: String, decode: () -> CGImage?) -> CGImage? {
        lock.lock()
        if let cached = images[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        // 解码放在锁外：同一个键偶尔被两个线程各解一次无妨，不能让一张图的解码挡住别的键。
        let decoded = decode()
        lock.lock()
        defer { lock.unlock() }
        if let cached = images[key] { return cached }
        images[key] = .some(decoded)
        return decoded
    }
}
