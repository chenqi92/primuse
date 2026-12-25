import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers

/// 播放背景用到的图片处理。全部是同步的纯函数，调用方放在后台执行：大图只经
/// ImageIO 的缩略图接口按目标尺寸解码（12MP 的照片不会整张解开），模糊只做一次。
enum PlayerBackdropImaging {
    nonisolated static func downscaledPNG(from data: Data, maxPixel: Int) -> Data? {
        guard let image = decodedImage(data: data, maxPixel: maxPixel) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// 原始图片缩到长边 `maxPixel` 并重新编码成 JPEG（带上照片的方向）。
    nonisolated static func downscaledJPEG(from data: Data, maxPixel: Int, quality: Double = 0.84) -> Data? {
        guard let image = decodedImage(data: data, maxPixel: maxPixel) else { return nil }
        return jpegData(image, quality: quality)
    }

    /// 按长边上限解码，立刻解出位图，SwiftUI 画的时候不会再在主线程上解码。
    nonisolated static func decodedImage(data: Data, maxPixel: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !data.isEmpty, let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        return thumbnail(from: source, maxPixel: maxPixel)
    }

    nonisolated static func decodedImage(url: URL, maxPixel: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        return thumbnail(from: source, maxPixel: maxPixel)
    }

    /// 封面模糊：先缩成小图再做一次高斯模糊并略提饱和度。结果是一张普通位图，
    /// 显示时没有任何实时滤镜。
    nonisolated static func blurredBackdrop(from image: CGImage) -> CGImage? {
        let longSide = CGFloat(max(image.width, image.height))
        guard longSide > 0 else { return nil }
        let target = CGFloat(PlayerBackdropPixelPolicy.blurSourcePixel)
        var input = CIImage(cgImage: image)
        if longSide > target {
            let scale = target / longSide
            input = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let extent = input.extent.integral
        let radius = max(extent.width, extent.height) * 0.06
        let blurred = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(radius))
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.22,
                kCIInputBrightnessKey: 0.0,
            ])
            .cropped(to: extent)
        return renderingContext().createCGImage(blurred, from: extent)
    }

    /// 估算背景图（或铺满延伸底图）的代表相对亮度（0…1，取 70 分位以反映高光压字区域同时忽略极小亮斑）。
    /// 只在后台解码/模糊后算一次，结果随位图缓存在 `PlayerBackdropMemoryCache` 中。
    nonisolated static func estimatedLuminance(of image: CGImage) -> Double {
        let side = 16
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return 0.26 }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = context.data else { return 0.26 }
        let bytes = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        var samples: [Double] = []
        samples.reserveCapacity(side * side)
        for index in 0..<(side * side) {
            let offset = index * 4
            let r = linear(Double(bytes[offset]) / 255)
            let g = linear(Double(bytes[offset + 1]) / 255)
            let b = linear(Double(bytes[offset + 2]) / 255)
            samples.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
        }
        samples.sort()
        guard !samples.isEmpty else { return 0.26 }
        let p70 = min(samples.count - 1, Int(Double(samples.count - 1) * 0.70))
        return samples[p70]
    }

    /// 卡片流动背景(`CoverFlowBackdrop`)的一层:封面裁成居中方图缩到 96 像素,大半径模糊、
    /// 提饱和,四周渐隐成透明,几层叠着转起来看不出方形的边。结果是普通位图,显示时没有实时滤镜。
    nonisolated static func coverFlowLayer(from image: CGImage) -> CGImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let side = min(width, height)
        guard side > 0 else { return nil }
        let target: CGFloat = 96
        let scale = target / side
        let placement = CGAffineTransform(translationX: -(width - side) / 2, y: -(height - side) / 2)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        let square = CIImage(cgImage: image)
            .cropped(to: CGRect(x: (width - side) / 2, y: (height - side) / 2, width: side, height: side))
            .transformed(by: placement)
        let extent = CGRect(x: 0, y: 0, width: target, height: target)
        let blurred = square
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(target) * 0.1)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.45,
                kCIInputBrightnessKey: -0.02,
            ])
            .cropped(to: extent)
        let mask = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: target / 2, y: target / 2),
            "inputRadius0": target * 0.26,
            "inputRadius1": target * 0.5,
            "inputColor0": CIColor.white,
            "inputColor1": CIColor.black,
        ])?.outputImage?.cropped(to: extent)
        let faded = mask.map { edge in
            blurred.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: edge,
            ])
        } ?? blurred
        return renderingContext().createCGImage(faded, from: extent)
    }

    /// 专辑页背景用的封底:缩小后轻轻模糊一次。封底上的曲目单、字都化开成色块和线条,
    /// 版式还认得出来,但不会和页面上的字抢。结果是普通位图,显示时没有实时滤镜。
    nonisolated static func softenedBackdrop(from image: CGImage) -> CGImage? {
        let longSide = CGFloat(max(image.width, image.height))
        guard longSide > 0 else { return nil }
        let target: CGFloat = 640
        var input = CIImage(cgImage: image)
        if longSide > target {
            let scale = target / longSide
            input = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let extent = input.extent.integral
        let radius = max(extent.width, extent.height) * 0.01
        let softened = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(radius))
            .cropped(to: extent)
        return renderingContext().createCGImage(softened, from: extent)
    }

    /// 铺满封面下面那一截的底图：封面下沿占高度 `fraction` 的那条，下面接上它的上下镜像，
    /// 缩成小图一起模糊一次。上半垫在封面渐隐那段底下，下半往下铺到屏幕底；接缝两边是封面
    /// 最下面同一行像素，所以渐隐处看到的就是封面自己的颜色。
    nonisolated static func fullBleedExtension(from image: CGImage, fraction: CGFloat, aspectRatio: CGFloat = 1) -> CGImage? {
        guard let image = fullBleedViewport(from: image, aspectRatio: aspectRatio) else { return nil }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0 else { return nil }
        let stripHeight = max(1, (height * min(max(fraction, 0.05), 1)).rounded())
        // Core Image 的原点在左下角：y 从 0 到 stripHeight 就是封面最下面那一条。
        let strip = CIImage(cgImage: image)
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: stripHeight))
        let upper = strip.transformed(by: CGAffineTransform(translationX: 0, y: stripHeight))
        let mirrored = strip.transformed(
            by: CGAffineTransform(scaleX: 1, y: -1).concatenating(CGAffineTransform(translationX: 0, y: stripHeight))
        )
        let scale = min(1, fullBleedExtensionWidth / width)
        let combined = upper.composited(over: mirrored)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = combined.extent.integral
        let blurred = combined
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(extent.width * 0.06))
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.16])
            .cropped(to: extent)
        return renderingContext().createCGImage(blurred, from: extent)
    }

    /// 手机横屏铺满封面右边那一截的底图：封面右沿占宽度 `fraction` 的那一条，右边接上它的左右镜像，
    /// 缩成小图一起模糊一次。左半垫在封面渐隐那段底下，右半往右铺到屏幕边；接缝两边是封面最右边同一列像素，
    /// 渐隐处看到的就是封面自己的颜色，歌名和控件压在模糊的封面上，左右连成一片。
    nonisolated static func fullBleedTrailingExtension(from image: CGImage, fraction: CGFloat, aspectRatio: CGFloat = 1) -> CGImage? {
        guard let image = fullBleedViewport(from: image, aspectRatio: aspectRatio) else { return nil }
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0 else { return nil }
        let stripWidth = max(1, (width * min(max(fraction, 0.05), 1)).rounded())
        // 最右边那一条挪到原点，右边接上以接缝为轴翻过来的一份。
        let strip = CIImage(cgImage: image)
            .cropped(to: CGRect(x: width - stripWidth, y: 0, width: stripWidth, height: height))
            .transformed(by: CGAffineTransform(translationX: stripWidth - width, y: 0))
        let mirrored = strip.transformed(
            by: CGAffineTransform(scaleX: -1, y: 1).concatenating(CGAffineTransform(translationX: stripWidth * 2, y: 0))
        )
        let scale = min(1, fullBleedExtensionWidth / height)
        let combined = strip.composited(over: mirrored)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = combined.extent.integral
        let blurred = combined
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(extent.height * 0.06))
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.1])
            .cropped(to: extent)
        return renderingContext().createCGImage(blurred, from: extent)
    }

    /// 与清晰封面相同：先裁成居中方图，再按当前横竖屏槽位等比铺满。
    nonisolated static func fullBleedViewport(from image: CGImage, aspectRatio: CGFloat) -> CGImage? {
        let side = CGFloat(min(image.width, image.height))
        guard side > 0 else { return nil }
        let aspect = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : 1
        let width = aspect < 1 ? side * aspect : side
        let height = aspect > 1 ? side / aspect : side
        return image.cropping(to: CGRect(
            x: (CGFloat(image.width) - width) / 2,
            y: (CGFloat(image.height) - height) / 2,
            width: width,
            height: height
        ).integral)
    }

    /// 延伸底图的宽度（横屏那一种是高度）。模糊过的图放大到整屏宽看不出差别。
    private nonisolated static let fullBleedExtensionWidth: CGFloat = 96

    /// 铺满封面顶部柔化的底图：整张封面缩成小图，重重模糊一次。播放页把它按封面同样的位置、
    /// 同样的裁法铺开，只露出状态栏和把手那一截，往下渐隐回清楚的封面。
    nonisolated static func fullBleedTopSoftening(from image: CGImage) -> CGImage? {
        guard let image = fullBleedViewport(from: image, aspectRatio: 1) else { return nil }
        let width = CGFloat(image.width)
        guard width > 0, image.height > 0 else { return nil }
        let scale = min(1, fullBleedTopSofteningWidth / width)
        let input = CIImage(cgImage: image)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = input.extent.integral
        let blurred = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(extent.width * 0.045))
            .cropped(to: extent)
        return renderingContext().createCGImage(blurred, from: extent)
    }

    private nonisolated static let fullBleedTopSofteningWidth: CGFloat = 128

    nonisolated static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: quality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    nonisolated static func contentID(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func thumbnail(from source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixel),
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }

    /// Returns the CPU software renderer whenever GPU submission is disallowed (e.g. iOS/tvOS background),
    /// ensuring detached backdrop renders can never submit Metal work while backgrounded.
    nonisolated static func usesSoftwareRenderer(
        allowsGPU: Bool = BackgroundGPURenderGate.shared.allowsGPURendering
    ) -> Bool {
        !allowsGPU
    }

    nonisolated static func renderingContext(
        allowsGPU: Bool = BackgroundGPURenderGate.shared.allowsGPURendering
    ) -> CIContext {
        allowsGPU ? gpuCIContext : cpuCIContext
    }

    // CIContext 本身线程安全，前后台各共用一份。
    private nonisolated static let gpuCIContext = CIContext(options: [
        .cacheIntermediates: false,
        .useSoftwareRenderer: false,
    ])
    private nonisolated static let cpuCIContext = CIContext(options: [
        .cacheIntermediates: false,
        .useSoftwareRenderer: true,
    ])
}

