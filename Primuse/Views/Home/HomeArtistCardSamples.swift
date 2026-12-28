import CoreImage
import CoreImage.CIFilterBuiltins
import MusicKit
import PrimuseKit
import SwiftUI
import Vision

/// 一张人像卡片是什么样：颜色从哪来、图是什么形状。
struct HomeArtistCardSample: Equatable, Sendable {
    let source: HomeArtistCardTone.Source
    /// 图的宽除以高。一张图都没有时是 nil，卡片上写首字。
    let aspectRatio: Double?

    var hasPicture: Bool { aspectRatio != nil }
}

extension ArtworkImagePreference {
    /// 宽除以高。MusicKit 自己画的封面总是铺成方的；没有宽高的坏图等于没有图。
    var aspectRatio: Double? {
        guard let size = image?.size else { return 1 }
        return size.width > 0 && size.height > 0 ? Double(size.width / size.height) : nil
    }
}

/// 每位艺术家的人像卡片上次是什么样，在卡片外面记一份：滑出去的卡片、换过筛选的首页会整个重建，第一帧就照这一份画。
/// 没有图的也记，不然每次重建都先空一下再露出首字。
///
/// 取色和别处的封面色是同一套（`ThemeService.extractDominantColor`），量的就是卡片正在显示的那张图，不为它另外读盘、
/// 下载；破界人像抠图在取色之后后台异步跑本地 `Vision` 分割并做有界缓存，不拖慢首帧上色。
@MainActor
final class HomeArtistCardSamples {
    static let shared = HomeArtistCardSamples()

    private struct Entry {
        var sample: HomeArtistCardSample?
        /// `sample` 是从哪张图量来的。只用来认是不是同一张图，不把照片留在内存里。
        weak var picture: PlatformImage?
        /// 最后报上来的是第几号，见 `beginReport`。
        var report = 0
    }

    private enum CutoutEntry {
        case none
        case image(CGImage)
    }

    private struct CachedCutout {
        var signature: UInt64
        var hasAlbumSubtitle: Bool
        var result: CutoutEntry
    }

    private let capacity: Int
    private let cutoutImageCapacity: Int
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var cutouts: [String: CachedCutout] = [:]
    private var cutoutImageOrder: [String] = []
    private var reports = 0

    init(capacity: Int = 64, cutoutImageCapacity: Int = 24) {
        self.capacity = max(1, capacity)
        self.cutoutImageCapacity = max(1, cutoutImageCapacity)
    }

    func sample(for artistID: String) -> HomeArtistCardSample? {
        entries[artistID]?.sample
    }

    /// 若这张照片之前已经算过破界人像抠图，重建卡片第一帧即可直接取出。
    func cachedCutout(for artistID: String, hasAlbumSubtitle: Bool) -> CGImage? {
        guard let cached = cutouts[artistID], cached.hasAlbumSubtitle == hasAlbumSubtitle else { return nil }
        if case .image(let image) = cached.result { return image }
        return nil
    }

    /// 这位的卡片上刚摆出一张图：量它的颜色和形状，记下来。
    func sample(for artistID: String, picture: ArtworkImagePreference) async -> HomeArtistCardSample {
        let report = beginReport(for: artistID)
        if let image = picture.image, let entry = entries[artistID], entry.picture === image, let sample = entry.sample {
            return sample
        }
        let pixels = picture.image?.platformCGImage
        let artwork = picture.musicKit?.artwork
        let source = await Task.detached(priority: .utility) { () -> HomeArtistCardTone.Source in
            if let pixels { return Self.source(ofPixels: pixels) }
            return Self.source(ofMusicKit: artwork)
        }.value
        let sample = HomeArtistCardSample(source: source, aspectRatio: picture.aspectRatio)
        // 借来的封面先到、照片后到，先开始量的不一定先量完：记下的只能是最后报上来的那张。
        if entries[artistID]?.report == report {
            entries[artistID] = Entry(sample: sample, picture: picture.image, report: report)
        }
        return sample
    }

