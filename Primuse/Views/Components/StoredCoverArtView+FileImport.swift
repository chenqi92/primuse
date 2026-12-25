import Foundation
import ImageIO

/// Off-main, size-bounded image file reader and thumbnail decoder for `LibraryArtworkEditorSheet`.
///
/// Prevents OOM and main-thread stalls when importing oversized RAW/TIFF/PNG images from Files
/// or rendering macOS upload previews.
enum LibraryArtworkFileImportHelper {
    nonisolated static func readBoundedImageData(
        from url: URL,
        maxBytes: Int = LibraryArtworkImageProcessor.maximumInputBytes
    ) -> Data? {
        guard maxBytes > 0 else { return nil }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = values.fileSize,
           fileSize > maxBytes {
            return nil
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes + 1),
              !data.isEmpty,
              data.count <= maxBytes else {
            return nil
        }
        return data
    }

    nonisolated static func decodePreviewImage(
        from data: Data,
        maximumPixels: Int = 512
    ) -> PlatformImage? {
        guard !data.isEmpty, maximumPixels > 0 else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false,
            ] as CFDictionary),
            let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
            ] as CFDictionary) else {
                return nil
            }
            #if os(macOS)
            return PlatformImage(cgImage: cgImage, size: .zero)
            #else
            return PlatformImage(cgImage: cgImage)
            #endif
        }
    }

    static func loadUploadedPreview(
        contentID: String,
        maximumPixels: Int = 512
    ) async -> PlatformImage? {
        await Task.detached(priority: .utility) { () -> PlatformImage? in
            guard !Task.isCancelled,
                  let data = MetadataAssetStore.shared.customArtworkData(contentID: contentID) else {
                return nil
            }
            return decodePreviewImage(from: data, maximumPixels: maximumPixels)
        }.value
    }
}