/// 自选的背景图片：预缩到屏幕尺寸的 JPEG，存在 MetadataAssetStore 的 custom 目录下
/// 自己的子目录里（用户数据，不随缓存清理），按内容哈希命名。
enum PlayerBackdropImageStore {
    /// 原图上限。再大的文件多半不是照片，也不值得为一张背景读进内存。
    static let maximumSourceBytes = 80 * 1024 * 1024
    /// 收别处送来的成品（扫码直传）时的上限。
    static let maximumStoredBytes = 4 * 1024 * 1024

    nonisolated static var directoryURL: URL {
        MetadataAssetStore.shared.customArtworkDirectoryURL
            .appendingPathComponent("backdrops", isDirectory: true)
    }

    nonisolated static func fileURL(id: String) -> URL? {
        guard LibraryArtworkContentIDPolicy.isValid(id) else { return nil }
        return directoryURL.appendingPathComponent("\(id).jpg")
    }

    nonisolated static func exists(id: String) -> Bool {
        guard let url = fileURL(id: id) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    nonisolated static func data(id: String) -> Data? {
        guard let url = fileURL(id: id) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// 导入一张原图：缩到 `maxPixel`、存盘，返回 id。读不出图片时返回 nil。
    nonisolated static func importImage(_ data: Data, maxPixel: Int) -> String? {
        guard !data.isEmpty, data.count <= maximumSourceBytes,
              let jpeg = PlayerBackdropImaging.downscaledJPEG(from: data, maxPixel: maxPixel) else {
            return nil
        }
        return store(jpeg)
    }

    /// 存一份已经处理好的 JPEG（扫码直传过来的）。`expectedID` 不对就不收。
    @discardableResult
    nonisolated static func storeProcessed(_ data: Data, expectedID: String? = nil) -> String? {
        guard !data.isEmpty, data.count <= maximumStoredBytes,
              let image = PlayerBackdropImaging.decodedImage(data: data, maxPixel: 64),
              image.width > 0 else { return nil }
        if let expectedID, PlayerBackdropImaging.contentID(for: data) != expectedID { return nil }
        return store(data)
    }

    nonisolated static func remove(id: String) {
        guard let url = fileURL(id: id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private nonisolated static func store(_ jpeg: Data) -> String? {
        let id = PlayerBackdropImaging.contentID(for: jpeg)
        guard let url = fileURL(id: id) else { return nil }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try jpeg.write(to: url, options: .atomic)
            }
            return id
        } catch {
            plog("⚠️ Player backdrop image store failed: \(error.localizedDescription)")
            return nil
        }
    }
}

/// 从音乐源取来的专辑封底，缩好后的副本放在缓存目录（可随缓存清理，下次再取）。
enum PlayerBackdropAlbumBackCache {
    nonisolated static var directoryURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Primuse/PlayerBackdrops", isDirectory: true)
    }

    nonisolated static func fileURL(forKey key: String, preservingAlpha: Bool = false) -> URL {
        directoryURL.appendingPathComponent(
            PlayerBackdropImaging.contentID(for: Data(key.utf8)) + (preservingAlpha ? ".png" : ".jpg")
        )
    }

    nonisolated static func store(_ data: Data, forKey key: String, preservingAlpha: Bool = false) {
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL(forKey: key, preservingAlpha: preservingAlpha), options: .atomic)
        } catch {
            plog("⚠️ Player backdrop cache write failed: \(error.localizedDescription)")
        }
    }
}

