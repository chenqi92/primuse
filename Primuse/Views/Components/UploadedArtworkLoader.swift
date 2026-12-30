import ImageIO
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 用户上传的专辑、艺人封面。按显示尺寸分档解码，解好的放进一个有上限的共享缓存。
/// 以前不论格子多大都解成 1200 像素、留在每张卡片自己的状态里：懒加载列表滚出视野的卡片
/// 并不销毁，几百张上传头像就占掉几个 GB，滚到后面整页卡住，后面的头像也解不出来。
@MainActor
enum UploadedArtworkLoader {
    /// 不知道显示尺寸时(详情页大图、编辑器)沿用原来的上限。
    nonisolated static let defaultMaximumPixels = 1_200
    /// 比默认上限小的几档，与封面视图的分档一致。
    nonisolated private static let smallerPixelTiers = [96, 192, 384, 768]

    nonisolated(unsafe) private static let decodedImages: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 500
        cache.totalCostLimit = 48 * 1_024 * 1_024
        return cache
    }()

    private static var purgeObservers: [NSObjectProtocol] = []

    /// 每个在读的任务都可能持有整份原图。排队的格子只留请求，离屏后可以直接撤掉。
    private static let readLimit = 4
    private static var activeCount = 0
    private static var pending: [Read] = []
    private static var reads: [NSString: Read] = [:]

    @MainActor
    private final class Read {
        let contentID: String
        let maximumPixels: Int
        let readData: @Sendable (String) async -> Data?
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<PlatformImage?, Never>] = [:]

        init(_ contentID: String, _ maximumPixels: Int, _ readData: @escaping @Sendable (String) async -> Data?) {
            self.contentID = contentID
            self.maximumPixels = maximumPixels
            self.readData = readData
        }
    }

    /// 边长(点)乘屏幕倍率，向上取到最近的一档。
    nonisolated static func maximumPixels(forSide side: CGFloat?, displayScale: CGFloat) -> Int {
        guard let side, side.isFinite, side > 0, displayScale.isFinite, displayScale > 0 else {
            return defaultMaximumPixels
        }
        let pixels = (side * displayScale).rounded(.up)
        return smallerPixelTiers.first { CGFloat($0) >= pixels } ?? defaultMaximumPixels
    }

    /// 缓存里现成的那一份。卡片滚回视野时第一帧就有图，不先露出下面那层。
    nonisolated static func cachedImage(contentID: String?, maximumPixels: Int) -> PlatformImage? {
        guard let contentID else { return nil }
        return decodedImages.object(forKey: cacheKey(contentID, maximumPixels))
    }

    nonisolated static func removeAllDecodedImages() {
        decodedImages.removeAllObjects()
    }

    static func load(
        contentID: String?,
        maximumPixels: Int = defaultMaximumPixels,
        readData: @escaping @Sendable (String) async -> Data? = { contentID in
            MetadataAssetStore.shared.customArtworkData(contentID: contentID)
        },
        apply: @MainActor (PlatformImage?) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        guard let contentID else {
            apply(nil)
            return
        }
        installPurgeObserversIfNeeded()
        if let cached = cachedImage(contentID: contentID, maximumPixels: maximumPixels) {
            apply(cached)
            return
        }
        let key = cacheKey(contentID, maximumPixels)
        let joinedActiveRead = reads[key]?.task != nil
        var image = await thumbnail(contentID, maximumPixels, readData)
        // 同步刚把文件写到本机时，通知触发的重读可能碰上前一次「还没有文件」的结果。
        if joinedActiveRead, image == nil, !Task.isCancelled {
            image = await thumbnail(contentID, maximumPixels, readData)
        }
        guard !Task.isCancelled else { return }
        apply(image)
    }

    private static func thumbnail(
        _ contentID: String, _ maximumPixels: Int, _ readData: @escaping @Sendable (String) async -> Data?
    ) async -> PlatformImage? {
        let key = cacheKey(contentID, maximumPixels)
        let read = reads[key] ?? Read(contentID, maximumPixels, readData)
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                read.waiters[waiter] = continuation
                if reads[key] == nil {
                    reads[key] = read
                    pending.append(read)
                    startPendingReads()
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let continuation = read.waiters.removeValue(forKey: waiter) else { return }
                continuation.resume(returning: nil)
                guard read.waiters.isEmpty else { return }
                reads[cacheKey(contentID, maximumPixels)] = nil
                if let task = read.task {
                    task.cancel()
                } else {
                    pending.removeAll { $0 === read }
                }
            }
        }
    }

    private static func startPendingReads() {
        while activeCount < readLimit, !pending.isEmpty {
            let read = pending.removeFirst()
            activeCount += 1
            read.task = Task.detached(priority: .utility) { [contentID = read.contentID, maximumPixels = read.maximumPixels, readData = read.readData] in
                var image: PlatformImage?
                if !Task.isCancelled, let data = await readData(contentID), !Task.isCancelled {
                    image = decode(data, maximumPixels: maximumPixels)
                }
                await finish(read, image: image)
            }
        }
    }

    private static func finish(_ read: Read, image: PlatformImage?) {
        // 同步文件读取中途无法打断，真正结束时才让出名额。同一个键可能已有新的请求。
        activeCount -= 1
        defer { startPendingReads() }
        let key = cacheKey(read.contentID, read.maximumPixels)
        guard reads[key] === read else { return }
        reads[key] = nil
        if let image {
            decodedImages.setObject(image, forKey: key, cost: cost(of: image))
        }
        for continuation in read.waiters.values { continuation.resume(returning: image) }
        read.waiters.removeAll()
    }

    nonisolated private static func decode(_ data: Data, maximumPixels: Int) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        #if os(macOS)
        return PlatformImage(cgImage: frame, size: .zero)
        #else
        return PlatformImage(cgImage: frame)
        #endif
    }

    nonisolated private static func cacheKey(_ contentID: String, _ maximumPixels: Int) -> NSString {
        "\(contentID)@\(maximumPixels)" as NSString
    }

    nonisolated private static func cost(of image: PlatformImage) -> Int {
        image.platformCGImage.map { $0.bytesPerRow * $0.height } ?? 0
    }

    /// 内存告警、退到后台时清空：盘上的原图还在，再显示时重新解。
    private static func installPurgeObserversIfNeeded() {
        guard purgeObservers.isEmpty else { return }
        var names: [Notification.Name] = [.primuseMemoryPressure]
        #if os(iOS) || os(tvOS)
        names.append(UIApplication.didEnterBackgroundNotification)
        #endif
        purgeObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                removeAllDecodedImages()
            }
        }
    }
}

