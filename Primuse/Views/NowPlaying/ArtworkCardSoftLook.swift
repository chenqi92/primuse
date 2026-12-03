import SwiftUI
import PrimuseKit

/// 柔光卡片封面的光晕按哪一首、哪个封面版本取。
struct ArtworkCardGlowSubject: Equatable, Sendable {
    let songID: String
    let coverRef: String?
    let sourceID: String?
    let filePath: String?
    let fileFormat: AudioFormat?
    let coverRevision: Int

    init?(song: Song?, coverRevision: Int) {
        guard let song else { return nil }
        songID = song.id
        coverRef = song.coverArtFileName
        sourceID = song.sourceID
        filePath = song.filePath
        fileFormat = song.fileFormat
        self.coverRevision = coverRevision
    }

    var cacheKey: String {
        ArtworkCardLookPolicy.glowCacheKey(songID: songID, coverReference: coverRef, coverRevision: coverRevision)
    }
}

/// 播放页常驻封面层(`LyricsArtworkFlight`)画柔光要的几样。nil 时照经典画。
struct ArtworkCardSoftFlight: Equatable {
    var subject: ArtworkCardGlowSubject?
    /// 浮动开关开着、在播放、页面醒着、没打开减弱动态效果;还要停在卡片位才真的浮动。
    var floatsWhenSettled: Bool
    var isLight: Bool
}

/// 取好的一张光晕和它的键(换歌时按键交叉淡入)。
struct ArtworkCardGlowImage: @unchecked Sendable {
    let key: String
    let image: CGImage
}

/// 光晕位图的来源:封面缩小一次、在主线程外画成 48 像素的模糊图(`ArtworkCardGlowRenderer`),
/// 按封面版本记在一个有上限的小缓存里。显示时只把这张小图放大铺开。
enum ArtworkCardGlowLoader {
    private static let cache = ArtworkCardRecentCache<CGImage>(capacity: ArtworkCardLookPolicy.glowCacheCapacity)
    private static let placeholderKey = "cardglow|placeholder"

    static func cached(_ subject: ArtworkCardGlowSubject) -> ArtworkCardGlowImage? {
        let key = subject.cacheKey
        return cache.value(forKey: key).map { ArtworkCardGlowImage(key: key, image: $0) }
    }

    /// 放一张已经画好的光晕进缓存(测试和取证用)。
    static func store(_ image: CGImage, for subject: ArtworkCardGlowSubject) {
        cache.insert(image, forKey: subject.cacheKey)
    }

    static var cachedCount: Int { cache.count }

    /// 取一张光晕:先看缓存,再拿内存里已经解好的播放页大封面,最后按 256 的封面档读(读不到时
    /// 去音乐源取,和顶部柔化那张一样)。封面怎么也取不到(占位图)时给一团深灰的柔光,像一片柔和的阴影。
    /// `sourceManager` 为 nil 时只读本机已有的封面(预热下一首用,不发请求)。
    static func load(_ subject: ArtworkCardGlowSubject, sourceManager: SourceManager?) async -> ArtworkCardGlowImage? {
        if let cached = cached(subject) { return cached }
        let key = subject.cacheKey
        let discriminator = String(subject.coverRevision)
        var cover = CachedArtworkView.memoryCachedSongArtwork(
            coverRef: subject.coverRef, songID: subject.songID, size: NowPlayingView.artworkRenderSize,
            sourceID: subject.sourceID, filePath: subject.filePath, fileFormat: subject.fileFormat,
            cacheDiscriminator: discriminator
        )
        if cover == nil, let sourceManager {
            cover = await CachedArtworkView.resolveImage(
                coverRef: subject.coverRef, songID: subject.songID, size: 256,
                sourceID: subject.sourceID, filePath: subject.filePath, fileFormat: subject.fileFormat,
                sourceManager: sourceManager, cacheDiscriminator: discriminator
            )
        } else if cover == nil {
            cover = await CachedArtworkView.resolveCachedImage(
                coverRef: subject.coverRef, songID: subject.songID, size: 256,
                sourceID: subject.sourceID, filePath: subject.filePath
            )
        }
        guard !Task.isCancelled else { return nil }
        let source = cover?.platformCGImage
        if source == nil, sourceManager == nil { return nil }
        let rendered: CGImage? = await Task.detached(priority: .utility) {
            if let source { return ArtworkCardGlowRenderer.render(from: source) }
            return placeholderGlow()
        }.value
        guard let rendered else { return nil }
        cache.insert(rendered, forKey: key)
        return ArtworkCardGlowImage(key: key, image: rendered)
    }