/// 解好的背景位图，按 key 放在内存里（换歌回来、重新打开播放页时立刻就有）。
final class PlayerBackdropMemoryCache: @unchecked Sendable {
    nonisolated static let shared = PlayerBackdropMemoryCache()

    private final class Box {
        let image: CGImage
        let luminance: Double?
        init(_ image: CGImage, luminance: Double? = nil) {
            self.image = image
            self.luminance = luminance
        }
    }

    private let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = PlayerBackdropMemoryCache.foregroundLimit
        return cache
    }()

    nonisolated static var foregroundLimit: Int {
        #if os(tvOS)
        return DecodedImageCacheBudget.foregroundLimit(for: .playerBackdrop, isTV: true)
        #else
        return DecodedImageCacheBudget.foregroundLimit(for: .playerBackdrop)
        #endif
    }

    nonisolated func image(forKey key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    nonisolated func entry(forKey key: String) -> (image: CGImage, luminance: Double?)? {
        guard let box = cache.object(forKey: key as NSString) else { return nil }
        return (box.image, box.luminance)
    }

    nonisolated func insert(_ image: CGImage, luminance: Double? = nil, forKey key: String) {
        cache.setObject(Box(image, luminance: luminance), forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    nonisolated func removeAll() {
        cache.removeAllObjects()
    }

    /// 换上限(`DecodedImageCacheBudget`):退到后台时先清空再压低,回到前台恢复。
    nonisolated func applyBudget(_ limit: Int, purge: Bool) {
        if purge { cache.removeAllObjects() }
        cache.totalCostLimit = limit
    }
}
