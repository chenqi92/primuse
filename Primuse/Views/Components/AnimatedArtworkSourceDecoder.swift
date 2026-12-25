import CoreGraphics
import Foundation
import ImageIO

/// Serialized, single-`CGImageSource` frame decoder for animated artwork.
///
/// Creating a fresh `CGImageSourceCreateWithData` on every cache-missed frame re-parses the
/// entire GIF/APNG/WebP container header and frame table on every loop pass. Holding one
/// `CGImageSource` inside a dedicated actor serializes ImageIO access safely off the main
/// thread and drains temporary decode allocations each frame via `autoreleasepool`.
actor AnimatedArtworkSourceDecoder {
    private final class SourceBox: @unchecked Sendable {
        let source: CGImageSource
        init(_ source: CGImageSource) { self.source = source }
    }

    nonisolated let frameCount: Int
    private(set) var decodedFrameCallCount = 0
    private let sourceBox: SourceBox

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary) else {
            return nil
        }
        self.frameCount = CGImageSourceGetCount(source)
        self.sourceBox = SourceBox(source)
    }

    func decodedFrame(
        at index: Int,
        cacheKey: String,
        maximumPixelSize: Int
    ) -> CGImage? {
        guard !Task.isCancelled, index >= 0, index < frameCount else { return nil }
        let key = "\(cacheKey)|\(maximumPixelSize)|\(index)" as NSString
        if let cached = animatedArtworkFrameCache.object(forKey: key) {
            return cached
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maximumPixelSize),
        ] as CFDictionary
        let decoded: CGImage? = autoreleasepool {
            guard !Task.isCancelled else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(sourceBox.source, index, options)
        }
        guard !Task.isCancelled, let decoded else { return nil }
        decodedFrameCallCount += 1
        animatedArtworkFrameCache.setObject(
            decoded,
            forKey: key,
            cost: decoded.bytesPerRow * decoded.height
        )
        return decoded
    }
}