    private static func placeholderGlow() -> CGImage? {
        if let cached = cache.value(forKey: placeholderKey) { return cached }
        guard let image = ArtworkCardGlowRenderer.render(red: 0.12, green: 0.12, blue: 0.13) else { return nil }
        cache.insert(image, forKey: placeholderKey)
        return image
    }
}

/// 羽化蒙版的九宫格图,按圆角、羽化宽与像素比例记几张(同时在用的只有一两种卡片圆角)。
@MainActor
enum ArtworkCardFeatherMaskCache {
    private static let cache = ArtworkCardRecentCache<ArtworkCardFeatherMask.NineSlice>(capacity: 6)

    static func slice(cornerRadius: CGFloat, featherWidth: CGFloat, edgeAlpha: Double, scale: CGFloat) -> ArtworkCardFeatherMask.NineSlice? {
        let radius = (cornerRadius * 4).rounded() / 4
        let width = (featherWidth * 4).rounded() / 4
        let pixelScale = min(max(scale, 1), 3)
        let key = "\(radius)|\(width)|\(edgeAlpha)|\(pixelScale)"
        if let cached = cache.value(forKey: key) { return cached }
        guard let slice = ArtworkCardFeatherMask.makeImage(
            cornerRadius: radius, featherWidth: width, edgeAlpha: edgeAlpha, scale: pixelScale
        ) else { return nil }
        cache.insert(slice, forKey: key)
        return slice
    }
}

// MARK: - SwiftUI 零件

/// 垫在卡片底下的光晕:位图按卡片边长 `side` 的 `glowExtent` 倍铺开、往下挪一点。换歌时新旧两张交叉淡入。
/// 放在缩放(飞行)里面,跟着封面一起缩放,不逐帧模糊。
struct ArtworkCardGlowLayer: View, Equatable {
    let subject: ArtworkCardGlowSubject?
    let side: CGFloat

    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(\.colorScheme) private var colorScheme
    @State private var shown: ArtworkCardGlowImage?

    init(subject: ArtworkCardGlowSubject?, side: CGFloat) {
        self.subject = subject
        self.side = side
        // 播放页每次展开都可能重新挂载:缓存里有的直接用上,不再淡入一遍。
        _shown = State(initialValue: subject.flatMap(ArtworkCardGlowLoader.cached))
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.subject == rhs.subject && lhs.side == rhs.side
    }

