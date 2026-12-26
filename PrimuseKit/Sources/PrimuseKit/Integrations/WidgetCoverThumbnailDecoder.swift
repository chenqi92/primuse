import CoreGraphics
import Foundation
import ImageIO

/// Bounded cover-art thumbnail decoding for WidgetKit extensions.
///
/// Always downsamples through `CGImageSourceCreateThumbnailAtIndex` and returns
/// `nil` on failure — never falling back to unbounded full-resolution decoding —
/// so extensions stay safely within WidgetKit's strict 30 MB memory budget.
public enum WidgetCoverThumbnailDecoder {
    public static let backdropBlurMaxPixelSize = 96
    public static let bleedCoverMaxPixelSize = 600

    /// Returns the single target pixel size for `CoverPlayerBackdrop`.
    /// Bleed layouts decode once at `bleedCoverMaxPixelSize` and reuse the decoded
    /// image across both layers; blur-only card layouts decode at `backdropBlurMaxPixelSize`.
    public static func backdropMaxPixelSize(isBleed: Bool) -> Int {
        isBleed ? bleedCoverMaxPixelSize : backdropBlurMaxPixelSize
    }

    public static func thumbnail(at fileURL: URL, maxPixelSize: Int) -> CGImage? {
        guard maxPixelSize > 0 else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(
                fileURL as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            return createThumbnail(from: source, maxPixelSize: maxPixelSize)
        }
    }

    public static func thumbnail(from data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty, maxPixelSize > 0 else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            return createThumbnail(from: source, maxPixelSize: maxPixelSize)
        }
    }

    private static func createThumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary)
    }
}
