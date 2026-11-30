import CryptoKit
import SwiftUI
import ImageIO
import MusicKit
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct ArtworkImagePreference: Equatable {
    let image: PlatformImage?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.image === rhs.image }
}

struct ArtworkImagePreferenceKey: PreferenceKey {
    static var defaultValue: ArtworkImagePreference? { nil }

    static func reduce(value: inout ArtworkImagePreference?, nextValue: () -> ArtworkImagePreference?) {
        // ZStack 后面的图片盖在前面之上；透明的未加载层不遮住已有图片。
        if let image = nextValue() { value = image }
    }
}

private struct ReportsArtworkImageKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var reportsArtworkImage: Bool {
        get { self[ReportsArtworkImageKey.self] }
        set { self[ReportsArtworkImageKey.self] = newValue }
    }
}

/// Loads cover art with a unified three-tier strategy:
/// 1. Memory cache (NSCache, keyed by songID + size bucket)
/// 2. Disk cache (MetadataAssetStore, keyed by songID)
/// 3. Source fetch (URL download / sidecar download / embedded extraction)
///
/// Decoding runs off the main thread via ImageIO so list scrolling never
/// pays for `PlatformImage(data:)` lazy decode at draw time. Each cover is
/// downsampled to a bounded pixel bucket selected from the view's point size
/// and display scale. Rectangular covers reserve enough pixels on their short
/// edge for square aspect-fill slots, within the full-resolution decode cap.
///
/// `coverRef` stores the source-side reference:
/// - Media servers: full API URL (https://...)
/// - NAS/protocol: sidecar relative path (/Music/Album/cover.jpg) or nil (embedded)
/// - Legacy: old hashed filename (abc123.jpg) — read from local cache directly
struct CachedArtworkView: View {
    let coverRef: String?
    var songID: String? = nil
    var size: CGFloat? = nil
    var cornerRadius: CGFloat = 12
    var sourceID: String? = nil
    var filePath: String? = nil
    var fileFormat: AudioFormat? = nil
    /// For album/artist artwork fetched by ArtworkFetchService
    var albumID: String? = nil
    var albumTitle: String? = nil
    var albumYear: Int? = nil
    var albumTrackCount: Int? = nil
    var artistID: String? = nil
    var artistName: String? = nil
    var placeholderIcon: String = "music.note"
    var showsPlaceholder: Bool = true
    var presentationRole: ArtworkPresentationRole = .staticFirstFrame
    var animationRequiresPlayback = false
    var isPlaying = true
    var isAnimationVisible = true
    var loadsHighResolution = true
    var fillsProposedSize: Bool = false
    var revisionToken: Int = 0
    var onResolutionChange: (Bool) -> Void = { _ in }
    private var crossfadesArtwork = false
    private var fitsWholeArtwork = false
    private var wholeArtworkFrameAspectRatio: CGFloat?
    private var tracksScrollVisibility = true

    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityPlayAnimatedImages) private var playAnimatedImages
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.reportsArtworkImage) private var reportsArtworkImage
    @Environment(\.motionCoverLookupEnabled) private var motionCoverLookupEnabled
    // 不用 @AppStorage: 每张封面四个偏好观察者, 一屏几十张, 任何一处写偏好都要全部醒来一遍。
    // 见 `AnimatedArtworkPreferences`。
    private var animatedArtworkEnabled: Bool { AnimatedArtworkPreferences.shared.animatedArtworkEnabled }
    private var animatedArtworkUnmeteredOnly: Bool { AnimatedArtworkPreferences.shared.animatedArtworkUnmeteredOnly }
    private var motionArtworkServiceEnabled: Bool { AnimatedArtworkPreferences.shared.motionArtworkServiceEnabled }
    /// 要问的动态封面源，按优先级；开关关着时为空。
    private var motionArtworkEndpoints: [MotionArtworkEndpoint] {
        _ = AnimatedArtworkPreferences.shared.importedMotionArtworkRevision
        return AnimatedArtworkPreferences.shared.activeMotionArtworkEndpoints
    }
    private func motionArtworkCookie(for configID: String) -> String? {
        let settings = AppServices.shared.scraperSettingsStore
        _ = settings.cookieSourceIDs
        guard let source = settings.sources.first(where: { $0.type == .custom(configID) }) else { return nil }
        return settings.cookie(for: source.id)
    }

    private var motionArtworkSong: PrimuseKit.Song? {
        if let songID { return library.song(id: songID) }
        return albumID.flatMap { library.albumSongs($0).first }
    }

    // Keep the bitmap in a reference holder: closures retained by a lazy
    // container otherwise capture old View / State values containing it.
    @State private var decodedArtworkState = DecodedArtworkState()
    /// 图换了才加一, body 读它来订阅。持有者不做成 @Observable: 在 .task、出现回调里
    /// 改 Observable 属性时 SwiftUI 会当场把整张视图图更新一遍, 一屏格子同时出现就是
    /// 一格一遍; @State 的改动并进下一次更新。
    @State private var decodedArtworkRevision = 0
    private var image: PlatformImage? {
        get {
            _ = decodedArtworkRevision
            return decodedArtworkState.image
        }
        nonmutating set {
            guard decodedArtworkState.image !== newValue else { return }
            decodedArtworkState.image = newValue
            decodedArtworkState.cachedIdentity = nil
            decodedArtworkRevision &+= 1
        }
    }

    @MainActor
    fileprivate final class DecodedArtworkState {
        var image: PlatformImage?; var cachedIdentity: String?
    }
    @State private var isArtworkVisible = true
    @State private var motionArtworkVideoURL: URL?
    /// 用户自己设的视频动态封面的首帧截图，见 `MotionArtworkVideoView.posterURL`。
    @State private var motionCoverPosterURL: URL?
    @State private var animatedArtworkData: Data?
    @State private var animatedArtworkDescriptor: ArtworkDescriptor?
    @State private var animatedArtworkIdentity: String?
    @State private var animatedArtworkStaticIdentity: String?
    @State private var animatedArtworkEndpointsKey: String?
    @State private var animatedArtworkContentKey: String?
    @State private var animatedArtworkExpiresAt: Date?
    @State private var animatedArtworkGeneration: String?
    @State private var resolvedAppleMusicArtwork: MusicKit.Artwork?
    @State private var resolvedAppleMusicArtworkID: String?
    @State private var loadedIdentity: String?
    @State private var displayedArtworkIdentity: String?
    /// 开了交叉淡入时，换歌后仍挂在屏幕上的上一首封面。只有 `crossfadesArtwork`
    /// 为真时才会被置位，所以读到它为真就等于「这是常驻位、且欠一次替换」。
    @State private var holdsPreviousArtwork = false
    /// 换歌那一次替换要换视图身份 —— 同一个 `Image` 换内容 SwiftUI 不做过渡，
    /// 只有新旧两个视图并存才能真正交叉淡入。没开交叉淡入时它恒为 0。
    @State private var artworkGeneration = 0
    @State private var cacheInvalidationRevision = 0
    @State private var artistAuthorization = false
    /// 灰色占位要等加载超过宽限期、或确认没有封面才露出来。冷启动内存缓存是空的，
    /// 满屏封面都要从盘上读，几十毫秒就回来；先闪一下占位再换成封面，整页看起来
    /// 就是在一块块地闪。
    @State private var placeholderRevealed = false
    @State private var animationPolicyRevision = 0
    @State private var animationCacheMaintenanceGeneration = 0
    @State private var animationCacheMaintenancePending = false


    /// Memory cache holds *already-decoded* PlatformImages. Cost is reported
    /// as real pixel byte count so the limit reflects actual memory pressure
    /// rather than the compressed source size.
    nonisolated(unsafe) private static let memoryCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 600
        cache.totalCostLimit = DecodedImageCacheBudget.foregroundLimit(for: .artworkViews)
        return cache
    }()

    /// Remember recent failed loads so scrolling away and back does not keep
    /// re-checking the same missing sidecar / source artwork. Each entry holds
    /// the time the view may ask again.
    nonisolated(unsafe) private static let failedLoadCache: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 1_000
        return cache
    }()

    static let failedLoadCacheTTL: TimeInterval = SourceArtworkFailureRetention.missingArtworkInterval
    nonisolated static let maximumSourceArtworkBytes = 32 * 1024 * 1024

    private final class ArtworkDescriptorBox: NSObject {
        let descriptor: ArtworkDescriptor
        init(_ descriptor: ArtworkDescriptor) { self.descriptor = descriptor }
    }

    private struct AnimatedArtworkInspection: Sendable {
        let descriptor: ArtworkDescriptor
        let contentKey: String
    }

    nonisolated(unsafe) private static let animationDescriptorCache: NSCache<NSString, ArtworkDescriptorBox> = {
        let cache = NSCache<NSString, ArtworkDescriptorBox>()
        cache.countLimit = 200
        return cache
    }()

    private static let animationDiskCache: ArtworkAnimationDiskCache = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("AnimatedArtwork", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        return ArtworkAnimationDiskCache(directory: directory)
    }()

    private nonisolated static let staticAnimationNegativeTTL: TimeInterval = 24 * 60 * 60
    private nonisolated static let transientAnimationFailureTTL: TimeInterval = 5 * 60
    private nonisolated static let configuredMotionArtworkMaximumPositiveTTL: TimeInterval = 24 * 60 * 60

    /// Deduplicates in-flight source fetches: multiple views requesting the same cover
    /// share a single network request instead of each fetching independently.
    private static let inFlightTracker = InFlightFetchTracker()
    private nonisolated static let memoryRevisions = ArtworkMemoryRevisions()

    private enum Bucket: String, Sendable, CaseIterable {
        case icon, thumb, smallCard, card, full

        var maximumPixels: Int {
            switch self {
            case .icon: 96
            case .thumb: 192
            case .smallCard: 384
            case .card: 768
            case .full: 1536
            }
        }
    }

    private var bucket: Bucket {
        Self.bucket(for: size, displayScale: displayScale)
    }

    private nonisolated static func bucket(for size: CGFloat?, displayScale: CGFloat = 3) -> Bucket {
        guard let size, size.isFinite, displayScale.isFinite, displayScale > 0 else { return .full }
        let pixels = max(1, ceil(size * displayScale))
        return Bucket.allCases.first { CGFloat($0.maximumPixels) >= pixels } ?? .full
    }

    /// Keep pathological source dimensions and hero surfaces bounded.
    private nonisolated static let fullMaxPixel: Int = 1536

    /// Shared session for source-side cover fetches. A delegate-backed
    /// URLSession strongly retains its delegate and never deallocates until
    /// explicitly invalidated, so creating one per fetch leaks both the
    /// session and the SmartSSLDelegate while scrolling long lists. Reuse a
    /// single long-lived session instead (SmartSSLDelegate is Sendable).
    private static let sharedArtworkSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: SmartSSLDelegate(), delegateQueue: nil)
    }()

    // Backward compatible init — old call sites use coverFileName
    init(coverFileName: String?, size: CGFloat? = nil, cornerRadius: CGFloat = 12,
         sourceID: String? = nil, filePath: String? = nil,
         fileFormat: AudioFormat? = nil,
         showsPlaceholder: Bool = true,
         presentationRole: ArtworkPresentationRole = .staticFirstFrame,
         animationRequiresPlayback: Bool = false,
         isPlaying: Bool = true,
         isAnimationVisible: Bool = true,
         loadsHighResolution: Bool = true,
         fillsProposedSize: Bool = false,
         revisionToken: Int = 0,
         onResolutionChange: @escaping (Bool) -> Void = { _ in }) {
        self.coverRef = coverFileName
        self.size = size
        self.cornerRadius = cornerRadius
        self.sourceID = sourceID
        self.filePath = filePath
        self.fileFormat = fileFormat
        self.showsPlaceholder = showsPlaceholder
        self.presentationRole = presentationRole
        self.animationRequiresPlayback = animationRequiresPlayback
        self.isPlaying = isPlaying
        self.isAnimationVisible = isAnimationVisible
        self.loadsHighResolution = loadsHighResolution
        self.fillsProposedSize = fillsProposedSize
        self.revisionToken = revisionToken
        self.onResolutionChange = onResolutionChange
    }

    // New init with explicit songID
    init(coverRef: String?, songID: String?, size: CGFloat? = nil, cornerRadius: CGFloat = 12,
         sourceID: String? = nil, filePath: String? = nil,
         fileFormat: AudioFormat? = nil,
         placeholderIcon: String = "music.note",
         showsPlaceholder: Bool = true,
         presentationRole: ArtworkPresentationRole = .staticFirstFrame,
         animationRequiresPlayback: Bool = false,
         isPlaying: Bool = true,
         isAnimationVisible: Bool = true,
         loadsHighResolution: Bool = true,
         fillsProposedSize: Bool = false,
         revisionToken: Int = 0,
         onResolutionChange: @escaping (Bool) -> Void = { _ in }) {
        self.coverRef = coverRef
        self.songID = songID
        self.size = size
        self.cornerRadius = cornerRadius
        self.sourceID = sourceID
        self.filePath = filePath
        self.fileFormat = fileFormat
        self.placeholderIcon = placeholderIcon
        self.showsPlaceholder = showsPlaceholder
        self.presentationRole = presentationRole
        self.animationRequiresPlayback = animationRequiresPlayback
        self.isPlaying = isPlaying
        self.isAnimationVisible = isAnimationVisible
        self.loadsHighResolution = loadsHighResolution
        self.fillsProposedSize = fillsProposedSize
        self.revisionToken = revisionToken
        self.onResolutionChange = onResolutionChange
    }

    // Album cover init. Rendering reads cache only; multi-provider online
    // scraping is maintenance work and must never be started by a view mount.
    init(albumID: String, albumTitle: String, artistName: String?,
         year: Int? = nil, trackCount: Int? = nil,
         size: CGFloat? = nil, cornerRadius: CGFloat = 12,
         showsPlaceholder: Bool = true,
         presentationRole: ArtworkPresentationRole = .staticFirstFrame,
         animationRequiresPlayback: Bool = false,
         isPlaying: Bool = true,
         isAnimationVisible: Bool = true,
         fillsProposedSize: Bool = false,
         revisionToken: Int = 0,
         onResolutionChange: @escaping (Bool) -> Void = { _ in }) {
        self.coverRef = nil
        self.albumID = albumID
        self.albumTitle = albumTitle
        self.albumYear = year
        self.albumTrackCount = trackCount
        self.artistName = artistName
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = "square.stack"
        self.showsPlaceholder = showsPlaceholder
        self.presentationRole = presentationRole
        self.animationRequiresPlayback = animationRequiresPlayback
        self.isPlaying = isPlaying
        self.isAnimationVisible = isAnimationVisible
        self.fillsProposedSize = fillsProposedSize
        self.revisionToken = revisionToken
        self.onResolutionChange = onResolutionChange
    }

    // Artist image init. Source-owned references may be fetched directly, but
    // a missing image does not fan out into an online scraper chain here.
    init(artistID: String, artistName: String, artworkReference: String? = nil,
         size: CGFloat? = nil, cornerRadius: CGFloat = 12,
         showsPlaceholder: Bool = true,
         fillsProposedSize: Bool = false,
         onResolutionChange: @escaping (Bool) -> Void = { _ in }) {
        self.coverRef = artworkReference
        self.artistID = artistID
        self.artistName = artistName
        self._artistAuthorization = State(initialValue: MusicAuthorization.currentStatus == .authorized)
        self.size = size
        self.cornerRadius = cornerRadius
        self.placeholderIcon = "music.mic"
        self.showsPlaceholder = showsPlaceholder
        self.fillsProposedSize = fillsProposedSize
        self.onResolutionChange = onResolutionChange
    }

    var body: some View {
        coverContent
        .if(size != nil && !fillsProposedSize) { view in
            view.frame(width: size!, height: size!)
        }
        .if(!fitsWholeArtwork && !fillsProposedSize) { view in
            view.aspectRatio(1, contentMode: .fit)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .if(reportsArtworkImage) { view in
            view.preference(key: ArtworkImagePreferenceKey.self, value: reportedArtworkImage)
        }
        .task(id: loadTaskIdentity) {
            await loadImage(
                for: loadIdentity,
                taskIdentity: loadTaskIdentity
            )
        }
        .modifier(OptionalAnimatedArtworkTasks(
            isEnabled: presentationRole == .animatedHero,
            loadIdentity: animationLoadIdentity,
            expiryIdentity: animatedArtworkExpiryIdentity,
            onLoad: { await loadAnimatedArtwork(for: $0) },
            onExpire: { await expireAnimatedArtwork(for: $0) },
            onPolicySignal: { animationPolicyRevision &+= 1 },
            onDisable: {
                motionArtworkVideoURL = nil
                motionCoverPosterURL = nil
                animatedArtworkData = nil
                animatedArtworkDescriptor = nil
                animatedArtworkIdentity = nil
                animatedArtworkStaticIdentity = nil
                animatedArtworkEndpointsKey = nil
                animatedArtworkContentKey = nil
                animatedArtworkExpiresAt = nil
                animatedArtworkGeneration = nil
            }
        ))
        .modifier(OptionalAppleMusicArtworkTask(
            isEnabled: sourceID == AppleMusicLibraryService.systemSourceID
                && !StoredArtworkOrigin.preservesLocalChoice(coverRef),
            loadIdentity: appleMusicArtworkLoadIdentity,
            identity: appleMusicArtworkIdentity,
            loadsHighResolution: loadsHighResolution,
            onResolve: { await resolveAppleMusicArtwork(for: $0) },
            onDisable: {
                resolvedAppleMusicArtwork = nil
                resolvedAppleMusicArtworkID = nil
            }
        ))
        .modifier(OptionalDeferredEmbeddedArtworkTask(songID: deferredEmbeddedArtworkSongID))
        .onChange(of: hasResolvedArtwork) { _, isResolved in
            if isResolved { onResolutionChange(true) }
        }
        .onAppear {
            if artistID != nil { artistAuthorization = MusicAuthorization.currentStatus == .authorized }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            if artistID != nil { artistAuthorization = MusicAuthorization.currentStatus == .authorized }
            if !tracksScrollVisibility, displayedImage == nil, !hasNoArtworkSource { cacheInvalidationRevision &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
            guard shouldReload(after: note) else { return }
            let diskKey = sourceAnimationDiskKey
            Self.memoryCache.removeObject(forKey: cacheKey as NSString)
            clearAnimatedArtworkCache()
            performAnimationCacheMaintenance(
                keys: diskKey.isEmpty ? [] : [diskKey],
                removesOnlyNegativeEntries: false
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
            guard ArtworkCacheReloadPolicy.shouldReload(
                cachedSongID: note.object as? String,
                displayedSongID: songID,
                hasResolvedImage: displayedImage != nil
            ) else { return }
            Self.failedLoadCache.removeObject(forKey: loadIdentity as NSString)
            clearAnimatedArtworkCache()
            cacheInvalidationRevision &+= 1
        }
        .onChange(of: NetworkMonitor.shared.pathGeneration) { _, _ in
            Self.failedLoadCache.removeObject(forKey: loadIdentity as NSString)
            let diskKeys = ([sourceAnimationDiskKey] + motionArtworkDiskKeys).filter { !$0.isEmpty }
            performAnimationCacheMaintenance(
                keys: diskKeys,
                removesOnlyNegativeEntries: true
            )
        }
        .onAppear { isArtworkVisible = true }
        #if os(macOS)
        .if(tracksScrollVisibility) { view in
            view.onScrollVisibilityChange(threshold: 0.01) { visible in
                if visible {
                    isArtworkVisible = true
                } else {
                    releaseStaticArtwork()
                }
            }
        }
        #endif
        .onDisappear {
            releaseStaticArtwork()
            clearAnimatedArtworkCache()
        }
    }

    @ViewBuilder
    private var coverContent: some View {
        if let size, !fillsProposedSize {
            coverLayer.frame(width: size, height: size)
        } else {
            GeometryReader { geometry in
                coverLayer.frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    /// body 拆出来 ── 直接写 if/else 链 SwiftUI ResultBuilder 类型推断超时,
    /// 抽成独立 ViewBuilder 编译能过。
    @ViewBuilder
    private var coverLayer: some View {
        if let artwork = appleMusicArtwork {
            // Apple Music user library 的 song.artwork.url 返回 musicKit://
            // 自定义 scheme, URLSession 拉不到, 必须走 MusicKit 自家的
            // ArtworkImage SwiftUI view 让 framework 内部解码。
            //
            // ArtworkImage 必须给定具体 width/height, 它不像普通 Image 那样
            // .resizable() 会跟着容器伸缩 —— 给个固定大尺寸 (size==nil 时是
            // 200pt) 在弹性网格 cell 里就会撑成一张巨图, 把整个网格挤裂。
            // 用 GeometryReader 拿到容器真实边长再喂给它, 让 Apple Music 封面
            // 跟其它来源的封面一样填满 cell。ArtworkImage 自身按 display scale
            // 解码, 所以传点数即可, 不用再乘 scale。
            if let motionArtworkVideoURL {
                MotionArtworkVideoView(
                    url: motionArtworkVideoURL,
                    displayMode: animationPlaybackPolicy.displayMode,
                    posterURL: motionCoverPosterURL
                ) {
                    appleMusicArtworkView(artwork)
                }
            } else if let animatedArtworkData, let animatedArtworkDescriptor {
                AnimatedArtworkDataView(
                    data: animatedArtworkData,
                    descriptor: animatedArtworkDescriptor,
                    cacheKey: animatedArtworkContentKey ?? animatedArtworkIdentity ?? animationCacheKey,
                    presentationRole: presentationRole,
                    isVisible: isAnimationVisible,
                    requiresPlayback: animationRequiresPlayback,
                    isPlaying: isPlaying,
                    maximumPixelSize: animationMaximumPixelSize
                ) {
                    appleMusicArtworkView(artwork)
                }
            } else {
                appleMusicArtworkView(artwork)
            }
        } else if let image = displayedImage {
            if tracksScrollVisibility {
                decodedArtwork(image).id(artworkGeneration).pmFadeTransition()
            } else {
                decodedArtwork(image)
            }
        } else if showsPlaceholder && (placeholderRevealed || hasNoArtworkSource) {
            if tracksScrollVisibility { placeholderView.pmFadeTransition() } else { placeholderView }
        } else {
            Color.clear
        }
    }

    /// 解码好的封面。动态封面只是在同一张静态图外面包一层播放器，所以淡入过渡挂在
    /// 上一层的「占位 ↔ 封面」之间，动静态互换不会因此闪一下。
    @ViewBuilder
    private func decodedArtwork(_ image: PlatformImage) -> some View {
        if fitsWholeArtwork {
            wholeArtwork(image)
        } else if artistID == nil, ArtworkContentLayout.isRectangular(image.size) {
            UncroppedArtwork(image: image) { animatedOrStaticArtwork(image) }
        } else {
            animatedOrStaticArtwork(image)
        }
    }

    @ViewBuilder
    private func animatedOrStaticArtwork(_ image: PlatformImage) -> some View {
        if let motionArtworkVideoURL {
            MotionArtworkVideoView(
                url: motionArtworkVideoURL,
                displayMode: animationPlaybackPolicy.displayMode,
                posterURL: motionCoverPosterURL
            ) {
                Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
            }
        } else if let animatedArtworkData, let animatedArtworkDescriptor {
            AnimatedArtworkDataView(
                data: animatedArtworkData,
                descriptor: animatedArtworkDescriptor,
                cacheKey: animatedArtworkContentKey ?? animationCacheKey,
                presentationRole: presentationRole,
                isVisible: isAnimationVisible,
                requiresPlayback: animationRequiresPlayback,
                isPlaying: isPlaying,
                maximumPixelSize: animationMaximumPixelSize
            ) {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
        } else {
            Image(platformImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        }
    }

    /// 整张封面等比放进框里，不裁不压。模糊背景用 `Color.clear.overlay` 钉在框内：
    /// 直接把 aspect-fill 的图放进 ZStack 会按图的比例把容器撑大。
    @ViewBuilder
    private func wholeArtwork(_ image: PlatformImage) -> some View {
        if SpokenWordCoverLayout.artworkFillsFrame(
            imageSize: image.size,
            frameAspectRatio: wholeArtworkFrameAspectRatio
        ) {
            Image(platformImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                Color.clear
                    .overlay {
                        Image(platformImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                    .blur(radius: max(6, (size ?? 120) * 0.08), opaque: true)
                    .overlay(Color.black.opacity(0.16))
                    // 模糊先离屏画成一张图。直接挂滤镜的话，播放页整页滑入滑出、列表滚动时
                    // 每一帧都要把它重算一遍，大半径的模糊就是有声书页进出场掉帧的来源。
                    .drawingGroup()
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
            }
            .clipped()
        }
    }

    private func appleMusicArtworkView(_ artwork: MusicKit.Artwork) -> some View {
        GeometryReader { geo in
            let side = max(geo.size.width, geo.size.height, 1)
            let requestSide = loadsHighResolution ? side : min(side, 96)
            ArtworkImage(artwork, width: requestSide, height: requestSide)
                .frame(width: requestSide, height: requestSide)
                .scaleEffect(side / requestSide)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
        .if(!fillsProposedSize) { view in
            view.aspectRatio(1, contentMode: .fit)
        }
    }

    /// Read only prepared Artwork values; MusicKit.Song getters can perform IO.
    private var appleMusicArtwork: MusicKit.Artwork? {
        guard isArtworkVisible,
              !StoredArtworkOrigin.preservesLocalChoice(coverRef),
              sourceID == AppleMusicLibraryService.systemSourceID,
              let amID = filePath else { return nil }
        if resolvedAppleMusicArtworkID == amID, let resolvedAppleMusicArtwork {
            return resolvedAppleMusicArtwork
        }
        return AppServices.shared.appleMusicLibrary.cachedMusicKitArtwork(amID: amID)
    }

    private var hasResolvedArtwork: Bool {
        appleMusicArtwork != nil || displayedImage != nil
    }

    private var reportedArtworkImage: ArtworkImagePreference? {
        guard hasResolvedArtwork else { return nil }
        // MusicKit 自己绘制的图没有可读像素时保持中性，不能借用被它遮住的下层图片。
        return ArtworkImagePreference(image: appleMusicArtwork == nil ? displayedImage : nil)
    }

    /// 与 `ArtworkSourceRequestIdentity.key` 为 nil、且不走专辑/艺人路径同义：
    /// 这种视图读盘、取源都拿不到任何东西。只比较字段是否为空，不拼缓存键。
    private var hasNoArtworkSource: Bool {
        albumID == nil && artistID == nil
            && (songID ?? "").isEmpty
            && (coverRef ?? "").isEmpty
            && (sourceID ?? "").isEmpty
            && (filePath ?? "").isEmpty
            && (fileFormat?.rawValue ?? "").isEmpty
    }

    /// A new player surface must reuse the mini player's decoded cover on
    /// its first frame, before SwiftUI starts the loading task.
    private var displayedImage: PlatformImage? {
        guard isArtworkVisible else { return nil }
        if let image, displayedArtworkIdentity == artworkContentIdentity || crossfadesArtwork { return image }
        if let retained = decodedArtworkState.image, decodedArtworkState.cachedIdentity == artworkContentIdentity { return retained }
        return Self.memoryCache.object(forKey: cacheKey as NSString) ?? cachedLowerResolutionImage()
    }

    private var appleMusicArtworkIdentity: String {
        guard !StoredArtworkOrigin.preservesLocalChoice(coverRef),
              sourceID == AppleMusicLibraryService.systemSourceID,
              let filePath, !filePath.isEmpty else { return "" }
        return filePath
    }

    private var appleMusicArtworkLoadIdentity: String {
        let identity = appleMusicArtworkIdentity
        guard !identity.isEmpty else { return "" }
        let syncedAt = AppServices.shared.appleMusicLibrary.lastSyncAt?.timeIntervalSinceReferenceDate ?? 0
        return "\(identity)|highResolution:\(loadsHighResolution)|sync:\(syncedAt)"
    }

    private func resolveAppleMusicArtwork(for identity: String) async {
        guard !identity.isEmpty else {
            resolvedAppleMusicArtwork = nil
            resolvedAppleMusicArtworkID = nil
            if sourceID == AppleMusicLibraryService.systemSourceID {
                onResolutionChange(displayedImage != nil)
            }
            return
        }
        if let cached = AppServices.shared.appleMusicLibrary.cachedMusicKitArtwork(amID: identity) {
            resolvedAppleMusicArtwork = cached
            resolvedAppleMusicArtworkID = identity
            onResolutionChange(true)
            return
        }
        if resolvedAppleMusicArtworkID != identity {
            resolvedAppleMusicArtwork = nil
            resolvedAppleMusicArtworkID = nil
        }
        let resolved = await AppServices.shared.appleMusicLibrary.musicKitArtwork(amID: identity)
        guard !Task.isCancelled, appleMusicArtworkIdentity == identity else { return }
        resolvedAppleMusicArtwork = resolved
        resolvedAppleMusicArtworkID = resolved == nil ? nil : identity
        // MusicKit 没封面时下层可能已经读到媒体库或文件里的封面(#77), 不能报成没有。
        onResolutionChange(resolved != nil || displayedImage != nil)
    }

    @ViewBuilder
    private var placeholderView: some View {
        #if os(macOS)
        if placeholderIcon == "music.note" || placeholderIcon == "square.stack" {
            MacDefaultArtwork()
        } else {
            symbolicPlaceholder
        }
        #else
        symbolicPlaceholder
        #endif
    }

    private var symbolicPlaceholder: some View {
        OptionalAppIconArtwork(symbol: placeholderIcon) {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(
                        LinearGradient(
                            colors: [Color.gray.opacity(0.2), Color.gray.opacity(0.3)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: placeholderIcon)
                    .font(.system(size: (size ?? 200) * 0.25))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Composite cache key — different sized views share the underlying disk
    /// cache but get separate decoded PlatformImage entries so the 44pt list
    /// cell never has to display (or hold) the 1500×1500 original.
    private var cacheKey: String {
        cacheKey(for: bucket)
    }

    private func cacheKey(for bucket: Bucket) -> String {
        let suffix = "@\(bucket.rawValue)"
        if let albumID { return "album_\(albumID)\(suffix)" }
        if let artistID {
            return "artist_\(artistID)#am-v1#\(artistAuthorization)#\(coverRef ?? "")#\(SubsonicArtistArtworkRequest.refreshToken(reference: coverRef))\(Self.memoryRevisions.key(songID: artistID, reference: nil))\(suffix)"
        }
        let songIdentity = ArtworkSourceRequestIdentity.key(
            songID: songID,
            artworkReference: coverRef,
            sourceID: sourceID,
            filePath: filePath,
            fileFormat: fileFormat?.rawValue,
            revision: String(revisionToken)
        ) ?? ""
        return songIdentity + Self.memoryRevisions.key(songID: songID, reference: coverRef) + "#fresh" + MetadataAssetStore.shared.artworkFreshnessToken(sourceID: sourceID, reference: coverRef) + suffix
    }

    private var loadIdentity: String {
        let refIdentity = coverRef ?? ""
        let sourceIdentity = "\(sourceID ?? "")|\(filePath ?? "")|\(fileFormat?.rawValue ?? "")"
        let albumRevision = albumID.map { Self.memoryRevisions.key(songID: $0, reference: nil) } ?? ""
        return "\(cacheKey)#ref\(refIdentity)#src\(sourceIdentity)#rev\(revisionToken)#inv\(cacheInvalidationRevision)\(albumRevision)"
    }

    private var artworkContentIdentity: String {
        "\(cacheKey(for: .full))#inv\(cacheInvalidationRevision)"
    }

    private var loadTaskIdentity: String {
        "\(loadIdentity)#highResolution\(loadsHighResolution)#visible\(isArtworkVisible)"
    }

    /// 还没有封面、看得见的单曲封面位。专辑、艺人封面不在内。
    private var deferredEmbeddedArtworkSongID: String? {
        guard isArtworkVisible, albumID == nil, artistID == nil,
              coverRef?.isEmpty ?? true,
              let sourceID, !sourceID.isEmpty,
              let songID, !songID.isEmpty else { return nil }
        return songID
    }

    private var animationCacheKey: String {
        let components = [
            songID ?? "",
            sourceID ?? "",
            coverRef ?? "",
            filePath ?? "",
            albumID ?? "",
            albumTitle ?? "",
            artistName ?? "",
        ]
        return components.allSatisfy(\.isEmpty)
            ? ""
            : components.joined(separator: "\u{1F}")
    }

    private var sourceAnimationDiskKey: String {
        guard !animationCacheKey.isEmpty else { return "" }
        let sourceRevision = songID.flatMap { library.song(id: $0)?.revision } ?? ""
        return [
            SubsonicArtworkPolicy.coverArtID(reference: coverRef) == nil ? "source-v1" : "subsonic-source-v2",
            animationCacheKey,
            MetadataAssetStore.shared.artworkFreshnessToken(sourceID: sourceID, reference: coverRef),
            sourceRevision,
            String(revisionToken),
        ].joined(separator: "\u{1F}")
    }

    private var motionArtworkLookupInput: MotionArtworkLookupInput? {
        guard presentationRole == .animatedHero,
              loadsHighResolution,
              isAnimationVisible,
              motionArtworkServiceEnabled,
              !motionArtworkEndpoints.isEmpty else { return nil }
        let song = songID.flatMap { library.song(id: $0) }
        let musicKitSong: MusicKit.Song? = {
            guard sourceID == AppleMusicLibraryService.systemSourceID,
                  let filePath, !filePath.isEmpty else { return nil }
            return AppServices.shared.appleMusicLibrary.cachedMusicKitSong(amID: filePath)
        }()
        let musicKitAlbum = musicKitSong?.albums?.first
        let appleAlbumIDs = MotionArtworkAppleAlbumIdentifiers(
            rawAlbumID: musicKitAlbum?.id.rawValue
        )
        let resolvedAlbumID = albumID ?? song?.albumID
        let resolvedTitle = albumTitle ?? musicKitAlbum?.title ?? song?.albumTitle
        let resolvedArtist = musicKitAlbum?.artistName
            ?? song?.albumArtistName
            ?? artistName
            ?? song?.artistName
        let localAlbumTrackCount = resolvedAlbumID.flatMap { albumID -> Int? in
            let album = library.visibleAlbum(id: albumID)
            let count = album?.songCount ?? 0
            return count > 0 ? count : nil
        }
        let resolvedTrackCount = albumTrackCount.flatMap { $0 > 0 ? $0 : nil }
            ?? musicKitAlbum?.trackCount
            ?? localAlbumTrackCount
        let resolvedYear = albumYear
            ?? musicKitAlbum?.releaseDate.map {
                Calendar(identifier: .gregorian).component(.year, from: $0)
            }
            ?? song?.year
        guard resolvedTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              resolvedArtist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return nil
        }
        return MotionArtworkLookupInput(
            appleCatalogAlbumID: appleAlbumIDs.catalogID,
            upc: musicKitAlbum?.upc,
            albumArtist: resolvedArtist,
            albumTitle: resolvedTitle,
            releaseYear: resolvedYear,
            trackCount: resolvedTrackCount
        )
    }

    /// 每个要问的动态封面源各一个缓存键，与 `motionArtworkEndpoints` 一一对应、同样按优先级。
    private var motionArtworkDiskKeys: [String] {
        let endpoints = motionArtworkEndpoints
        guard !endpoints.isEmpty, let input = motionArtworkLookupInput else { return [] }
        return endpoints.map { motionArtworkDiskKey(endpoint: $0, input: input) }
    }

    /// 某个动态封面源、某张专辑的缓存键。沿用只有一个服务地址时的写法：迁移过来的那一条地址没变，
    /// 之前缓存的动态封面与「没有」的记录照样认得。
    private func motionArtworkDiskKey(
        endpoint: MotionArtworkEndpoint,
        input: MotionArtworkLookupInput
    ) -> String {
        var components = [
            "configured-service-v1",
            endpoint.trimmedURL,
            input.appleCatalogAlbumID ?? "",
            input.appleLibraryAlbumID ?? "",
            input.upc ?? "",
            input.isrcs.sorted().joined(separator: ","),
            input.musicBrainzReleaseID ?? "",
            input.albumArtist ?? "",
            input.albumTitle ?? "",
            input.releaseYear.map { String($0) } ?? "",
            input.trackCount.map { String($0) } ?? "",
            input.storefront ?? "",
        ]
        if let id = endpoint.scraperID {
            let config = ScraperConfigStore.shared.config(for: id)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var data = (try? config.map { try encoder.encode($0) }) ?? Data()
            data.append((try? encoder.encode(config?.secrets)) ?? Data())
            data.append(Data((motionArtworkCookie(for: id) ?? "").utf8))
            components += [
                id, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                motionArtworkSong?.title ?? "", motionArtworkSong?.artistName ?? "",
                motionArtworkSong?.duration.description ?? "",
            ]
        }
        return components.joined(separator: "\u{1F}")
    }

    private var animationLoadIdentity: String {
        guard presentationRole == .animatedHero else { return "" }
        return [
            loadIdentity,
            loadedIdentity ?? "",
            resolvedAppleMusicArtworkID ?? "",
            String(animatedArtworkEnabled),
            String(animatedArtworkUnmeteredOnly),
            String(motionArtworkServiceEnabled),
            motionArtworkEndpoints.map(\.trimmedURL).joined(separator: "\u{1E}"),
            sourceAnimationDiskKey,
            motionArtworkDiskKeys.joined(separator: "\u{1E}"),
            // 歌曲、专辑的视频动态封面设了或移除了要重新挑。
            motionCoverLookupEnabled ? String(MotionCoverStore.shared.revision) : "-",
            String(loadsHighResolution),
            String(isAnimationVisible),
            String(animationRequiresPlayback),
            String(isPlaying),
            String(reduceMotion),
            String(playAnimatedImages),
            String(scenePhase == .active),
            String(ProcessInfo.processInfo.isLowPowerModeEnabled),
            Self.thermalCondition(ProcessInfo.processInfo.thermalState).rawValue,
            String(NetworkMonitor.shared.pathGeneration),
            String(animationPolicyRevision),
            String(animationCacheMaintenanceGeneration),
        ].joined(separator: "|")
    }

    private var animatedArtworkExpiryIdentity: String {
        guard let animatedArtworkIdentity,
              let animatedArtworkExpiresAt else { return "" }
        return [
            animatedArtworkIdentity,
            String(animatedArtworkExpiresAt.timeIntervalSinceReferenceDate),
            animatedArtworkGeneration ?? "uncached",
        ].joined(separator: "|")
    }

    private var animationPlaybackPolicy: ArtworkAnimationPolicy {
        ArtworkAnimationPolicy(
            isEnabled: animatedArtworkEnabled,
            presentationRole: presentationRole,
            isVisible: loadsHighResolution && isAnimationVisible,
            isSceneActive: scenePhase == .active,
            requiresPlayback: animationRequiresPlayback,
            isPlaying: isPlaying,
            reduceMotion: reduceMotion,
            playAnimatedImages: playAnimatedImages,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalCondition: Self.thermalCondition(ProcessInfo.processInfo.thermalState)
        )
    }

    private var animationMaximumPixelSize: Int {
        // Animation frames have a separate longest-edge decoder. Keep their
        // existing limits when changing static aspect-fill cache buckets.
        guard let size else { return Self.fullMaxPixel }
        if size <= 96 { return 288 }
        if size <= 320 { return 768 }
        return Self.fullMaxPixel
    }

    /// 用户给这首歌（或它的专辑）设的视频动态封面与首帧截图。
    private func localMotionCover() -> (video: URL, poster: URL)? {
        guard motionCoverLookupEnabled,
              let resolved = MotionCoverStore.shared.effectiveAsset(
                songID: songID,
                albumID: albumID ?? songID.flatMap { library.song(id: $0)?.albumID }
              ) else { return nil }
        return (MotionCoverStore.videoURL(for: resolved.asset), MotionCoverStore.posterURL(for: resolved.asset))
    }

    @MainActor private static var lastStillMotionCoverLog: String?

    /// 诊断：设了动态封面却停着不动时记一行原因，同一首歌同一组原因只记一次（#428 这类「不显示」的反馈对得上）。
    private func logStillMotionCoverIfNeeded() {
        let policy = animationPlaybackPolicy
        let reasons = [
            policy.requiresPlayback && !policy.isPlaying ? "paused" : nil,
            policy.isVisible ? nil : "hidden",
            policy.isSceneActive ? nil : "background",
            policy.reduceMotion ? "reduceMotion" : nil,
            policy.playAnimatedImages ? nil : "autoPlayOff",
            policy.isLowPowerModeEnabled ? "lowPower" : nil,
            policy.thermalCondition.permitsAnimation ? nil : "thermal",
        ].compactMap { $0 }.joined(separator: ",")
        let key = "\(songID ?? albumID ?? "")|\(reasons)"
        guard Self.lastStillMotionCoverLog != key else { return }
        Self.lastStillMotionCoverLog = key
        plog("🎞️ motion cover held on first frame song=\(songID ?? "-") album=\(albumID ?? "-") reasons=\(reasons.isEmpty ? "loading" : reasons)")
    }

    private var motionArtworkEndpointsKey: String {
        motionArtworkEndpoints.map(\.trimmedURL).joined(separator: "\u{1E}")
    }

    @MainActor
    private func loadAnimatedArtwork(for identity: String) async {
        let displayMode = animationPlaybackPolicy.displayMode
        guard !identity.isEmpty,
              !animationCacheMaintenancePending,
              loadedIdentity == loadIdentity,
              displayMode.preservesDynamicArtwork else {
            clearAnimatedArtworkCache()
            return
        }

        // 用户给这首歌（或它的专辑）指定的视频动态封面优先于来源自带的动图和在线服务（#411）。
        if motionCoverLookupEnabled,
           let local = localMotionCover() {
            let localVideo = local.video
            motionCoverPosterURL = local.poster
            if motionArtworkVideoURL != localVideo {
                animatedArtworkData = nil
                animatedArtworkDescriptor = nil
                animatedArtworkContentKey = nil
                animatedArtworkExpiresAt = nil
                animatedArtworkGeneration = nil
                motionArtworkVideoURL = localVideo
            }
            animatedArtworkIdentity = localVideo.path
            animatedArtworkStaticIdentity = loadIdentity
            animatedArtworkEndpointsKey = nil
            if displayMode != .playing { logStillMotionCoverIfNeeded() }
            return
        }

        let key = animationCacheKey
        let diskKey = sourceAnimationDiskKey
        guard !key.isEmpty, !diskKey.isEmpty else {
            clearAnimatedArtworkCache()
            return
        }

        let endpointsKey = motionArtworkEndpointsKey
        if animatedArtworkStaticIdentity == loadIdentity,
           let currentIdentity = animatedArtworkIdentity,
           motionArtworkVideoURL != nil || (animatedArtworkData != nil && animatedArtworkDescriptor != nil) {
            let isCurrentSource = currentIdentity == diskKey
            let isCurrentService = motionArtworkServiceEnabled
                && animatedArtworkEndpointsKey == endpointsKey
                && motionArtworkDiskKeys.contains(currentIdentity)
                && (animatedArtworkExpiresAt.map { $0 > Date() } ?? true)
            if isCurrentSource || isCurrentService {
                return
            }
        }

        motionArtworkVideoURL = nil
        motionCoverPosterURL = nil
        animatedArtworkData = nil
        animatedArtworkDescriptor = nil
        animatedArtworkIdentity = nil
        animatedArtworkStaticIdentity = nil
        animatedArtworkEndpointsKey = nil
        animatedArtworkContentKey = nil
        animatedArtworkExpiresAt = nil
        animatedArtworkGeneration = nil

        var sourceLookupSuppressed = false
        if let cached = try? await Self.animationDiskCache.lookup(forKey: diskKey) {
            guard !Task.isCancelled, animationLoadIdentity == identity else { return }
            switch cached {
            case .asset(let data):
                if let inspection = await Self.animatedInspection(
                    for: data,
                    cacheKey: diskKey
                ) {
                    guard await prepareStaticFallbackIfNeeded(
                        from: data,
                        for: identity
                    ) else { return }
                    guard !Task.isCancelled, animationLoadIdentity == identity else { return }
                    animatedArtworkData = data
                    animatedArtworkDescriptor = inspection.descriptor
                    animatedArtworkIdentity = diskKey
                    animatedArtworkStaticIdentity = loadIdentity
                    animatedArtworkEndpointsKey = nil
                    animatedArtworkContentKey = inspection.contentKey
                    return
                }
                try? await Self.animationDiskCache.removeValue(forKey: diskKey)
            case .negative:
                sourceLookupSuppressed = true
            }
        }

        if !sourceLookupSuppressed {
            // Lazily migrate an animation persisted by an older build in the
            // ordinary static mirror, then replace that mirror with frame 0.
            let legacyData = await Self.loadFromDiskCache(
                songID: songID, ref: coverRef, sourceID: sourceID, maximumPixels: Self.fullMaxPixel
            )
            if let legacyData,
               let inspection = await Self.animatedInspection(
                for: legacyData,
                cacheKey: diskKey
               ) {
                guard !Task.isCancelled, animationLoadIdentity == identity else { return }
                _ = try? await Self.animationDiskCache.storeAsset(
                    legacyData,
                    forKey: diskKey
                )
                guard await prepareStaticFallbackIfNeeded(
                    from: legacyData,
                    for: identity
                ) else { return }
                guard !Task.isCancelled, animationLoadIdentity == identity else { return }
                animatedArtworkData = legacyData
                animatedArtworkDescriptor = inspection.descriptor
                animatedArtworkIdentity = diskKey
                animatedArtworkStaticIdentity = loadIdentity
                animatedArtworkEndpointsKey = nil
                animatedArtworkContentKey = inspection.contentKey
                return
            }
        }

        let network = NetworkMonitor.shared
        let fetchPolicy = ArtworkAnimationFetchPolicy(
            isEnabled: animatedArtworkEnabled,
            presentationRole: presentationRole,
            isVisible: loadsHighResolution && isAnimationVisible,
            isReachable: network.isReachable,
            isExpensive: network.isExpensive,
            isConstrained: network.isConstrained,
            isOnUnmeteredNetwork: network.isOnUnmeteredNetwork,
            unmeteredOnly: animatedArtworkUnmeteredOnly,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalCondition: Self.thermalCondition(ProcessInfo.processInfo.thermalState)
        )
        let ignoredGenericFolderCover = Self.shouldIgnoreGenericFolderCover(
            ref: coverRef,
            filePath: filePath
        )
        let effectiveAnimationRef = ignoredGenericFolderCover ? nil : coverRef
        let allowsRemoteFetch = displayMode == .playing
        let canFetchRemoteSource = allowsRemoteFetch
            && fetchPolicy.shouldFetchRemoteAnimation
            && effectiveAnimationRef?.isEmpty == false
        let canReadEmbeddedSource = allowsRemoteFetch
            && sourceID?.isEmpty == false
            && filePath?.isEmpty == false
        if !sourceLookupSuppressed,
           sourceID != AppleMusicLibraryService.systemSourceID,
           canFetchRemoteSource || canReadEmbeddedSource {
            let capturedManager = sourceManager
            let fetched = await Self.inFlightTracker.deduplicated(key: "animation:\(diskKey)") {
                await Self.loadOriginalAnimationFromSource(
                    ref: effectiveAnimationRef,
                    songID: songID,
                    sourceID: sourceID,
                    filePath: filePath,
                    fileFormat: fileFormat,
                    sourceManager: capturedManager,
                    allowsRemoteFetch: canFetchRemoteSource
                )
            }
            guard !Task.isCancelled, animationLoadIdentity == identity else { return }
            if let fetched,
               let inspection = await Self.animatedInspection(
                for: fetched,
                cacheKey: diskKey
               ) {
                guard !Task.isCancelled, animationLoadIdentity == identity else { return }
                _ = try? await Self.animationDiskCache.storeAsset(
                    fetched,
                    forKey: diskKey
                )
                guard await prepareStaticFallbackIfNeeded(
                    from: fetched,
                    for: identity
                ) else { return }
                guard !Task.isCancelled, animationLoadIdentity == identity else { return }
                animatedArtworkData = fetched
                animatedArtworkDescriptor = inspection.descriptor
                animatedArtworkIdentity = diskKey
                animatedArtworkStaticIdentity = loadIdentity
                animatedArtworkEndpointsKey = nil
                animatedArtworkContentKey = inspection.contentKey
                return
            }
            try? await Self.animationDiskCache.storeNegative(
                forKey: diskKey,
                expiresAt: Date().addingTimeInterval(
                    fetched == nil
                        ? Self.transientAnimationFailureTTL
                        : Self.staticAnimationNegativeTTL
                )
            )
        }

        guard hasResolvedArtwork else { return }
        await loadConfiguredMotionArtwork(
            for: identity,
            fetchPolicy: fetchPolicy,
            allowsRemoteFetch: allowsRemoteFetch
        )
    }

    @MainActor
    private func prepareStaticFallbackIfNeeded(
        from data: Data,
        for identity: String
    ) async -> Bool {
        if hasResolvedArtwork { return true }

        let capturedBucket = bucket
        let capturedCacheKey = cacheKey
        let ticket: MetadataAssetStore.ArtworkLoadTicket?
        if let coverRef, SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: coverRef, maximumPixels: Self.fullMaxPixel) != nil {
            ticket = await MetadataAssetStore.shared.beginArtworkLoad(songID: songID, sourceID: sourceID, reference: coverRef)
        } else { ticket = nil }
        let fallbackTask = Task.detached(priority: .utility) {
            guard let mirror = ArtworkImageCompatibility.staticFirstFrameJPEG(
                from: data,
                maximumPixelSize: Self.fullMaxPixel
            ), let decoded = Self.decode(mirror, bucket: capturedBucket) else {
                return Optional<(Data, PlatformImage)>.none
            }
            return (mirror, decoded)
        }
        let fallback = await withTaskCancellationHandler {
            await fallbackTask.value
        } onCancel: {
            fallbackTask.cancel()
        }
        guard !Task.isCancelled,
              animationLoadIdentity == identity,
              let (mirror, decoded) = fallback else { return false }
        guard await Self.cacheStaticCover(
            mirror, songID: songID, ref: coverRef, sourceID: sourceID,
            maximumPixels: Self.fullMaxPixel, ticket: ticket
        ) else { return false }
        guard !Task.isCancelled, animationLoadIdentity == identity else { return false }

        Self.memoryCache.setObject(
            decoded,
            forKey: capturedCacheKey as NSString,
            cost: Self.imageCost(decoded)
        )
        showArtwork(decoded, decodedAsynchronously: true)
        Self.failedLoadCache.removeObject(forKey: loadIdentity as NSString)
        onResolutionChange(true)
        return !Task.isCancelled && animationLoadIdentity == identity
    }

    /// 按优先级问动态封面源：第一个给出动态封面的就用。某个源缓存里记着「没有」、这次没找到、
    /// 出错，或者这次不能联网去问（只用 Wi-Fi 时在蜂窝网络下），就接着问下一个；每个源各有自己的
    /// 缓存键与「没有」的记录。
    @MainActor
    private func loadConfiguredMotionArtwork(
        for identity: String,
        fetchPolicy: ArtworkAnimationFetchPolicy,
        allowsRemoteFetch: Bool
    ) async {
        let endpoints = motionArtworkEndpoints
        guard motionArtworkServiceEnabled,
              hasResolvedArtwork,
              !endpoints.isEmpty,
              let input = motionArtworkLookupInput else {
            return
        }
        _ = await MotionArtworkEndpointList.firstFound(in: endpoints) { endpoint in
            await attemptMotionArtwork(
                from: endpoint,
                input: input,
                for: identity,
                fetchPolicy: fetchPolicy,
                allowsRemoteFetch: allowsRemoteFetch
            )
        }
    }

    /// 问一个动态封面源（先看缓存）。返回值决定还要不要问下一个源。
    @MainActor
    private func attemptMotionArtwork(
        from source: MotionArtworkEndpoint,
        input: MotionArtworkLookupInput,
        for identity: String,
        fetchPolicy: ArtworkAnimationFetchPolicy,
        allowsRemoteFetch: Bool
    ) async -> MotionArtworkEndpointAttempt {
        guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
        // 请求前再过一遍校验（受限主机、不合法的地址），同步或备份带来的坏数据也拦得住。
        guard let endpoint = source.endpointURL,
              MotionArtworkEndpointClient.isValidEndpoint(endpoint) else {
            return .missing
        }
        let sourceConfig = source.scraperID.flatMap { ScraperConfigStore.shared.config(for: $0) }
        if source.scraperID != nil, sourceConfig?.isDeleted == true || sourceConfig?.dynamicCover == nil {
            return .missing
        }
        let diskKey = motionArtworkDiskKey(endpoint: source, input: input)
        let endpointsKey = motionArtworkEndpointsKey

        let cacheLookupNow = Date()
        if let cached = try? await Self.animationDiskCache.detailedLookup(
            forKey: diskKey,
            now: cacheLookupNow
        ) {
            guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
            switch cached {
            case .asset(let record):
                let data = record.data

                if MotionArtworkEndpointClient.isVideoData(data),
                   let url = try? await Self.animationDiskCache.assetFileURL(forKey: diskKey, generation: record.generation) {
                    guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
                    motionArtworkVideoURL = url
                    motionCoverPosterURL = nil
                    animatedArtworkIdentity = diskKey
                    animatedArtworkStaticIdentity = loadIdentity
                    animatedArtworkEndpointsKey = endpointsKey
                    animatedArtworkExpiresAt = record.expiresAt
                    animatedArtworkGeneration = record.generation
                    noteServiceMaterialForLockScreen(videoAt: url)
                    return .found
                }

                if let inspection = await Self.animatedInspection(
                    for: data,
                    cacheKey: diskKey
                ) {
                    let expiration = record.expiresAt
                        ?? cacheLookupNow.addingTimeInterval(
                            Self.configuredMotionArtworkMaximumPositiveTTL
                        )
                    var generation = record.generation
                    if record.expiresAt == nil,
                       let refreshedGeneration = try? await Self.animationDiskCache.storeAsset(
                            data,
                            forKey: diskKey,
                            expiresAt: expiration
                       ) {
                        generation = refreshedGeneration
                    }
                    guard expiration > Date() else {
                        try? await Self.animationDiskCache.removeValue(forKey: diskKey)
                        break
                    }
                    guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
                    animatedArtworkData = data
                    animatedArtworkDescriptor = inspection.descriptor
                    animatedArtworkIdentity = diskKey
                    animatedArtworkStaticIdentity = loadIdentity
                    animatedArtworkEndpointsKey = endpointsKey
                    animatedArtworkContentKey = inspection.contentKey
                    animatedArtworkExpiresAt = expiration
                    animatedArtworkGeneration = generation
                    noteServiceMaterialForLockScreen(animation: data)
                    return .found
                }
                try? await Self.animationDiskCache.removeValue(forKey: diskKey)
            case .negative:
                // 这个源记着没有（或刚出过错还没到重试的时候）：问下一个。
                return .missing
            }
        }

        // 这次不联网：这个源跳过，后面的源也许还有缓存。
        guard allowsRemoteFetch, fetchPolicy.shouldFetchRemoteAnimation else { return .missing }
        let now = Date()
        let allowExpensiveNetwork = !animatedArtworkUnmeteredOnly

        do {
            let scraper = sourceConfig.map {
                ConfigurableScraper(config: $0, cookie: motionArtworkCookie(for: $0.id), allowExpensiveNetwork: allowExpensiveNetwork)
            }
            let resolution = try await MotionArtworkEndpointClient.shared.resolve(
                endpoint: endpoint,
                input: input,
                requestKey: diskKey,
                allowExpensiveNetwork: allowExpensiveNetwork,
                scraper: scraper,
                title: motionArtworkSong?.title,
                trackArtist: motionArtworkSong?.artistName ?? input.albumArtist,
                durationMs: motionArtworkSong.flatMap { song in
                    guard song.duration.isFinite else { return nil }
                    return Int(min(max(song.duration, 0), 86_400) * 1_000)
                }
            )
            guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
            switch resolution {
            case .video(let data):
                let expiration = Date().addingTimeInterval(Self.configuredMotionArtworkMaximumPositiveTTL)
                let generation = try await Self.animationDiskCache.storeAsset(data, forKey: diskKey, expiresAt: expiration)
                guard let url = try await Self.animationDiskCache.assetFileURL(forKey: diskKey, generation: generation) else {
                    return .missing
                }
                guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
                motionArtworkVideoURL = url
                motionCoverPosterURL = nil
                animatedArtworkIdentity = diskKey
                animatedArtworkStaticIdentity = loadIdentity
                animatedArtworkEndpointsKey = endpointsKey
                animatedArtworkExpiresAt = expiration
                animatedArtworkGeneration = generation
                noteServiceMaterialForLockScreen(videoAt: url)
                return .found
            case .downloaded(let payload):
                let expiration = Self.configuredMotionArtworkExpiration(
                    providerExpiration: payload.asset.expiresAt,
                    now: Date()
                )
                guard expiration > Date() else {
                    try? await storeMotionArtworkNegative(
                        forKey: diskKey,
                        expiresAt: Date().addingTimeInterval(
                            Self.transientAnimationFailureTTL
                        )
                    )
                    return .missing
                }
                let generation = try? await Self.animationDiskCache.storeAsset(
                    payload.data,
                    forKey: diskKey,
                    expiresAt: expiration
                )
                guard let contentKey = await Self.animationContentKey(
                    for: payload.data,
                    cacheKey: diskKey
                ) else { return .missing }
                guard !Task.isCancelled, animationLoadIdentity == identity else { return .abandoned }
                animatedArtworkData = payload.data
                animatedArtworkDescriptor = payload.descriptor
                animatedArtworkIdentity = diskKey
                animatedArtworkStaticIdentity = loadIdentity
                animatedArtworkEndpointsKey = endpointsKey
                animatedArtworkContentKey = contentKey
                animatedArtworkExpiresAt = expiration
                animatedArtworkGeneration = generation
                noteServiceMaterialForLockScreen(animation: payload.data)
                return .found
            case .notFound, .ambiguous(_), .unsupported:
                try? await storeMotionArtworkNegative(
                    forKey: diskKey,
                    expiresAt: now.addingTimeInterval(Self.staticAnimationNegativeTTL)
                )
                return .missing
            case .temporarilyUnavailable(let retryAfter):
                try? await storeMotionArtworkNegative(
                    forKey: diskKey,
                    expiresAt: Self.transientNegativeExpiry(
                        retryAfter: retryAfter,
                        now: now
                    )
                )
                return .missing
            }
        } catch is CancellationError {
            return .abandoned
        } catch let error as MotionArtworkEndpointClientError where error == .notAnimatedImage {
            try? await storeMotionArtworkNegative(
                forKey: diskKey,
                expiresAt: now.addingTimeInterval(Self.staticAnimationNegativeTTL)
            )
            return .missing
        } catch {
            try? await storeMotionArtworkNegative(
                forKey: diskKey,
                expiresAt: now.addingTimeInterval(Self.transientAnimationFailureTTL)
            )
            return .missing
        }
    }

    /// 锁屏动态封面只用本机已有的素材：服务给的这份留个底，锁屏不必再去要。
    private func noteServiceMaterialForLockScreen(animation data: Data? = nil, videoAt url: URL? = nil) {
        let resolvedAlbumID = albumID ?? songID.flatMap { library.song(id: $0)?.albumID }
        let registry = MotionCoverServiceMaterialRegistry.shared
        if let data {
            registry.noteAnimation(data, songID: songID, albumID: resolvedAlbumID)
        } else if let url {
            registry.noteVideo(at: url, songID: songID, albumID: resolvedAlbumID)
        }
    }

    private func storeMotionArtworkNegative(
        forKey key: String,
        expiresAt: Date
    ) async throws {
        try await Self.animationDiskCache.storeNegative(
            forKey: key,
            expiresAt: expiresAt
        )
    }

    private nonisolated static func transientNegativeExpiry(
        retryAfter: Date?,
        now: Date
    ) -> Date {
        let fallback = now.addingTimeInterval(transientAnimationFailureTTL)
        guard let retryAfter, retryAfter > now else { return fallback }
        return min(retryAfter, now.addingTimeInterval(staticAnimationNegativeTTL))
    }

    private nonisolated static func configuredMotionArtworkExpiration(
        providerExpiration: Date?,
        now: Date
    ) -> Date {
        let localLimit = now.addingTimeInterval(configuredMotionArtworkMaximumPositiveTTL)
        guard let providerExpiration else { return localLimit }
        return min(providerExpiration, localLimit)
    }

    @MainActor
    private func expireAnimatedArtwork(for identity: String) async {
        guard !identity.isEmpty,
              animatedArtworkExpiryIdentity == identity,
              let cacheKey = animatedArtworkIdentity,
              let expiration = animatedArtworkExpiresAt else { return }

        let delay = max(0, expiration.timeIntervalSinceNow)
        do {
            try await Task.sleep(for: .seconds(delay))
        } catch {
            return
        }
        guard !Task.isCancelled,
              animatedArtworkExpiryIdentity == identity else { return }

        if let generation = animatedArtworkGeneration {
            _ = try? await Self.animationDiskCache.removeAsset(
                forKey: cacheKey,
                matchingGeneration: generation
            )
        }
        guard !Task.isCancelled,
              animatedArtworkExpiryIdentity == identity else { return }
        clearAnimatedArtworkCache()
        animationPolicyRevision &+= 1
    }

    private func clearAnimatedArtworkCache() {
        if let animatedArtworkContentKey {
            Self.animationDescriptorCache.removeObject(
                forKey: animatedArtworkContentKey as NSString
            )
        }
        motionArtworkVideoURL = nil
        motionCoverPosterURL = nil
        animatedArtworkData = nil
        animatedArtworkDescriptor = nil
        animatedArtworkIdentity = nil
        animatedArtworkStaticIdentity = nil
        animatedArtworkEndpointsKey = nil
        animatedArtworkContentKey = nil
        animatedArtworkExpiresAt = nil
        animatedArtworkGeneration = nil
    }

    /// Lazy containers keep a card's State after it scrolls off screen. The
    /// shared cache must be the only owner of reusable offscreen bitmaps, so
    /// memory-pressure eviction can actually release them. Also stop the body
    /// from immediately retaining another cache hit while the card is hidden.
    private func releaseStaticArtwork() {
        isArtworkVisible = false
        image = nil
        loadedIdentity = nil
        displayedArtworkIdentity = nil
        holdsPreviousArtwork = false
        placeholderRevealed = false
        resolvedAppleMusicArtwork = nil
        resolvedAppleMusicArtworkID = nil
    }

    @MainActor
    private func performAnimationCacheMaintenance(
        keys: [String],
        removesOnlyNegativeEntries: Bool
    ) {
        animationCacheMaintenanceGeneration &+= 1
        let generation = animationCacheMaintenanceGeneration
        animationCacheMaintenancePending = true
        cacheInvalidationRevision &+= 1

        Task {
            for key in Set(keys) where !key.isEmpty {
                if removesOnlyNegativeEntries {
                    try? await Self.animationDiskCache.removeNegative(forKey: key)
                } else {
                    try? await Self.animationDiskCache.removeValue(forKey: key)
                }
            }
            guard !Task.isCancelled,
                  animationCacheMaintenanceGeneration == generation else { return }
            animationCacheMaintenancePending = false
            cacheInvalidationRevision &+= 1
        }
    }

    private nonisolated static func animatedInspection(
        for data: Data,
        cacheKey: String
    ) async -> AnimatedArtworkInspection? {
        guard let contentKey = await animationContentKey(
            for: data,
            cacheKey: cacheKey
        ) else { return nil }
        let key = contentKey as NSString
        if let cached = animationDescriptorCache.object(forKey: key) {
            return AnimatedArtworkInspection(
                descriptor: cached.descriptor,
                contentKey: contentKey
            )
        }
        let inspection = Task.detached(priority: .utility) {
            ArtworkImageCompatibility.inspect(data)
        }
        let descriptor = await withTaskCancellationHandler {
            await inspection.value
        } onCancel: {
            inspection.cancel()
        }
        guard let descriptor, descriptor.isAnimated else { return nil }
        animationDescriptorCache.setObject(ArtworkDescriptorBox(descriptor), forKey: key)
        return AnimatedArtworkInspection(
            descriptor: descriptor,
            contentKey: contentKey
        )
    }

    private nonisolated static func animationContentKey(
        for data: Data,
        cacheKey: String
    ) async -> String? {
        let hashing = Task.detached(priority: .utility) { () -> String? in
            guard !Task.isCancelled else { return nil }
            let key = "\(cacheKey)|\(data.count)|\(data.hashValue)"
            return Task.isCancelled ? nil : key
        }
        return await withTaskCancellationHandler {
            await hashing.value
        } onCancel: {
            hashing.cancel()
        }
    }

    private nonisolated static func thermalCondition(
        _ state: ProcessInfo.ThermalState
    ) -> ArtworkThermalCondition {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .critical
        }
    }

    private func shouldReload(after note: Notification) -> Bool {
        if note.userInfo?["all"] as? Bool == true { return true }
        if let invalidatedSource = note.userInfo?["sourceID"] as? String, invalidatedSource == sourceID { return true }

        let localTokens = Set([songID, coverRef, albumID, artistID].compactMap { $0 }.filter { !$0.isEmpty })
        guard !localTokens.isEmpty else { return false }
        // 补读一批写回带着几千个令牌: 拿自己这几个去查发布方建好的集合。
        if let batch = ArtworkInvalidationBatch.from(note) {
            return localTokens.contains(where: batch.contains)
        }

        var invalidatedTokens: [String] = []
        if let token = note.object as? String, !token.isEmpty {
            invalidatedTokens.append(token)
        }
        for key in ["songID", "oldRef", "newRef", "albumID", "artistID"] {
            if let token = note.userInfo?[key] as? String, !token.isEmpty {
                invalidatedTokens.append(token)
            }
        }
        if let tokens = note.userInfo?["tokens"] as? [String] {
            invalidatedTokens.append(contentsOf: tokens)
        }
        if let songIDs = note.userInfo?["songIDs"] as? [String] {
            invalidatedTokens.append(contentsOf: songIDs)
        }
        return invalidatedTokens.contains { localTokens.contains($0) }
    }

    private func loadImage(for identity: String, taskIdentity: String) async {
        guard isArtworkVisible, !Task.isCancelled else { return }
        let key = cacheKey
        if !tracksScrollVisibility, !crossfadesArtwork, !holdsPreviousArtwork, !placeholderRevealed,
           decodedArtworkState.image == nil, !key.isEmpty, !hasNoArtworkSource, appleMusicArtwork == nil,
           let cached = Self.memoryCache.object(forKey: key as NSString) {
            decodedArtworkState.image = cached; decodedArtworkState.cachedIdentity = artworkContentIdentity
            onResolutionChange(true)
            return
        }
        let contentIdentity = artworkContentIdentity
        if displayedArtworkIdentity != contentIdentity {
            displayedArtworkIdentity = contentIdentity
            loadedIdentity = nil
            if crossfadesArtwork {
                // 常驻封面位换歌：先把上一首的图留在屏幕上，等新图到手或确认新歌没有
                // 封面再换掉，中间不露占位。
                if image != nil { holdsPreviousArtwork = true }
            } else if image != nil {
                image = nil
            }
            placeholderRevealed = false
        }

        guard !key.isEmpty, !hasNoArtworkSource else {
            revealPlaceholder(animated: false)
            if holdsPreviousArtwork {
                dropHeldArtwork()
            } else if image != nil {
                image = nil
            }
            loadedIdentity = identity
            onResolutionChange(hasResolvedArtwork)
            return
        }

        if appleMusicArtwork != nil, !reportsArtworkImage {
            if holdsPreviousArtwork {
                dropHeldArtwork()
            } else if image != nil {
                image = nil
            }
            loadedIdentity = identity
            onResolutionChange(true)
            return
        }

        guard loadedIdentity != identity || image == nil else { return }

        let cacheNSKey = key as NSString
        let failureNSKey = identity as NSString

        // Tier 1: Memory cache — already decoded, hand it to the View directly.
        if let cached = Self.memoryCache.object(forKey: cacheNSKey) {
            loadedIdentity = identity
            showArtwork(cached, decodedAsynchronously: false)
            onResolutionChange(true)
            return
        }

        // Retain the thumbnail through both the entrance and the larger
        // decode, including a first mount whose entrance already settled.
        if image == nil || holdsPreviousArtwork,
           let cached = cachedLowerResolutionImage() {
            showArtwork(cached, decodedAsynchronously: false)
            onResolutionChange(true)
        }
        guard loadsHighResolution else {
            // 大封面位入场期间不读盘，此时没有图就照旧先放占位。
            revealPlaceholder(animated: false)
            return
        }

        var placeholderTask: Task<Void, Never>?
        if showsPlaceholder, !placeholderRevealed, !hasResolvedArtwork {
            placeholderTask = Task { @MainActor in
                try? await Task.sleep(for: Self.placeholderGracePeriod)
                guard !Task.isCancelled, isArtworkVisible, !hasResolvedArtwork else { return }
                revealPlaceholder(animated: true)
            }
        }
        defer { placeholderTask?.cancel() }

        // Publish the disk thumbnail before waiting for a source slot or TLS.
        // It stays provisional so the same mount can still upgrade to full size.
        if !Self.shouldIgnoreGenericFolderCover(ref: coverRef, filePath: filePath),
           let preview = await Self.loadCachedPreview(ref: coverRef, songID: songID,
            sourceID: sourceID, artistID: artistID, bucket: bucket, onlyProvisional: true) {
            guard !Task.isCancelled, loadIdentity == identity, loadTaskIdentity == taskIdentity else { return }
            showArtwork(preview, decodedAsynchronously: true)
            onResolutionChange(true)
        }

        if Self.hasRecentFailure(for: failureNSKey) {
            // 命中失败缓存说明这一首这次就是取不到封面，留着上一首的图会张冠李戴。
            // 先无动画地放出占位，留着的图再淡出时就是和占位对着淡。
            revealPlaceholder(animated: false)
            dropHeldArtwork()
            loadedIdentity = identity
            onResolutionChange(hasResolvedArtwork)
            return
        }

        // Capture everything the off-main path needs. SwiftUI Views are
        // @MainActor; the awaited helper is `nonisolated`, so the IO and
        // decode run on the cooperative pool, not the main thread.
        let capturedBucket = bucket
        let capturedRef = coverRef
        let capturedSongID = songID
        let capturedAlbumID = albumID
        let capturedAlbumTitle = albumTitle
        let capturedArtistID = artistID
        let capturedArtistName = artistName
        let capturedSourceID = sourceID
        let capturedFilePath = filePath
        let capturedFileFormat = fileFormat
        let capturedSourceManager = sourceManager

        let decoded = await Self.loadAndDecode(
            cacheKey: key,
            bucket: capturedBucket,
            ref: capturedRef,
            songID: capturedSongID,
            albumID: capturedAlbumID,
            albumTitle: capturedAlbumTitle,
            artistID: capturedArtistID,
            artistName: capturedArtistName,
            sourceID: capturedSourceID,
            filePath: capturedFilePath,
            fileFormat: capturedFileFormat,
            sourceManager: capturedSourceManager,
            fetchDiscriminator: String(revisionToken),
            animationDiskKey: sourceAnimationDiskKey
        )
        guard !Task.isCancelled,
              loadIdentity == identity,
              loadTaskIdentity == taskIdentity else { return }
        loadedIdentity = identity
        if let decoded {
            showArtwork(decoded, decodedAsynchronously: true)
        } else {
            // 解码结果为空同样要把上一首的图换掉。
            revealPlaceholder(animated: false)
            dropHeldArtwork()
        }
        if sourceID != AppleMusicLibraryService.systemSourceID || appleMusicArtworkIdentity.isEmpty {
            onResolutionChange(hasResolvedArtwork)
        }
        if decoded == nil {
            // A transfer the network cut off is asked again after a short
            // pause; a source that simply has no cover waits the full window.
            let interval = SourceArtworkFailureRetention.shared.suppressionInterval(
                sourceID: sourceID, reference: coverRef
            )
            Self.failedLoadCache.setObject(NSDate(timeIntervalSinceNow: interval), forKey: failureNSKey)
        }
    }

    /// 封面落地的统一入口。
    ///
    /// 内存命中与低分辨率复用保持瞬间显示 —— 几万首歌的列表快速滚动时，缓存好的图
    /// 每复用一次就重播一次淡入既错又掉帧。只有从占位首次取得封面才淡入；常驻位
    /// 换歌后的第一次替换走换歌档，与上一首的封面交叉淡入。
    private func showArtwork(_ decoded: PlatformImage, decodedAsynchronously: Bool) {
        if holdsPreviousArtwork {
            // 三件事必须同一个事务：离场的旧视图渲染的仍是上一首的图，入场的新视图
            // 渲染新图，两者在同一个 ZStack 里对着淡。
            withAnimation(PMMotion.trackChange.animation) {
                holdsPreviousArtwork = false
                image = decoded
                artworkGeneration &+= 1
            }
        } else if decodedAsynchronously && image == nil && cachedLowerResolutionImage() == nil
                    && placeholderRevealed {
            // 占位已经露出来了（加载慢），从占位淡入；宽限期内就到手的图直接出现，
            // 和内存命中一样看不出加载过。
            withAnimation(PMMotion.contentAppear.animation) { image = decoded }
        } else {
            // Resolution changes keep the same layer and must not inherit
            // the container's entrance animation or replay a content fade.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { image = decoded }
        }
    }

    private static let placeholderGracePeriod: Duration = .milliseconds(180)

    /// 只有「加载超过宽限期还没回来」才淡入占位；确认没有封面的几种情况像加宽限期
    /// 之前一样直接出现 —— 列表滚动里每个新挂上的格子都淡入一次占位，冷启动时再
    /// 叠上封面的淡入，就是一格两段动画。
    private func revealPlaceholder(animated: Bool) {
        guard !placeholderRevealed else { return }
        if animated {
            withAnimation(PMMotion.contentAppear.animation) { placeholderRevealed = true }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { placeholderRevealed = true }
        }
    }

    /// 新歌确实没有封面时，把留着的上一首封面淡出到占位。只有常驻位会留图，所以这里
    /// 不会改到其它调用点的行为。
    private func dropHeldArtwork() {
        guard holdsPreviousArtwork else { return }
        guard image != nil else {
            holdsPreviousArtwork = false
            return
        }
        withAnimation(PMMotion.trackChange.animation) {
            holdsPreviousArtwork = false
            image = nil
            artworkGeneration &+= 1
        }
    }

    private func cachedLowerResolutionImage() -> PlatformImage? {
        let candidates = Bucket.allCases.reversed().filter {
            $0.maximumPixels < bucket.maximumPixels
        }
        for candidate in candidates {
            if let cached = Self.memoryCache.object(
                forKey: cacheKey(for: candidate) as NSString
            ) {
                return cached
            }
        }
        return nil
    }

    private static func hasRecentFailure(for key: NSString) -> Bool {
        guard let retryAfter = failedLoadCache.object(forKey: key) else { return false }
        if retryAfter.timeIntervalSinceNow > 0 {
            return true
        }
        failedLoadCache.removeObject(forKey: key)
        return false
    }

    // MARK: - Load + Decode (off-main)

    nonisolated static func resolveCachedImage(
        coverRef: String?, songID: String?, size: CGFloat, sourceID: String?, artistID: String? = nil,
        filePath: String? = nil
    ) async -> PlatformImage? {
        guard !shouldIgnoreGenericFolderCover(ref: coverRef, filePath: filePath) else { return nil }
        return await loadCachedPreview(ref: coverRef, songID: songID, sourceID: sourceID,
            artistID: artistID, bucket: bucket(for: size))
    }

    private nonisolated static func loadCachedPreview(
        ref: String?, songID: String?, sourceID: String?, artistID: String?, bucket: Bucket,
        onlyProvisional: Bool = false
    ) async -> PlatformImage? {
        guard sourceID != AppleMusicLibraryIdentity.sourceID
                || StoredArtworkOrigin.preservesLocalChoice(ref) else { return nil }
        let store = MetadataAssetStore.shared
        if let artistID {
            let baseID = SourceOwnedArtworkReference.resolve(ref).map { _ in
                SubsonicArtistArtworkRequest.cacheID(artistID: artistID, reference: ref ?? "")
            } ?? artistID
            let requestedID = ArtistArtworkResolutionPolicy.cacheID(baseID: baseID, maximumPixels: bucket.maximumPixels)
            if onlyProvisional, store.cachedArtistImage(forArtistID: requestedID,
                maximumAge: SubsonicArtistArtworkRequest.isServerArtist(ref) ? SubsonicArtistArtworkRequest.refreshInterval : nil) != nil {
                return nil
            }
            for key in [requestedID, baseID, artistID] {
                if let data = store.cachedArtistImage(forArtistID: key),
                   !SubsonicArtistArtworkRequest.isServerArtist(ref) || !SourceArtworkDataValidator.isDefaultArtistPlaceholder(data),
                   let image = decode(data, bucket: bucket) { return image }
            }
            return nil
        }
        if onlyProvisional {
            guard SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: ref, maximumPixels: bucket.maximumPixels) != nil,
                  !store.hasFreshSourceCover(sourceID: sourceID, reference: ref,
                    maximumPixels: bucket.maximumPixels) else { return nil }
        }
        let data = store.cachedSourceCover(sourceID: sourceID, reference: ref,
            maximumPixels: 480, allowsStale: true)
            ?? store.displayCoverData(songID: songID, reference: ref, allowsStale: true)
        return data.flatMap { decode($0, bucket: bucket) }
    }

    private nonisolated static func resolvedSongCacheKey(
        coverRef: String?, songID: String?, size: CGFloat, sourceID: String?,
        filePath: String?, fileFormat: AudioFormat?, cacheDiscriminator: String = ""
    ) -> (key: String, bucket: Bucket)? {
        let parts = [songID ?? "", coverRef ?? "", sourceID ?? "", filePath ?? "", fileFormat?.rawValue ?? ""]
        guard parts.contains(where: { !$0.isEmpty }) else { return nil }
        let bucket = bucket(for: size)
        let key = parts.joined(separator: "\u{1F}") + memoryRevisions.key(songID: songID, reference: coverRef)
            + "@playlist-\(bucket.rawValue)#\(cacheDiscriminator)#fresh"
            + MetadataAssetStore.shared.artworkFreshnessToken(sourceID: sourceID, reference: coverRef)
        return (key, bucket)
    }

    nonisolated static func memoryCachedSongArtwork(
        coverRef: String?, songID: String?, size: CGFloat, sourceID: String?,
        filePath: String?, fileFormat: AudioFormat?, cacheDiscriminator: String = ""
    ) -> PlatformImage? {
        resolvedSongCacheKey(coverRef: coverRef, songID: songID, size: size, sourceID: sourceID, filePath: filePath, fileFormat: fileFormat, cacheDiscriminator: cacheDiscriminator)
            .flatMap { memoryCache.object(forKey: $0.key as NSString) }
    }

    nonisolated static func cacheMemorySongArtwork(_ image: PlatformImage, coverRef: String?, songID: String?, size: CGFloat, sourceID: String?, filePath: String?, fileFormat: AudioFormat?, cacheDiscriminator: String = "") {
        guard let resolved = resolvedSongCacheKey(coverRef: coverRef, songID: songID, size: size, sourceID: sourceID, filePath: filePath, fileFormat: fileFormat, cacheDiscriminator: cacheDiscriminator) else { return }
        memoryCache.setObject(image, forKey: resolved.key as NSString, cost: imageCost(image))
    }

    nonisolated static func resolveImage(coverRef: String?, songID: String?, size: CGFloat, sourceID: String?, filePath: String?, fileFormat: AudioFormat?, sourceManager: SourceManager, cacheDiscriminator: String = "") async -> PlatformImage? {
        guard let resolved = resolvedSongCacheKey(coverRef: coverRef, songID: songID, size: size, sourceID: sourceID, filePath: filePath, fileFormat: fileFormat, cacheDiscriminator: cacheDiscriminator) else { return nil }
        if let cached = memoryCache.object(forKey: resolved.key as NSString) { return cached }
        return await loadAndDecode(cacheKey: resolved.key, bucket: resolved.bucket, ref: coverRef, songID: songID, albumID: nil, albumTitle: nil, artistID: nil, artistName: nil, sourceID: sourceID, filePath: filePath, fileFormat: fileFormat, sourceManager: sourceManager, fetchDiscriminator: cacheDiscriminator)
    }

    /// 本机已经有的这首歌封面里最清楚的一份原始数据，只读磁盘、不去音乐源取：锁屏全屏封面拿它合成壁纸，
    /// 方形封面铺满时只看得见中间不到一半宽，越清楚越好。服务器封面按 1536 / 480 两档缓存，先找大档；
    /// 本地选图、内嵌封面读原图。泛用文件夹里的 cover.jpg 和界面一样不认。
    nonisolated static func largestLocalCoverData(
        songID: String,
        coverRef: String?,
        sourceID: String?,
        filePath: String?
    ) -> Data? {
        let ignoresFolderCover = shouldIgnoreGenericFolderCover(ref: coverRef, filePath: filePath)
        let ref = ignoresFolderCover ? nil : coverRef
        let store = MetadataAssetStore.shared
        let smallestSourceBucket = Bucket.smallCard.maximumPixels
        if SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: ref, maximumPixels: smallestSourceBucket) != nil {
            return store.cachedSourceCover(
                sourceID: sourceID, reference: ref, maximumPixels: smallestSourceBucket, allowsStale: true
            )
        }
        return store.displayCoverData(songID: ignoresFolderCover ? nil : songID, reference: ref, allowsStale: true)
    }

    /// 按某个显示尺寸把一首歌的封面先解码进内存缓存，键与同尺寸的 `CachedArtworkView` 完全一致。
    /// 播放页大封面入场期间只认内存缓存（不读盘），没命中就拿小图放大顶着、等入场结束才解码 ——
    /// 第一次展开一首歌总是先糊后清。播放页没展开时提前在这里备好，展开那一下就是清楚的图。
    /// 只读本机磁盘里的封面（迷你条取到图时已经写进去了），不去音乐源取：没有封面的歌
    /// 每换一首都再跑一趟远端读取不值得。读盘与解码都在协作线程池上。返回内存里是否已有这张图。
    @discardableResult
    nonisolated static func prewarm(
        songID: String,
        coverRef: String?,
        sourceID: String?,
        filePath: String?,
        fileFormat: AudioFormat?,
        revisionToken: Int,
        size: CGFloat,
        displayScale: CGFloat
    ) async -> Bool {
        guard sourceID != AppleMusicLibraryIdentity.sourceID || StoredArtworkOrigin.preservesLocalChoice(coverRef),
              let identity = ArtworkSourceRequestIdentity.key(
                songID: songID,
                artworkReference: coverRef,
                sourceID: sourceID,
                filePath: filePath,
                fileFormat: fileFormat?.rawValue,
                revision: String(revisionToken)
              ),
              !identity.isEmpty else { return false }
        let key = identity + memoryRevisions.key(songID: songID, reference: coverRef) + "#fresh" + MetadataAssetStore.shared.artworkFreshnessToken(sourceID: sourceID, reference: coverRef) + "@\(bucket(for: size, displayScale: displayScale).rawValue)"
        guard memoryCache.object(forKey: key as NSString) == nil else { return true }
        let ignoredGenericFolderCover = shouldIgnoreGenericFolderCover(ref: coverRef, filePath: filePath)
        guard let data = await loadFromDiskCache(
            songID: ignoredGenericFolderCover ? nil : songID,
            ref: ignoredGenericFolderCover ? nil : coverRef,
            sourceID: sourceID,
            maximumPixels: bucket(for: size, displayScale: displayScale).maximumPixels
        ) else { return false }
        return finalize(data: data, bucket: bucket(for: size, displayScale: displayScale), cacheKey: key) != nil
    }

    /// Top-level loader: tries memory cache, disk cache, then falls back to
    /// the source. Decodes via ImageIO, writes both layers of cache, returns
    /// the decoded PlatformImage. Runs on the cooperative pool.
    private nonisolated static func loadAndDecode(
        cacheKey: String,
        bucket: Bucket,
        ref: String?,
        songID: String?,
        albumID: String?,
        albumTitle: String?,
        artistID: String?,
        artistName: String?,
        sourceID: String?,
        filePath: String?,
        fileFormat: AudioFormat?,
        sourceManager: SourceManager,
        fetchDiscriminator: String = "",
        animationDiskKey: String? = nil
    ) async -> PlatformImage? {
        let ignoredGenericFolderCover = shouldIgnoreGenericFolderCover(ref: ref, filePath: filePath)
        let effectiveRef = ignoredGenericFolderCover ? nil : ref

        // Album path. A SwiftUI card must not implicitly launch JavaScript
        // searches against every enabled provider. Background/manual scraping
        // fills this cache; the deterministic song layer remains the fallback.
        if let albumID, albumTitle != nil {
            let data = await MetadataAssetStore.shared.cachedAlbumCover(forAlbumID: albumID)
            guard let data else { return nil }
            return finalize(data: data, bucket: bucket, cacheKey: cacheKey)
        }

        if await NetworkMonitor.shared.isUnsatisfied {
            if let preview = await loadCachedPreview(ref: effectiveRef, songID: ignoredGenericFolderCover ? nil : songID,
                sourceID: sourceID, artistID: artistID, bucket: bucket) { return preview }
            guard artistID == nil,
                  let data = await loadFromSource(ref: nil, songID: songID, sourceID: sourceID,
                    filePath: filePath, fileFormat: fileFormat, sourceManager: sourceManager, purpose: .thumbnail)
            else { return nil }
            return decode(data, bucket: bucket)
        }

        // Catalog artist photos have a separate namespace from old scrapes
        // and source portraits, so neither can mask a newly available photo.
        if let artistID, let artistName {
            let isAppleMusicArtist = await MainActor.run {
                AppServices.shared.musicLibrary.artistHasAppleMusicSongs(artistID)
            }
            if let data = await ArtworkFetchService.shared.fetchArtistImage(
                artistName: artistName, artistID: artistID, isAppleMusicArtist: isAppleMusicArtist),
               let image = finalize(data: data, bucket: bucket, cacheKey: cacheKey) { return image }
            let owned = SourceOwnedArtworkReference.resolve(effectiveRef)
            let baseID = owned.map { _ in
                SubsonicArtistArtworkRequest.cacheID(artistID: artistID, reference: effectiveRef ?? "")
            } ?? artistID
            let pixels = ArtistArtworkResolutionPolicy.requestedPixels(for: bucket.maximumPixels)
            let requestedID = ArtistArtworkResolutionPolicy.cacheID(baseID: baseID, maximumPixels: pixels)
            let isServerArtist = SubsonicArtistArtworkRequest.isServerArtist(effectiveRef)
            let store = MetadataAssetStore.shared
            let result = await ArtistArtworkResolutionPolicy.resolve(
                cached: {
                    await store.cachedArtistImage(forArtistID: requestedID,
                        maximumAge: isServerArtist ? SubsonicArtistArtworkRequest.refreshInterval : nil)
                },
                fetch: {
                    guard let owned else { return nil }
                    return await sourceManager.artworkData(for: owned.reference, sourceID: owned.sourceID,
                        maximumBytes: maximumSourceArtworkBytes,
                        purpose: pixels > SubsonicArtworkPolicy.thumbnailPixels ? .fullResolution : .thumbnail)
                },
                store: { data in _ = await store.storeArtistImage(data, forArtistID: requestedID) },
                fallback: {
                    // Keep expired and pre-upgrade 480px portraits available offline.
                    // They are not evidence of a successful full-resolution request.
                    for fallbackID in [requestedID, baseID, artistID] {
                        if let data = await store.cachedArtistImage(forArtistID: fallbackID),
                           !isServerArtist || !SourceArtworkDataValidator.isDefaultArtistPlaceholder(data) {
                            return data
                        }
                    }
                    // If no older portrait exists, try a single thumbnail request.
                    // Its known medium/small fallback may be displayed, never promoted.
                    guard pixels > SubsonicArtworkPolicy.thumbnailPixels, let owned,
                          !Task.isCancelled,
                          let data = await sourceManager.artworkData(for: owned.reference,
                            sourceID: owned.sourceID, maximumBytes: maximumSourceArtworkBytes,
                            purpose: .thumbnail), !Task.isCancelled else { return nil }
                    _ = await store.storeArtistImage(data, forArtistID: baseID)
                    return data
                }
            )
            guard let result else { return nil }
            // Keep fallback portraits on disk, without making a memory hit
            // suppress the catalog retry after authorization/network recovery.
            return decode(result.data, bucket: bucket)
        }

        // Explicit local artwork takes precedence over MusicKit. Other Apple
        // Music rows keep using official artwork instead of a stale song mirror.
        let isAppleMusic = sourceID == AppleMusicLibraryIdentity.sourceID
        if !isAppleMusic || StoredArtworkOrigin.preservesLocalChoice(effectiveRef),
           let data = await loadFromDiskCache(
            songID: ignoredGenericFolderCover ? nil : songID,
            ref: effectiveRef,
            sourceID: sourceID,
            maximumPixels: bucket.maximumPixels
           ) {
            if let decoded = finalize(data: data, bucket: bucket, cacheKey: cacheKey) {
                // Older builds could persist an entire GIF/APNG/WebP in the
                // ordinary song-cover mirror. Migrate that entry lazily so
                // list and grid mounts only read a bounded first frame.
                if let songID,
                   isMultiFrameImage(data),
                   let animationDiskKey,
                   !animationDiskKey.isEmpty {
                    let preserved: Bool
                    do {
                        _ = try await animationDiskCache.storeAsset(
                            data,
                            forKey: animationDiskKey
                        )
                        preserved = true
                    } catch {
                        preserved = false
                    }
                    if preserved,
                       let staticMirror = staticCoverCacheData(from: data) {
                        await cacheStaticCover(
                            staticMirror, songID: songID, ref: effectiveRef,
                            sourceID: sourceID, maximumPixels: bucket.maximumPixels
                        )
                    }
                }
                return decoded
            }
            // Earlier builds accepted ImageIO's `.statusIncomplete`, so a
            // prematurely ended Jellyfin/Emby response could persist as a
            // half-black cover. Remove the bad song mirror and continue to the
            // source in this same load instead of returning the corrupted file
            // forever.
            if FileLogger.isDiagnosticModeActive {
                let label = await diagnosticSongLabel(songID)
                plog("🖼️ cover cache undecodable song=\(label) \(ArtworkImageCompatibility.diagnosticSummary(data))")
            }
            if let sourceCacheID = SourceArtworkPolicy.cacheID(
                sourceID: sourceID, reference: effectiveRef, maximumPixels: bucket.maximumPixels
            ) {
                await MetadataAssetStore.shared.invalidateCoverCache(forSongID: sourceCacheID)
            } else if let songID {
                await MetadataAssetStore.shared.invalidateCoverCache(forSongID: songID)
            }
        }

        guard let fetchKey = ArtworkSourceRequestIdentity.key(
            songID: songID,
            artworkReference: effectiveRef,
            sourceID: sourceID,
            filePath: filePath,
            fileFormat: fileFormat?.rawValue,
            revision: fetchDiscriminator
        ) else { return nil }
        let sourceCacheID = SourceArtworkPolicy.cacheID(
            sourceID: sourceID, reference: effectiveRef, maximumPixels: bucket.maximumPixels
        )
        let purpose: ArtworkFetchPurpose = sourceCacheID != nil
            && bucket.maximumPixels > SubsonicArtworkPolicy.thumbnailPixels ? .fullResolution : .thumbnail
        let requestKey = (sourceCacheID.map { $0 + "#rev" + fetchDiscriminator } ?? fetchKey)
            + "#fresh" + MetadataAssetStore.shared.artworkFreshnessToken(sourceID: sourceID)
        let ticket: MetadataAssetStore.ArtworkLoadTicket?
        if sourceCacheID != nil, let effectiveRef {
            ticket = await MetadataAssetStore.shared.beginArtworkLoad(songID: songID, sourceID: sourceID, reference: effectiveRef)
        } else { ticket = nil }
        let fetched = await inFlightTracker.deduplicated(key: requestKey) {
            await loadFromSource(
                ref: effectiveRef,
                songID: songID,
                sourceID: sourceID,
                filePath: filePath,
                fileFormat: fileFormat,
                sourceManager: sourceManager,
                purpose: purpose
            )
        }
        guard let fetched else {
            if let ticket, !(await MetadataAssetStore.shared.isCurrentArtworkLoad(ticket)) { return nil }
            // Offline fallback is provisional: never store it under the
            // requested server version or mark a thumbnail as a full cover.
            if sourceCacheID != nil, !Task.isCancelled {
                var fallback = MetadataAssetStore.shared.cachedSourceCover(
                    sourceID: sourceID, reference: effectiveRef, maximumPixels: 480, allowsStale: true
                )
                if fallback == nil, let songID {
                    fallback = await MetadataAssetStore.shared.cachedCoverData(forSongID: songID)
                }
                if fallback == nil, !Task.isCancelled {
                    fallback = await loadFromSource(
                        ref: nil, songID: songID, sourceID: sourceID, filePath: filePath,
                        fileFormat: fileFormat, sourceManager: sourceManager, purpose: .thumbnail
                    )
                    if !Task.isCancelled, let fallback, let songID, let sourceID, let effectiveRef,
                       let stored = staticCoverCacheData(from: fallback) {
                        _ = await MetadataAssetStore.shared.cacheEmbeddedSourceCover(stored,
                            songID: songID, sourceID: sourceID, reference: effectiveRef, ticket: ticket)
                    }
                }
                if !Task.isCancelled, let fallback, let decoded = decode(fallback, bucket: bucket) {
                    return decoded
                }
            }
            if FileLogger.isDiagnosticModeActive {
                let label = await diagnosticSongLabel(songID)
                plog(
                    "🖼️ cover miss song=\(label) source=\(sourceID ?? "-") ref=\(effectiveRef ?? "nil") "
                        + "file=\(filePath.map { ($0 as NSString).lastPathComponent } ?? "-") "
                        + "ignoredFolderCover=\(ignoredGenericFolderCover)"
                )
            }
            return nil
        }
        if let ticket, !(await MetadataAssetStore.shared.isCurrentArtworkLoad(ticket)) { return nil }
        guard let decoded = decode(fetched, bucket: bucket) else {
            if FileLogger.isDiagnosticModeActive {
                let label = await diagnosticSongLabel(songID)
                plog(
                    "🖼️ cover rejected song=\(label) source=\(sourceID ?? "-") ref=\(effectiveRef ?? "nil") "
                        + ArtworkImageCompatibility.diagnosticSummary(fetched)
                )
            }
            return nil
        }
        if isMultiFrameImage(fetched),
           let animationDiskKey,
           !animationDiskKey.isEmpty {
            _ = try? await animationDiskCache.storeAsset(
                fetched,
                forKey: animationDiskKey
            )
        }
        if let staticMirror = staticCoverCacheData(from: fetched) {
            guard await cacheStaticCover(
                staticMirror, songID: songID, ref: effectiveRef,
                sourceID: sourceID, maximumPixels: bucket.maximumPixels, ticket: ticket
            ) else { return nil }
        }
        memoryCache.setObject(decoded, forKey: cacheKey as NSString, cost: imageCost(decoded))
        return decoded
    }

    /// 诊断日志里标一首歌:ID 前段加歌名,用户说「这首没封面」时按歌名就能在日志里找到。
    private nonisolated static func diagnosticSongLabel(_ songID: String?) async -> String {
        guard let songID, !songID.isEmpty else { return "-" }
        let title = await MainActor.run {
            AppServices.shared.musicLibrary.unobservedVisibleSong(id: songID)?.title
        }
        return "\(songID.prefix(12))「\(title ?? "?")」"
    }

    /// Static artwork mirrors must never retain a multi-frame container. The
    /// animation original has its own bounded cache and is only read by a
    /// visible hero surface.
    nonisolated static func staticCoverCacheData(from data: Data) -> Data? {
        guard ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard CGImageSourceGetCount(source) > 1 || data.count > 8 * 1024 * 1024
            || max(width, height) > fullMaxPixel else { return data }
        return ArtworkImageCompatibility.staticFirstFrameJPEG(
            from: data,
            maximumPixelSize: fullMaxPixel
        )
    }

    private nonisolated static func isMultiFrameImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [
            kCGImageSourceShouldCache: false,
        ] as CFDictionary) else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    /// Decode + write to memory cache. NSCache is thread-safe so this can
    /// happen on the cooperative pool.
    private nonisolated static func finalize(
        data: Data,
        bucket: Bucket,
        cacheKey: String
    ) -> PlatformImage? {
        guard let decoded = decode(data, bucket: bucket) else { return nil }
        memoryCache.setObject(decoded, forKey: cacheKey as NSString, cost: imageCost(decoded))
        return decoded
    }

    // MARK: - Disk Cache

    private nonisolated static func loadFromDiskCache(
        songID: String?, ref: String?, sourceID: String?, maximumPixels: Int
    ) async -> Data? {
        if SourceArtworkPolicy.cacheID(
            sourceID: sourceID, reference: ref, maximumPixels: maximumPixels
        ) != nil {
            return MetadataAssetStore.shared.cachedSourceCover(
                sourceID: sourceID, reference: ref, maximumPixels: maximumPixels, checksAge: false
            )
        }
        return MetadataAssetStore.shared.displayCoverData(songID: songID, reference: ref, allowsStale: false)
    }

    @discardableResult
    private nonisolated static func cacheStaticCover(
        _ data: Data, songID: String?, ref: String?, sourceID: String?, maximumPixels: Int,
        ticket: MetadataAssetStore.ArtworkLoadTicket? = nil
    ) async -> Bool {
        if SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: ref, maximumPixels: maximumPixels) != nil {
            return await MetadataAssetStore.shared.cacheSourceCover(
                data, songID: songID, sourceID: sourceID, reference: ref,
                maximumPixels: maximumPixels, ticket: ticket
            )
        }
        if let songID { return await MetadataAssetStore.shared.cacheCover(data, forSongID: songID) }
        return true
    }

    /// 「音乐」这类泛用文件夹里的 cover.jpg 不当这首歌的封面(整个文件夹的歌会共用一张不相干的图)。
    /// 「下载全部封面和歌词」挑候选时也按它跳过。
    nonisolated static func shouldIgnoreGenericFolderCover(
        ref: String?,
        filePath: String?
    ) -> Bool {
        SourceArtworkPolicy.shouldIgnoreGenericFolderCover(ref: ref, filePath: filePath)
    }

    // MARK: - Source Fetch

    private nonisolated static func loadOriginalAnimationFromSource(
        ref: String?,
        songID: String?,
        sourceID: String?,
        filePath: String?,
        fileFormat: AudioFormat?,
        sourceManager: SourceManager,
        allowsRemoteFetch: Bool
    ) async -> Data? {
        let maximumBytes = ArtworkAnimationLimits.default.maximumCompressedBytes
        // Apple Music 资料库的歌没有可问的连接器, 也没有能读内嵌动图的缓存文件。
        guard sourceID != AppleMusicLibraryIdentity.sourceID else { return nil }

        if allowsRemoteFetch, let ref, !ref.isEmpty {
            if let sourceID, !sourceID.isEmpty {
                if let data = await sourceManager.artworkData(
                    for: ref,
                    sourceID: sourceID,
                    maximumBytes: maximumBytes,
                    purpose: .originalAnimation
                ) {
                    return data
                }
                if SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: ref, maximumPixels: 480) != nil {
                    return nil
                }
            } else if ref.contains("://"), let url = URL(string: ref) {
                let identity = MetadataAssetStore.shared.artworkRequestIdentity(
                    sourceID: nil, reference: ref, maximumBytes: maximumBytes, original: true
                )
                return await ArtworkRequestCoordinator.shared.request(identity: identity, maximumPixels: 1536) { _ in
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 15
                    request.setValue("image/*", forHTTPHeaderField: "Accept")
                    if let (data, response) = try? await TrustedHTTPTransport.data(
                        for: request, session: sharedArtworkSession, maxBytes: maximumBytes
                    ), let http = response as? HTTPURLResponse,
                       (200...299).contains(http.statusCode), !data.isEmpty {
                        return data
                    }
                    return nil
                }
            }
        }

        // Embedded artwork is read only from an already cached local audio
        // object, so it remains available without relaxing network policy.
        if let sourceID, !sourceID.isEmpty,
           let filePath, !filePath.isEmpty {
            let inferredFormat = fileFormat
                ?? AudioFormat.from(fileExtension: (filePath as NSString).pathExtension)
                ?? .mp3
            let localSong = Song(
                id: songID ?? "",
                title: "",
                fileFormat: inferredFormat,
                filePath: filePath,
                sourceID: sourceID,
                fileSize: 0,
                dateAdded: Date()
            )
            if let cachedURL = await sourceManager.cachedURLForBackgroundRead(for: localSong) {
                let metadata = await FileMetadataReader.read(from: cachedURL)
                if let data = metadata.coverArtData,
                   !data.isEmpty,
                   data.count <= maximumBytes {
                    return data
                }
            }
        }

        return nil
    }

    nonisolated static func loadFromSource(
        ref: String?, songID: String?,
        sourceID: String?, filePath: String?,
        fileFormat: AudioFormat?,
        sourceManager: SourceManager,
        purpose: ArtworkFetchPurpose,
        priority: ArtworkRequestCoordinator.Priority = .background
    ) async -> Data? {
        let maximumArtworkBytes = sourceID == nil ? 8 * 1024 * 1024 : maximumSourceArtworkBytes

        // 直播电台用的是一个虚拟 sourceID：它背后没有连接器，台标是一个普通
        // 公网地址。把它当成「无归属」处理，否则 Case 1 会去问一个不存在的
        // 连接器，Case 2 又因为 sourceID 非空而被跳过 —— 台标就永远加载不出来。
        // 播客单集同理:封面是 feed 里写的公网地址。
        let isLiveRadioReference = sourceID == RadioStation.playbackSourceID
            || sourceID == PodcastPlaybackSong.sourceID
        // Apple Music 资料库的歌没有连接器可问(以前落到 UnsupportedSourceConnector 里报
        // 「未实现」)。MusicKit 有封面时由 ArtworkImage 画; 没有时(导入「音乐」App 的文件常见,
        // 没订阅的用户只有这种歌)用系统媒体库条目的封面, 再退到文件内嵌的封面(#77)。
        let isAppleMusicLibrary = sourceID == AppleMusicLibraryIdentity.sourceID
        if isAppleMusicLibrary, let songID, !songID.isEmpty, let amID = filePath,
           let data = await AppServices.shared.appleMusicLibrary.importedArtworkData(songID: songID, amID: amID) {
            return data
        }

        // Case 1: Any source-owned reference, including a historical absolute
        // LAN URL, stays inside the connector operation until its bytes arrive.
        // This lets adaptive routing observe the actual image failure and retry
        // the complete request through the alternate endpoint.
        if let ref, !ref.isEmpty, let sourceID, !isLiveRadioReference, !isAppleMusicLibrary {
            if let data = await sourceManager.artworkData(
                for: ref,
                sourceID: sourceID,
                maximumBytes: maximumArtworkBytes,
                purpose: purpose, priority: priority
            ) {
                return data
            }
            if SourceArtworkPolicy.cacheID(sourceID: sourceID, reference: ref, maximumPixels: 480) != nil {
                return nil
            }
        }

        // Case 2: A URL without source ownership (for example a scraper CDN)
        // cannot be rebased, but it is still bounded and response-validated.
        // Apple Music 资料库的封面地址不在这里取: 有封面的那张由 ArtworkImage 画, 不必再下载一份。
        if sourceID == nil || isLiveRadioReference,
           let ref,
           ref.contains("://"),
           let url = URL(string: ref) {
            let identity = MetadataAssetStore.shared.artworkRequestIdentity(
                sourceID: nil, reference: ref, maximumBytes: maximumArtworkBytes
            )
            return await ArtworkRequestCoordinator.shared.request(identity: identity,
                maximumPixels: purpose == .thumbnail ? 480 : 1536, priority: priority) { _ in
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.timeoutInterval = 10
                if let (data, response) = try? await TrustedHTTPTransport.data(
                    for: request,
                    session: sharedArtworkSession,
                    maxBytes: maximumArtworkBytes
                ),
                   let http = response as? HTTPURLResponse,
                   (200...299).contains(http.statusCode),
                   data.isEmpty == false {
                    return data
                }
                return nil
            }
        }

        // Case 3: embedded extraction from a file already on this device.
        // 直播流没有「本地缓存的音频文件」可供抽取内嵌封面，跳过。
        //
        // 本地源要走 directLocalFileURL: 它的音频文件本来就在磁盘上, 从不
        // 产生缓存副本, 所以 cachedURLForBackgroundRead 对它永远是 nil。
        // 少了这一条, 封面 content 被容量驱逐之后本地源就再没有任何回源路径,
        // 界面上是封面凭空消失且刷新不回来。
        if let sourceID, !isLiveRadioReference, !isAppleMusicLibrary, let filePath {
            let inferredFormat = fileFormat
                ?? AudioFormat.from(fileExtension: (filePath as NSString).pathExtension)
                ?? .mp3
            let dummySong = Song(id: "", title: "", fileFormat: inferredFormat, filePath: filePath,
                                 sourceID: sourceID, fileSize: 0, dateAdded: Date())
            var localURL = await sourceManager.cachedURLForBackgroundRead(for: dummySong)
            if localURL == nil {
                localURL = await sourceManager.directLocalFileURL(for: dummySong)
            }
            if let localURL {
                let metadata = await FileMetadataReader.read(from: localURL)
                return metadata.coverArtData
            }
        }

        return nil
    }

    // MARK: - Decode

    /// Synchronous decode. Called from `loadAndDecode` on the cooperative
    /// pool, not the main thread. Uses ImageIO's thumbnail API which both
    /// downsamples and force-decodes the bitmap so SwiftUI never re-decodes
    /// at draw time.
    private nonisolated static func decode(_ data: Data, bucket: Bucket) -> PlatformImage? {
        let maxPixel = bucket.maximumPixels
        // ImageIO 没有 SVG 解码器，矢量图走栅格化器。放在 ImageIO 之前是因为
        // 下面那两道完整性检查都是按位图容器写的，SVG 一进去就被判为坏图。
        if SVGImageSupport.looksLikeSVG(data) {
            guard let image = SVGArtworkRasterizer.makeCGImage(
                from: data,
                maximumPixelSize: maxPixel
            ) else { return nil }
            return PlatformImage.fromCGImage(image)
        }
        guard ArtworkImageCompatibility.isCompleteImage(data),
              !ArtworkImageCompatibility.hasRedundantJPEGSampling(data) else {
            return nil
        }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        var longestEdge = maxPixel
        if width.isFinite, height.isFinite, width > 0, height > 0 {
            let aspect = max(width, height) / min(width, height)
            longestEdge = Int(min(Double(fullMaxPixel), ceil(Double(maxPixel) * aspect)))
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longestEdge
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            return PlatformImage.fromCGImage(cg)
        }
        return nil
    }

    private nonisolated static func imageCost(_ image: PlatformImage) -> Int {
        if let cg = image.platformCGImage {
            return cg.bytesPerRow * cg.height
        }
        #if os(iOS)
        return (image.size.width * image.size.height * image.scale * image.scale * 4).finiteInt()
        #else
        return (image.size.width * image.size.height * 4).finiteInt()
        #endif
    }

    // MARK: - Static helpers

    static func invalidateAlbumCover(_ albumID: String) {
        memoryRevisions.invalidate(albumID)
        for bucket in Bucket.allCases {
            memoryCache.removeObject(forKey: "album_\(albumID)@\(bucket.rawValue)" as NSString)
        }
        postArtworkInvalidation(token: albumID)
    }

    static func invalidateCache(for fileName: String) {
        memoryRevisions.invalidate(fileName)
        for bucket in Bucket.allCases {
            memoryCache.removeObject(forKey: "\(fileName)@\(bucket.rawValue)" as NSString)
            memoryCache.removeObject(forKey: "album_\(fileName)@\(bucket.rawValue)" as NSString)
            memoryCache.removeObject(forKey: "artist_\(fileName)@\(bucket.rawValue)" as NSString)
        }
        failedLoadCache.removeAllObjects()
        postArtworkInvalidation(token: fileName)
    }

    /// 一批歌同时失效时发一条点名的通知，不清空整个内存缓存。在屏封面按
    /// songIDs/tokens 自己比对后只丢掉自己那份；没点到的封面继续用解码好的图。
    static func invalidateCache(forSongs songs: [PrimuseKit.Song]) {
        guard !songs.isEmpty else { return }
        for song in songs {
            memoryRevisions.invalidate(song.id)
            if let ref = song.coverArtFileName { memoryRevisions.invalidate(ref) }
        }
        let songIDs = songs.map(\.id)
        let refs = songs.compactMap(\.coverArtFileName).filter { !$0.isEmpty }
        for token in songIDs + refs {
            for bucket in Bucket.allCases {
                memoryCache.removeObject(forKey: "\(token)@\(bucket.rawValue)" as NSString)
            }
        }
        failedLoadCache.removeAllObjects()
        postArtworkInvalidation(
            token: nil,
            userInfo: ["songIDs": songIDs, "tokens": refs]
        )
    }

    static func clearMemoryCache() {
        memoryCache.removeAllObjects()
        failedLoadCache.removeAllObjects()
        postArtworkInvalidation(token: nil, userInfo: ["all": true])
    }

    /// 系统内存告警时丢掉已解码的封面。和 `clearMemoryCache()` 的区别是不发
    /// `.primuseArtworkDidInvalidate`: 盘上的图没有变, 广播会让每个在屏封面
    /// 立刻重新读盘解码一遍 —— 正好是内存告警时最不该做的事。这里只是把缓存
    /// 交还给系统, 之后谁滚进视野谁再解码。
    /// `failedLoadCache` 只存几百个日期, 留着, 免得压力过后满屏重试读不到的封面。
    static func purgeDecodedImageCache() {
        memoryCache.removeAllObjects()
        animationDescriptorCache.removeAllObjects()
    }

    /// 换已解码封面的上限(`DecodedImageCacheBudget`):退到后台时先清空再压低,
    /// 回到前台只恢复上限。NSCache 调低上限时不一定马上淘汰,所以要压低时先清空。
    static func applyDecodedImageBudget(_ limit: Int, purge: Bool) {
        if purge { purgeDecodedImageCache() }
        memoryCache.totalCostLimit = limit
    }

    private static func postArtworkInvalidation(token: String?, userInfo: [AnyHashable: Any] = [:]) {
        if Thread.isMainThread {
            NotificationCenter.default.post(
                name: .primuseArtworkDidInvalidate,
                object: token,
                userInfo: userInfo
            )
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .primuseArtworkDidInvalidate,
                    object: token,
                    userInfo: userInfo
                )
            }
        }
    }
}

private struct ArtworkContentViewportKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

/// 播放页封面槽位露出来的那一块,以及长方形封面要盖满它的程度(0 整张放进去,1 盖满)。
struct ArtworkContentFill: Equatable {
    var visibleRect: CGRect
    var amount: CGFloat
}

private struct ArtworkContentFillKey: EnvironmentKey {
    static let defaultValue: ArtworkContentFill? = nil
}

extension EnvironmentValues {
    var artworkContentViewport: CGRect? {
        get { self[ArtworkContentViewportKey.self] }
        set { self[ArtworkContentViewportKey.self] = newValue }
    }

    var artworkContentFill: ArtworkContentFill? {
        get { self[ArtworkContentFillKey.self] }
        set { self[ArtworkContentFillKey.self] = newValue }
    }
}

/// Keep rectangular covers intact, including animated frames and uploaded album art.
/// The player supplies the unobscured portion of its moving artwork layer.
struct UncroppedArtwork<Content: View>: View {
    let image: PlatformImage
    @ViewBuilder var content: () -> Content
    @Environment(\.artworkContentViewport) private var viewport
    @Environment(\.artworkContentFill) private var fill

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            // 播放页方框里给的视口避开顶部控件和渐隐,整张放进去;别处方框里短边太窄时放大一些。
            let whole = viewport.map { ArtworkContentLayout.fittedRect(imageSize: image.size, in: $0) }
                ?? ArtworkContentLayout.displayRect(imageSize: image.size, in: bounds)
            // 「铺满」的槽位不是方的:长方形封面和方封面一样盖满整块、两头裁,
            // 不然铺满时正中间只剩一个小长方形,四周全是模糊底。
            let fitted = fill.map {
                ArtworkContentLayout.interpolate(
                    from: whole,
                    to: ArtworkContentLayout.filledRect(imageSize: image.size, in: $0.visibleRect),
                    fraction: $0.amount
                )
            } ?? whole
            Color.clear
                .overlay {
                    Image(platformImage: image).resizable().scaledToFill()
                }
                .clipped()
                .blur(radius: max(6, min(geometry.size.width, geometry.size.height) * 0.08), opaque: true)
                .overlay(Color.black.opacity(0.16))
                // drawingGroup 的离屏纹理在 UIKit 宿主缩放时会缺块，合成分组能保留完整补边。
                .compositingGroup()
                .overlay(alignment: .topLeading) {
                    content()
                        .frame(width: fitted.width, height: fitted.height)
                        .clipped()
                        .position(x: fitted.midX, y: fitted.midY)
                }
                .clipped()
        }
    }
}

extension CachedArtworkView {
    /// 常驻的「当前歌曲封面」位（迷你条、底栏、播放页）用：歌曲换了之后保留旧封面，
    /// 等新封面就绪再交叉淡入。
    ///
    /// 列表、网格里的封面不要开：那里一屏几十张图，缓存命中就该瞬间显示。
    func artworkCrossfade(_ enabled: Bool = true) -> CachedArtworkView {
        var copy = self
        copy.crossfadesArtwork = enabled
        return copy
    }

    /// 书籍封面位：外层给定书框（`fillsProposedSize` 一并打开），封面按原比例
    /// 整张显示，不再强制方形，也不填满裁切。动态封面在这里只取静态帧。
    /// - Parameter frameAspectRatio: 框的宽 ÷ 高。给了的话，图本身就是这个比例时直接铺满，
    ///   不垫模糊底。
    func bookCoverLayout(_ enabled: Bool = true, frameAspectRatio: CGFloat? = nil) -> CachedArtworkView {
        var copy = self
        copy.fitsWholeArtwork = enabled
        copy.wholeArtworkFrameAspectRatio = frameAspectRatio
        return copy
    }

    func tracksScrollVisibility(_ enabled: Bool) -> CachedArtworkView {
        var copy = self
        copy.tracksScrollVisibility = enabled
        return copy
    }
}

extension View {
    @ViewBuilder
    func `if`<Content: View>(_ condition: Bool, transform: (Self) -> Content) -> some View {
        if condition { transform(self) } else { self }
    }
}

/// Keeps rapid list scrolling from turning every briefly-visible row into a
/// simultaneous NAS/cloud request. Four source fetches leave room for the
/// foreground audio Range lane and make cancellation effective before hundreds
/// of off-screen covers have started network work.
private actor ArtworkFetchLimiter {
    private let maximumConcurrentFetches = 4
    private var activeFetches = 0

    func run(_ operation: @Sendable @escaping () async -> Data?) async -> Data? {
        guard await acquire() else { return nil }
        defer { activeFetches -= 1 }
        guard !Task.isCancelled else { return nil }
        return await operation()
    }

    private func acquire() async -> Bool {
        while activeFetches >= maximumConcurrentFetches {
            guard !Task.isCancelled else { return false }
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch {
                return false
            }
        }
        guard !Task.isCancelled else { return false }
        activeFetches += 1
        return true
    }
}

/// Deduplicates concurrent requests for the same cover and tracks each visible
/// view as a waiter. SwiftUI cancels `.task` when a row leaves the hierarchy;
/// when the last waiter disappears, cancel the shared source request instead
/// of letting a fast scroll download artwork for hundreds of off-screen rows.
private actor InFlightFetchTracker {
    private struct Entry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data?, Never>]
    }

    private let limiter = ArtworkFetchLimiter()
    private var inFlight: [String: Entry] = [:]

    func deduplicated(key: String, fetch: @Sendable @escaping () async -> Data?) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            let result: Data? = await withCheckedContinuation { continuation in
                if inFlight[key] != nil {
                    inFlight[key]?.waiters[waiterID] = continuation
                    return
                }
                let task = Task {
                    let data = await limiter.run(fetch)
                    guard inFlight[key]?.id == waiterID, let entry = inFlight.removeValue(forKey: key) else { return }
                    for pending in entry.waiters.values { pending.resume(returning: data) }
                }
                inFlight[key] = Entry(id: waiterID, task: task, waiters: [waiterID: continuation])
            }
            return Task.isCancelled ? nil : result
        } onCancel: {
            Task { await self.cancel(waiterID, for: key) }
        }
    }

    private func cancel(_ waiterID: UUID, for key: String) {
        guard let continuation = inFlight[key]?.waiters.removeValue(forKey: waiterID) else { return }
        if inFlight[key]?.waiters.isEmpty == true {
            inFlight.removeValue(forKey: key)?.task.cancel()
        }
        continuation.resume(returning: nil)
    }
}

