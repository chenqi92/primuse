import CryptoKit
import ImageIO
import PrimuseKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Bounded, off-main ImageIO thumbnail cache shared by `CoverArtView` and `ArtworkView`
/// so view `body` never performs synchronous full-resolution `PlatformImage(data:)` decoding
/// on the main thread.
enum CoverArtDecodedCache {
    nonisolated(unsafe) private static let cache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 8 * 1_024 * 1_024
        return cache
    }()

    @MainActor private static var purgeObservers: [NSObjectProtocol] = []

    nonisolated static func cacheKey(for data: Data, maximumPixels: Int) -> NSString {
        let digest = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(digest)@\(max(1, maximumPixels))" as NSString
    }

    nonisolated static func cachedImage(for data: Data?, maximumPixels: Int) -> PlatformImage? {
        guard let data, !data.isEmpty else { return nil }
        return cache.object(forKey: cacheKey(for: data, maximumPixels: maximumPixels))
    }

    nonisolated static func removeAll() {
        cache.removeAllObjects()
    }

    @MainActor
    static func decode(data: Data?, maximumPixels: Int) async -> PlatformImage? {
        guard let data, !data.isEmpty, maximumPixels > 0 else { return nil }
        installPurgeObserversIfNeeded()
        return await Task.detached(priority: .utility) { () -> PlatformImage? in
            guard !Task.isCancelled else { return nil }
            let key = cacheKey(for: data, maximumPixels: maximumPixels)
            if let hit = cache.object(forKey: key) {
                return hit
            }
            guard let decoded = decodeSync(data: data, maximumPixels: maximumPixels) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }
            let cost = decoded.platformCGImage.map { $0.bytesPerRow * $0.height } ?? 0
            cache.setObject(decoded, forKey: key, cost: cost)
            return decoded
        }.value
    }

    nonisolated static func decodeSync(data: Data, maximumPixels: Int) -> PlatformImage? {
        guard !data.isEmpty, maximumPixels > 0 else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false,
            ] as CFDictionary),
            let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, maximumPixels),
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

    @MainActor
    private static func installPurgeObserversIfNeeded() {
        guard purgeObservers.isEmpty else { return }
        var names: [Notification.Name] = [.primuseMemoryPressure]
        #if os(iOS) || os(tvOS)
        names.append(UIApplication.didEnterBackgroundNotification)
        #endif
        purgeObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                removeAll()
            }
        }
    }
}

struct CoverArtDecodeKey: Equatable, Sendable {
    let data: Data?
    let maximumPixels: Int
}

struct CoverArtDecodedState {
    private(set) var key: CoverArtDecodeKey?
    private(set) var image: PlatformImage?

    func image(for currentKey: CoverArtDecodeKey) -> PlatformImage? {
        guard key == currentKey else { return nil }
        return image
    }

    mutating func update(key: CoverArtDecodeKey, image: PlatformImage?) {
        if let image {
            self.key = key
            self.image = image
        } else {
            self.key = nil
            self.image = nil
        }
    }
}

struct CoverArtView: View {
    let data: Data?
    var predecodedImage: PlatformImage? = nil
    var size: CGFloat = 48
    var cornerRadius: CGFloat = 8
    /// Mac 上没有数据时是否画音符。默认不画：没数据多半是「还没有当前歌曲」
    /// 或「封面还在读」，冷启动续播恢复前画音符会先闪一下再变成封面。
    /// 只有确认这首歌没有封面时才传 true。
    var showsMissingArtworkIcon = false

    @Environment(\.displayScale) private var displayScale
    @State private var decodedState = CoverArtDecodedState()

    init(
        data: Data?,
        size: CGFloat = 48,
        cornerRadius: CGFloat = 8,
        showsMissingArtworkIcon: Bool = false
    ) {
        self.data = data
        self.predecodedImage = nil
        self.size = size
        self.cornerRadius = cornerRadius
        self.showsMissingArtworkIcon = showsMissingArtworkIcon
    }

    init(
        image: PlatformImage?,
        size: CGFloat = 48,
        cornerRadius: CGFloat = 8,
        showsMissingArtworkIcon: Bool = false
    ) {
        self.data = nil
        self.predecodedImage = image
        self.size = size
        self.cornerRadius = cornerRadius
        self.showsMissingArtworkIcon = showsMissingArtworkIcon
    }

    private var maximumPixels: Int {
        UploadedArtworkLoader.maximumPixels(forSide: size, displayScale: displayScale)
    }

    var body: some View {
        let currentKey = CoverArtDecodeKey(data: data, maximumPixels: maximumPixels)
        let image = predecodedImage ?? decodedState.image(for: currentKey)
        Group {
            if let image {
                if ArtworkContentLayout.isRectangular(image.size) {
                    UncroppedArtwork(image: image) {
                        Image(platformImage: image).renderingMode(.original).resizable().scaledToFill()
                    }
                } else {
                    Image(platformImage: image).renderingMode(.original).resizable().scaledToFill()
                }
            } else {
                #if os(macOS)
                if showsMissingArtworkIcon {
                    MacDefaultArtwork()
                } else {
                    Color.clear
                        .accessibilityHidden(true)
                }
                #else
                OptionalAppIconArtwork {
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .fill(.ultraThinMaterial)
                        Image(systemName: "music.note")
                            .font(.system(size: size * 0.4))
                            .foregroundStyle(.secondary)
                    }
                }
                #endif
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: currentKey) {
            guard predecodedImage == nil, let data, !data.isEmpty else {
                decodedState.update(key: currentKey, image: nil)
                return
            }
            let decoded = await CoverArtDecodedCache.decode(data: data, maximumPixels: currentKey.maximumPixels)
            guard !Task.isCancelled else { return }
            decodedState.update(key: currentKey, image: decoded)
        }
    }
}

#Preview {
    HStack(spacing: 16) {
        CoverArtView(data: nil, size: 40)
        CoverArtView(data: nil, size: 60)
        CoverArtView(data: nil, size: 100)
    }
    .padding()
}

#if os(macOS)
struct MacDefaultArtwork: View {
    var body: some View {
        OptionalAppIconArtwork {
            GeometryReader { geometry in
                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: min(geometry.size.width, geometry.size.height) * 0.32))
                            .foregroundStyle(.secondary)
                    }
            }
            .accessibilityHidden(true)
        }
    }
}
#endif

struct OptionalAppIconArtwork<Fallback: View>: View {
    @AppStorage(MissingArtworkStyle.storageKey) private var styleRawValue = MissingArtworkStyle.standard.rawValue
    let symbol: String
    private let fallback: Fallback

    init(symbol: String = "music.note", @ViewBuilder fallback: () -> Fallback) {
        self.symbol = symbol
        self.fallback = fallback()
    }

    var body: some View {
        if MissingArtworkStyle(storedValue: styleRawValue).usesAppIcon(forPlaceholderSymbol: symbol) {
            CurrentAppIconArtwork()
        } else {
            fallback
        }
    }
}

struct CurrentAppIconArtwork: View {
    #if os(macOS)
    @AppStorage("pm.mac.appIcon") private var iconID = ""
    #else
    @AppStorage("primuse.appIconChoice") private var iconID = ""
    #endif

    private var previewAsset: String {
        #if os(macOS)
        MacAppIcon.option(for: iconID).previewAsset
        #else
        AppIconService.shared.availableOptions.first { $0.id == iconID }?.previewAsset ?? "AppIconPreview"
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            Image(previewAsset)
                .resizable()
                .scaledToFill()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
        }
        .accessibilityHidden(true)
    }
}
