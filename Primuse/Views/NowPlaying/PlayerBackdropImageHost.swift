import SwiftUI
import PrimuseKit

extension EnvironmentValues {
    @Entry var playerBackdropMode: PlayerBackdropMode? = nil
}

/// 原生播放页背景上的那张图（封面模糊 / 专辑封底 / 自选图片），叠在封面取色的色场之上。
/// 选的是封面取色、或者图还没准备好时什么也不画，色场照旧露出来。
///
/// 只放在原生播放页：全屏效果打开时整页换成全屏舞台，背景图不参与。
struct PlayerBackdropImageHost: View {
    let song: Song?
    let isLight: Bool
    let strength: Double
    let usesIncreasedContrast: Bool
    /// 播放页是当前正在看的那一面（定时轮播只在这时走）。
    let isSurfaceVisible: Bool
    /// 入场动画结束前不开始读盘解码。
    let allowsLoading: Bool
    /// 暂停时不推进背景图定时轮播，避免无播放时周期性解码大图与交叉淡入。
    var isPlaying: Bool = true

    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(\.displayScale) private var displayScale
    @State private var store = PlayerBackdropSettingsStore.shared
    @State private var resolver = PlayerBackdropResolver.shared
    /// 挂载时手里已经有的那张。播放页每次展开都是重新挂载，这张再淡入一遍，整个入场
    /// 露的都是底下的浅色底；之后换上的图照常淡入。
    @State private var frameIDOnAppear = PlayerBackdropResolver.shared.displayedFrameID

    private struct TimerKey: Equatable {
        let isActive: Bool
        let interval: Int
        /// 换上新图就从头计时：上一张取得慢时，新图照样停够一个间隔。
        let frameID: String?
    }

    @Environment(\.playerBackdropMode) private var backdropMode