private final class ArtworkMemoryRevisions: @unchecked Sendable {
    private let lock = NSLock()
    private var revisions: [String: UInt64] = [:]
    func invalidate(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        revisions[token, default: 0] &+= 1
    }
    func key(songID: String?, reference: String?) -> String {
        lock.lock()
        defer { lock.unlock() }
        return "#memory\(revisions[songID ?? ""] ?? 0):\(revisions[reference ?? ""] ?? 0)"
    }
}

private struct OptionalAnimatedArtworkTasks: ViewModifier {
    let isEnabled: Bool
    let loadIdentity: String
    let expiryIdentity: String
    let onLoad: (String) async -> Void
    let onExpire: (String) async -> Void
    let onPolicySignal: () -> Void
    let onDisable: () -> Void

    func body(content: Content) -> some View {
        Group {
            if isEnabled {
                content
                    .task(id: loadIdentity) {
                        await onLoad(loadIdentity)
                    }
                    .task(id: expiryIdentity) {
                        await onExpire(expiryIdentity)
                    }
                    .onReceive(NotificationCenter.default.publisher(
                        for: Notification.Name.NSProcessInfoPowerStateDidChange
                    )) { _ in
                        onPolicySignal()
                    }
                    .onReceive(NotificationCenter.default.publisher(
                        for: ProcessInfo.thermalStateDidChangeNotification
                    )) { _ in
                        onPolicySignal()
                    }
            } else {
                content
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { onDisable() }
        }
    }
}

private struct OptionalAppleMusicArtworkTask: ViewModifier {
    let isEnabled: Bool
    let loadIdentity: String
    let identity: String
    let loadsHighResolution: Bool
    let onResolve: (String) async -> Void
    let onDisable: () -> Void

    func body(content: Content) -> some View {
        Group {
            if isEnabled {
                content.task(id: loadIdentity) {
                    guard loadsHighResolution else { return }
                    await onResolve(identity)
                }
            } else {
                content
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { onDisable() }
        }
    }
}

private struct OptionalDeferredEmbeddedArtworkTask: ViewModifier {
    let songID: String?

    func body(content: Content) -> some View {
        if let songID {
            content.task(id: songID) {
                await AppServices.shared.metadataBackfill.loadDeferredEmbeddedArtworkForDisplay(songID: songID)
            }
        } else {
            content
        }
    }
}
