import PrimuseKit
import SwiftUI

// 播放页「封面样式」选了全屏(`NowPlayingArtworkStyle.fullScreen`):封面等比铺满整页,歌名和按钮叠在封面上。
// 封面仍是布局外常驻的那一层(`LyricsArtworkFlight`),只是槽位换成整页、按主体取景、下半部垫一道遮罩;
// 这里放它要的几样:每首歌算一次的取景与亮度、飞行修饰要的输入、遮罩的画法和提前备好。

/// 全屏封面取景与遮罩要的那几样:封面里的人脸和主要物体、封面的比例、下半部的亮度。每首歌(封面版本)
/// 拿已经在用的那张小图算一次,结果很小,放内存缓存;播放页上不做任何逐帧的分析。
struct FullScreenArtworkAnalysis: Equatable, Sendable {
    let subjects: LockScreenWallpaperSubjects
    let imageWidth: Double
    let imageHeight: Double
    /// 封面下半部(歌名和按钮压着的那一截)的代表亮度,算法同背景图(`PlayerBackdropImaging.estimatedLuminance`)。
    let lowerLuminance: Double

    /// 取景结果连同它是哪一首的,换歌后别拿上一首的结果。
    struct Keyed: Equatable {
        let key: String
        let value: FullScreenArtworkAnalysis
    }

    /// 封面铺满宽高比为 `windowAspect` 的整页时,画面中心落在封面上的哪一点。
    func focus(windowAspect: Double) -> LockScreenWallpaperFocus {
        FullScreenArtworkFraming.focus(
            imageWidth: imageWidth, imageHeight: imageHeight, windowAspect: windowAspect, subjects: subjects
        )
    }

    /// 分析用的封面尺寸(点)。和顶部柔化取的是同一档,内存里多半已经有这张,不再另解一次。
    static let analysisSide: CGFloat = 256
    /// 下半部按这么高算亮度(占封面高度)。
    static let lowerFraction = 0.45

    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 64
        return cache
    }()
    @MainActor private static var loading: [String: Task<FullScreenArtworkAnalysis?, Never>] = [:]

    private final class Box: NSObject {
        let value: FullScreenArtworkAnalysis
        init(_ value: FullScreenArtworkAnalysis) { self.value = value }
    }

    static func cacheKey(song: Song, coverRevision: Int) -> String {
        "fullscreen|\(song.id)|\(song.coverArtFileName ?? "")|\(coverRevision)"
    }

    static func cached(song: Song, coverRevision: Int) -> FullScreenArtworkAnalysis? {
        cache.object(forKey: cacheKey(song: song, coverRevision: coverRevision) as NSString)?.value
    }

    /// 取封面小图、在后台跑一次人脸与物体检测、量下半部亮度,结果放进缓存。同一首同时只算一份。
    @MainActor
    static func load(song: Song, coverRevision: Int, sourceManager: SourceManager) async -> FullScreenArtworkAnalysis? {
        if let cached = cached(song: song, coverRevision: coverRevision) { return cached }
        let key = cacheKey(song: song, coverRevision: coverRevision)
        if let running = loading[key] { return await running.value }
        let task = Task.detached(priority: .utility) {
            await compute(song: song, coverRevision: coverRevision, sourceManager: sourceManager)
        }
        loading[key] = task
        let result = await task.value
        loading[key] = nil
        if let result { cache.setObject(Box(result), forKey: key as NSString) }
        return result
    }

    nonisolated private static func compute(
        song: Song,
        coverRevision: Int,
        sourceManager: SourceManager
    ) async -> FullScreenArtworkAnalysis? {
        let cover = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: analysisSide,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            sourceManager: sourceManager,
            cacheDiscriminator: String(coverRevision)
        )
        guard let image = cover?.platformCGImage else { return nil }
        return analyze(image)
    }

    nonisolated static func analyze(_ image: CGImage) -> FullScreenArtworkAnalysis {
        let lowerHeight = max(1, Int((Double(image.height) * lowerFraction).rounded()))
        let lower = image.cropping(to: CGRect(
            x: 0, y: image.height - lowerHeight, width: image.width, height: lowerHeight
        )) ?? image
        return FullScreenArtworkAnalysis(
            subjects: ArtworkSubjectDetector.subjects(in: image),
            imageWidth: Double(image.width),
            imageHeight: Double(image.height),
            lowerLuminance: PlayerBackdropImaging.estimatedLuminance(of: lower)
        )
    }

    /// 在这一层里按 `artworkRect` 铺开(方图边长取长边、居中)的封面,要往哪边挪多少点才对上按主体取景的封面层。
    /// 顶部柔化那张模糊封面按它挪,和下面清楚的封面对齐。
    static func contentOffset(in artworkRect: CGRect, analysis: FullScreenArtworkAnalysis?) -> CGSize {
        guard let analysis, artworkRect.width > 0, artworkRect.height > 0 else { return .zero }
        let side = max(artworkRect.width, artworkRect.height)
        let window = FullScreenArtworkFraming.window(
            side: side, visibleWidth: artworkRect.width, visibleHeight: artworkRect.height,
            focus: analysis.focus(windowAspect: artworkRect.width / artworkRect.height)
        )
        return CGSize(width: side / 2 - window.midX, height: side / 2 - window.midY)
    }
}

