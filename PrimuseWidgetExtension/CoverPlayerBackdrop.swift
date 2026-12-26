import SwiftUI
import WidgetKit
import PrimuseKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Bounded thumbnail cache for `CoverPlayerBackdrop`.
///
/// Decodes strictly via `WidgetCoverThumbnailDecoder` and returns `nil` when
/// ImageIO downsampling fails — never falling back to full-resolution decoding.
enum WidgetBoundedCoverCache {
    private final class Box {
        let image: WidgetImage
        init(_ image: WidgetImage) { self.image = image }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 8
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    static func thumbnail(named coverImageName: String?, maxPixelSize: Int) -> WidgetImage? {
        guard let coverImageName, !coverImageName.isEmpty, maxPixelSize > 0,
              let containerURL = FileManager.default.containerURL(
                  forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
              ) else { return nil }
        let fileURL = containerURL.appendingPathComponent(coverImageName)
        guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        let stamp = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = values.fileSize ?? 0
        let cacheKey = "\(coverImageName)|\(maxPixelSize)|\(stamp)|\(size)" as NSString
        if let cached = cache.object(forKey: cacheKey)?.image {
            return cached
        }
        guard let cgImage = WidgetCoverThumbnailDecoder.thumbnail(at: fileURL, maxPixelSize: maxPixelSize) else {
            return nil
        }
        #if canImport(UIKit)
        let image = UIImage(cgImage: cgImage)
        #elseif canImport(AppKit)
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
        let cost = max(1, cgImage.bytesPerRow * cgImage.height)
        cache.setObject(Box(image), forKey: cacheKey, cost: cost)
        return image
    }
}

/// 清晰的封面怎么铺在底上。卡片样式只有模糊封面; 铺满时封面贴着小组件的边画, 靠里的一侧渐隐进
/// 模糊封面, 和播放页「封面样式 › 铺满」一样连成一整块。
enum CoverPlayerBleed {
    case none
    /// 整块就是封面, 下半截压暗(小号, 以及经典款的小号)。
    case whole
    /// 中号: 左边一块, 往右渐隐。
    case leading
    /// 大号: 上面一截铺满整宽, 往下渐隐。
    case top
}

enum CoverPlayerBleedMetrics {
    /// 铺满样式 App 写的是 600 像素封面(见 `AudioPlayerService.updatePlaybackState`), 按原尺寸读, 贴边铺满才不糊。
    static let coverPixelSize = WidgetCoverThumbnailDecoder.bleedCoverMaxPixelSize

    /// 中号比整高略宽, 右栏的字照卡片样式的位置排, 正好压在渐隐的尾巴上。
    static func leadingWidth(in size: CGSize) -> CGFloat {
        min(size.height * 1.15, size.width * 0.6)
    }
    static let leadingFadeStart: CGFloat = 0.55

    /// 大号往下留出歌名、进度和按钮那一截(连下边距约 128pt), 渐隐差不多在歌名顶上收完:
    /// 封面下沿常有字, 半透明地叠在歌名后面会显得脏。
    static func topHeight(in size: CGSize) -> CGFloat {
        max(size.height * 0.55, size.height - 110)
    }
    static let topFadeStart: CGFloat = 0.5

    /// 渐隐按 smoothstep 取几个点, 不留硬边。
    static func fadeStops(from start: CGFloat) -> [Gradient.Stop] {
        let span = 1 - start
        return [
            .init(color: .black, location: start),
            .init(color: .black.opacity(0.84), location: start + span * 0.25),
            .init(color: .black.opacity(0.5), location: start + span * 0.5),
            .init(color: .black.opacity(0.16), location: start + span * 0.75),
            .init(color: .black.opacity(0), location: 1),
        ]
    }
}

struct CoverPlayerBackdrop: View {
    let coverImageName: String?
    var bleed: CoverPlayerBleed = .none
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if renderingMode == .fullColor {
            GeometryReader { geometry in
                let size = geometry.size
                let pixelSize = WidgetCoverThumbnailDecoder.backdropMaxPixelSize(isBleed: bleed != .none)
                let decodedCover = WidgetBoundedCoverCache.thumbnail(
                    named: coverImageName,
                    maxPixelSize: pixelSize
                )
                ZStack(alignment: .topLeading) {
                    WidgetDesign.canvasBase
                    if let decodedCover {
                        if bleed == .whole {
                            coverFill(decodedCover)
                                .frame(width: size.width, height: size.height)
                            // 整块就是封面: 下半截压暗, 字和按钮压在上面。
                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(0), location: 0.30),
                                    .init(color: .black.opacity(0.72), location: 1),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        } else {
                            // Reuse the single decoded thumbnail across blurred backdrop and sharp bleed
                            // so WidgetKit never decodes or caches two copies of the same artwork.
                            coverFill(decodedCover)
                                .frame(width: size.width, height: size.height)
                                .scaleEffect(1.35)
                                .blur(radius: 30)
                                .saturation(1.25)
                            // 浅色封面上白字也要读得清。
                            LinearGradient(
                                colors: [.black.opacity(0.22), .black.opacity(0.48)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            sharpBleed(decodedCover, in: size)
                        }
                    } else {
                        // 单色时中性色在这块深底上是白的, 压到 0.16 才不把白字衬没。
                        LinearGradient(
                            colors: [
                                WidgetDesign.prefersMonochrome
                                    ? Color.white.opacity(0.16)
                                    : WidgetDesign.brandTint.opacity(0.55),
                                WidgetDesign.canvasBase,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
            }
            .accessibilityHidden(true)
        } else {
            Color.clear
        }
    }

    private func coverFill(_ image: WidgetImage) -> some View {
        Color.clear
            .overlay {
                Image(widgetImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.fullColor)
                    .aspectRatio(contentMode: .fill)
            }
            .clipped()
    }

    /// 铺满时压在模糊底上的那张清晰封面。先按自己那一块定框、裁掉, 再套渐隐蒙版。
    @ViewBuilder
    private func sharpBleed(_ image: WidgetImage, in size: CGSize) -> some View {
        switch bleed {
        case .leading:
            coverFill(image)
                .frame(width: CoverPlayerBleedMetrics.leadingWidth(in: size), height: size.height)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: CoverPlayerBleedMetrics.fadeStops(from: CoverPlayerBleedMetrics.leadingFadeStart),
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
        case .top:
            let height = CoverPlayerBleedMetrics.topHeight(in: size)
            // 方封面按整宽画、贴着顶边, 多出来的下半截落在渐隐段里裁掉。
            coverFill(image)
                .frame(width: size.width, height: max(size.width, height))
                .frame(width: size.width, height: height, alignment: .top)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: CoverPlayerBleedMetrics.fadeStops(from: CoverPlayerBleedMetrics.topFadeStart),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            // 歌名和进度压在渐隐的尾巴上, 底下再压暗一层。
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0), location: 0.5),
                    .init(color: .black.opacity(0.4), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        case .none, .whole:
            EmptyView()
        }
    }
}