    var body: some View {
        let settings = store.settings(for: backdropMode)
        let source = settings.effectiveSource(hasCustomImages: store.hasCustomImages)

        GeometryReader { geometry in
            let longSide = Double(max(geometry.size.width, geometry.size.height) * displayScale)
            let request = PlayerBackdropResolver.Request(
                source: source,
                rotation: settings.rotation,
                step: resolver.rotation.step,
                song: song,
                customImageIDs: store.customImageIDs,
                maxPixel: PlayerBackdropPixelPolicy.storagePixel(forDisplayLongSide: longSide),
                allowsLoading: allowsLoading
            )
            imageLayer(size: geometry.size, source: source)
                .onChange(of: request, initial: true) { _, request in
                    resolver.update(request, sourceManager: sourceManager, sourcesStore: sourcesStore)
                }
        }
        .onChange(of: song?.id, initial: true) { _, songID in
            resolver.observeSong(songID, rotation: settings.rotation)
        }
        .onChange(of: resolver.frame?.id) {
            // 轮播转回挂载时那张也要淡入，不能直接盖在上一张上。
            frameIDOnAppear = nil
        }
        .task(id: TimerKey(
            isActive: isSurfaceVisible && isPlaying && settings.rotation == .timed && source.supportsRotation,
            interval: settings.intervalSeconds,
            frameID: resolver.frame?.id
        )) {
            guard isSurfaceVisible, isPlaying, settings.rotation == .timed, source.supportsRotation else { return }
            let interval = max(PlayerBackdropSettings.intervalChoices.first ?? 15, settings.intervalSeconds)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                resolver.advanceTimer(rotation: .timed)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 外层 ZStack 一直在（没有图时是空的），挂在它上面的 onChange 才始终有效。
    private func imageLayer(size: CGSize, source: PlayerBackdropSource) -> some View {
        ZStack {
            if let frame = resolver.frame, frame.source == source {
                // 上一张连同它自己的保护渐变垫在下面；新图也带着自己的渐变整层溶解进来
                // （`PlayerBackdropTransitionPolicy`），渐变不会在一帧里跳到新图的深浅。
                if let previous = resolver.previousFrame, previous.source == source {
                    backdropLayer(previous.image, luminance: previous.luminance, size: size)
                }
                let layer = backdropLayer(frame.image, luminance: frame.luminance, size: size).id(frame.id)
                if frame.id == frameIDOnAppear {
                    layer
                } else {
                    layer.modifier(PlayerBackdropDissolveIn())
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func backdropLayer(_ image: CGImage, luminance: Double?, size: CGSize) -> some View {
        ZStack {
            backdropImage(image, size: size)
            scrim(imageLuminance: luminance)
        }
    }

    private func backdropImage(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.medium)
            .aspectRatio(contentMode: .fill)
            .frame(width: size.width, height: size.height)
            .clipped()
    }

    private func scrim(imageLuminance: Double?) -> some View {
        let value = PlayerBackdropScrimPolicy.scrim(
            isLight: isLight,
            strength: strength,
            usesIncreasedContrast: usesIncreasedContrast,
            imageLuminance: imageLuminance
        )
        let base: Color = isLight ? .white : .black
        return LinearGradient(
            stops: [
                .init(color: base.opacity(value.topOpacity), location: 0),
                .init(color: base.opacity(value.middleOpacity), location: 0.5),
                .init(color: base.opacity(value.bottomOpacity), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// 背景图换图时整层（图加它自己的保护渐变）溶解进来，盖在上一张上。
private struct PlayerBackdropDissolveIn: ViewModifier {
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: PlayerBackdropTransitionPolicy.dissolveSeconds)) { shown = true }
            }
    }
}

/// 铺满封面（「封面样式」选了铺满）下面那一截：封面下沿接着往下延伸的模糊镜像，盖住封面取色
/// 色场的下半。色场下半是封面里另挑的第二种颜色再压暗，跟封面下沿往往不是一个色，渐隐处像接了
/// 一块别的底（暖色封面常常压成一片棕）；换成封面自己的像素，渐隐就是封面慢慢化开。
/// 遮罩和背景图共用一套规则，跟着「背景浓淡」走。
///
/// 铺满封面下沿那一截渐隐的蒙版：smoothstep 取五个点，起止两头都是平的。电台铺满的台标与设置里的预览用它；
/// 播放页的音乐、播客封面在 `LyricsArtworkFlight` 里按同样的点画（那边还要随飞行收到 0）。
/// 手机横屏铺满的台标往尾侧（右栏那一边）渐隐，比例跟音乐横屏一样。
struct FullBleedArtworkFadeMask: View {
    var fadesTowardTrailing = false
    var fraction: CGFloat = FullBleedArtworkExtension.fadeFraction

    var body: some View {
        let fade = min(max(fraction, 0), 1)
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 1 - fade),
                .init(color: .black.opacity(0.844), location: 1 - fade * 0.75),
                .init(color: .black.opacity(0.5), location: 1 - fade * 0.5),
                .init(color: .black.opacity(0.156), location: 1 - fade * 0.25),
                .init(color: .clear, location: 1),
            ],
            startPoint: fadesTowardTrailing ? .leading : .top,
            endPoint: fadesTowardTrailing ? .trailing : .bottom
        )
    }
}

/// 铺满封面（台标）顶上那一截：状态栏和下拉把手压在封面上，垫一道背景色的淡底让时间看得清。
/// 音乐、播客、电台的播放页与设置里的预览共用这一份，一个样子。宽度跟父视图，高度是 `bandHeight`。
///
/// 把手照旧常驻（下拉收起要看得出来），但不再是一根亮白的条：压到和状态栏图标差不多的分量，
/// 浅色封面上靠一层很淡的影子分开，像系统面板顶上的把手一样是界面的一部分，不像贴在照片上（#338）。
/// 宽度和版面里那根一样，切到歌词时两根交叉淡变，看不出换了一根。
struct FullBleedTopChrome: View {
    let topSafeArea: CGFloat
    let appearance: NowPlayingAppearance
    /// 底下垫着模糊的封面(`FullBleedArtworkTopSoftening`):时间已经看得清,淡底减轻,不再压出一道灰。
    var softened = false
    /// 播放页上传进来:往下拉着收起时淡底跟着渐隐,把手留着。设置里的预览不传。
    var pullMotion: NowPlayingSurfaceMotion? = nil
    /// 把手离这一条正中横着挪多少(屏幕坐标,右为正):iPhone Duo 上封面伸进了竖栏那一条,
    /// 把手要对着版面那一列的正中，和版面里那根重合。
    var grabberOffset: CGFloat = 0

    static func bandHeight(topSafeArea: CGFloat) -> CGFloat { topSafeArea + 44 }

    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(
                colors: [appearance.backgroundBase.opacity(softened ? 0.24 : 0.42), appearance.backgroundBase.opacity(0)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: Self.bandHeight(topSafeArea: topSafeArea))
            .modifier(NowPlayingPullFade(motion: pullMotion))

            Capsule()
                .fill(appearance.primary.opacity(appearance.isLight ? 0.3 : 0.36))
                .frame(width: 48, height: 5)
                .shadow(color: .black.opacity(appearance.isLight ? 0 : 0.16), radius: 1.5)
                .playerGrabberVisibility()
                .padding(.top, topSafeArea + 6)
                .offset(x: grabberOffset)
        }
        .frame(height: Self.bandHeight(topSafeArea: topSafeArea), alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 播放页铺满封面顶上那一截：柔化（设置里开着时）、淡底和把手，摆在封面 `artworkRect` 的顶端。
/// 只在铺满时挂上，那个开关也只在这时被观察，不让整个播放页跟着它重算。
struct FullBleedArtworkTop: View {
    let song: Song?
    let coverRevision: Int
    let artworkRect: CGRect
    let topSafeArea: CGFloat
    let appearance: NowPlayingAppearance
    let allowsLoading: Bool
    /// 往下拉着收起时柔化与淡底渐隐(`NowPlayingPullFade`)。
    var pullMotion: NowPlayingSurfaceMotion? = nil
    /// 见 `FullBleedTopChrome.grabberOffset`。
    var grabberOffset: CGFloat = 0

    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var softens = PlayerAppearancePreferences.fullBleedTopSofteningByDefault

    var body: some View {
        let band = FullBleedTopChrome.bandHeight(topSafeArea: topSafeArea)
        ZStack {
            if softens {
                FullBleedArtworkTopSoftening(
                    song: song,
                    coverRevision: coverRevision,
                    artworkRect: artworkRect,
                    height: FullBleedArtworkTopSoftening.height(topSafeArea: topSafeArea),
                    allowsLoading: allowsLoading
                )
                .modifier(NowPlayingPullFade(motion: pullMotion))
            }
            FullBleedTopChrome(
                topSafeArea: topSafeArea,
                appearance: appearance,
                softened: softens,
                pullMotion: pullMotion,
                grabberOffset: grabberOffset
            )
                .frame(width: artworkRect.width)
                .position(x: artworkRect.midX, y: artworkRect.minY + band / 2)
        }
    }
}

/// iPhone Duo 上铺满的封面(台标)画进了系统竖栏那一条，竖排的状态栏和前置摄像头那一块(遮挡区)压在封面上：
/// 和顶上 `FullBleedTopChrome` 那道一样垫背景色的淡底，让时间、电量看得清。从屏幕边往里、从贴着的上沿
/// (外屏横握另一个方向是下沿)往另一头渐隐，没有一刀切的边。只画和封面相交的那几块的外接框；
/// 没有遮挡区(普通 iPhone、Xcode 27.0 构建)时什么也不画。
struct FullBleedOcclusionScrim: View {
    /// 遮挡区，和 `artworkRect` 同一套坐标(这一层自己的坐标，左上角是原点)。
    let regions: [OcclusionAvoidancePolicy.Region]
    let artworkRect: CGRect
    let containerSize: CGSize
    let appearance: NowPlayingAppearance
    var pullMotion: NowPlayingSurfaceMotion? = nil

    /// 从遮挡区边上往封面里渐隐出去多远。
    static let feather: CGFloat = 44
    static let opacity: Double = 0.45

    /// 和封面相交的遮挡区的外接框(裁在封面里)。
    static func coveredBox(regions: [OcclusionAvoidancePolicy.Region], artworkRect: CGRect) -> CGRect? {
        var box: CGRect?
        for region in regions where region.width > 0 && region.height > 0 {
            let rect = CGRect(x: region.minX, y: region.minY, width: region.width, height: region.height)
                .intersection(artworkRect)
            guard !rect.isNull, rect.width > 0, rect.height > 0 else { continue }
            box = box.map { $0.union(rect) } ?? rect
        }
        return box
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let box = Self.coveredBox(regions: regions, artworkRect: artworkRect) {
                // 贴着哪条屏幕边就从哪边起渐隐(竖栏在左 / 在右，状态栏在顶上 / 在底下)。
                let fromRight = box.maxX >= containerSize.width - 1
                    || (box.minX > 1 && box.midX > containerSize.width / 2)
                let fromBottom = box.minY > 1 && box.maxY >= containerSize.height - 1
                let width = box.width + Self.feather
                let height = box.height + Self.feather
                let base = appearance.backgroundBase
                Rectangle()
                    .fill(Self.gradient(
                        base: base,
                        solid: box.width / width,
                        start: fromRight ? .trailing : .leading,
                        end: fromRight ? .leading : .trailing
                    ))
                    .mask {
                        Self.gradient(
                            base: .black,
                            solid: box.height / height,
                            start: fromBottom ? .bottom : .top,
                            end: fromBottom ? .top : .bottom,
                            peak: 1
                        )
                    }
                    .frame(width: width, height: height)
                    .position(
                        x: fromRight ? box.maxX - width / 2 : box.minX + width / 2,
                        y: fromBottom ? box.maxY - height / 2 : box.minY + height / 2
                    )
                    .modifier(NowPlayingPullFade(motion: pullMotion))
            }
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// `solid` 那一截实色，往后按 smoothstep 取的几个点渐隐到 0。
    private static func gradient(
        base: Color,
        solid: CGFloat,
        start: UnitPoint,
        end: UnitPoint,
        peak: Double = opacity
    ) -> LinearGradient {
        let solid = min(max(solid, 0), 1)
        let fade = 1 - solid
        return LinearGradient(
            stops: [
                .init(color: base.opacity(peak), location: 0),
                .init(color: base.opacity(peak), location: solid),
                .init(color: base.opacity(peak * 0.844), location: solid + fade * 0.25),
                .init(color: base.opacity(peak * 0.5), location: solid + fade * 0.5),
                .init(color: base.opacity(peak * 0.156), location: solid + fade * 0.75),
                .init(color: base.opacity(0), location: 1),
            ],
            startPoint: start,
            endPoint: end
        )
    }
}

/// 往下拉着收起播放页时按下拉距离渐隐:背后的 App 露出来以后，顶上的柔化与淡底不再挂在卡片顶上。
/// 拉过 `fadeDistance` 就完全退掉，拉回去随回弹淡回来。下拉距离只在这个修饰符里读，每帧只刷新这一层。
struct NowPlayingPullFade: ViewModifier {
    let motion: NowPlayingSurfaceMotion?

    static let fadeDistance: CGFloat = 140

    static func opacity(pullDistance: CGFloat) -> Double {
        let t = min(max(pullDistance / fadeDistance, 0), 1)
        return Double(1 - t * t * (3 - 2 * t))
    }

    func body(content: Content) -> some View {
        content.opacity(motion.map { Self.opacity(pullDistance: $0.pullDistance) } ?? 1)
    }
}

/// 铺满封面顶上那一截的柔化（「播放页样式与按钮」里可关，#338）：状态栏和把手底下换成同一张封面的
/// 模糊版，往下渐渐露出清楚的封面，像底部渐隐进背景那样，顶上也不再是一刀切的照片边。模糊图在后台
/// 做好一次放进背景图缓存，播放页上只是一张静态图加一道渐变遮罩，不做实时模糊。
///
/// 摆在 `artworkRect` 顶上、和封面同宽，高度 `height`；图按封面同样的边长居中裁切，和下面的封面对齐。
struct FullBleedArtworkTopSoftening: View {
    let song: Song?
    let coverRevision: Int
    let artworkRect: CGRect
    let height: CGFloat
    /// 入场动画结束前不开始取图；内存里已经有的照样立刻用。
    let allowsLoading: Bool

    @Environment(SourceManager.self) private var sourceManager
    @State private var shown: FullBleedTopSofteningImage?

    init(song: Song?, coverRevision: Int, artworkRect: CGRect, height: CGFloat, allowsLoading: Bool) {
        self.song = song
        self.coverRevision = coverRevision
        self.artworkRect = artworkRect
        self.height = height
        self.allowsLoading = allowsLoading
        _shown = State(initialValue: song.flatMap {
            FullBleedTopSofteningImage.cached(song: $0, coverRevision: coverRevision)
        })
    }

    /// 顶上实打实模糊那一截占的比例，再往下渐隐到 `height` 处变回清楚的封面。
    static let solidFraction: CGFloat = 0.42

    private struct LoadKey: Equatable {
        let cacheKey: String?
        let allowsLoading: Bool
    }

    var body: some View {
        let cacheKey = song.map { FullBleedTopSofteningImage.cacheKey(song: $0, coverRevision: coverRevision) }
        let visibleHeight = max(1, min(height, artworkRect.height))
        ZStack {
            if let shown {
                let side = max(artworkRect.width, artworkRect.height)
                Image(decorative: shown.image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipped()
                    .frame(width: artworkRect.width, height: artworkRect.height)
                    .clipped()
                    .frame(width: artworkRect.width, height: visibleHeight, alignment: .top)
                    .clipped()
                    .mask { Self.mask }
                    .id(shown.key)
                    .transition(.opacity)
            }
        }
        .frame(width: artworkRect.width, height: visibleHeight)
        .position(x: artworkRect.midX, y: artworkRect.minY + visibleHeight / 2)
        .task(id: LoadKey(cacheKey: cacheKey, allowsLoading: allowsLoading)) {
            guard let song, let cacheKey, shown?.key != cacheKey else { return }
            if let cached = FullBleedTopSofteningImage.cached(song: song, coverRevision: coverRevision) {
                withAnimation(Self.crossfade) { shown = cached }
                return
            }
            // 换歌后新封面没好之前留着上一首的，好了再交叉淡入。
            guard allowsLoading else { return }
            let loaded = await FullBleedTopSofteningImage.load(
                song: song,
                coverRevision: coverRevision,
                sourceManager: sourceManager
            )
            guard !Task.isCancelled else { return }
            withAnimation(Self.crossfade) { shown = loaded }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static let crossfade = Animation.easeInOut(duration: 0.35)

    /// 上面一截实色，往下按 smoothstep 取的五个点渐隐，看不出从哪一行开始变清楚。
    static var mask: LinearGradient {
        let solid = solidFraction
        let fade = 1 - solid
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: solid),
                .init(color: .black.opacity(0.844), location: solid + fade * 0.25),
                .init(color: .black.opacity(0.5), location: solid + fade * 0.5),
                .init(color: .black.opacity(0.156), location: solid + fade * 0.75),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 柔化那一截从封面顶端往下多高：状态栏、把手，再往下留一段渐隐。
    static func height(topSafeArea: CGFloat) -> CGFloat { topSafeArea + 72 }
}

/// 顶部柔化用的模糊封面，和铺满延伸底图共用背景图的内存缓存。
struct FullBleedTopSofteningImage: Sendable {
    let key: String
    let image: CGImage

    static func cacheKey(song: Song, coverRevision: Int) -> String {
        "fullbleedtop|\(song.id)|\(song.coverArtFileName ?? "")|\(coverRevision)"
    }

    static func cached(song: Song, coverRevision: Int) -> FullBleedTopSofteningImage? {
        let key = cacheKey(song: song, coverRevision: coverRevision)
        guard let image = PlayerBackdropMemoryCache.shared.image(forKey: key) else { return nil }
        return FullBleedTopSofteningImage(key: key, image: image)
    }

    /// 取封面小图、在后台模糊一次，结果放进背景图的内存缓存。
    static func load(
        song: Song,
        coverRevision: Int,
        sourceManager: SourceManager
    ) async -> FullBleedTopSofteningImage? {
        if let cached = cached(song: song, coverRevision: coverRevision) { return cached }
        let key = cacheKey(song: song, coverRevision: coverRevision)
        let cover = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: 256,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            sourceManager: sourceManager,
            cacheDiscriminator: String(coverRevision)
        )
        guard !Task.isCancelled, let image = cover?.platformCGImage else { return nil }
        let softened = await Task.detached(priority: .userInitiated) {
            PlayerBackdropImaging.fullBleedTopSoftening(from: image)
        }.value
        guard let softened else { return nil }
        PlayerBackdropMemoryCache.shared.insert(softened, forKey: key)
        return FullBleedTopSofteningImage(key: key, image: softened)
    }
}

/// 只在背景选的是封面取色时铺：流动色彩、声音律动和背景图是用户特意选的，封面下面照旧露出它们。
/// 竖屏的铺满封面往下延伸；手机横屏的铺满封面在左、歌名和控件在右，往右延伸。
struct FullBleedArtworkExtension: View {
    /// 往封面哪一边延伸。
    enum Edge: Sendable {
        /// 竖屏：封面下沿往下铺到屏幕底。
        case bottom
        /// 手机横屏：封面右沿往右铺到屏幕边。
        case trailing
    }

    /// 封面下沿渐隐那一截占封面高度的比例，播放页的铺满封面位用同一个值。
    nonisolated static let fadeFraction: CGFloat = 0.3

    let song: Song?
    let coverRevision: Int
    /// 铺满封面在这一层坐标里的位置。
    let artworkRect: CGRect
    let pageSize: CGSize
    let isLight: Bool
    let strength: Double
    let usesIncreasedContrast: Bool
    /// 入场动画结束前不开始取图；内存里已经有的照样立刻用。
    let allowsLoading: Bool
    let edge: Edge
    /// 封面靠这一边渐隐那一截占封面高度（往右延伸时是宽度）的比例，和封面位的渐隐一致。
    let fadeFraction: CGFloat

    @AppStorage(PlayerAppearancePreferences.fullBleedMiddleSofteningKey)
    private var softens = PlayerAppearancePreferences.fullBleedMiddleSofteningByDefault

    @Environment(SourceManager.self) private var sourceManager
    @State private var shown: FullBleedArtworkExtensionImages?

    init(
        song: Song?,
        coverRevision: Int,
        artworkRect: CGRect,
        pageSize: CGSize,
        isLight: Bool,
        strength: Double,
        usesIncreasedContrast: Bool,
        allowsLoading: Bool,
        edge: Edge = .bottom,
        fadeFraction: CGFloat = FullBleedArtworkExtension.fadeFraction
    ) {
        self.song = song
        self.coverRevision = coverRevision
        self.artworkRect = artworkRect
        self.pageSize = pageSize
        self.isLight = isLight
        self.strength = strength
        self.usesIncreasedContrast = usesIncreasedContrast
        self.allowsLoading = allowsLoading
        self.edge = edge
        self.fadeFraction = fadeFraction
        // 播放页每次展开都重新挂载：备好的那张直接用上，不再淡入一遍。
        _shown = State(initialValue: song.flatMap {
            FullBleedArtworkExtensionImages.cached(song: $0, coverRevision: coverRevision, edge: edge, aspectRatio: Self.aspectRatio(artworkRect), fraction: fadeFraction)
        })
    }

    private static func aspectRatio(_ rect: CGRect) -> CGFloat {
        guard rect.height > 0 else { return 1 }
        return (rect.width / rect.height * 100).rounded() / 100
    }

    private struct LoadKey: Equatable {
        let cacheKey: String?
        let allowsLoading: Bool
    }

    var body: some View {
        let cacheKey = song.map {
            FullBleedArtworkExtensionImages.cacheKey(song: $0, coverRevision: coverRevision, edge: edge, aspectRatio: Self.aspectRatio(artworkRect), fraction: fadeFraction)
        }
        ZStack {
            if softens, let shown, shown.aspectRatio == Self.aspectRatio(artworkRect), shown.edge == edge {
                extensionLayer(shown)
                    .id(shown.key)
                    .transition(.opacity)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height)
        .task(id: LoadKey(cacheKey: cacheKey, allowsLoading: allowsLoading && softens)) {
            guard softens, let song, let cacheKey, shown?.key != cacheKey else { return }
            if let cached = FullBleedArtworkExtensionImages.cached(song: song, coverRevision: coverRevision, edge: edge, aspectRatio: Self.aspectRatio(artworkRect), fraction: fadeFraction) {
                withAnimation(Self.crossfade) { shown = cached }
                return
            }
            // 换歌后新封面没好之前留着上一首的，好了再交叉淡入；取不到封面就退回色场。
            guard allowsLoading else { return }
            let loaded = await FullBleedArtworkExtensionImages.load(
                song: song,
                coverRevision: coverRevision,
                sourceManager: sourceManager,
                edge: edge,
                fraction: fadeFraction,
                aspectRatio: Self.aspectRatio(artworkRect)
            )
            guard !Task.isCancelled else { return }
            withAnimation(Self.crossfade) { shown = loaded }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static let crossfade = Animation.easeInOut(duration: 0.35)

    @ViewBuilder
    private func extensionLayer(_ images: FullBleedArtworkExtensionImages) -> some View {
        switch edge {
        case .bottom: bottomLayer(images)
        case .trailing: trailingLayer(images)
        }
    }

    private func bottomLayer(_ images: FullBleedArtworkExtensionImages) -> some View {
        // 封面可能比这一页宽(iPhone Duo 分栏时左栏的封面伸过左栏外面那条竖栏):左右按两者合起来的范围铺。
        let minX = min(artworkRect.minX, 0)
        let maxX = max(artworkRect.maxX, pageSize.width)
        let width = maxX - minX
        let fadeHeight = max(1, artworkRect.height * fadeFraction)
        // 往屏幕底外多铺一截，版面比窗口略矮时底边也不露缝。
        let lowerHeight = max(1, pageSize.height - artworkRect.maxY + 40)
        let total = fadeHeight + lowerHeight
        return VStack(spacing: 0) {
            Image(decorative: images.upper, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: width, height: fadeHeight)
            Image(decorative: images.lower, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: width, height: lowerHeight)
        }
        .overlay {
            scrim(
                seam: fadeHeight / total,
                settle: min(1, fadeHeight * 1.6 / total),
                along: .vertical,
                imageLuminance: images.luminance
            )
        }
        .mask { overlapFade(fraction: fadeHeight / total, along: .vertical) }
        .frame(width: width, height: total)
        .position(x: (minX + maxX) / 2, y: artworkRect.maxY - fadeHeight + total / 2)
    }

    /// 横屏：左半垫在封面渐隐那段底下，右半一直铺到屏幕边（多铺一截，版面比窗口略窄时也不露缝）。上下铺满整页。
    private func trailingLayer(_ images: FullBleedArtworkExtensionImages) -> some View {
        let height = max(artworkRect.height, pageSize.height)
        let fadeWidth = max(1, artworkRect.width * fadeFraction)
        let farWidth = max(1, pageSize.width - artworkRect.maxX + 40)
        let total = fadeWidth + farWidth
        return HStack(spacing: 0) {
            Image(decorative: images.upper, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: fadeWidth, height: height)
            Image(decorative: images.lower, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: farWidth, height: height)
        }
        .overlay {
            scrim(
                seam: fadeWidth / total,
                settle: min(1, fadeWidth * 1.6 / total),
                along: .horizontal,
                imageLuminance: images.luminance
            )
        }
        .mask { overlapFade(fraction: fadeWidth / total, along: .horizontal) }
        .frame(width: total, height: height)
        .position(x: artworkRect.maxX - fadeWidth + total / 2, y: pageSize.height / 2)
    }

    /// 飞行封面缩走后，延伸底图的起点仍要渐入，不能露出原来由封面遮住的硬边。
    private func overlapFade(fraction: CGFloat, along axis: Axis) -> some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black.opacity(0.156), location: fraction * 0.25),
                .init(color: .black.opacity(0.5), location: fraction * 0.5),
                .init(color: .black.opacity(0.844), location: fraction * 0.75),
                .init(color: .black, location: fraction),
                .init(color: .black, location: 1),
            ],
            startPoint: axis == .vertical ? .top : .leading,
            endPoint: axis == .vertical ? .bottom : .trailing
        )
    }

    /// 渐隐那段从无到有，封面下沿处到背景图遮罩的中段，再往下一点到底部那一档：
    /// 歌名、进度条和按钮压在上面和压在模糊封面背景上一样看得清。
    private func scrim(seam: CGFloat, settle: CGFloat, along axis: Axis, imageLuminance: Double?) -> some View {
        let value = PlayerBackdropScrimPolicy.scrim(
            isLight: isLight,
            strength: strength,
            usesIncreasedContrast: usesIncreasedContrast,
            imageLuminance: imageLuminance
        )
        let base: Color = isLight ? .white : .black
        let opacityScale = usesIncreasedContrast ? 1.0 : 0.35
        return LinearGradient(
            stops: [
                .init(color: base.opacity(0), location: 0),
                .init(color: base.opacity(value.middleOpacity * opacityScale), location: seam),
                .init(color: base.opacity(value.bottomOpacity * opacityScale), location: max(seam, settle)),
                .init(color: base.opacity(value.bottomOpacity * opacityScale), location: 1),
            ],
            startPoint: axis == .vertical ? .top : .leading,
            endPoint: axis == .vertical ? .bottom : .trailing
        )
    }
}

/// 铺满封面延伸底图（`PlayerBackdropImaging.fullBleedExtension`）切成的上下两半。
struct FullBleedArtworkExtensionImages: Sendable {
    let key: String
    let aspectRatio: CGFloat
    let edge: FullBleedArtworkExtension.Edge
    /// 垫在封面渐隐那段底下的半张（竖屏是上半，横屏是左半）。
    let upper: CGImage
    /// 往外铺到屏幕边的半张。
    let lower: CGImage
    let luminance: Double?

    private init?(key: String, combined: CGImage, luminance: Double?, edge: FullBleedArtworkExtension.Edge, aspectRatio: CGFloat) {
        self.aspectRatio = aspectRatio
        self.edge = edge
        let near: CGRect
        let far: CGRect
        switch edge {
        case .bottom:
            let half = combined.height / 2
            guard half > 0 else { return nil }
            near = CGRect(x: 0, y: 0, width: combined.width, height: half)
            far = CGRect(x: 0, y: half, width: combined.width, height: combined.height - half)
        case .trailing:
            let half = combined.width / 2
            guard half > 0 else { return nil }
            near = CGRect(x: 0, y: 0, width: half, height: combined.height)
            far = CGRect(x: half, y: 0, width: combined.width - half, height: combined.height)
        }
        guard let upper = combined.cropping(to: near), let lower = combined.cropping(to: far) else { return nil }
        self.key = key
        self.upper = upper
        self.lower = lower
        self.luminance = luminance
    }

    static func cacheKey(song: Song, coverRevision: Int, edge: FullBleedArtworkExtension.Edge = .bottom, aspectRatio: CGFloat = 1, fraction: CGFloat = FullBleedArtworkExtension.fadeFraction) -> String {
        let prefix = edge == .bottom ? "fullbleed" : "fullbleed-trailing"
        return "\(prefix)-v2|\(song.id)|\(song.coverArtFileName ?? "")|\(coverRevision)|\(aspectRatio)|\(fraction)"
    }

    static func cached(
        song: Song,
        coverRevision: Int,
        edge: FullBleedArtworkExtension.Edge = .bottom,
        aspectRatio: CGFloat = 1,
        fraction: CGFloat = FullBleedArtworkExtension.fadeFraction
    ) -> FullBleedArtworkExtensionImages? {
        let key = cacheKey(song: song, coverRevision: coverRevision, edge: edge, aspectRatio: aspectRatio, fraction: fraction)
        guard let entry = PlayerBackdropMemoryCache.shared.entry(forKey: key) else { return nil }
        return FullBleedArtworkExtensionImages(key: key, combined: entry.image, luminance: entry.luminance, edge: edge, aspectRatio: aspectRatio)
    }

    /// 取封面小图、在后台做一次模糊，结果放进背景图的内存缓存。
    static func load(
        song: Song,
        coverRevision: Int,
        sourceManager: SourceManager,
        edge: FullBleedArtworkExtension.Edge = .bottom,
        fraction: CGFloat = FullBleedArtworkExtension.fadeFraction,
        aspectRatio: CGFloat = 1
    ) async -> FullBleedArtworkExtensionImages? {
        if let cached = cached(song: song, coverRevision: coverRevision, edge: edge, aspectRatio: aspectRatio, fraction: fraction) { return cached }
        let key = cacheKey(song: song, coverRevision: coverRevision, edge: edge, aspectRatio: aspectRatio, fraction: fraction)
        let cover = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: 256,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            sourceManager: sourceManager,
            cacheDiscriminator: String(coverRevision)
        )
        guard !Task.isCancelled, let image = cover?.platformCGImage else { return nil }
        let resolved: (CGImage, Double)? = await Task.detached(priority: .userInitiated) {
            let combined: CGImage?
            switch edge {
            case .bottom: combined = PlayerBackdropImaging.fullBleedExtension(from: image, fraction: fraction, aspectRatio: aspectRatio)
            case .trailing: combined = PlayerBackdropImaging.fullBleedTrailingExtension(from: image, fraction: fraction, aspectRatio: aspectRatio)
            }
            guard let combined else { return nil }
            let luminance = PlayerBackdropImaging.estimatedLuminance(of: combined)
            return (combined, luminance)
        }.value
        guard let (combined, luminance) = resolved else { return nil }
        PlayerBackdropMemoryCache.shared.insert(combined, luminance: luminance, forKey: key)
        return FullBleedArtworkExtensionImages(key: key, combined: combined, luminance: luminance, edge: edge, aspectRatio: aspectRatio)
    }
}

#if os(iOS)
/// 播放页没打开时先把背景图备好。播放页是点迷你条才挂载的，宿主要等入场动画结束才开始读图，
/// 第一次展开（以及换歌后再展开）整个入场露的都是底下的色场。这里按宿主会算出的同一份请求
/// 提前准备，展开时拿到的就是现成的那张。
///
/// 专辑封底要列音乐源目录、下载原图，只用已经在内存里的，不为它发请求。
struct PlayerBackdropPrewarmer: View {
    var isActive = true
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlayerAppearancePreferences.fullBleedMiddleSofteningKey)
    private var middleSoftening = PlayerAppearancePreferences.fullBleedMiddleSofteningByDefault
    @State private var store = PlayerBackdropSettingsStore.shared
    @State private var resolver = PlayerBackdropResolver.shared
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(PlayerAppearancePreferences.podcastArtworkStyleKey)
    private var podcastArtworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var fullBleedTopSoftening = PlayerAppearancePreferences.fullBleedTopSofteningByDefault
    @AppStorage(NowPlayingArtworkCardLook.storageKey)
    private var cardLookRawValue = NowPlayingArtworkCardLook.defaultValue.rawValue

    private struct PrewarmKey: Equatable {
        let request: PlayerBackdropResolver.Request
        let isSceneActive: Bool
    }

    /// 铺满封面下面那截延伸（`FullBleedArtworkExtension`）也提前备好。
    private struct ExtensionKey: Equatable {
        let cacheKey: String?
        let isSceneActive: Bool
    }

    var body: some View {
        let mode = PlayerBackdropSettingsStore.mode(for: player.currentSong, isLiveRadio: player.isLiveRadio)
        let settings = store.settings(for: mode)
        let source = settings.effectiveSource(hasCustomImages: store.hasCustomImages)
        let song = player.isLiveRadio ? nil : player.currentSong

        // 和播放页一样铺满整个窗口，算出的像素档位才对得上。
        GeometryReader { geometry in
            let longSide = Double(max(geometry.size.width, geometry.size.height) * displayScale)
            let request = PlayerBackdropResolver.Request(
                source: source,
                rotation: settings.rotation,
                step: resolver.rotation.step,
                song: song,
                customImageIDs: store.customImageIDs,
                maxPixel: PlayerBackdropPixelPolicy.storagePixel(forDisplayLongSide: longSide),
                allowsLoading: source != .albumBack
            )
            Color.clear
                .onChange(
                    of: PrewarmKey(request: request, isSceneActive: isActive && scenePhase == .active),
                    initial: true
                ) { _, key in
                    // 退到后台连播时不跟着每首歌解图，回到前台再补。
                    guard key.isSceneActive else { return }
                    resolver.update(key.request, sourceManager: sourceManager, sourcesStore: sourcesStore)
                }
        }
        .ignoresSafeArea()
        // 按歌轮播要先记下换了歌，备好的才是展开后宿主要的那一张。
        .onChange(of: song?.id, initial: true) { _, songID in
            resolver.observeSong(songID, rotation: settings.rotation)
        }
        .task(id: extensionKey(song: song, source: source)) {
            guard let song, extensionKey(song: song, source: source).isSceneActive else { return }
            _ = await FullBleedArtworkExtensionImages.load(
                song: song,
                coverRevision: player.coverRevision,
                sourceManager: sourceManager,
                aspectRatio: 1 / NowPlayingView.fullBleedArtworkMaxAspect
            )
        }
        // 顶部柔化那张模糊封面同样提前备好，展开时顶上不会晚一拍才淡入。它不看背景选的是什么。
        .task(id: topSofteningKey(song: song)) {
            guard let song, topSofteningKey(song: song).isSceneActive else { return }
            _ = await FullBleedTopSofteningImage.load(
                song: song,
                coverRevision: player.coverRevision,
                sourceManager: sourceManager
            )
        }
        // 柔光卡片封面底下那团光晕(一张 48 像素的小图)也提前备好,展开时和封面一起出现。
        .task(id: cardGlowKey(song: song)) {
            guard cardGlowKey(song: song).isSceneActive,
                  let subject = ArtworkCardGlowSubject(song: song, coverRevision: player.coverRevision) else { return }
            _ = await ArtworkCardGlowLoader.load(subject, sourceManager: sourceManager)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 柔光样式、卡片封面(没选铺满)、不是 MV 时才用得上;有声书的书封不画光晕,播客单集照画。
    private func cardGlowKey(song: Song?) -> ExtensionKey {
        let isBook = song.map { SpokenWordStore.shared.isSpokenWord($0) && !SpokenWordStore.shared.isPodcast($0) && !PodcastPlaybackSong.isEpisode($0) } ?? true
        let applies = NowPlayingArtworkCardLook(storedValue: cardLookRawValue) == .soft
            && !usesFullBleedArtwork(song: song) && !player.isMusicVideoPlaybackActive && !isBook
        let subject = applies ? ArtworkCardGlowSubject(song: song, coverRevision: player.coverRevision) : nil
        return ExtensionKey(cacheKey: subject?.cacheKey, isSceneActive: isActive && subject != nil && scenePhase == .active)
    }

    /// 只有 iPhone 选了铺满封面、背景是封面取色时才用得上；电台的台标和 MV 不铺这一截，也不备。
    /// 播客单集看播客那一页选的样式。
    private func extensionKey(song: Song?, source: PlayerBackdropSource) -> ExtensionKey {
        let applies = usesFullBleedArtwork(song: song) && middleSoftening && source == .coverAmbient
        return ExtensionKey(
            cacheKey: applies ? song.map {
                FullBleedArtworkExtensionImages.cacheKey(song: $0, coverRevision: player.coverRevision, aspectRatio: 1 / NowPlayingView.fullBleedArtworkMaxAspect)
            } : nil,
            isSceneActive: isActive && applies && scenePhase == .active
        )
    }

    private func topSofteningKey(song: Song?) -> ExtensionKey {
        let applies = usesFullBleedArtwork(song: song) && fullBleedTopSoftening
        return ExtensionKey(
            cacheKey: applies ? song.map {
                FullBleedTopSofteningImage.cacheKey(song: $0, coverRevision: player.coverRevision)
            } : nil,
            isSceneActive: isActive && applies && scenePhase == .active
        )
    }

    private func usesFullBleedArtwork(song: Song?) -> Bool {
        let isPodcast = song.map { PodcastPlaybackSong.isEpisode($0) || SpokenWordStore.shared.isPodcast($0) } ?? false
        return UIDevice.current.userInterfaceIdiom == .phone
            && PlayerAppearancePreferences.artworkStyle(
                rawValue: isPodcast ? podcastArtworkStyleRawValue : artworkStyleRawValue
            ) == .fullBleed
            && !player.isMusicVideoPlaybackActive
    }
}
#endif