    /// 在取色完成后异步提取越过斜切线的人物前景抠图；纯色图、非人像或未跨线时返回 nil 并缓存结论，不重复运行 Vision。
    func cutout(
        for artistID: String,
        picture: ArtworkImagePreference,
        hasAlbumSubtitle: Bool
    ) async -> CGImage? {
        guard let platformImage = picture.image,
              let pixels = platformImage.platformCGImage,
              let aspectRatio = picture.aspectRatio else {
            cutouts[artistID] = nil
            return nil
        }
        let signature = HomeArtistCutoutExtractor.visualSignature(of: pixels).signature
        if let cached = cutouts[artistID],
           cached.signature == signature,
           cached.hasAlbumSubtitle == hasAlbumSubtitle {
            if case .image(let image) = cached.result { return image }
            return nil
        }

        let extracted = await HomeArtistCutoutExtractor.shared.extract(
            from: pixels,
            aspectRatio: aspectRatio,
            hasAlbumSubtitle: hasAlbumSubtitle
        )
        guard !Task.isCancelled else { return extracted }

        if let extracted {
            rememberCutoutImage(
                extracted,
                for: artistID,
                signature: signature,
                hasAlbumSubtitle: hasAlbumSubtitle
            )
        } else {
            removeCutoutImageOrder(for: artistID)
            cutouts[artistID] = CachedCutout(signature: signature, hasAlbumSubtitle: hasAlbumSubtitle, result: .none)
        }
        return extracted
    }

    /// 这位一张图都没有：颜色按名字定。还在量的那张已经不在了，量完也不记。
    func sampleWithoutPicture(for artistID: String, name: String) -> HomeArtistCardSample {
        let report = beginReport(for: artistID)
        let sample = HomeArtistCardSample(source: .name(name), aspectRatio: nil)
        entries[artistID] = Entry(sample: sample, report: report)
        removeCutoutImageOrder(for: artistID)
        cutouts[artistID] = nil
        return sample
    }

    /// 每报上来一次编一个号，后来的号大。记满了先扔最早的一位。
    private func beginReport(for artistID: String) -> Int {
        if entries[artistID] == nil {
            if order.count >= capacity {
                let evicted = order.removeFirst()
                entries[evicted] = nil
                removeCutoutImageOrder(for: evicted)
                cutouts[evicted] = nil
            }
            order.append(artistID)
        }
        reports &+= 1
        entries[artistID, default: Entry()].report = reports
        return reports
    }

    func rememberCutoutImage(
        _ image: CGImage,
        for artistID: String,
        picture: PlatformImage,
        hasAlbumSubtitle: Bool
    ) {
        let sig = picture.platformCGImage.map { HomeArtistCutoutExtractor.visualSignature(of: $0).signature } ?? 0
        rememberCutoutImage(image, for: artistID, signature: sig, hasAlbumSubtitle: hasAlbumSubtitle)
    }

    private func rememberCutoutImage(
        _ image: CGImage,
        for artistID: String,
        signature: UInt64,
        hasAlbumSubtitle: Bool
    ) {
        removeCutoutImageOrder(for: artistID)
        if cutoutImageOrder.count >= cutoutImageCapacity {
            let evicted = cutoutImageOrder.removeFirst()
            cutouts[evicted] = nil
        }
        cutoutImageOrder.append(artistID)
        cutouts[artistID] = CachedCutout(signature: signature, hasAlbumSubtitle: hasAlbumSubtitle, result: .image(image))
    }

    private func removeCutoutImageOrder(for artistID: String) {
        if let idx = cutoutImageOrder.firstIndex(of: artistID) {
            cutoutImageOrder.remove(at: idx)
        }
    }

    private nonisolated static func source(ofPixels pixels: CGImage) -> HomeArtistCardTone.Source {
        guard let result = ThemeService.extractDominantColor(from: PlatformImage.fromCGImage(pixels)),
              let color = ThemeService.liquidColor(from: result.accent) else { return .colorless }
        return .picture(color)
    }

    /// MusicKit 自己画的封面读不出像素，但随封面给了几种颜色，不用另外去要。背景色占得最多，排在最前；
    /// 资料库里的条目可能一种都没给，那就不上颜色。
    private nonisolated static func source(ofMusicKit artwork: MusicKit.Artwork?) -> HomeArtistCardTone.Source {
        let colors: [CGColor?] = [
            artwork?.backgroundColor, artwork?.primaryTextColor, artwork?.secondaryTextColor,
            artwork?.tertiaryTextColor, artwork?.quaternaryTextColor,
        ]
        return HomeArtistCardTone.Source(artworkColors: colors.compactMap { color -> LiquidBackdropColor? in
            guard let color else { return nil }
            return ThemeService.liquidColor(from: Color(cgColor: color))
        })
    }
}