/// 封面层飞行修饰(`LyricsArtworkMotion`)在全屏时要的输入。音乐封面选了全屏、这一页真的铺满整页时才有。
struct FullScreenArtworkFlightInput {
    let song: Song
    let coverRevision: Int
    /// 封面正停在全屏的封面位上;飞向歌词小封面时为假,取景收回正中、遮罩收掉。
    let fillsPage: Bool
    /// 整页的宽 ÷ 高。
    let pageAspect: Double
    /// 歌名上沿在整页里的高度比例(封面位那一块的下沿)。
    let contentTop: CGFloat
    let isLight: Bool
    /// 「背景浓淡」。
    let strength: Double
    let usesIncreasedContrast: Bool
    /// 入场动画结束前不开始取图,内存里已有的照用。
    let allowsLoading: Bool

    struct LoadKey: Equatable {
        let cacheKey: String
        let allowsLoading: Bool
    }

    var cacheKey: String { FullScreenArtworkAnalysis.cacheKey(song: song, coverRevision: coverRevision) }
    var loadKey: LoadKey { LoadKey(cacheKey: cacheKey, allowsLoading: allowsLoading) }

    /// 遮罩的浓淡:和背景图一样跟「背景浓淡」与封面下半部的亮度走,再垫上下限;封面很亮时歌名那一带按文字
    /// 对比度再提(`FullScreenArtworkScrim`)。
    func scrim(lowerLuminance: Double?) -> FullScreenArtworkScrim {
        FullScreenArtworkScrim(backdrop: PlayerBackdropScrimPolicy.scrim(
            isLight: isLight,
            strength: strength,
            usesIncreasedContrast: usesIncreasedContrast,
            imageLuminance: lowerLuminance
        ), isLight: isLight, lowerLuminance: lowerLuminance)
    }

    /// 交给飞行修饰的那一份:停在全屏位时按主体取景、画遮罩;其余时候取景正中、遮罩为 0,飞行途中一起插值。
    func framing(_ flight: LyricsArtworkFlight, analysis: FullScreenArtworkAnalysis?) -> LyricsArtworkFlight {
        var framed = flight
        framed.scrimContentTop = contentTop
        framed.scrimIsLight = isLight
        guard fillsPage else { return framed }
        if let focus = analysis?.focus(windowAspect: pageAspect) {
            framed.framingFocus = CGPoint(x: focus.x, y: focus.y)
        }
        let opacities = scrim(lowerLuminance: analysis?.lowerLuminance)
        framed.scrimMiddle = CGFloat(opacities.middleOpacity)
        framed.scrimBottom = CGFloat(opacities.bottomOpacity)
        return framed
    }
}

/// 全屏封面下半部的遮罩:播放页底色从歌名往上渐隐到透明(`FullScreenArtworkScrim.stops`)。只是一道渐变,
/// 画在封面层自己里面,跟着封面一起缩放、裁切,不另起一层图。
struct FullScreenArtworkScrimGradient: View {
    let contentTop: CGFloat
    let middle: CGFloat
    let bottom: CGFloat
    let isLight: Bool

    var body: some View {
        let base = NowPlayingAppearance(colorScheme: isLight ? .light : .dark, contrast: .standard).backgroundBase
        LinearGradient(
            stops: FullScreenArtworkScrim.stops(
                contentTop: Double(contentTop), middle: Double(middle), bottom: Double(bottom)
            ).map { Gradient.Stop(color: base.opacity($0.opacity), location: $0.location) },
            startPoint: .top,
            endPoint: .bottom
        )
        .allowsHitTesting(false)
    }
}

/// 迷你条状态下把这一首(和接下来那首)的取景先算好:展开播放页、换歌时封面从第一帧就按主体取景,
/// 不是先居中再挪过去。只在音乐封面选了全屏的 iPhone 上做,退到后台不做。
struct FullScreenArtworkPrewarm: ViewModifier {
    let song: Song?
    var isActive = true

    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue

    private struct Key: Equatable {
        let cacheKey: String?
        let isActive: Bool
    }

    func body(content: Content) -> some View {
        let applies = isActive && scenePhase == .active && isPhone
            && NowPlayingArtworkStyle(storedValue: artworkStyleRawValue) == .fullScreen
        let coverRevision = player.coverRevision
        content.task(id: Key(cacheKey: song.map { FullScreenArtworkAnalysis.cacheKey(song: $0, coverRevision: coverRevision) },
                             isActive: applies)) {
            guard applies, let song else { return }
            _ = await FullScreenArtworkAnalysis.load(song: song, coverRevision: coverRevision, sourceManager: sourceManager)
            // 接下来那首稍等一会儿再算,不跟起播抢资源。
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let next = nextSong() else { return }
            _ = await FullScreenArtworkAnalysis.load(song: next, coverRevision: coverRevision, sourceManager: sourceManager)
        }
    }

    private var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    /// 只在任务里读一次队列,不在 body 里读,不建立观察。
    private func nextSong() -> Song? {
        let entries = player.queueEntries
        return player.upcomingQueueTraversalTargets(maximumCount: 1, respectsRepeatOne: false)
            .first
            .flatMap { entries.indices.contains($0.queueIndex) ? entries[$0.queueIndex].song : nil }
            .flatMap { $0.sourceID == AppleMusicLibraryService.systemSourceID ? nil : $0 }
    }
}
