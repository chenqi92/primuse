import CryptoKit
import Foundation
import ImageIO
import PrimuseKit
import UniformTypeIdentifiers

/// A decoded, size-bounded Commons portrait ready for display. `CGImage` is immutable once created.
struct ArtistCommonsPortraitImage: @unchecked Sendable {
    let sourceURL: URL
    let cgImage: CGImage
}

/// Downloads the Commons portrait chosen for an artist profile and keeps a small downsampled copy on disk.
/// Network access happens only in `prefetch`, which `ArtistMetadataStore` calls from the gated, user-initiated
/// profile fetch; opening an artist page only reads this cache.
actor ArtistCommonsPortraitLoader {
    static let shared = ArtistCommonsPortraitLoader()
    static let defaultMaxCachedImages = 500

    typealias RequestLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let cacheDirectory: URL?
    private let loader: RequestLoader
    private let maxCachedImages: Int

    init(
        cacheDirectory: URL? = ArtistCommonsPortraitLoader.defaultCacheDirectory(),
        loader: RequestLoader? = nil,
        maxCachedImages: Int = ArtistCommonsPortraitLoader.defaultMaxCachedImages
    ) {
        self.cacheDirectory = cacheDirectory
        self.loader = loader ?? Self.makeDefaultLoader()
        self.maxCachedImages = max(1, maxCachedImages)
    }

    static func defaultCacheDirectory() -> URL {
        FileManager.default
            .primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("artist-portraits", isDirectory: true)
    }

    /// Downloads and caches the portrait unless it is already cached. Returns whether a verified image is cached.
    @discardableResult
    func prefetch(_ portrait: ArtistCommonsPortrait) async -> Bool {
        guard ArtistCommonsPortraitPolicy.isUploadImageURL(portrait.imageURL),
              let fileURL = cacheFileURL(for: portrait.imageURL) else { return false }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: fileURL.path) {
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            return true
        }

        var request = URLRequest(url: portrait.imageURL)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let result = try? await loader(request),
              !Task.isCancelled,
              let http = result.1 as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, ArtistCommonsPortraitPolicy.isUploadImageURL(finalURL),
              http.mimeType?.lowercased().hasPrefix("image/") == true,
              result.0.count <= ArtistCommonsPortraitPolicy.maxImageBytes,
              let image = Self.downsampledImage(from: result.0),
              let encoded = Self.encoded(image) else { return false }
        do {
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: fileURL, options: .atomic)
        } catch {
            return false
        }
        trimCache()
        return true
    }

    /// Local cache only; never touches the network.
    func cachedImage(for portrait: ArtistCommonsPortrait) -> ArtistCommonsPortraitImage? {
        guard let fileURL = cacheFileURL(for: portrait.imageURL),
              let data = try? Data(contentsOf: fileURL),
              data.count <= ArtistCommonsPortraitPolicy.maxImageBytes,
              let image = Self.downsampledImage(from: data) else { return nil }
        return ArtistCommonsPortraitImage(sourceURL: portrait.imageURL, cgImage: image)
    }

    /// Rejects oversized sources before decoding, then decodes a thumbnail no larger than the display bound.
    static func downsampledImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width <= ArtistCommonsPortraitPolicy.maxSourcePixelDimension,
              height <= ArtistCommonsPortraitPolicy.maxSourcePixelDimension,
              width * height <= ArtistCommonsPortraitPolicy.maxSourcePixelCount else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ArtistCommonsPortraitPolicy.maxDecodedPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    private static func encoded(_ image: CGImage) -> Data? {
        let isOpaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, (isOpaque ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private func cacheFileURL(for imageURL: URL) -> URL? {
        guard let cacheDirectory else { return nil }
        let digest = SHA256.hash(data: Data(imageURL.absoluteString.utf8))
        return cacheDirectory.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
    }

    private func trimCache() {
        guard let cacheDirectory,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: cacheDirectory,
                  includingPropertiesForKeys: [.contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ),
              files.count > maxCachedImages else { return }
        let byAge = files.map { url -> (URL, TimeInterval) in
            let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (url, date?.timeIntervalSinceReferenceDate ?? 0)
        }.sorted { $0.1 < $1.1 }
        for (url, _) in byAge.prefix(files.count - maxCachedImages) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// No redirects (the final URL must stay on `upload.wikimedia.org`) and a byte cap enforced while streaming.
    private static func makeDefaultLoader() -> RequestLoader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": WikipediaInsightPolicy.userAgent]
        let session = URLSession(configuration: configuration, delegate: ArtistCommonsRedirectRefusal(), delegateQueue: nil)
        return { request in
            let limit = ArtistCommonsPortraitPolicy.maxImageBytes
            let (bytes, response) = try await session.bytes(for: request)
            guard response.expectedContentLength <= Int64(limit) else { throw URLError(.dataLengthExceedsMaximum) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return (data, response)
        }
    }
}

private final class ArtistCommonsRedirectRefusal: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