extension UploadedArtworkLoader {
    /// 这一层此刻要画的上传图：手上的那张，或缓存里现成的；滚出视野时不拿。
    nonisolated static func shown(
        _ image: PlatformImage?, contentID: String?, isOnScreen: Bool, maximumPixels: Int
    ) -> PlatformImage? {
        guard contentID != nil, isOnScreen else { return nil }
        return image ?? cachedImage(contentID: contentID, maximumPixels: maximumPixels)
    }

    /// 静态卡片下面的自动封面层要不要挂。上传图已经画出来、或卡片滚出了视野就不挂：
    /// 被盖住的层照样读盘、联网、解码。上传图还没取到或取不到时照旧垫在下面。
    nonisolated static func mountsAutomaticLayers(
        upload: PlatformImage?, contentID: String?, isOnScreen: Bool, isStatic: Bool
    ) -> Bool {
        guard isStatic, contentID != nil else { return true }
        return isOnScreen && upload == nil
    }
}

extension View {
    /// 上传封面那一层滚出视野就放掉解好的图。Mac 的懒加载格子滚出去并不销毁，也不一定收到
    /// `onDisappear`，要看滚动可见性；首页看板这类卡片数固定的地方关着这项检测。
    func uploadedArtworkVisibility(isTracked: Bool, onChange: @escaping (Bool) -> Void) -> some View {
        modifier(UploadedArtworkVisibilityModifier(isTracked: isTracked, onChange: onChange))
    }
}

private struct UploadedArtworkVisibilityModifier: ViewModifier {
    let isTracked: Bool
    let onChange: (Bool) -> Void
    @Environment(\.tracksArtworkScrollVisibility) private var tracksScrollVisibility
    @State private var release = CachedArtworkView.DecodedArtworkState()

    func body(content: Content) -> some View {
        #if os(macOS)
        visible(content)
            .if(isTracked && tracksScrollVisibility) { view in
                view.onScrollVisibilityChange(threshold: 0.01) { onChange($0) }
            }
        #else
        visible(content)
        #endif
    }

    /// 同封面视图：当场改可见状态会在一次布局里再次触发布局，等本轮布局结束、行仍在屏幕外才放。
    private func visible(_ content: Content) -> some View {
        content.onScreenPresence {
            release.cancelRelease()
            onChange(true)
        } left: {
            release.releaseAfterLayout { onChange(false) }
        }
    }
}