/// 后台串行执行本地 `Vision` 人像分割，避免一排卡片同时触发多路神经网络推理峰值。
actor HomeArtistCutoutExtractor {
    static let shared = HomeArtistCutoutExtractor()

    private static let maximumPixels = Int(HomeArtistCardLayout.maximumPicturePixels)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    func extract(from sourceImage: CGImage, aspectRatio: Double, hasAlbumSubtitle: Bool) -> CGImage? {
        guard sourceImage.width >= 48, sourceImage.height >= 48 else { return nil }
        let working = Self.downscaledIfNeeded(sourceImage, maximumPixels: Self.maximumPixels)
        // 纯色或双色几何块（如测试夹具或纯文字色块封面）无需启动 Vision。
        guard Self.visualSignature(of: working).hasVariance else { return nil }

        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8

        let handler = VNImageRequestHandler(cgImage: working, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first else { return nil }
        return Self.compositeIfEligible(
            working: working,
            maskBuffer: observation.pixelBuffer,
            aspectRatio: aspectRatio,
            hasAlbumSubtitle: hasAlbumSubtitle,
            ciContext: ciContext
        )
    }

    /// 用任意单通道 8 位蒙版合成破界抠图（亦供确定性测试直接校验蒙版与合成逻辑）。
    nonisolated static func compositeIfEligible(
        working: CGImage,
        maskBuffer: CVPixelBuffer,
        aspectRatio: Double,
        hasAlbumSubtitle: Bool,
        ciContext: CIContext = CIContext(options: [.cacheIntermediates: false])
    ) -> CGImage? {
        CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
        let maskWidth = CVPixelBufferGetWidth(maskBuffer)
        let maskHeight = CVPixelBufferGetHeight(maskBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(maskBuffer)
        let baseAddress = CVPixelBufferGetBaseAddress(maskBuffer)
        let eligible: Bool
        if let baseAddress {
            let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
            eligible = HomeArtistCutoutPolicy.shouldPopOut(
                maskWidth: maskWidth,
                maskHeight: maskHeight,
                aspectRatio: aspectRatio,
                hasAlbumSubtitle: hasAlbumSubtitle
            ) { col, row in
                ptr[row * bytesPerRow + col] >= 128
            }
        } else {
            eligible = false
        }
        CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly)
        guard eligible else { return nil }

        let inputCI = CIImage(cgImage: working)
        let rawMaskCI = CIImage(cvPixelBuffer: maskBuffer)
        guard rawMaskCI.extent.width > 0, rawMaskCI.extent.height > 0 else { return nil }
        let scaleX = inputCI.extent.width / rawMaskCI.extent.width
        let scaleY = inputCI.extent.height / rawMaskCI.extent.height
        let scaledMask = rawMaskCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let blend = CIFilter.blendWithMask()
        blend.inputImage = inputCI
        blend.backgroundImage = CIImage.empty()
        blend.maskImage = scaledMask
        guard let outputCI = blend.outputImage else { return nil }
        return ciContext.createCGImage(outputCI, from: inputCI.extent)
    }

    private nonisolated static func downscaledIfNeeded(_ image: CGImage, maximumPixels: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maximumPixels, longest > 0 else { return image }
        let scale = Double(maximumPixels) / Double(longest)
        let targetW = max(1, Int((Double(image.width) * scale).rounded()))
        let targetH = max(1, Int((Double(image.height) * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetW,
                  height: targetH,
                  bitsPerComponent: 8,
                  bytesPerRow: targetW * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? image
    }

    /// 在 6×6 网格上计算抗重编码抖动的视觉指纹，并判断是否存在真实照片色彩层次。
    nonisolated static func visualSignature(of image: CGImage) -> (signature: UInt64, hasVariance: Bool) {
        let grid = 6
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: grid,
                  height: grid,
                  bitsPerComponent: 8,
                  bytesPerRow: grid * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return (0, true) }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: grid, height: grid))
        guard let data = ctx.data else { return (0, true) }
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let aspectBucket = UInt64(max(0, Int((Double(image.width) / Double(max(1, image.height)) * 64).rounded())))
        hash = (hash ^ aspectBucket) &* 0x0000_0100_0000_01b3
        var buckets = Set<UInt16>()
        for i in 0..<(grid * grid) {
            let r = ptr[i * 4]
            let g = ptr[i * 4 + 1]
            let b = ptr[i * 4 + 2]
            let packed = (UInt64(r >> 3) << 10) | (UInt64(g >> 3) << 5) | UInt64(b >> 3)
            hash = (hash ^ packed) &* 0x0000_0100_0000_01b3
            buckets.insert((UInt16(r >> 4) << 8) | (UInt16(g >> 4) << 4) | UInt16(b >> 4))
        }
        return (hash, buckets.count >= 4)
    }
}