    var body: some View {
        let spec = ArtworkCardSoftLookSpec.spec(isLight: colorScheme == .light)
        let extent = max(0, side * CGFloat(spec.glowExtent))
        ZStack {
            if let shown {
                Image(decorative: shown.image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: extent, height: extent)
                    .id(shown.key)
                    .transition(.opacity)
            }
        }
        // 外层飞行修饰关掉了动画,这里用自己的隐式动画淡入淡出。
        .animation(.easeInOut(duration: 0.35), value: shown?.key)
        .frame(width: extent, height: extent)
        .offset(y: side * CGFloat(spec.glowOffsetY))
        .opacity(spec.glowOpacity)
        .task(id: subject?.cacheKey) {
            guard let subject, shown?.key != subject.cacheKey else { return }
            // 换歌后新封面的光晕没好之前留着上一首的,好了再交叉淡入。
            guard let loaded = await ArtworkCardGlowLoader.load(subject, sourceManager: sourceManager),
                  !Task.isCancelled else { return }
            shown = loaded
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 一圈上亮下暗的微光描边,画在卡片边缘以内。
struct ArtworkCardRim: View {
    let cornerRadius: CGFloat
    /// 描边宽度,按这一层的坐标(飞行里是绘制尺寸,要除以当时的缩放)。
    let lineWidth: CGFloat
    let spec: ArtworkCardSoftLookSpec

    var body: some View {
        RoundedRectangle(cornerRadius: max(0, cornerRadius), style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [Self.color(spec.rimTop), Self.color(spec.rimBottom)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: max(0, lineWidth)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    static func color(_ stop: ArtworkCardSoftLookSpec.RimStop) -> Color {
        Color(white: stop.white).opacity(stop.opacity)
    }
}

/// 卡片边缘那一圈羽化。`emphasis` 为 0 时蒙版整块实色(和不羽化一样),飞向歌词小封面途中跟着收掉;
/// 只改透明度不改结构,收到 0 那一下不重建。
struct ArtworkCardFeather: ViewModifier {
    let emphasis: CGFloat
    /// 蒙版铺多大(卡片在这一层里的可见大小)。
    let size: CGSize
    /// 停在卡片位时的圆角和羽化宽,按这一层的坐标。
    let cornerRadius: CGFloat
    let featherWidth: CGFloat
    let edgeAlpha: Double

    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let slice = ArtworkCardFeatherMaskCache.slice(
            cornerRadius: cornerRadius, featherWidth: featherWidth, edgeAlpha: edgeAlpha, scale: displayScale
        )
        content.mask {
            ZStack {
                if let slice {
                    let cap = CGFloat(slice.capInset)
                    Image(decorative: slice.image, scale: CGFloat(slice.scale))
                        .resizable(capInsets: EdgeInsets(top: cap, leading: cap, bottom: cap, trailing: cap), resizingMode: .stretch)
                }
                Color.black.opacity(Double(1 - min(max(emphasis, 0), 1)))
            }
            .frame(width: size.width, height: size.height)
        }
    }
}

/// 封面极慢地上下浮动:进入浮动时接一段一直往返的隐式动画,停下时缓缓落回原位。
/// 只有这一层的位移在动,播放页的 body 不跟着每帧重算。
struct ArtworkCardFloat: ViewModifier {
    let isActive: Bool
    /// 往上抬多少(这一层的坐标)。
    let amplitude: CGFloat
    let period: Double

    @State private var isRaised = false

    func body(content: Content) -> some View {
        content
            .offset(y: isRaised ? -amplitude : 0)
            .animation(
                isActive
                    ? .easeInOut(duration: max(0.5, period / 2)).repeatForever(autoreverses: true)
                    : .easeOut(duration: 0.6),
                value: isRaised
            )
            .onAppear { isRaised = isActive }
            .onChange(of: isActive) { _, active in isRaised = active }
    }
}

/// 不飞行的卡片封面(设置页的实时预览、Mac 播放页)用的柔光:光晕、描边、羽化、浮动都挂在封面上;
/// 经典样式时只画 `classicShadow`(传 nil 就什么都不加,由调用方照旧画自己的阴影)。
struct ArtworkCardStaticLook: ViewModifier {
    let subject: ArtworkCardGlowSubject?
    let side: CGFloat
    let cornerRadius: CGFloat
    var classicShadow: LyricsArtworkShadow?
    /// 这张封面适合画柔光(音乐、播客的方形封面;MV、书封传 false)。
    var isEligible = true
    /// 此刻在播放、页面露着、在前台。
    var isAwake = false

    @AppStorage(NowPlayingArtworkCardLook.storageKey)
    private var lookRawValue = NowPlayingArtworkCardLook.defaultValue.rawValue
    @AppStorage(NowPlayingArtworkCardLook.floatsStorageKey)
    private var floatsEnabled = NowPlayingArtworkCardLook.floatsByDefault
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let look = NowPlayingArtworkCardLook(storedValue: lookRawValue)
        let emphasis = ArtworkCardLookPolicy.emphasis(look: look, isCardSlot: isEligible, fillsSlot: false, isMusicVideo: false)
        if emphasis > 0 {
            let spec = ArtworkCardSoftLookSpec.spec(isLight: colorScheme == .light)
            content
                .modifier(ArtworkCardFeather(
                    emphasis: 1,
                    size: CGSize(width: side, height: side),
                    cornerRadius: cornerRadius,
                    featherWidth: side * CGFloat(spec.featherWidthFraction),
                    edgeAlpha: spec.featherEdgeAlpha
                ))
                .overlay {
                    ArtworkCardRim(cornerRadius: cornerRadius, lineWidth: CGFloat(spec.rimWidth), spec: spec)
                        .frame(width: side, height: side)
                }
                .modifier(ArtworkCardFloat(
                    isActive: ArtworkCardLookPolicy.floats(
                        look: look, floatsEnabled: floatsEnabled, emphasis: emphasis,
                        isPlaying: isAwake, isSurfaceAwake: isAwake, reduceMotion: reduceMotion
                    ),
                    amplitude: CGFloat(spec.floatAmplitude),
                    period: spec.floatPeriod
                ))
                .background {
                    ArtworkCardGlowLayer(subject: subject, side: side).equatable()
                }
        } else if let classicShadow {
            content.shadow(color: classicShadow.color.opacity(classicShadow.opacity), radius: classicShadow.radius, y: classicShadow.y)
        } else {
            content
        }
    }
}
