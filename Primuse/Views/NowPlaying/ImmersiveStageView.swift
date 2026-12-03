import Foundation
import PrimuseKit
import SwiftUI

struct ImmersiveStageCompanion: Equatable {
    let text: String
    let syllables: [LyricSyllable]?
    let writingDirection: LyricWritingDirection?

    init(
        text: String,
        syllables: [LyricSyllable]? = nil,
        writingDirection: LyricWritingDirection? = nil
    ) {
        self.text = text
        self.syllables = syllables?.isEmpty == false ? syllables : nil
        self.writingDirection = writingDirection
    }

    static func items(
        for line: LyricLine,
        translatedText: String?,
        documentFallback: LyricWritingDirection
    ) -> [ImmersiveStageCompanion] {
        LyricCompanionTextPolicy.items(for: line, translatedText: translatedText).map { item in
            let direction = LyricWritingDirectionPolicy.resolvePresentationDirection(
                for: LyricLine(
                    timestamp: line.timestamp,
                    text: item.text,
                    languageCode: item.languageCode
                ),
                documentFallback: documentFallback
            )
            return ImmersiveStageCompanion(
                text: item.syllables != nil ? item.text : LyricCompanionTextPolicy.displayText(item.text),
                syllables: item.syllables,
                writingDirection: direction
            )
        }
    }
}

struct ImmersiveStageLyric: Identifiable, Equatable {
    let id: Int
    let text: String
    let isActive: Bool
    let offset: Int
    let fillProgress: Double?
    let syllables: [LyricSyllable]?
    let startTime: TimeInterval?
    let endTime: TimeInterval?
    let writingDirection: LyricWritingDirection?
    /// Backing vocals answering this line. They run on their own time window,
    /// so they are nested instead of taking a row of their own — a row of
    /// their own would compete with the lead line for the current position.
    let background: [ImmersiveStageBackgroundLyric]
    /// Authored rows that belong to this line: a romanization first, then
    /// translations, carrying optional per-word timing when authored.
    let companions: [ImmersiveStageCompanion]

    init(
        id: Int,
        text: String,
        isActive: Bool,
        offset: Int,
        fillProgress: Double? = nil,
        syllables: [LyricSyllable]? = nil,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        writingDirection: LyricWritingDirection? = nil,
        background: [ImmersiveStageBackgroundLyric] = [],
        companions: [ImmersiveStageCompanion] = []
    ) {
        self.id = id
        self.text = text
        self.isActive = isActive
        self.offset = offset
        self.fillProgress = fillProgress.map { min(max($0, 0), 1) }
        self.syllables = syllables?.isEmpty == false ? syllables : nil
        self.startTime = startTime
        self.endTime = endTime
        self.writingDirection = writingDirection
        self.background = background
        self.companions = companions.compactMap { item in
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ImmersiveStageCompanion(
                text: trimmed,
                syllables: item.syllables,
                writingDirection: item.writingDirection
            )
        }
    }
}

/// One backing-vocal row. It never nests further, which keeps the row view
/// free of recursion.
struct ImmersiveStageBackgroundLyric: Identifiable, Equatable {
    let id: String
    let text: String
    let syllables: [LyricSyllable]?
    let startTime: TimeInterval?
    let endTime: TimeInterval?
    let writingDirection: LyricWritingDirection?
    let companions: [ImmersiveStageCompanion]

    init(
        id: String,
        text: String,
        syllables: [LyricSyllable]? = nil,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        writingDirection: LyricWritingDirection? = nil,
        companions: [ImmersiveStageCompanion] = []
    ) {
        self.id = id
        self.text = text
        self.syllables = syllables?.isEmpty == false ? syllables : nil
        self.startTime = startTime
        self.endTime = endTime
        self.writingDirection = writingDirection
        self.companions = companions.compactMap { item in
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ImmersiveStageCompanion(
                text: trimmed,
                syllables: item.syllables,
                writingDirection: item.writingDirection
            )
        }
    }
}

extension ImmersiveStageBackgroundLyric {
    /// Projects the backing groups of one lyric line onto the stage model.
    static func rows(
        for line: LyricLine,
        documentFallback: LyricWritingDirection,
        companions: (LyricLine) -> [ImmersiveStageCompanion]
    ) -> [ImmersiveStageBackgroundLyric] {
        (line.background ?? []).compactMap { background in
            let text = background.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return ImmersiveStageBackgroundLyric(
                id: background.id,
                text: text,
                syllables: background.syllables,
                startTime: background.isSynchronized ? background.timestamp : nil,
                endTime: background.endTime,
                writingDirection: LyricWritingDirectionPolicy.resolvePresentationDirection(
                    for: background,
                    documentFallback: documentFallback
                ),
                companions: companions(background)
            )
        }
    }
}

/// iOS、macOS 与 tvOS 共用的八类动态播放舞台。封面、封面墙、封面流与实时频谱由平台容器注入。
struct ImmersiveStageView<Artwork: View>: View {
    var style: FullscreenPlayerEffect
    var platform: ImmersiveStagePlatform = .iOS
    var metrics: ImmersiveStageMetrics
    var track: ImmersiveStageTrack
    /// Read by small progress-only children so playback ticks do not invalidate
    /// the complete full-screen scene tree.
    var playbackTime: (@MainActor () -> TimeInterval)? = nil
    var palette: ImmersiveArtworkPalette = .fallback
    var lyricWindow: [ImmersiveStageLyric] = []
    var currentLyric: String?
    var nextLyric: String?
    var lyricsWritingDirection: LyricWritingDirection = .natural
    var levels: [CGFloat] = []
    /// 首选输入：只在消费频谱的叶子视图内求值，避免 25 Hz 采样让整棵沉浸树重算。
    var levelsProvider: (@MainActor () -> [CGFloat])?
    /// 同一份频谱，但读它不建立观察。只给自己按 TimelineView 定节奏的层（沙画、萤火、神经共鸣、
    /// 星尘粒子、涟漪）用；没给时这些层也读 `levelsProvider`。
    var scheduledLevelsProvider: (@MainActor () -> [CGFloat])? = nil
    var galleryArtworkCount = 0
    var galleryArtwork: (Int, CGFloat) -> AnyView = { _, _ in AnyView(Color.clear) }
    /// 封面流(#191)的唱片架：偏移量 -1…-`flowBeforeCount` 在左（刚放过的）、1…`flowAfterCount` 在右
    /// （接下来的），0 是正在播的这首。由平台容器按播放队列给，每边最多画
    /// `AlbumFlowLayoutPolicy.maximumNeighborsPerSide` 张。
    var flowBeforeCount = 0
    var flowAfterCount = 0
    /// 偏移量上那一张的静态封面，按给的边长取图；0 是正在播的这首，垫在成品卡片底下。
    var flowArtwork: (Int, CGFloat) -> AnyView = { _, _ in AnyView(Color.clear) }
    /// 偏移量上那一张的身份（0 是中间这张）。换歌时每张沿用自己的身份，整排从旧位置滑到新位置；
    /// 没给时按偏移量，换歌就原地换图。
    var flowItemID: (Int) -> String? = { _ in nil }
    /// 偏移量上那一张书脊上的歌名与取色。
    var flowCardInfo: (Int) -> ImmersiveAlbumFlowCardInfo? = { _ in nil }
    /// 浏览中的那张的歌手与专辑（歌名一块的第二行），只在浏览时取。
    var flowCardSubtitle: (Int) -> String = { _ in "" }
    /// 浏览到哪（`ImmersiveAlbumFlowBrowser.position`）：0 是正在播的这首，k 是往右第 k 张，拖动途中是小数。
    var flowShift: Double = 0
    /// 架子张开多少（`ImmersiveAlbumFlowBrowser.settle`）：1 停住时停住的那张整个抽出来，0 拖动中架子合拢。
    var flowSettle: Double = 1
    /// 上拉排到下一首时，抽出的那张跟着手往上抬了多少点。
    var flowQueueLift: Double = 0
    /// 舞台上那行小提示（怎么选、排好了）。
    var flowHint: ImmersiveAlbumFlowHint? = nil
    var isRenderingActive = true
    var reduceMotion = false
    var lyricsMotionEnabled = ImmersiveLyricsMotionSettings.defaultValue
    /// 「动态歌词」的导演：每首歌的编排和此刻的动静，背景与歌词共用一个。
    @State private var kineticDirector = ImmersiveKineticDirector()
    @State private var discFullTextHeight: CGFloat = 0 // 唱片场景完整版文字的高(见 vinylDeckScene)
    /// 「动态歌词」的背景：默认每首歌随机，设置里可以固定成某一个。
    @AppStorage(ImmersiveKineticScenePreference.storageKey)
    private var kineticSceneRawValue = ImmersiveKineticScenePreference.automaticValue
    /// 各动态层的重绘帧率；经环境传给舞台里的每一层。
    var frameRate: ImmersiveFrameRateMode = .defaultValue
    /// 动效强度：按时间走的层的速度、起伏幅度与对声音的敏感度；经环境传给舞台里的每一层。
    var motionIntensity: ImmersiveMotionIntensity = .defaultValue
    var lyricInterlude = false
    var lyricsPlaceholder = ""
    var visualizerDisclosure = ""
    var controlsInset: CGFloat = 0
    var showsClock = false
    /// 休憩时舞台把可读文字淡出，只留画面；时钟与歌词由容器的休憩层负责。
    var isResting = false
    /// 省电档（`ImmersiveIdlePowerPolicy`）：装饰动画、频谱、唱片转动都停下。
    var isLowPower = false
    /// 底部细进度条跟随容器的浮动控件一起出现、一起隐去。
    var showsPlaybackProgress = true
    var chromeBlurRadius: CGFloat = 52
    /// 专辑文件夹里的盘面图:黑胶唱机画成画胶唱片。
    var discFace: CGImage?
    var discPosition = CGPoint(x: 0.5, y: 0.5)
    var discStyle = ImmersiveDiscStyle.vinyl
    /// 「水彩小剧场」点角色的通道：手机、iPad 和 Mac 的全屏页给，预览和电视不给（只表演）。
    var theaterPokes: ImmersiveTheaterPokeChannel? = nil
    @ViewBuilder var artwork: (CGFloat) -> Artwork

    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    /// 设置里选的歌词字体(#332)。歌名、规格这些标题照旧用系统字体,只换歌词。
    @Environment(\.lyricsTypeface) private var lyricsTypeface

    private func writingDirection(for line: ImmersiveStageLyric) -> LyricWritingDirection {
        line.writingDirection ?? LyricWritingDirectionPolicy.resolvePresentationDirection(
            for: line.text,
            documentFallback: lyricsWritingDirection
        )
    }

    private func layoutDirection(for line: ImmersiveStageLyric) -> LayoutDirection {
        switch writingDirection(for: line) {
        case .natural: inheritedLayoutDirection
        case .leftToRight: .leftToRight
        case .rightToLeft: .rightToLeft
        }
    }

    private var lyricDisplayPlatform: ImmersiveLyricDisplayPlatform {
        switch platform {
        case .iOS: .handheld
        case .macOS: .desktop
        case .tvOS: .television
        }
    }

    var body: some View {
        ZStack {
            scene
            persistentOverlay
            ImmersiveGrain(opacity: 0.032)
        }
        .frame(width: metrics.size.width, height: metrics.size.height)
        .background(palette.secondary)
        .foregroundStyle(ImmersiveStagePalette.ink)
        .environment(\.immersiveFrameRate, frameRate)
        .environment(\.immersiveMotionIntensity, motionIntensity)
        .overlay(alignment: .bottom) {
            ImmersiveHairlinePlaybackProgress(
                initialElapsed: track.elapsed,
                duration: track.duration,
                isPlaying: playbackClockIsActive && showsPlaybackProgress,
                playbackTime: playbackTime,
                height: max(1, metrics.f(platform == .tvOS ? 4 : 2)),
                accent: palette.primary
            )
            .opacity(showsPlaybackProgress ? 1 : 0)
        }
        .clipped()
    }

    /// 每个场景都经 `ImmersiveStageDeferredScene` 推迟构造，别直接内联回来（见那个类型的说明）。
    @ViewBuilder
    private var scene: some View {
        switch style.scene {
        case .coverGallery:
            ImmersiveStageDeferredScene { coverGalleryScene }
        case .flowingLines:
            ImmersiveStageDeferredScene { flowingLinesScene }
        case .radialPulse:
            ImmersiveStageDeferredScene { radialPulseScene }
        case .vinylDeck:
            ImmersiveStageDeferredScene { vinylDeckScene }
        case .auroraVeil:
            ImmersiveStageDeferredScene { auroraVeilScene }
        case .spectrumHorizon:
            ImmersiveStageDeferredScene { spectrumHorizonScene }
        case .particleBloom:
            ImmersiveStageDeferredScene { particleBloomScene }
        case .albumFlow:
            ImmersiveStageDeferredScene { albumFlowScene }
        case .chladniPlate:
            ImmersiveStageDeferredScene { chladniPlateScene }
        case .fireflySync:
            ImmersiveStageDeferredScene { fireflySyncScene }
        case .flyBrain:
            ImmersiveStageDeferredScene { flyBrainScene }
        case .kineticLyrics:
            ImmersiveStageDeferredScene { kineticLyricsScene }
        case .watercolorStorybook:
            ImmersiveStageDeferredScene { watercolorStoryScene }
        case .watercolorTheater:
            ImmersiveStageDeferredScene { watercolorTheaterScene }
        }
    }

    /// 未提供闭包时退回静态数组，与旧的 levels 输入行为一致。
    /// 动效强度不是「标准」时，频段先按那一档重塑（`ImmersiveMotionIntensity.shaped`）再交给各层。
    private var spectrumProvider: @MainActor () -> [CGFloat] {
        let source: @MainActor () -> [CGFloat]
        if let levelsProvider {
            source = levelsProvider
        } else {
            let snapshot = levels
            source = { snapshot }
        }
        return shapedByIntensity(source)
    }

    /// TimelineView 定节奏的层读这一份：读观察的那份，每发布一次频谱就在时间表之外多画一遍，
    /// 帧率档位管不住（神经共鸣在电视 60 帧档因此只有 35 帧左右）。靠发布驱动重画的层（频谱环、能量光晕、
    /// 天际线、脉动封面）没有时间表，照旧读 `spectrumProvider`。
    private var scheduledSpectrumProvider: @MainActor () -> [CGFloat] {
        guard let scheduledLevelsProvider else { return spectrumProvider }
        return shapedByIntensity(scheduledLevelsProvider)
    }

    private func shapedByIntensity(
        _ source: @escaping @MainActor () -> [CGFloat]
    ) -> @MainActor () -> [CGFloat] {
        let intensity = motionIntensity
        guard intensity != .standard else { return source }
        return { intensity.shaped(source()) }
    }

    private var baseHorizontalInset: CGFloat {
        switch metrics.layout {
        case .phonePortrait:
            metrics.s(24)
        case .phoneLandscape:
            metrics.s(36)
        case .wide:
            metrics.s(platform == .tvOS ? 118 : 76)
        }
    }

    /// 前后缘分别取各自的安全区，避免把一侧的系统控件或摄像头区域套到另一侧。
    private var leadingInset: CGFloat {
        max(metrics.safeArea.leading, baseHorizontalInset)
    }

    private var trailingInset: CGFloat {
        max(metrics.safeArea.trailing, baseHorizontalInset)
    }

    private var topInset: CGFloat {
        metrics.stageContentTopInset(isTV: platform == .tvOS)
    }

    /// 贴着左上角、右上角放的内容的上沿:iOS 全屏页的圆钮排在那两个角上(`cornerContentTopInset`)。
    /// Mac 的控件不在那里,电视没有,照 `topInset`。
    private var cornerTopInset: CGFloat {
        platform == .iOS ? metrics.cornerContentTopInset : topInset
    }

    private var bottomInset: CGFloat {
        max(metrics.safeArea.bottom, metrics.s(14)) + controlsInset
    }

    private var playbackClockIsActive: Bool {
        isRenderingActive && track.isPlaying
    }

    /// 装饰性的动态（背景动画、频谱、唱片转动）。省电档里停下，歌词照常跟着播放走。
    private var decorativeClockIsActive: Bool {
        playbackClockIsActive && !isLowPower
    }

    private var sceneIsAnimating: Bool {
        !reduceMotion && decorativeClockIsActive
    }

    // MARK: - 1. 流动封面墙

    private var coverGalleryScene: some View {
        ZStack {
            ImmersiveGalleryBackdrop(
                count: galleryArtworkCount,
                palette: palette,
                isAnimating: sceneIsAnimating,
                artwork: galleryArtwork
            )
            LinearGradient(
                colors: [palette.secondary.opacity(0.40), palette.secondary.opacity(0.88)],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [palette.primary.opacity(0.28), .clear],
                center: metrics.isPortrait ? UnitPoint(x: 0.5, y: 0.30) : UnitPoint(x: 0.24, y: 0.5),
                startRadius: 0,
                endRadius: max(metrics.size.width, metrics.size.height) * 0.5
            )
            ImmersiveVignette(color: .black, clearStop: 0.08, strength: 0.60)

            if metrics.isPortrait {
                VStack(alignment: .leading, spacing: metrics.s(22)) {
                    portraitArtworkPlate(
                        side: min(metrics.size.width * 0.63, metrics.size.height * 0.31),
                        radius: metrics.f(12)
                    )
                    galleryTrackBlock
                    singleLyric(fontSize: metrics.s(16))
                    Spacer(minLength: 0)
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset + metrics.s(22))
                .padding(.bottom, bottomInset)
            } else {
                HStack(spacing: metrics.s(platform == .tvOS ? 82 : 46)) {
                    artworkPlate(
                        side: metrics.isHandheldLandscape
                            ? min(metrics.size.height * 0.52, metrics.size.width * 0.36)
                            : min(metrics.size.height * 0.48, metrics.size.width * 0.30),
                        radius: metrics.f(14)
                    )
                    VStack(alignment: .leading, spacing: metrics.s(18)) {
                        galleryTrackBlock
                        singleLyric(
                            fontSize: metrics.s(platform == .tvOS ? 29 : 18),
                            availableWidth: metrics.size.width * 0.48
                        )
                    }
                    .frame(maxWidth: metrics.size.width * 0.48, alignment: .leading)
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
            }
        }
    }

    // MARK: - 8. 封面流(#191)

    /// 唱片架：选中的那张（没在浏览时就是正在播的这首）从架子里抽出来、正对着人，播放队列里刚放过的
    /// 竖插在左边、接下来的竖插在右边，只露书脊；都立在一面映着专辑色的台面上。背景铺专辑色，歌名在
    /// 上面，歌词在架子下面；浏览时歌名换成浏览中的那首，歌词让给那行提示。几何与全屏页的拖动、点按
    /// 判定共用 `ImmersiveAlbumFlowGeometry`。
    private var albumFlowScene: some View {
        let layout = ImmersiveAlbumFlowGeometry.layout(
            metrics: metrics,
            platform: platform,
            controlsInset: controlsInset
        )
        let lyricFonts = ImmersiveAlbumFlowGeometry.lyricFonts(metrics: metrics, platform: platform)
        let centerSide = CGFloat(layout.centerSide)
        let baseline = CGFloat(layout.baseline)
        let radius = metrics.f(platform == .tvOS ? 10 : 6)
        let before = min(flowBeforeCount, AlbumFlowLayoutPolicy.maximumNeighborsPerSide)
        let after = min(flowAfterCount, AlbumFlowLayoutPolicy.maximumNeighborsPerSide)
        let slots = albumFlowSlots(before: before, after: after)
        let textWidth = metrics.size.width - leadingInset - trailingInset
        let browseIndex = min(max(Int(flowShift.rounded()), -before), after)
        let hidesLyrics = browseIndex != 0 || flowHint != nil
        let hintSize = metrics.font(platform == .tvOS ? 22 : 13, minimum: platform == .tvOS ? 20 : 12)
        let card = ImmersiveAlbumFlowCardStyle(
            layout: layout,
            radius: radius,
            spineFont: ImmersiveAlbumFlowGeometry.spineFontSize(layout: layout, platform: platform),
            browseIndex: browseIndex
        )

        return ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [palette.primary.opacity(0.92), palette.secondary],
                startPoint: .top,
                endPoint: .bottom
            )
            ImmersiveAlbumFlowAmbience(
                tint: palette.primary,
                glowCenter: UnitPoint(
                    x: 0.5,
                    y: Double(layout.centerMidY) / Double(max(metrics.size.height, 1))
                ),
                glowRadius: centerSide * 1.5,
                baseline: baseline,
                shelfHeight: CGFloat(layout.shelfDepth),
                isAnimating: sceneIsAnimating
            )
            ImmersiveVignette(color: .black, clearStop: 0.18, strength: 0.42)

            // 抽出那张落在台面上的影子：拖动时架子合拢、影子淡掉。
            ImmersiveAlbumFlowFloorShadow(width: centerSide * 0.92)
                .opacity(flowSettle)
                .position(x: CGFloat(layout.centerMidX), y: baseline - centerSide * 0.012)

            // 每张按队列条目的身份画：换歌时整排滑过一格（浏览中的那张按身份接住，画面不跳），
            // 离得远的跳转就淡入淡出。拖动、浏览时按 `flowShift` / `flowSettle` 一帧帧插值。
            ZStack(alignment: .topLeading) {
                ForEach(slots) { slot in
                    albumFlowCard(slot: slot, style: card)
                }
            }
            .frame(width: metrics.size.width, height: metrics.size.height, alignment: .topLeading)
            .animation(reduceMotion ? nil : .smooth(duration: 0.55), value: slots.map(\.id))

            albumFlowTitle(width: textWidth, browseIndex: browseIndex)
                .frame(
                    width: textWidth,
                    height: CGFloat(layout.titleHeight),
                    alignment: .bottom
                )
                .position(
                    x: metrics.size.width / 2,
                    y: CGFloat(layout.titleOriginY) + CGFloat(layout.titleHeight) / 2
                )

            // 歌词另起一个视图包住（和提示一起），不在这条长修饰链上再往深里叠。
            ImmersiveAlbumFlowLyricBand(
                lyrics: AnyView(albumFlowLyrics(fonts: lyricFonts, width: textWidth)),
                hint: flowHint,
                hidesLyrics: hidesLyrics,
                width: textWidth,
                height: CGFloat(layout.lyricHeight),
                hintSize: hintSize,
                reduceMotion: reduceMotion,
                isResting: isResting
            )
            .position(
                x: metrics.size.width / 2,
                y: CGFloat(layout.lyricOriginY) + CGFloat(layout.lyricHeight) / 2
            )
        }
        .frame(width: metrics.size.width, height: metrics.size.height, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
    }

    /// 架子上每张唱片都一样的那几样：几何、圆角、书脊字号、停在哪一张。
    private struct ImmersiveAlbumFlowCardStyle {
        let layout: AlbumFlowLayoutPolicy.Layout
        let radius: CGFloat
        let spineFont: CGFloat
        let browseIndex: Int
    }

    /// 架子上的一张。正在播的那张叠上舞台通用的封面卡片（动态封面、玻璃描边、斜向高光与专辑色投影），
    /// 没在浏览时随音乐轻轻起伏；浏览中的那张上拉时跟着手往上抬。
    private func albumFlowCard(slot: AlbumFlowSlot, style: ImmersiveAlbumFlowCardStyle) -> some View {
        let centerSide = CGFloat(style.layout.centerSide)
        let position = Double(slot.offset) - flowShift
        let info = flowCardInfo(slot.offset)
        let isPlaying = slot.offset == 0
        let isLifted = slot.offset == style.browseIndex && style.browseIndex != 0
        return ImmersiveAlbumFlowRackCard(
            layout: style.layout,
            position: position,
            settle: flowSettle,
            cornerRadius: style.radius,
            spine: ImmersiveAlbumFlowSpine(
                title: info?.title ?? "",
                tint: info?.tint ?? palette.primary,
                width: centerSide * CGFloat(style.layout.spineFaceShare),
                height: centerSide,
                fontSize: style.spineFont,
                cornerRadius: max(style.radius * 0.6, 2),
                isPlaying: isPlaying
            ),
            // 统一按抽出那张的尺寸取图再整张缩放：抽出、插回都是同一张图，不重新取、不闪。
            cover: flowArtwork(slot.offset, centerSide),
            hero: isPlaying ? AnyView(artworkPlate(side: centerSide, radius: style.radius)) : nil
        )
        .modifier(ImmersiveAlbumFlowBob(
            amplitude: isPlaying ? centerSide * 0.008 : 0,
            isAnimating: isPlaying && sceneIsAnimating && style.browseIndex == 0 && flowSettle > 0.99
        ))
        .offset(y: isLifted ? -CGFloat(flowQueueLift) : 0)
        // 外侧的压在下面，越靠中间的越在上面。
        .zIndex(-abs(position))
        .transition(.opacity)
    }

    private struct AlbumFlowSlot: Identifiable {
        let id: String
        let offset: Int
    }

    /// 中间加两侧要画的几张。身份重复（容器没给、或同一条目出现两次）时退回按偏移量区分。
    private func albumFlowSlots(before: Int, after: Int) -> [AlbumFlowSlot] {
        var seen = Set<String>()
        return (-before ... after).map { offset in
            let candidate = flowItemID(offset) ?? "offset:\(offset)"
            let id = seen.insert(candidate).inserted ? candidate : "\(candidate)#\(offset)"
            seen.insert(id)
            return AlbumFlowSlot(id: id, offset: offset)
        }
    }

    /// 封面流的歌词：当前这句（逐字歌词照样扫光），下面再带一句淡一些的下一句；当前这句带译文时
    /// 让译文占那一行。手机横屏只放当前这句。没歌词时是「暂无歌词」。
    private func albumFlowLyrics(fonts: ImmersiveAlbumFlowGeometry.LyricFonts, width: CGFloat) -> some View {
        let current = resolvedCurrentStageLyric
        let next = fonts.showsNextLine && current?.companions.isEmpty != false
            ? resolvedFocusLyrics.first { !$0.isActive && $0.offset > 0 }
            : nil
        return VStack(spacing: fonts.spacing) {
            if let current {
                lyricLine(
                    current,
                    fontSize: fonts.current,
                    lineLimit: fonts.currentLineLimit,
                    textAlignment: .center,
                    availableWidth: width
                )
                .frame(maxWidth: .infinity)
            }
            if let next {
                lyricLine(next, fontSize: fonts.next, lineLimit: 1, textAlignment: .center, availableWidth: width)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(width: width)
        .animation(
            .easeOut(duration: lyricsMotionEnabled && !reduceMotion ? 0.28 : 0.01),
            value: resolvedCurrentLyric
        )
        .immersiveRestingText(isResting)
    }

    /// 歌名一块：平时是正在播的这首，浏览时换成浏览中的那首。
    private func albumFlowTitle(width: CGFloat, browseIndex: Int) -> some View {
        let titleSize = ImmersiveAlbumFlowGeometry.titleSize(metrics: metrics, platform: platform)
        let browsed = browseIndex == 0 ? nil : flowCardInfo(browseIndex)
        let title = browsed?.title ?? track.title
        let subtitle = browsed == nil ? track.subtitle : flowCardSubtitle(browseIndex)
        return VStack(spacing: metrics.s(4)) {
            Text(title)
                .font(.system(size: titleSize, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(subtitle)
                .font(.system(size: ImmersiveAlbumFlowGeometry.subtitleSize(metrics: metrics, platform: platform)))
                .foregroundStyle(ImmersiveStagePalette.text.opacity(0.68))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .multilineTextAlignment(.center)
        .contentTransition(.opacity)
        .animation(.easeOut(duration: reduceMotion ? 0.01 : 0.2), value: title)
        .frame(maxWidth: width)
        .environment(\.layoutDirection, inheritedLayoutDirection)
        .immersiveRestingText(isResting)
    }

    // MARK: - 9. 克拉尼沙画

    /// 竖屏：板在上、文字在下。其余视口：板贴前缘、在内容区里竖直居中，从板的右边再留出间距只放歌词
    /// （`lyricsOnlyColumn`）；控件在歌词这一侧。
    private var chladniPlateScene: some View {
        let isPhoneLandscape = metrics.layout == .phoneLandscape
        let innerWidth = metrics.size.width - leadingInset - trailingInset
        let contentBottom = metrics.size.height - max(metrics.safeArea.bottom, metrics.s(14))
        // Duo 内屏竖握按高度取的 0.44 会把板下面的歌名挤小，那里改成 0.37、间距收紧。
        let plateSide = metrics.isPortrait
            ? min(innerWidth, metrics.size.height * (metrics.isHandheldPortrait ? 0.37 : 0.44))
            : min(
                contentBottom - topInset - metrics.s(isPhoneLandscape ? 6 : 28),
                innerWidth * (isPhoneLandscape ? (metrics.isHandheldLandscape ? 0.52 : 0.46) : 0.44)
            )
        let plateCenterY = topInset + (contentBottom - topInset) / 2
        let textLeading = leadingInset + plateSide
            + metrics.s(isPhoneLandscape ? 40 : (platform == .tvOS ? 110 : 76))
        let textWidth = max(metrics.s(160), metrics.size.width - trailingInset - textLeading)
        let plateCenter = metrics.isPortrait
            ? UnitPoint(x: 0.5, y: (topInset + metrics.s(14) + plateSide / 2) / max(metrics.size.height, 1))
            : UnitPoint(
                x: (leadingInset + plateSide / 2) / max(metrics.size.width, 1),
                y: plateCenterY / max(metrics.size.height, 1)
            )

        return ZStack {
            LinearGradient(
                colors: [palette.secondary.opacity(0.88), ImmersiveStagePalette.obsidian],
                startPoint: .top,
                endPoint: .bottom
            )
            ImmersiveEnergyGlow(
                levelsProvider: spectrumProvider,
                palette: palette,
                center: plateCenter,
                radius: plateSide * 0.95,
                baseOpacity: 0.12,
                reactiveOpacity: 0.22
            )
            ImmersiveVignette(color: ImmersiveStagePalette.obsidian, clearStop: 0.30, strength: 0.46)

            if metrics.isPortrait {
                VStack(alignment: .leading, spacing: metrics.s(metrics.isHandheldPortrait ? 12 : 24)) {
                    chladniPlate(side: plateSide)
                        .frame(maxWidth: .infinity, alignment: .center)
                    titleBlock(size: metrics.s(40), weight: .semibold)
                    formatAndLyric(fontSize: metrics.s(12), availableWidth: innerWidth)
                    Spacer(minLength: 0)
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset + metrics.s(14))
                .padding(.bottom, bottomInset)
            } else {
                chladniPlate(side: plateSide)
                    .position(x: leadingInset + plateSide / 2, y: plateCenterY)

                lyricsOnlyColumn(
                    fontSize: metrics.s(isPhoneLandscape ? 25 : (platform == .tvOS ? 58 : 48)),
                    width: textWidth,
                    alignment: .leading
                )
                .position(x: textLeading + textWidth / 2, y: lyricsOnlyCenterY)
            }
        }
    }

    private func chladniPlate(side: CGFloat) -> some View {
        ImmersiveChladniPlate(
            levelsProvider: scheduledSpectrumProvider,
            palette: palette,
            isAnimating: sceneIsAnimating,
            songKey: "\(track.title)\u{1F}\(track.artist)\u{1F}\(track.album)",
            side: side,
            labelSize: metrics.font(platform == .tvOS ? 17 : 10, minimum: 8)
        )
    }

    // MARK: - 10. 萤火同步

    /// 萤火与草地铺满整幅。竖屏文字靠上：专辑小卡、歌名、当前这句歌词，萤火虫偏下。
    /// 其余视口萤火压到下面六成，上面那截夜空居中只放歌词（`lyricsOnlyColumn`）。
    private var fireflySyncScene: some View {
        let isPhoneLandscape = metrics.layout == .phoneLandscape
        let textWidth = metrics.size.width - leadingInset - trailingInset
        let fieldTop: CGFloat = metrics.isPortrait ? 0.30 : 0.44

        return ZStack {
            ImmersiveFireflyMeadow(
                levelsProvider: scheduledSpectrumProvider,
                palette: palette,
                isAnimating: sceneIsAnimating,
                count: metrics.layout == .wide ? 360 : 220,
                fieldTop: fieldTop
            )
            ImmersiveVignette(color: ImmersiveStagePalette.obsidian, clearStop: 0.42, strength: 0.38)

            if metrics.isPortrait {
                VStack(alignment: .leading, spacing: metrics.s(14)) {
                    compactHeader(artSide: metrics.s(60))
                    titleBlock(size: metrics.s(38), weight: .semibold, maxWidth: textWidth)
                    singleLyric(fontSize: metrics.s(18), availableWidth: textWidth)
                        .frame(maxWidth: textWidth, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset + metrics.s(8))
                .padding(.bottom, bottomInset)
            } else {
                let skyBottom = metrics.size.height * fieldTop
                lyricsOnlyColumn(
                    fontSize: metrics.s(isPhoneLandscape ? (metrics.isHandheldLandscape ? 30 : 24) : (platform == .tvOS ? 58 : 48)),
                    width: metrics.size.width * (isPhoneLandscape ? 0.70 : 0.62),
                    alignment: .center
                )
                .position(
                    x: metrics.size.width / 2,
                    y: topInset + max(skyBottom - topInset, 0) / 2 + metrics.s(6)
                )
            }
        }
    }

    // MARK: - 11. 神经共鸣

    /// 竖屏：文字在上、大脑居中、歌词在下。其余视口：前缘一列只放歌词（`lyricsOnlyColumn`），
    /// 和大脑的中心齐平，大脑占后面那一大块；角落一行小字写数据来源（CC BY 4.0 要求署名）。
    private var flyBrainScene: some View {
        let isPhoneLandscape = metrics.layout == .phoneLandscape
        let innerWidth = metrics.size.width - leadingInset - trailingInset
        let availableTop = topInset
        let availableHeight = max(metrics.size.height - bottomInset - availableTop, 1)
        let textWidth = metrics.isPortrait
            ? innerWidth
            : innerWidth * (isPhoneLandscape && !metrics.isHandheldLandscape ? 0.38 : 0.34)
        let brainLeading = metrics.isPortrait
            ? leadingInset
            : leadingInset + textWidth + metrics.s(isPhoneLandscape ? 12 : 32)
        let brainWidth = metrics.isPortrait ? innerWidth : metrics.size.width - trailingInset - brainLeading
        let halfWidth = metrics.isPortrait
            ? min(innerWidth * 0.48, metrics.size.height * (metrics.isHandheldPortrait ? 0.27 : 0.23))
            : min(brainWidth * (metrics.isHandheldLandscape ? 0.48 : 0.45), availableHeight * 0.64)
        let brainCenterX = brainLeading + brainWidth / 2
        let brainCenterY = metrics.isPortrait
            ? metrics.size.height * 0.50
            : availableTop + availableHeight * 0.47
        let center = UnitPoint(
            x: brainCenterX / max(metrics.size.width, 1),
            y: brainCenterY / max(metrics.size.height, 1)
        )

        return ZStack {
            LinearGradient(
                colors: [Color(red: 0.020, green: 0.040, blue: 0.090), Color(red: 0.008, green: 0.016, blue: 0.040)],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [palette.primary.opacity(0.14), .clear],
                center: center,
                startRadius: 0,
                endRadius: halfWidth * 1.5
            )
            // 全息投影的冷光：中心一团很淡的蓝。
            RadialGradient(
                colors: [Color(red: 0.30, green: 0.62, blue: 1.0).opacity(0.12), .clear],
                center: center,
                startRadius: 0,
                endRadius: halfWidth * 0.9
            )
            ImmersiveFlyBrain(
                levelsProvider: scheduledSpectrumProvider,
                palette: palette,
                isAnimating: sceneIsAnimating,
                center: center,
                halfWidth: halfWidth,
                labelSize: metrics.font(platform == .tvOS ? 15 : 9, minimum: 7)
            )
            ImmersiveVignette(color: .black, clearStop: 0.40, strength: 0.40)

            if metrics.isPortrait {
                VStack(alignment: .leading, spacing: metrics.s(12)) {
                    compactHeader(artSide: metrics.s(56))
                    titleBlock(size: metrics.s(34), weight: .semibold)
                    Spacer(minLength: 0)
                    singleLyric(fontSize: metrics.s(17), availableWidth: innerWidth)
                    flyBrainCredit
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset + metrics.s(8))
                .padding(.bottom, bottomInset)
            } else {
                lyricsOnlyColumn(
                    fontSize: metrics.s(isPhoneLandscape ? 22 : (platform == .tvOS ? 50 : 40)),
                    width: textWidth,
                    alignment: .leading
                )
                .position(x: leadingInset + textWidth / 2, y: brainCenterY)

                flyBrainCredit
                    .frame(width: textWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, leadingInset)
                    .padding(.bottom, bottomInset)
            }
        }
    }

    /// 数据来源：Male CNS 连接组（CC BY 4.0）。专有名词，不翻译。
    private var flyBrainCredit: some View {
        Text(verbatim: "Male CNS v1.0 · Janelia FlyEM / Google · CC BY 4.0")
            .font(.system(size: metrics.font(platform == .tvOS ? 13 : 8, minimum: 8), weight: .regular, design: .monospaced))
            .foregroundStyle(ImmersiveStagePalette.text.opacity(0.36))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .immersiveRestingText(isResting)
    }

    // MARK: - 12. 动态歌词

    /// 一次只放一句，压在画面正中，一个字一个字地动起来（`ImmersiveKineticLyricsPolicy`）。每首歌由导演
    /// （`ImmersiveKineticDirector`）固定挑一套背景场景、换句镜头、字的强调与机位，副歌换更激烈的镜头；背景是
    /// Metal 着色器，有频谱时跟着鼓点动，读不到频谱时跟着歌词的字头动。左上角是封面、歌手和专辑；没有带时间的
    /// 歌词、或者第一句还没到时，正中放歌名。竖排的歌按卷轴排，竖列占满页头以下（横屏是整个高度）那一段。
    private var kineticLyricsScene: some View {
        let width = kineticLyricsWidth
        let headerSide = kineticHeaderSide
        let director = preparedKineticDirector
        // 歌词的竖直中心：页头下沿到控件让出的那一段之间的正中；竖排时是竖列那一段的正中。
        let verticalArea = kineticVerticalArea
        let centerY = director.direction.staging == .vertical
            ? (verticalArea.top + verticalArea.bottom) / 2
            : (cornerTopInset + headerSide + metrics.size.height - bottomInset) / 2
        let clock = playbackTime
        let elapsed = track.elapsed
        let duration = track.duration
        return ZStack {
            ImmersiveKineticSceneBackdrop(
                scene: director.direction.scene,
                palette: palette,
                director: director,
                progress: { duration > 0 ? (clock?() ?? elapsed) / duration : 0 },
                isAnimating: sceneIsAnimating
            )
            ImmersiveVignette(color: .black, clearStop: 0.26, strength: 0.52)

            compactHeader(artSide: headerSide)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, cornerTopInset)

            kineticLyricsBlock(width: width)
                .frame(width: width)
                .position(x: metrics.size.width / 2, y: centerY)
        }
    }

    private var kineticHeaderSide: CGFloat {
        metrics.s(metrics.isPortrait ? 56 : (platform == .tvOS ? 96 : 62))
    }

    /// 竖列能占的那一段（上沿、下沿）：竖屏在页头下面，横屏和大屏页头在左上角、竖列在正中，占整个高度。
    private var kineticVerticalArea: (top: CGFloat, bottom: CGFloat) {
        let top = metrics.isPortrait
            ? cornerTopInset + kineticHeaderSide + metrics.s(24)
            : topInset + metrics.s(16)
        let bottom = metrics.size.height - bottomInset - metrics.s(16)
        return (top, max(bottom, top + 1))
    }

    /// 动态歌词的导演：换歌时按新歌重挑编排；频谱（不建立观察的那份）、播放进度交给它，背景和歌词每帧来取。
    private var preparedKineticDirector: ImmersiveKineticDirector {
        let director = kineticDirector
        director.prepare(
            for: track,
            fixedScene: ImmersiveKineticScenePreference.fixedScene(storedValue: kineticSceneRawValue)
        )
        director.levelsProvider = scheduledSpectrumProvider
        let clock = playbackTime
        let elapsed = track.elapsed
        director.playbackTime = { clock?() ?? elapsed }
        return director
    }

    private var kineticLyricsWidth: CGFloat {
        let available = max(metrics.size.width - leadingInset - trailingInset, 1)
        return metrics.isPortrait ? available : available * 0.82
    }

    /// 整句的基准字号：比整页歌词的当前句大一档，放不下时按宽度缩小。
    private var kineticFontBase: CGFloat {
        switch metrics.layout {
        case .phonePortrait: metrics.s(36)
        case .phoneLandscape: metrics.s(metrics.isHandheldLandscape ? 50 : 40)
        case .wide: metrics.s(platform == .tvOS ? 118 : 104)
        }
    }

    private var kineticMaximumLines: Int {
        switch metrics.layout {
        case .phonePortrait: 4
        case .phoneLandscape: metrics.isHandheldLandscape ? 3 : 2
        case .wide: 3
        }
    }

    private func kineticFontSize(for text: String, width: CGFloat) -> CGFloat {
        CGFloat(ImmersiveKineticLyricsPolicy.fontSize(
            for: text,
            base: Double(kineticFontBase),
            // 不再靠 minimumScaleFactor 兜底（见 `ImmersiveKineticLyricText`），最小字号放到原来兜底后的那么小。
            minimum: Double(kineticFontBase) * 0.36,
            availableWidth: Double(width),
            maximumLines: kineticMaximumLines
        ))
    }

    /// 有跟着播放走的歌词时一句一句动；没有歌词、歌词不带时间、第一句还没到时正中放歌名。
    private func kineticLyricsBlock(width: CGFloat) -> some View {
        let followsLyrics = hasStageLyrics && !lyricWindow.isEmpty
        return ZStack {
            if followsLyrics {
                kineticLyricsTimeline(width: width)
                    .transition(.opacity)
            } else {
                titleBlock(
                    size: kineticFontBase * 1.12,
                    weight: .semibold,
                    maxWidth: width,
                    alignment: .center
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: reduceMotion ? 0.01 : 0.4), value: followsLyrics)
    }

    @ViewBuilder
    private func kineticLyricsTimeline(width: CGFloat) -> some View {
        if #available(tvOS 18.0, *) {
            TimelineView(.animation(
                minimumInterval: reduceMotion ? 0.10 : kineticFrameInterval,
                // 休憩时舞台文字已经淡出，不必再按帧画。
                paused: !playbackClockIsActive || isResting
            )) { _ in
                kineticLyricsFrame(width: width, at: playbackTime?() ?? track.elapsed)
            }
            .immersiveRestingText(isResting)
        } else {
            focusedLyrics(
                alignment: .center,
                proposedCurrentFontSize: kineticFontBase * 0.72,
                availableWidth: width
            )
        }
    }

    /// 翻转、甩镜、碎字这些镜头半秒就走完，三十帧下一顿一顿的：手机、Mac 上按六十帧画（三十帧档、低电量、
    /// 发热时仍是三十帧），电视照旧。
    private var kineticFrameInterval: TimeInterval? {
        #if os(tvOS)
        frameRate.minimumInterval(base: 1 / 30)
        #else
        frameRate.minimumInterval(fastBase: 1 / 60, televisionFloor: 1 / 30)
        #endif
    }

    /// 这一刻台上的东西：正在退场的上一句、当前这句，或者两句之间的空档里那三个点。每句按自己的镜头进出：
    /// 逐字浮现时字一个个弹上来、飘走，其余镜头整句一起走（`ImmersiveKineticDirectionPolicy`）。
    @available(tvOS 18.0, *)
    private func kineticLyricsFrame(width: CGFloat, at time: TimeInterval) -> some View {
        let director = kineticDirector
        let motion = syllableCrestIsAnimating
        let ordered = lyricWindow.sorted { $0.offset < $1.offset }
        let active = ordered.first(where: \.isActive)
        let previous = ordered.last { $0.offset < 0 }
        let upcoming = ordered.first { $0.offset > 0 }
        let activeTokens = active.map { kineticTokens($0, at: time) } ?? []
        let previousTokens = previous.map { kineticTokens($0, at: time) } ?? []
        let upcomingTokens = upcoming.map { kineticTokens($0, at: time) } ?? []
        // 读不到频谱时背景跟着这几句的字头动。
        director.lyricOnsets = (previousTokens + activeTokens + upcomingTokens).map(\.start)
        // 跟着谱面走的场景提前把接下来几句的字排进谱面。
        if director.direction.scene.playsRhythmChart {
            let beatLocked = director.latestDrive.beatClock.isLocked
            director.lyricCues = ordered.filter { $0.offset >= -1 }.flatMap { kineticCues($0, beatLocked: beatLocked) }
        }
        let previousMove = previous.map { kineticMove(for: $0, motion: motion) }
        let activeMove = active.map { kineticMove(for: $0, motion: motion) }
        let upcomingMove = upcoming.map { kineticMove(for: $0, motion: motion) }
        let previousEnter = kineticEnterStart(previous, tokens: previousTokens, move: previousMove)
        let activeEnter = kineticEnterStart(active, tokens: activeTokens, move: activeMove)
        let upcomingEnter = kineticEnterStart(upcoming, tokens: upcomingTokens, move: upcomingMove)
        let upcomingStart = upcoming.flatMap { upcomingTokens.first?.start ?? $0.startTime }
        let activeStart = activeTokens.first?.start ?? active?.startTime
        // 竖排卷轴：句子不退场，往右卷开、变淡；没有空档那三个点。
        let scroll = kineticScroll(
            active: active,
            activeStart: activeStart,
            upcoming: upcoming,
            upcomingStart: upcomingStart,
            motion: motion,
            at: time
        )
        let activeExit = scroll != nil ? nil : kineticExitStart(
            tokens: activeTokens,
            move: activeMove,
            nextEnterStart: upcomingEnter,
            nextLineStart: upcomingStart
        )
        let previousExit = scroll != nil ? nil : kineticExitStart(
            tokens: previousTokens,
            move: previousMove,
            nextEnterStart: activeEnter ?? upcomingEnter,
            nextLineStart: activeStart ?? upcomingStart
        )
        // 台上画哪几句：进场已经开始、出场还没走完的都画。下一句可能在当前句还没切过去时就开始进场（整句镜头
        // 比第一个字早一截开始），所以三句都要看；按句子的 id 排，同一句换了角色视图也不换。
        let entries = [
            previous.flatMap { line in previousMove.map {
                ImmersiveKineticStageEntry(line: line, tokens: previousTokens, move: $0, enterStart: previousEnter, exitStart: previousExit)
            } },
            active.flatMap { line in activeMove.map {
                ImmersiveKineticStageEntry(line: line, tokens: activeTokens, move: $0, enterStart: activeEnter, exitStart: activeExit)
            } },
            upcoming.flatMap { line in upcomingMove.map {
                ImmersiveKineticStageEntry(line: line, tokens: upcomingTokens, move: $0, enterStart: upcomingEnter, exitStart: nil)
            } },
        ].compactMap { $0 }.filter { entry in
            guard !entry.tokens.isEmpty else { return false }
            if let scroll {
                return ImmersiveKineticDirectionPolicy.suitsVerticalLayout(entry.line.text)
                    && scroll.opacity(for: entry.line) > 0.01
            }
            if let enterStart = entry.enterStart, time < enterStart { return false }
            if let exitStart = entry.exitStart,
               time >= exitStart + kineticExitSpan(entry.move, tokenCount: entry.tokens.count) {
                return false
            }
            return true
        }
        // 空档：台上那句已经唱完先走了、下一句还没来。
        let interlude = ImmersiveKineticLyricsPolicy.interludeVisibility(
            previousExit: active == nil ? previousExit : activeExit,
            nextLineStart: upcomingStart,
            at: time
        )
        // 冲击字的歌每个字砸下来整句都震一下，别的歌只有重点字震。
        let shake = ImmersiveKineticLyricsPolicy.shake(
            for: activeTokens,
            strikes: director.direction.accent == .slam ? nil : active.map { director.strikes(for: $0, tokens: activeTokens) },
            at: time,
            motion: motion
        )
        // 背景最近一帧的动静（不读频谱）：鼓点让镜头往前顶一下，副歌时角度更大。
        let drive = director.latestDrive
        // 卷轴上所有句子共用一个机位，整卷一起转；别的机位每句一个角度。
        let sharedCamera = scroll.map { _ in kineticCamera(lineIndex: 0, sungFraction: 0, drive: drive, at: time, motion: motion) }
        return ZStack {
            ForEach(entries) { entry in
                let isActive = entry.line.id == active?.id
                let camera = sharedCamera ?? kineticCamera(for: entry, drive: drive, at: time, motion: motion)
                kineticLine(
                    entry.line,
                    tokens: entry.tokens,
                    move: entry.move,
                    enterStart: entry.enterStart,
                    exitStart: entry.exitStart,
                    width: width,
                    time: time,
                    camera: camera,
                    scrolls: scroll != nil
                )
                .offset(
                    x: (isActive ? CGFloat(shake.x) * kineticFontBase : 0) + (scroll?.offset(for: entry.line) ?? 0),
                    y: isActive ? CGFloat(shake.y) * kineticFontBase : 0
                )
                .opacity(scroll?.opacity(for: entry.line) ?? 1)
                .modifier(ImmersiveKineticCameraEffect(pose: camera))
                .accessibilityHidden(!isActive)
            }
            if let active, activeTokens.isEmpty {
                lyricsTypeface.text(active.text, size: kineticFontSize(for: active.text, width: width), weight: .bold)
                    .foregroundStyle(ImmersiveStagePalette.ink)
                    .multilineTextAlignment(.center)
                    .lineLimit(kineticMaximumLines)
                    .minimumScaleFactor(0.6)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: width)
                    .environment(\.layoutDirection, layoutDirection(for: active))
            }
            if interlude > 0 {
                ImmersiveKineticInterlude(
                    visibility: interlude,
                    time: time,
                    dotSize: max(kineticFontBase * 0.22, 6),
                    color: ImmersiveStagePalette.ink,
                    animates: syllableCrestIsAnimating
                )
            }
        }
        .frame(width: width)
    }

    /// 一句此刻的机位：每句一个角度，唱着时镜头慢慢移、慢慢推近，鼓点往前顶一下。竖排的歌里不能竖排的那句
    /// （带拉丁字母）按环绕机位走。
    private func kineticCamera(
        for entry: ImmersiveKineticStageEntry,
        drive: ImmersiveKineticDrive,
        at time: TimeInterval,
        motion: Bool
    ) -> ImmersiveKineticCameraPose {
        var staging = kineticDirector.direction.staging
        if staging == .vertical, !ImmersiveKineticDirectionPolicy.suitsVerticalLayout(entry.line.text) {
            staging = .orbit
        }
        let start = entry.tokens.first?.start ?? time
        let end = entry.tokens.map(\.end).max() ?? start
        let sung = end > start ? (time - start) / (end - start) : 0
        return kineticCamera(staging: staging, lineIndex: entry.line.id, sungFraction: sung, drive: drive, at: time, motion: motion)
    }

    private func kineticCamera(
        staging: ImmersiveKineticStaging? = nil,
        lineIndex: Int,
        sungFraction: Double,
        drive: ImmersiveKineticDrive,
        at time: TimeInterval,
        motion: Bool
    ) -> ImmersiveKineticCameraPose {
        ImmersiveKineticDirectionPolicy.camera(
            staging: staging ?? kineticDirector.direction.staging,
            lineIndex: lineIndex,
            seed: kineticDirector.seedUnit,
            time: time,
            swell: drive.swell,
            climax: drive.climaxLevel,
            sungFraction: sungFraction,
            amplitude: metrics.isPortrait ? 0.6 : 1,
            motion: motion && !kineticDirector.holdsLevelCamera
        )
    }

    /// 竖排卷轴此刻卷到哪儿：只在竖排的歌、动效开着、当前这句能竖排时有。下一句带拉丁字母时不往它卷。
    private func kineticScroll(
        active: ImmersiveStageLyric?,
        activeStart: TimeInterval?,
        upcoming: ImmersiveStageLyric?,
        upcomingStart: TimeInterval?,
        motion: Bool,
        at time: TimeInterval
    ) -> ImmersiveKineticScroll? {
        guard motion, kineticDirector.direction.staging == .vertical, let active,
              ImmersiveKineticDirectionPolicy.suitsVerticalLayout(active.text) else { return nil }
        let rollsOn = upcoming.map { ImmersiveKineticDirectionPolicy.suitsVerticalLayout($0.text) } ?? false
        let position = ImmersiveKineticDirectionPolicy.scrollPosition(
            activeID: active.id,
            activeFirst: activeStart,
            upcomingFirst: rollsOn ? upcomingStart : nil,
            at: time
        )
        // 一句常见一两列；两句之间的空当要明显比一句里两列之间宽，不然几列等距排开分不出哪两列是一句。
        let pitch = min(kineticFontBase * 0.88 * 5.5, kineticLyricsWidth * 0.42)
        return ImmersiveKineticScroll(position: position, pitch: pitch)
    }

    /// 立体字的厚度往哪边露：跟着这一句的机位角度走。动效关掉、这首歌不用立体字时是平的字。
    private func kineticExtrusion(for camera: ImmersiveKineticCameraPose, motion: Bool) -> CGVector? {
        guard kineticDirector.direction.extruded, motion else { return nil }
        let vector = ImmersiveKineticDirectionPolicy.extrusion(for: camera)
        return CGVector(dx: vector.dx, dy: vector.dy)
    }

    /// 一句用哪个镜头；动效关掉时一律逐字浮现（这时它退化成只淡入淡出）。
    private func kineticMove(for line: ImmersiveStageLyric, motion: Bool) -> ImmersiveKineticDirector.LineMove {
        guard motion else { return ImmersiveKineticDirector.LineMove(transition: .cascade, side: 1) }
        return kineticDirector.move(for: line)
    }

    private func kineticEnterStart(
        _ line: ImmersiveStageLyric?,
        tokens: [ImmersiveKineticLyricsPolicy.Token],
        move: ImmersiveKineticDirector.LineMove?
    ) -> TimeInterval? {
        guard let line, let move, let first = tokens.first?.start ?? line.startTime else { return nil }
        guard move.transition.movesWholeLine else { return first - ImmersiveKineticLyricsPolicy.entranceLead }
        return ImmersiveKineticDirectionPolicy.enterStart(firstTokenStart: first, transition: move.transition)
    }

    private func kineticExitStart(
        tokens: [ImmersiveKineticLyricsPolicy.Token],
        move: ImmersiveKineticDirector.LineMove?,
        nextEnterStart: TimeInterval?,
        nextLineStart: TimeInterval?
    ) -> TimeInterval? {
        guard let move, move.transition.movesWholeLine else {
            return ImmersiveKineticLyricsPolicy.exitStart(of: tokens, nextLineStart: nextLineStart)
        }
        guard let lastEnd = tokens.map(\.end).max() else { return nil }
        return ImmersiveKineticDirectionPolicy.exitStart(
            lastTokenEnd: lastEnd,
            nextEnterStart: nextEnterStart,
            transition: move.transition
        )
    }

    private func kineticExitSpan(_ move: ImmersiveKineticDirector.LineMove?, tokenCount: Int) -> TimeInterval {
        guard let move, move.transition.movesWholeLine else {
            return ImmersiveKineticLyricsPolicy.exitSpan(tokenCount: tokenCount)
        }
        return ImmersiveKineticDirectionPolicy.exitDuration(move.transition)
    }

    /// 竖排：一个字一行排成列，列从右往左。按竖列那一段的高度定字号和分列（`verticalLayout`）：一列放得下就一列，
    /// 放不下再分两三列，太宽时整体缩小字号。
    @available(tvOS 18.0, *)
    private func kineticColumns(
        tokens: [ImmersiveKineticLyricsPolicy.Token],
        appearances: [ImmersiveKineticLyricsPolicy.Appearance],
        width: CGFloat,
        overhang: Double,
        extrusion: CGVector?
    ) -> some View {
        let area = kineticVerticalArea
        let layout = ImmersiveKineticDirectionPolicy.verticalLayout(
            tokenCount: tokens.count,
            availableHeight: Double(area.bottom - area.top),
            preferredFontSize: Double(kineticFontBase * 0.88),
            minimumFontSize: Double(kineticFontBase * 0.45)
        )
        var fontSize = CGFloat(layout.fontSize)
        let columns = layout.columns
        let wanted = CGFloat(columns.count) * fontSize * 1.6
        if wanted > width { fontSize *= width / wanted }
        return HStack(alignment: .top, spacing: fontSize * 0.6) {
            ForEach(Array(columns.reversed().enumerated()), id: \.offset) { _, range in
                ImmersiveKineticLyricText(
                    tokens: Array(tokens[range]),
                    appearances: Array(appearances[range]),
                    fontSize: fontSize,
                    lineLimit: range.count,
                    glowColor: palette.primary,
                    separator: "\n",
                    overhangRatio: overhang,
                    extrusion: extrusion
                )
            }
        }
        // 列序是从右往左排好的，不跟着界面方向再翻一次。
        .environment(\.layoutDirection, .leftToRight)
    }

    /// 镜头带着整句走时整句此刻的样子：出场开始后按出场算，之前按进场算。
    private func kineticLineTransform(
        _ move: ImmersiveKineticDirector.LineMove,
        enterStart: TimeInterval?,
        exitStart: TimeInterval?,
        at time: TimeInterval
    ) -> ImmersiveKineticLineTransform {
        guard move.transition.movesWholeLine else { return .identity }
        if let exitStart, time >= exitStart {
            return ImmersiveKineticDirectionPolicy.exiting(
                move.transition,
                progress: (time - exitStart) / ImmersiveKineticDirectionPolicy.exitDuration(move.transition),
                side: move.side
            )
        }
        guard let enterStart else { return .identity }
        return ImmersiveKineticDirectionPolicy.entering(
            move.transition,
            progress: (time - enterStart) / ImmersiveKineticDirectionPolicy.enterDuration(move.transition),
            side: move.side
        )
    }

    /// 谱面要提前知道的字：逐字歌词每个字都算，唱多久用它自己的时间（唱得长的是长音）；逐行歌词对上了拍子时只取
    /// 句首和最后一个字（字的快慢交给拍子，按字数摊开的时刻和唱的对不上），读不到拍子时按字数摊开、轨道上才有东西
    /// 可打。逐行歌词只有最后一个字带长短：拖到句尾，句尾常是拖长的那个字。
    private func kineticCues(_ line: ImmersiveStageLyric, beatLocked: Bool) -> [ImmersiveKineticRhythmChart.Cue] {
        guard line.fillProgress == nil else { return [] }
        let tokens = ImmersiveKineticLyricsPolicy.tokens(
            text: line.text,
            syllables: line.syllables,
            lineStart: line.startTime,
            lineEnd: line.endTime
        )
        guard let first = tokens.first, let last = tokens.last else { return [] }
        if !(line.syllables?.isEmpty ?? true) {
            return tokens.map { .init(start: $0.start, duration: max($0.end - $0.start, 0)) }
        }
        let tail = ImmersiveKineticRhythmChart.Cue(
            start: last.start,
            duration: max((line.endTime ?? last.end) - last.start, 0)
        )
        guard !beatLocked else {
            return tokens.count > 1 ? [.init(start: first.start), tail] : [tail]
        }
        return tokens.dropLast().map { .init(start: $0.start) } + [tail]
    }

    /// 一句里会各自动起来的字。逐字歌词用它自己的时间；逐行歌词有频谱时跟着声音里的起音亮，读不到频谱时整句
    /// 一起亮——按字数摊开会像固定频率一个字一个字蹦，跟唱的快慢对不上。
    private func kineticTokens(_ line: ImmersiveStageLyric, at time: TimeInterval) -> [ImmersiveKineticLyricsPolicy.Token] {
        guard line.fillProgress == nil else { return [] }
        let tokens = ImmersiveKineticLyricsPolicy.tokens(
            text: line.text,
            syllables: line.syllables,
            lineStart: line.startTime,
            lineEnd: line.endTime
        )
        guard line.syllables?.isEmpty ?? true, let first = tokens.first else { return tokens }
        switch kineticDirector.lineTiming(for: line, at: time) {
        case .rhythm:
            return ImmersiveKineticLyricsPolicy.rhythmTokens(tokens, onsets: kineticDirector.onsets(since: first.start))
        case .wholeLine:
            return ImmersiveKineticLyricsPolicy.wholeLineTokens(tokens)
        }
    }

    /// 一句连同它的和声、译文：主唱一个字一个字动，和声按自己的时间在下面小一号地动，译文跟着整句淡入淡出。
    @available(tvOS 18.0, *)
    private func kineticLine(
        _ line: ImmersiveStageLyric,
        tokens: [ImmersiveKineticLyricsPolicy.Token],
        move: ImmersiveKineticDirector.LineMove,
        enterStart: TimeInterval?,
        exitStart: TimeInterval?,
        width: CGFloat,
        time: TimeInterval,
        camera: ImmersiveKineticCameraPose,
        scrolls: Bool = false
    ) -> some View {
        let fontSize = kineticFontSize(for: line.text, width: width)
        let motion = syllableCrestIsAnimating
        // 卷轴上的句子不自己进出：字跟着整句淡入、唱到时点亮，挪动和淡出交给卷轴。
        let choreography: ImmersiveKineticLyricsPolicy.Choreography = scrolls ? .wholeLine : move.transition.choreography
        let accent = kineticDirector.direction.accent
        let overhang = choreography == .scatter
            ? ImmersiveKineticLyricsPolicy.scatterOverhangRatio
            : ImmersiveKineticLyricsPolicy.maximumOverhangRatio
        let extrusion = kineticExtrusion(for: camera, motion: motion)
        // 整句一起走时译文不自己退场：整句的镜头带着它走。碎裂时整句不动，译文跟着字一起淡出。
        let companionExit = choreography == .wholeLine ? nil : exitStart
        let companion = ImmersiveKineticLyricsPolicy.companionAppearance(
            lineStart: tokens.first?.start ?? 0,
            exitStart: companionExit,
            at: time,
            motion: motion
        )
        let standsVertically = kineticDirector.direction.staging == .vertical
            && ImmersiveKineticDirectionPolicy.suitsVerticalLayout(line.text)
        // 每个字唱到时动得不一样（两三种动作轮着来，句尾和断句处是重点字），副歌时幅度大一些。
        let appearances = ImmersiveKineticLyricsPolicy.appearances(
            for: tokens,
            exitStart: exitStart,
            at: time,
            motion: motion,
            choreography: choreography,
            accent: accent,
            strikes: kineticDirector.strikes(for: line, tokens: tokens),
            vertical: standsVertically,
            intensity: kineticDirector.latestDrive.climaxLevel
        )
        return VStack(spacing: fontSize * 0.28) {
            Group {
                if standsVertically {
                    kineticColumns(
                        tokens: tokens,
                        appearances: appearances,
                        width: width,
                        overhang: overhang,
                        extrusion: extrusion
                    )
                } else {
                    ImmersiveKineticLyricText(
                        tokens: tokens,
                        appearances: appearances,
                        fontSize: fontSize,
                        lineLimit: kineticMaximumLines,
                        glowColor: palette.primary,
                        overhangRatio: overhang,
                        extrusion: extrusion
                    )
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: PMString("immersive_current_lyric_accessibility", line.text)))

            ForEach(line.background) { background in
                let backing = ImmersiveKineticLyricsPolicy.tokens(
                    text: background.text,
                    syllables: background.syllables,
                    lineStart: background.startTime,
                    lineEnd: background.endTime
                )
                if !backing.isEmpty {
                    ImmersiveKineticLyricText(
                        tokens: backing,
                        appearances: ImmersiveKineticLyricsPolicy.appearances(
                            for: backing,
                            exitStart: exitStart,
                            at: time,
                            motion: motion,
                            choreography: choreography,
                            accent: accent
                        ),
                        fontSize: fontSize * 0.6,
                        lineLimit: 2,
                        glowColor: palette.primary
                    )
                    .opacity(0.78)
                    .accessibilityHidden(true)
                }
                kineticCompanions(background.companions, fontSize: fontSize * 0.7, appearance: companion, time: time, availableWidth: width)
            }

            kineticCompanions(line.companions, fontSize: fontSize, appearance: companion, time: time, availableWidth: width)
        }
        .frame(width: width)
        .environment(\.layoutDirection, layoutDirection(for: line))
        .modifier(ImmersiveKineticLineMotion(
            transform: scrolls ? .identity : kineticLineTransform(move, enterStart: enterStart, exitStart: exitStart, at: time),
            side: move.side,
            width: width,
            fontSize: fontSize
        ))
    }

    // MARK: - 13. 水彩绘本

    /// 纸面、水彩、封面和墨线都在 `ImmersiveWatercolorStoryScene`；歌词带里的字照旧走舞台自己的当前句加下一句
    /// （`albumFlowLyrics`），逐字扫光、译文、从右往左和歌词字体都不变，场景只把白字乘成墨色。
    private var watercolorStoryScene: some View {
        ImmersiveWatercolorStoryScene(
            metrics: metrics,
            platform: platform,
            palette: palette,
            title: track.title,
            subtitle: track.subtitle,
            songKey: "\(track.title)\u{1F}\(track.artist)\u{1F}\(track.album)",
            insets: EdgeInsets(top: topInset, leading: leadingInset, bottom: bottomInset, trailing: trailingInset),
            hasLyrics: hasStageLyrics,
            isAnimating: sceneIsAnimating,
            isResting: isResting,
            levelsProvider: scheduledSpectrumProvider,
            lyrics: { fonts, width in albumFlowLyrics(fonts: fonts, width: width) },
            artwork: artwork
        )
    }

    // MARK: - 14. 水彩小剧场

    /// 布景、纸偶和表演都在 `ImmersiveWatercolorTheaterScene`；歌词带里的字照旧走舞台自己的当前句加下一句
    /// （`albumFlowLyrics`）。当前句的时间交给判定层：有歌词时按它判断在不在唱、选镜头和意象。
    private var watercolorTheaterScene: some View {
        let current = hasStageLyrics ? resolvedCurrentStageLyric : nil
        let cue: ImmersiveTheaterLyricCue? = current.flatMap { line in
            guard line.id >= 0, let start = line.startTime else { return nil }
            return ImmersiveTheaterLyricCue(id: line.id, text: line.text, start: start, end: line.endTime)
        }
        // 设置页预览、效果抽屉只有一份不动的示意频谱：当作读不到频谱，角色按固定拍子摇，不会因为没有鼓点飘起来。
        // 分开赋值:三目里那个空闭包会被推成 @Sendable,连带要求舞台的频谱读取也是 @Sendable。
        let theaterLevels: @MainActor () -> [CGFloat]
        if levelsProvider == nil {
            theaterLevels = { [] }
        } else {
            theaterLevels = scheduledSpectrumProvider
        }
        return ImmersiveWatercolorTheaterScene(
            metrics: metrics,
            platform: platform,
            palette: palette,
            title: track.title,
            subtitle: track.subtitle,
            songKey: "\(track.title)\u{1F}\(track.artist)\u{1F}\(track.album)",
            insets: EdgeInsets(top: topInset, leading: leadingInset, bottom: bottomInset, trailing: trailingInset),
            hasLyrics: hasStageLyrics,
            lyricCue: cue,
            firstLyricStart: lyricWindow.first(where: { $0.id == 0 })?.startTime,
            elapsed: track.elapsed,
            duration: track.duration,
            playbackTime: playbackTime,
            isPlaying: track.isPlaying,
            motionAllowed: !reduceMotion && isRenderingActive && !isLowPower,
            isResting: isResting,
            levelsProvider: theaterLevels,
            pokes: theaterPokes,
            lyrics: { fonts, width in albumFlowLyrics(fonts: fonts, width: width) }
        )
    }

    // MARK: - 只放歌词（沙画、萤火、神经共鸣的非竖屏）

    /// 只放歌词那一列的竖直中心：内容区上沿到控件让出的那一段之间的正中。
    private var lyricsOnlyCenterY: CGFloat {
        topInset + max(metrics.size.height - bottomInset - topInset, 0) / 2
    }

    /// 这首歌有能显示的歌词（间奏里暂时没有当前句也算）；只有「暂无歌词」「正在加载」这类占位时为 false。
    private var hasStageLyrics: Bool {
        if lyricInterlude { return true }
        if lyricWindow.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        return currentLyric?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// 这三个效果在非竖屏里不放封面、歌名与歌手，画面之外只有歌词：前后句压暗、当前句放大。
    /// 没有歌词时这里改放歌名与歌手；点出控件时歌词上方淡入一行「歌名 · 歌手」，控件藏起来就跟着藏，
    /// 歌词本身不挪位置。
    @ViewBuilder
    private func lyricsOnlyColumn(fontSize: CGFloat, width: CGFloat, alignment: TextAlignment) -> some View {
        let horizontal: HorizontalAlignment = alignment == .center ? .center : .leading
        let frameAlignment = Alignment(horizontal: horizontal, vertical: .center)
        if hasStageLyrics {
            focusedLyrics(alignment: alignment, proposedCurrentFontSize: fontSize, availableWidth: width)
                .frame(width: width, alignment: frameAlignment)
                .overlay(alignment: Alignment(horizontal: horizontal, vertical: .top)) {
                    lyricsOnlyEyebrow(alignment: alignment)
                        .frame(width: width, alignment: frameAlignment)
                        .alignmentGuide(.top) { $0[.bottom] + metrics.s(platform == .tvOS ? 26 : 16) }
                        .opacity(showsPlaybackProgress ? 1 : 0)
                        .animation(.easeInOut(duration: 0.3), value: showsPlaybackProgress)
                }
        } else {
            titleBlock(size: fontSize * 1.5, weight: .semibold, maxWidth: width, alignment: horizontal)
                .frame(width: width, alignment: frameAlignment)
        }
    }

    private func lyricsOnlyEyebrow(alignment: TextAlignment) -> some View {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return Text(verbatim: artist.isEmpty ? track.title : "\(track.title) · \(artist)")
            .font(.system(size: metrics.font(platform == .tvOS ? 22 : (metrics.isWide ? 17 : 13), minimum: 12), weight: .semibold))
            .foregroundStyle(ImmersiveStagePalette.text.opacity(0.62))
            .multilineTextAlignment(alignment)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .immersiveRestingText(isResting)
    }

    private var galleryTrackBlock: some View {
        VStack(alignment: .leading, spacing: metrics.s(platform == .tvOS ? 18 : 9)) {
            Text(verbatim: "\(PMString("ext.tv.nowPlaying.eyebrow")) · \(track.source.isEmpty ? track.album : track.source)")
                .font(.system(size: metrics.font(platform == .tvOS ? 18 : 10, minimum: 9), weight: .semibold, design: .monospaced))
                .tracking(metrics.f(1.8))
                .foregroundStyle(palette.primary.opacity(0.86))
                .lineLimit(1)
            titleBlock(
                size: metrics.s(platform == .tvOS ? 90 : (metrics.isPortrait ? 44 : 52)),
                weight: .light
            )
        }
        .immersiveRestingText(isResting)
    }

    // MARK: - 2. 流动声纹

    private var flowingLinesScene: some View {
        let diameter = metrics.isPortrait
            ? min(metrics.size.width * 0.54, metrics.size.height * 0.28)
            : min(metrics.size.height * 0.54, metrics.size.width * (metrics.isHandheldLandscape ? 0.37 : 0.34))
        let fieldCenter = metrics.isPortrait
            ? UnitPoint(x: 0.5, y: 0.42)
            : UnitPoint(x: 0.53, y: 0.44)

        return ZStack {
            LinearGradient(
                colors: [palette.secondary, ImmersiveStagePalette.obsidian.opacity(0.82)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            ImmersiveOrganicContourField(
                palette: palette,
                isAnimating: sceneIsAnimating,
                center: fieldCenter
            )
            ImmersiveVignette(color: .black, clearStop: 0.30, strength: 0.54)

            orbitingArtwork(diameter: diameter)
                .position(
                    x: metrics.size.width * fieldCenter.x,
                    y: metrics.size.height * fieldCenter.y
                )

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Spacer(minLength: 0)
                    threeLineLyrics(
                        alignment: .trailing,
                        fontSize: metrics.s(metrics.isPortrait ? 13 : (platform == .tvOS ? 27 : 17)),
                        availableWidth: metrics.size.width * (metrics.isPortrait ? 0.66 : 0.34)
                    )
                    .frame(
                        maxWidth: metrics.size.width * (metrics.isPortrait ? 0.66 : 0.34),
                        alignment: .trailing
                    )
                }
                Spacer()
                titleBlock(
                    size: metrics.s(metrics.isPortrait ? 44 : (platform == .tvOS ? 94 : 58)),
                    weight: .semibold,
                    maxWidth: metrics.isPortrait ? nil : metrics.size.width * 0.46
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
            // 歌词贴右上角,在效果、队列两颗圆钮底下。
            .padding(.top, cornerTopInset)
            .padding(.bottom, bottomInset + metrics.s(metrics.isPortrait ? 12 : 0))
        }
    }

    private func orbitingArtwork(diameter: CGFloat) -> some View {
        ZStack {
            ImmersiveOrbitRing(
                palette: palette,
                isAnimating: sceneIsAnimating,
                diameter: diameter * 1.16
            )
            rotatingCircularArtwork(diameter: diameter)
        }
        .frame(width: diameter * 1.16, height: diameter * 1.16)
    }

    private func formatAndLyric(fontSize: CGFloat, availableWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: metrics.s(12)) {
            // 规格这一行按比例缩到 10 号以下就认不出来了。
            Text(track.format.uppercased())
                .font(.system(size: max(fontSize, 10), weight: .semibold, design: .monospaced))
                .tracking(max(fontSize, 10) * 0.14)
                .foregroundStyle(ImmersiveStagePalette.text.opacity(0.78))
                .lineLimit(1)
            singleLyric(fontSize: fontSize * 1.08, availableWidth: availableWidth)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .immersiveRestingText(isResting)
    }

    // MARK: - 3. 环形声谱

    /// 环形声谱的可见外沿是 `radialArtwork` 里涟漪层的 1.4 倍直径，三层都按这个尺寸摆。
    private var radialRingSpanRatio: CGFloat { 1.4 }

    /// 竖屏：环在上、文字在下。其余视口：环贴前缘、整高居中，文字列从环的可见外沿
    /// 再留出间距、占满到后缘；控件在文字这一侧（`ImmersivePlayerView.showcaseControlAlignment`）。
    private var radialPulseScene: some View {
        let isPhoneLandscape = metrics.layout == .phoneLandscape
        let innerWidth = metrics.size.width - leadingInset - trailingInset
        let landscapeRingSpan = min(
            metrics.size.height - topInset - max(metrics.safeArea.bottom, metrics.s(14))
                - metrics.s(isPhoneLandscape ? 4 : 24),
            innerWidth * (isPhoneLandscape ? (metrics.isHandheldLandscape ? 0.50 : 0.44) : 0.42)
        )
        // Duo 内屏竖握比手机竖屏方正，按高度取的 0.46 让环把下面的歌名挤小；那里改成 0.36、间距收紧。
        let diameter = metrics.isPortrait
            ? min(metrics.size.height * (metrics.isHandheldPortrait ? 0.36 : 0.46), metrics.size.width * 0.88)
            : landscapeRingSpan / radialRingSpanRatio
        let ringSpan = diameter * radialRingSpanRatio
        let textLeading = leadingInset + ringSpan
            + metrics.s(isPhoneLandscape ? 32 : (platform == .tvOS ? 96 : 64))
        let textWidth = max(metrics.s(160), metrics.size.width - trailingInset - textLeading)
        let layers = ImmersiveLayerAblation.self
        return ZStack {
            if layers.shows("background") { palette.secondary } else { Color.black }
            if layers.shows("glow") {
                ImmersiveEnergyGlow(
                    levelsProvider: spectrumProvider,
                    palette: palette,
                    center: metrics.isPortrait ? .top : .leading,
                    radius: diameter * 1.2,
                    baseOpacity: 0.26,
                    reactiveOpacity: 0.34
                )
            }
            if layers.shows("vignette") {
                ImmersiveVignette(color: ImmersiveStagePalette.obsidian, clearStop: 0.34, strength: 0.46)
            }

            if metrics.isPortrait {
                VStack(spacing: metrics.s(metrics.isHandheldPortrait ? 14 : 28)) {
                    radialArtwork(diameter: diameter)
                    if layers.shows("text") {
                        titleBlock(size: metrics.s(43), weight: .semibold)
                        formatAndLyric(
                            fontSize: metrics.s(12),
                            availableWidth: metrics.size.width - leadingInset - trailingInset
                        )
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset + metrics.s(14))
                .padding(.bottom, bottomInset)
            } else {
                radialArtwork(diameter: diameter)
                    .position(x: leadingInset + ringSpan / 2, y: metrics.size.height / 2)

                if layers.shows("text") {
                    VStack(alignment: .leading, spacing: metrics.s(18)) {
                        titleBlock(
                            size: metrics.s(isPhoneLandscape ? 46 : (platform == .tvOS ? 94 : 60)),
                            weight: .semibold
                        )
                        formatAndLyric(
                            fontSize: metrics.s(platform == .tvOS ? 23 : 14),
                            availableWidth: textWidth
                        )
                    }
                    .frame(width: textWidth, alignment: .leading)
                    .position(x: textLeading + textWidth / 2, y: metrics.size.height / 2)
                }
            }
        }
    }

    /// 三层都显式按可见外沿定尺寸，不靠 ZStack 把画布撑到涟漪层的大小。
    private func radialArtwork(diameter: CGFloat) -> some View {
        let barWidth = max(1.4, metrics.f(platform == .tvOS ? 5 : 3))
        let span = diameter * radialRingSpanRatio
        // 光晕那层整块模糊，每次频谱发布都要重新模糊。电视上按一半尺寸画、模糊完再放大回去：
        // 要模糊的像素只剩四分之一，光晕本来就是虚的，看不出差别。
        let glowScale: CGFloat = platform == .tvOS ? 0.5 : 1
        let layers = ImmersiveLayerAblation.self
        return ZStack {
            if layers.shows("ripples") {
                ImmersiveBassRipples(
                    levelsProvider: scheduledSpectrumProvider,
                    palette: palette,
                    isAnimating: sceneIsAnimating,
                    startRatio: 0.60 / radialRingSpanRatio
                )
                .frame(width: span, height: span)
            }

            if layers.shows("blurredring") {
                ImmersiveSpectrumRingHost(
                    levelsProvider: spectrumProvider,
                    barWidth: barWidth * glowScale,
                    isAnimating: sceneIsAnimating,
                    tint: palette.primary,
                    isPlaying: decorativeClockIsActive
                )
                .frame(width: span * glowScale, height: span * glowScale)
                .blur(radius: max(4, metrics.f(12)) * glowScale)
                .scaleEffect(1 / glowScale)
                .frame(width: span, height: span)
                .opacity(0.9)
            }

            if layers.shows("ring") {
                ImmersiveSpectrumRingHost(
                    levelsProvider: spectrumProvider,
                    barWidth: barWidth,
                    isAnimating: sceneIsAnimating,
                    tint: palette.primary,
                    isPlaying: decorativeClockIsActive
                )
                .frame(width: span, height: span)
            }

            if layers.shows("artwork") {
                rotatingCircularArtwork(diameter: diameter * 0.60)
            }
        }
        .frame(width: diameter, height: diameter)
    }

    // MARK: - 4. 黑胶唱机

    private var vinylDeckScene: some View {
        let isCompactDisc = discStyle == .compactDisc
        let layout = ImmersiveDiscGeometry.layout(
            metrics: metrics, platform: platform, controlsInset: controlsInset, hasTonearm: true
        )
        let recordFrame = layout.frame(at: discPosition)
        let compactText = discFullTextHeight > layout.textBounds.height + 0.5 // 完整版放不下才用紧凑版
        return ZStack(alignment: .topLeading) {
            LinearGradient(
                colors: [palette.secondary.opacity(0.96), ImmersiveStagePalette.obsidian],
                startPoint: .top, endPoint: .bottom
            )
            RadialGradient(
                colors: [palette.primary.opacity(0.34), .clear],
                center: UnitPoint(x: recordFrame.midX / max(metrics.size.width, 1),
                                  y: recordFrame.midY / max(metrics.size.height, 1)),
                startRadius: 0, endRadius: layout.diameter * 1.1
            )
            ImmersiveVignette(color: .black, clearStop: 0.20, strength: 0.70)
            turntable(diameter: layout.diameter, isCompactDisc: isCompactDisc)
                .position(x: recordFrame.midX, y: recordFrame.midY)
            // 不用 ViewThatFits:Swift 6 异步排版在后台线程量候选会调 discText 里 ForEach 的闭包而断言闪退。紧凑时另藏一份完整版接着量高,放得下再换回。
            discText(width: layout.textBounds.width, compact: compactText)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if !compactText { discFullTextHeight = $0 } }
                .background { if compactText { discText(width: layout.textBounds.width, compact: false).hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { discFullTextHeight = $0 } } }
                .frame(width: layout.textBounds.width, height: layout.textBounds.height, alignment: metrics.isPortrait ? .topLeading : .leading)
                .position(x: layout.textBounds.midX, y: layout.textBounds.midY)
        }
    }

    private func discText(width: CGFloat, compact: Bool) -> some View {
        let isTV = platform == .tvOS
        let titleSize = metrics.font(metrics.isWide ? (isTV ? 74 : 52) : 30, minimum: 22) * (compact ? 0.86 : 1)
        let detailSize = metrics.font(metrics.isWide ? (isTV ? 25 : 19) : 14, minimum: 13)
        let lyricSize = metrics.font(metrics.isWide ? (isTV ? 46 : 34) : 22, minimum: 18) * (compact ? 0.86 : 1)
        let sectionGap = metrics.s(metrics.isWide ? (isTV ? 48 : 36) : 24) * (compact ? 0.6 : 1)
        let lines = resolvedFocusLyrics.filter { !compact || $0.offset >= 0 }
        return VStack(alignment: .leading, spacing: sectionGap) {
            VStack(alignment: .leading, spacing: detailSize * 0.65) {
                Text(track.title)
                    .font(.system(size: titleSize, weight: .semibold))
                    .tracking(-titleSize * 0.02)
                    .lineSpacing(titleSize * 0.12)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                Text(track.subtitle)
                    .font(.system(size: detailSize))
                    .foregroundStyle(ImmersiveStagePalette.text.opacity(0.66))
                    .lineSpacing(detailSize * 0.22)
                    .lineLimit(compact ? 1 : 2)
                Text(track.format.uppercased())
                    .font(.system(size: detailSize * 0.76, weight: .medium, design: .monospaced))
                    .tracking(detailSize * 0.06)
                    .foregroundStyle(ImmersiveStagePalette.text.opacity(0.44))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            VStack(alignment: .leading, spacing: lyricSize * (compact ? 0.4 : 0.6)) {
                ForEach(lines) { line in
                    lyricLine(line, fontSize: line.isActive ? lyricSize : lyricSize * 0.72,
                              lineLimit: line.isActive ? (compact ? 2 : 3) : 1,
                              textAlignment: .leading, availableWidth: width)
                        .lineSpacing(lyricSize * 0.2)
                        .frame(maxWidth: .infinity, alignment: writingDirection(for: line) == .rightToLeft ? .trailing : .leading)
                }
            }
        }
        .frame(width: width, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .immersiveRestingText(isResting)
    }

    private func turntable(diameter: CGFloat, isCompactDisc: Bool) -> some View {
        let width = diameter * 1.14
        return ZStack(alignment: .topLeading) {
            ImmersiveVinylRecord(
                palette: palette,
                isSpinning: decorativeClockIsActive,
                reduceMotion: reduceMotion,
                diameter: diameter,
                face: discFace,
                isCompactDisc: isCompactDisc
            ) { side in
                artwork(side)
            }
            if !isCompactDisc {
                ImmersiveVinylTonearm(
                    recordDiameter: diameter,
                    isPlaying: track.isPlaying,
                    tint: palette.primary
                )
            }
        }
        .frame(width: width, height: diameter, alignment: .topLeading)
        .animation(.easeInOut(duration: reduceMotion ? 0 : 0.3), value: discStyle)
    }

    // MARK: - 5. 星夜极光

    /// 文字都落在下方深色地面上，大标题不压在最亮的极光带里；星空与流星在上半幅。
    private var auroraVeilScene: some View {
        ZStack {
            ImmersiveAuroraCurtains(palette: palette, isAnimating: sceneIsAnimating)
            ImmersiveVignette(color: ImmersiveStagePalette.obsidian, clearStop: 0.34, strength: 0.46)

            if metrics.isPortrait {
                VStack(alignment: .leading, spacing: metrics.s(16)) {
                    compactHeader(artSide: metrics.s(64))
                    Spacer()
                    titleBlock(size: metrics.s(40), weight: .semibold)
                    singleLyric(fontSize: metrics.s(20))
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, cornerTopInset)
                .padding(.bottom, bottomInset + metrics.s(16))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    compactHeader(artSide: metrics.s(platform == .tvOS ? 100 : 66))
                    Spacer()
                    HStack(alignment: .bottom, spacing: metrics.s(48)) {
                        titleBlock(
                            size: metrics.s(platform == .tvOS ? 90 : 58),
                            weight: .semibold,
                            maxWidth: metrics.size.width * 0.40
                        )
                        Spacer(minLength: 0)
                        singleLyric(
                            fontSize: metrics.s(platform == .tvOS ? 30 : 20),
                            availableWidth: metrics.size.width * 0.36
                        )
                        .frame(maxWidth: metrics.size.width * 0.36, alignment: .leading)
                    }
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, cornerTopInset)
                .padding(.bottom, bottomInset)
            }
        }
    }

    // MARK: - 6. 声场地平线

    /// 舞台式构图：封面居中立在发光地平线上，频谱天际线在它身后升起，
    /// 标题与歌词居中排在封面上方。
    private var spectrumHorizonScene: some View {
        let isPhoneLandscape = metrics.layout == .phoneLandscape
        let horizonY = metrics.size.height - bottomInset + metrics.s(6)
        let side = metrics.isPortrait
            ? min(metrics.size.width * 0.58, metrics.size.height * (metrics.isHandheldPortrait ? 0.32 : 0.28))
            : (isPhoneLandscape
                ? (metrics.isHandheldLandscape
                    ? min(metrics.size.height * 0.40, metrics.size.width * 0.28)
                    : min(metrics.size.height * 0.34, metrics.size.width * 0.22))
                : min(metrics.size.height * 0.40, metrics.size.width * 0.26))
        let barHeight = metrics.size.height * (metrics.isPortrait ? 0.20 : 0.24)
        let textRegionTop = topInset
        let textRegionHeight = max(1, horizonY - side - metrics.s(16) - textRegionTop)
        let textWidth = metrics.isPortrait ? nil : metrics.size.width * 0.64

        return ZStack {
            LinearGradient(
                colors: [palette.secondary.opacity(0.92), ImmersiveStagePalette.obsidian],
                startPoint: .top,
                endPoint: .bottom
            )
            ImmersiveEnergyGlow(
                levelsProvider: spectrumProvider,
                palette: palette,
                center: UnitPoint(x: 0.5, y: horizonY / max(metrics.size.height, 1)),
                radius: max(metrics.size.width, metrics.size.height) * 0.55,
                baseOpacity: 0.14,
                reactiveOpacity: 0.30
            )
            ImmersiveSpectrumSkyline(
                levelsProvider: spectrumProvider,
                palette: palette,
                horizonY: horizonY,
                maxBarHeight: barHeight
            )
            ImmersiveVignette(color: ImmersiveStagePalette.obsidian, clearStop: 0.30, strength: 0.42)

            artworkPlate(side: side, radius: metrics.f(metrics.isPortrait ? 16 : 20))
                .position(x: metrics.size.width / 2, y: horizonY - side / 2)

            VStack(spacing: metrics.s(14)) {
                titleBlock(
                    size: metrics.s(metrics.isPortrait ? 40 : (isPhoneLandscape ? 34 : (platform == .tvOS ? 84 : 56))),
                    weight: .semibold,
                    maxWidth: textWidth,
                    alignment: .center
                )
                singleLyric(
                    fontSize: metrics.s(metrics.isPortrait ? 16 : (isPhoneLandscape ? 16 : (platform == .tvOS ? 30 : 19))),
                    availableWidth: textWidth,
                    alignment: .center
                )
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
            .frame(width: metrics.size.width, height: textRegionHeight, alignment: .center)
            .position(x: metrics.size.width / 2, y: textRegionTop + textRegionHeight / 2)
        }
    }

    // MARK: - 7. 星尘律动

    /// 横屏时文字在左、发射粒子的圆形封面在右；竖屏封面居中在上，文字在下。
    private var particleBloomScene: some View {
        let diameter = metrics.isPortrait
            ? min(metrics.size.width * 0.56, metrics.size.height * 0.28)
            : min(metrics.size.height * 0.52, metrics.size.width * (metrics.isHandheldLandscape ? 0.36 : 0.30))
        let availableTop = topInset
        let availableBottom = metrics.size.height - bottomInset
        let emitter = metrics.isPortrait
            ? UnitPoint(
                x: 0.5,
                y: (availableTop + metrics.s(20) + diameter / 2) / max(metrics.size.height, 1)
            )
            : UnitPoint(
                x: (metrics.size.width - trailingInset - diameter / 2) / max(metrics.size.width, 1),
                y: (availableTop + (availableBottom - availableTop) / 2) / max(metrics.size.height, 1)
            )

        return ZStack {
            LinearGradient(
                colors: [palette.secondary.opacity(0.94), ImmersiveStagePalette.obsidian],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            ImmersiveParticleField(
                levelsProvider: scheduledSpectrumProvider,
                palette: palette,
                isAnimating: sceneIsAnimating,
                emitter: emitter
            )
            ImmersiveVignette(color: ImmersiveStagePalette.obsidian, clearStop: 0.26, strength: 0.52)

            if metrics.isPortrait {
                VStack(alignment: .leading, spacing: metrics.s(26)) {
                    pulsingArtwork(diameter: diameter)
                        .frame(maxWidth: .infinity, alignment: .center)
                    titleBlock(size: metrics.s(42), weight: .semibold)
                    formatAndLyric(
                        fontSize: metrics.s(13),
                        availableWidth: metrics.size.width - leadingInset - trailingInset
                    )
                    Spacer(minLength: 0)
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset + metrics.s(20))
                .padding(.bottom, bottomInset)
            } else {
                HStack(spacing: metrics.s(platform == .tvOS ? 88 : 54)) {
                    VStack(alignment: .leading, spacing: metrics.s(18)) {
                        titleBlock(size: metrics.s(platform == .tvOS ? 92 : 58), weight: .semibold)
                        formatAndLyric(
                            fontSize: metrics.s(platform == .tvOS ? 23 : 14),
                            availableWidth: metrics.size.width * 0.40
                        )
                    }
                    .frame(maxWidth: metrics.size.width * 0.40, alignment: .leading)
                    Spacer(minLength: 0)
                    pulsingArtwork(diameter: diameter)
                }
                .padding(.leading, leadingInset)
                .padding(.trailing, trailingInset)
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
            }
        }
    }

    private func pulsingArtwork(diameter: CGFloat) -> some View {
        ImmersivePulsingArtwork(
            levelsProvider: spectrumProvider,
            palette: palette,
            diameter: diameter,
            artwork: artwork
        )
    }

    // MARK: - Shared content

    private func compactHeader(artSide: CGFloat) -> some View {
        HStack(spacing: metrics.s(platform == .tvOS ? 22 : 13)) {
            artworkPlate(side: artSide, radius: metrics.f(8))
            VStack(alignment: .leading, spacing: metrics.s(5)) {
                Text(track.artist)
                    .font(.system(size: metrics.font(platform == .tvOS ? 25 : 14, minimum: 13), weight: .semibold))
                    .lineLimit(1)
                Text(track.album.uppercased())
                    .font(.system(size: metrics.font(platform == .tvOS ? 16 : 9, minimum: 9), weight: .medium, design: .monospaced))
                    .tracking(metrics.f(1.7))
                    .foregroundStyle(ImmersiveStagePalette.text.opacity(0.52))
                    .lineLimit(1)
            }
        }
        .immersiveRestingText(isResting)
    }

    private func titleBlock(
        size: CGFloat,
        weight: Font.Weight,
        maxWidth: CGFloat? = nil,
        alignment: HorizontalAlignment = .leading
    ) -> some View {
        let textAlignment: TextAlignment = alignment == .center
            ? .center
            : (alignment == .trailing ? .trailing : .leading)
        return VStack(alignment: alignment, spacing: metrics.s(8)) {
            Text(track.title)
                .font(.system(size: size, weight: weight))
                .tracking(-size * 0.028)
                .multilineTextAlignment(textAlignment)
                .lineLimit(2)
                .minimumScaleFactor(0.44)
            Text(track.subtitle)
                .font(.system(size: max(size * 0.27, metrics.font(12, minimum: 13)), weight: .regular))
                .foregroundStyle(ImmersiveStagePalette.text.opacity(0.62))
                .multilineTextAlignment(textAlignment)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(
            maxWidth: maxWidth ?? .infinity,
            alignment: Alignment(horizontal: alignment, vertical: .center)
        )
        .immersiveRestingText(isResting)
    }

    private func artworkPlate(side: CGFloat, radius: CGFloat) -> some View {
        ImmersiveArtworkPlate(
            side: side,
            cornerRadius: radius,
            glowColor: palette.primary,
            artwork: artwork
        )
    }

    private func portraitArtworkPlate(side: CGFloat, radius: CGFloat) -> some View {
        artworkPlate(side: side, radius: radius)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    /// 旋转角取自同一时钟：暂停时停在当前角度，恢复时从原处继续，不会跳回起点。
    private func rotatingCircularArtwork(diameter: CGFloat) -> some View {
        TimelineView(.animation(
            minimumInterval: frameRate.minimumInterval(base: 1 / 24),
            paused: !sceneIsAnimating
        )) { context in
            let seconds = context.date.timeIntervalSinceReferenceDate * motionIntensity.speed
            let angle = reduceMotion ? 0 : seconds.truncatingRemainder(dividingBy: 22) / 22 * 360
            artwork(diameter)
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.18), lineWidth: 1) }
                .shadow(color: palette.primary.opacity(0.38), radius: diameter * 0.12)
                .rotationEffect(.degrees(angle))
        }
        .frame(width: diameter, height: diameter)
    }

    private func singleLyric(
        fontSize: CGFloat,
        availableWidth: CGFloat? = nil,
        alignment: TextAlignment = .leading
    ) -> some View {
        focusedLyrics(
            alignment: alignment,
            proposedCurrentFontSize: fontSize,
            availableWidth: availableWidth
        )
    }

    private func threeLineLyrics(
        alignment: TextAlignment,
        fontSize: CGFloat,
        availableWidth: CGFloat? = nil
    ) -> some View {
        focusedLyrics(
            alignment: alignment,
            proposedCurrentFontSize: fontSize * 1.16,
            availableWidth: availableWidth
        )
    }

    private func focusedLyrics(
        alignment: TextAlignment,
        proposedCurrentFontSize: CGFloat,
        availableWidth: CGFloat?
    ) -> some View {
        let lines = resolvedFocusLyrics
        let width = max(
            1,
            availableWidth ?? (metrics.size.width - leadingInset - trailingInset)
        )
        let typography = ImmersiveLyricTypographyPolicy.metrics(
            for: resolvedCurrentLyric,
            canvasWidth: metrics.size.width,
            canvasHeight: metrics.size.height,
            availableWidth: width,
            platform: lyricDisplayPlatform
        )
        let currentFontSize = max(proposedCurrentFontSize, CGFloat(typography.currentFontSize))
        let adjacentFontSize = max(
            CGFloat(typography.adjacentFontSize),
            min(currentFontSize * 0.64, proposedCurrentFontSize)
        )
        let stackAlignment: HorizontalAlignment = alignment == .trailing
            ? .trailing
            : (alignment == .center ? .center : .leading)
        return VStack(alignment: stackAlignment, spacing: CGFloat(typography.verticalSpacing)) {
            ForEach(lines) { line in
                let direction = writingDirection(for: line)
                let resolvedAlignment: TextAlignment = direction == .rightToLeft
                    ? .leading
                    : alignment
                let frameAlignment: Alignment = resolvedAlignment == .trailing
                    ? .trailing
                    : (resolvedAlignment == .center
                        ? .center
                        : (direction == .rightToLeft ? .trailing : .leading))
                lyricLine(
                    line,
                    fontSize: line.isActive ? currentFontSize : adjacentFontSize,
                    lineLimit: line.isActive
                        ? typography.currentLineLimit
                        : typography.adjacentLineLimit,
                    textAlignment: resolvedAlignment,
                    availableWidth: width
                )
                .frame(maxWidth: .infinity, alignment: frameAlignment)
            }
        }
        .frame(
            maxWidth: width,
            alignment: Alignment(horizontal: stackAlignment, vertical: .center)
        )
        .animation(
            .easeOut(duration: lyricsMotionEnabled && !reduceMotion ? 0.28 : 0.01),
            value: resolvedCurrentLyric
        )
        .immersiveRestingText(isResting)
    }

    @ViewBuilder
    private func kineticCompanions(
        _ items: [ImmersiveStageCompanion],
        fontSize: CGFloat,
        appearance: ImmersiveKineticLyricsPolicy.Appearance,
        time: TimeInterval,
        availableWidth: CGFloat
    ) -> some View {
        ForEach(items.indices, id: \.self) { slot in
            let item = items[slot]
            Group {
                if #available(tvOS 18.0, *), let syllables = item.syllables {
                    ImmersiveSyllableCrestText(
                        syllables: syllables,
                        time: time,
                        fontSize: fontSize * 0.42,
                        lineLimit: 2,
                        textAlignment: .center,
                        isRightToLeft: item.writingDirection == .rightToLeft,
                        glowColor: palette.primary,
                        showsCrest: false,
                        availableWidth: availableWidth,
                        fontWeight: .medium,
                        foregroundColor: ImmersiveStagePalette.text.opacity(0.84)
                    )
                } else {
                    lyricsTypeface.text(item.text, size: fontSize * 0.42, weight: .medium)
                        .foregroundStyle(ImmersiveStagePalette.text.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.72)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .opacity(appearance.opacity)
            .offset(y: CGFloat(appearance.offset) * fontSize * 0.5)
            .blur(radius: CGFloat(appearance.blur) * fontSize * 0.5)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    /// `availableWidth` 是这一句能占多宽：逐字浪尖按它先把字号算到放得下（见 `ImmersiveSyllableCrestText`）。
    private func lyricLine(_ line: ImmersiveStageLyric, fontSize: CGFloat, lineLimit: Int,
                           textAlignment: TextAlignment, availableWidth: CGFloat? = nil) -> some View {
        VStack(alignment: lyricStackAlignment(for: textAlignment), spacing: fontSize * 0.18) {
            leadLyricLine(
                line,
                fontSize: fontSize,
                lineLimit: lineLimit,
                textAlignment: textAlignment,
                availableWidth: availableWidth
            )
            ForEach(line.background) { background in
                backgroundLyricLine(
                    background,
                    isLineActive: line.isActive,
                    fontSize: fontSize * 0.7,
                    lineLimit: lineLimit,
                    textAlignment: textAlignment,
                    availableWidth: availableWidth
                )
                stageCompanions(background.companions, fontSize: fontSize * 0.7, isActive: line.isActive,
                                lineLimit: lineLimit, alignment: textAlignment, availableWidth: availableWidth)
            }
            stageCompanions(line.companions, fontSize: fontSize, isActive: line.isActive,
                            lineLimit: lineLimit, alignment: textAlignment, availableWidth: availableWidth)
        }
        .environment(\.layoutDirection, layoutDirection(for: line))
    }

    @ViewBuilder
    private func stageCompanions(
        _ items: [ImmersiveStageCompanion],
        fontSize: CGFloat,
        isActive: Bool,
        lineLimit: Int,
        alignment: TextAlignment,
        availableWidth: CGFloat? = nil
    ) -> some View {
        let companionSize = fontSize * 0.55
        ForEach(items.indices, id: \.self) { slot in
            let item = items[slot]
            if isActive, let syllables = item.syllables {
                TimelineView(.animation(
                    minimumInterval: reduceMotion ? 0.10 : frameRate.minimumInterval(base: 1 / 30),
                    paused: !playbackClockIsActive || isResting
                )) { _ in
                    let now = playbackTime?() ?? track.elapsed
                    if #available(tvOS 18.0, *) {
                        ImmersiveSyllableCrestText(
                            syllables: syllables,
                            time: now,
                            fontSize: companionSize,
                            lineLimit: lineLimit,
                            textAlignment: alignment,
                            isRightToLeft: item.writingDirection == .rightToLeft,
                            glowColor: palette.primary,
                            showsCrest: false,
                            availableWidth: availableWidth,
                            fontWeight: .medium,
                            foregroundColor: ImmersiveStagePalette.text.opacity(0.76)
                        )
                    } else {
                        let progress = ImmersiveLyricHighlightProgressPolicy.progress(in: syllables, at: now)
                        let baseText = lyricsTypeface.text(item.text, size: companionSize, weight: .medium)
                            .multilineTextAlignment(alignment)
                            .lineLimit(lineLimit)
                            .minimumScaleFactor(0.72)
                            .fixedSize(horizontal: false, vertical: true)
                        baseText
                            .foregroundStyle(ImmersiveStagePalette.text.opacity(0.32))
                            .overlay {
                                baseText
                                    .foregroundStyle(ImmersiveStagePalette.text.opacity(0.76))
                                    .mask {
                                        ImmersiveLyricFillMask(
                                            progress: min(1, max(0, progress)),
                                            text: item.text,
                                            fontSize: companionSize,
                                            isRightToLeft: item.writingDirection == .rightToLeft
                                        )
                                    }
                            }
                    }
                }
                .accessibilityHidden(true)
            } else {
                lyricsTypeface.text(item.text, size: companionSize, weight: .medium)
                    .foregroundStyle(ImmersiveStagePalette.text.opacity(isActive ? 0.62 : 0.34))
                    .multilineTextAlignment(alignment)
                    .lineLimit(lineLimit)
                    .minimumScaleFactor(0.72)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
    }

    private func lyricStackAlignment(for textAlignment: TextAlignment) -> HorizontalAlignment {
        switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    /// Backing vocals sweep on their own window while the lead line is on
    /// screen, and stay dim once the lead line has moved on.
    @ViewBuilder
    private func backgroundLyricLine(
        _ line: ImmersiveStageBackgroundLyric,
        isLineActive: Bool,
        fontSize: CGFloat,
        lineLimit: Int,
        textAlignment: TextAlignment,
        availableWidth: CGFloat? = nil
    ) -> some View {
        let stageLyric = ImmersiveStageLyric(
            id: line.id.hashValue,
            text: line.text,
            isActive: isLineActive,
            offset: 0,
            syllables: line.syllables,
            startTime: line.startTime,
            endTime: line.endTime,
            writingDirection: line.writingDirection
        )
        Group {
            if isLineActive, line.syllables != nil || hasLineTiming(stageLyric) {
                TimelineView(.animation(
                    minimumInterval: reduceMotion ? 0.10 : frameRate.minimumInterval(base: 1 / 30),
                    // 休憩时舞台文字已经淡出，逐字扫光不必再按帧画。
                    paused: !playbackClockIsActive || isResting
                )) { _ in
                    let now = playbackTime?() ?? track.elapsed
                    activeLyricText(
                        stageLyric,
                        fontSize: fontSize,
                        lineLimit: lineLimit,
                        textAlignment: textAlignment,
                        progress: activeLyricProgress(for: stageLyric, at: now),
                        time: now,
                        availableWidth: availableWidth
                    )
                }
            } else {
                lyricsTypeface.text(line.text, size: fontSize, weight: .medium)
                    .foregroundStyle(ImmersiveStagePalette.text.opacity(0.42))
                    .multilineTextAlignment(textAlignment)
                    .lineLimit(lineLimit)
                    .minimumScaleFactor(0.72)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
        .opacity(0.72)
        // The lead row already carries the spoken lyric, so the backing group
        // must not announce itself as a second "current lyric".
        .accessibilityHidden(true)
        .environment(\.layoutDirection, layoutDirection(for: stageLyric))
    }

    @ViewBuilder
    private func leadLyricLine(
        _ line: ImmersiveStageLyric,
        fontSize: CGFloat,
        lineLimit: Int,
        textAlignment: TextAlignment,
        availableWidth: CGFloat? = nil
    ) -> some View {
        Group {
            if line.isActive, line.syllables != nil || hasLineTiming(line) {
                TimelineView(.animation(
                    minimumInterval: reduceMotion ? 0.10 : frameRate.minimumInterval(base: 1 / 30),
                    // 休憩时舞台文字已经淡出，逐字扫光不必再按帧画。
                    paused: !playbackClockIsActive || isResting
                )) { _ in
                    let now = playbackTime?() ?? track.elapsed
                    activeLyricText(
                        line,
                        fontSize: fontSize,
                        lineLimit: lineLimit,
                        textAlignment: textAlignment,
                        progress: activeLyricProgress(for: line, at: now),
                        time: now,
                        availableWidth: availableWidth
                    )
                }
            } else if line.isActive {
                activeLyricText(
                    line,
                    fontSize: fontSize,
                    lineLimit: lineLimit,
                    textAlignment: textAlignment,
                    progress: line.fillProgress ?? 1
                )
            } else {
                lyricsTypeface.text(line.text, size: fontSize,
                                    weight: line.offset < 0 ? .regular : .medium)
                    .foregroundStyle(
                        ImmersiveStagePalette.text.opacity(line.offset < 0 ? 0.30 : 0.56)
                    )
                    .multilineTextAlignment(textAlignment)
                    .lineLimit(lineLimit)
                    .minimumScaleFactor(0.72)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
    }

    private func hasLineTiming(_ line: ImmersiveStageLyric) -> Bool {
        guard let start = line.startTime, let end = line.endTime else { return false }
        return start.isFinite && end.isFinite && end > start
    }

    private func activeLyricProgress(
        for line: ImmersiveStageLyric,
        at playbackTime: TimeInterval
    ) -> Double {
        if let fillProgress = line.fillProgress { return fillProgress }
        if let syllables = line.syllables {
            return ImmersiveLyricHighlightProgressPolicy.progress(
                in: syllables,
                at: playbackTime
            )
        }
        guard let start = line.startTime, let end = line.endTime else { return 1 }
        return ImmersiveLyricHighlightProgressPolicy.progress(
            from: start,
            to: end,
            at: playbackTime
        )
    }

    /// 当前句。逐字歌词走逐字浪尖（`ImmersiveSyllableCrestText`），逐行歌词和 tvOS 17 照旧整句扫光。
    @ViewBuilder
    private func activeLyricText(
        _ line: ImmersiveStageLyric,
        fontSize: CGFloat,
        lineLimit: Int,
        textAlignment: TextAlignment,
        progress: Double,
        time: TimeInterval? = nil,
        availableWidth: CGFloat? = nil
    ) -> some View {
        if #available(tvOS 18.0, *),
           line.fillProgress == nil,
           let syllables = line.syllables,
           let time {
            ImmersiveSyllableCrestText(
                syllables: syllables,
                time: time,
                fontSize: fontSize,
                lineLimit: lineLimit,
                textAlignment: textAlignment,
                isRightToLeft: writingDirection(for: line) == .rightToLeft,
                glowColor: palette.primary,
                showsCrest: syllableCrestIsAnimating,
                availableWidth: availableWidth
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: PMString(
                "immersive_current_lyric_accessibility",
                line.text
            )))
        } else {
            sweptLyricText(
                line,
                fontSize: fontSize,
                lineLimit: lineLimit,
                textAlignment: textAlignment,
                progress: progress
            )
        }
    }

    /// 逐字浪尖的浮起、放大与光。歌词动效关掉、减弱动态效果、省电档里只逐字亮起。
    private var syllableCrestIsAnimating: Bool {
        lyricsMotionEnabled && !reduceMotion && !isLowPower
    }

    private func sweptLyricText(
        _ line: ImmersiveStageLyric,
        fontSize: CGFloat,
        lineLimit: Int,
        textAlignment: TextAlignment,
        progress: Double
    ) -> some View {
        let clampedProgress = min(1, max(0, progress))
        let lineWritingDirection = writingDirection(for: line)
        let text = lyricsTypeface.text(line.text, size: fontSize, weight: .bold)
            .multilineTextAlignment(textAlignment)
            .lineLimit(lineLimit)
            .minimumScaleFactor(0.72)
            .fixedSize(horizontal: false, vertical: true)

        return text
            .foregroundStyle(ImmersiveStagePalette.ink.opacity(0.64))
            .overlay {
                text
                    .foregroundStyle(LinearGradient(
                        colors: [ImmersiveStagePalette.ink, palette.primary, ImmersiveStagePalette.ink],
                        startPoint: .leading,
                        endPoint: .trailing
                    ))
                    .mask {
                        ImmersiveLyricFillMask(
                            progress: clampedProgress,
                            text: line.text,
                            fontSize: fontSize,
                            isRightToLeft: lineWritingDirection == .rightToLeft
                        )
                    }
            }
            .shadow(color: palette.primary.opacity(0.34), radius: max(2, fontSize * 0.10))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: PMString(
                "immersive_current_lyric_accessibility",
                line.text
            )))
    }

    private var resolvedCurrentStageLyric: ImmersiveStageLyric? {
        guard !lyricInterlude else { return nil }
        if let active = lyricWindow.first(where: \.isActive),
           !active.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return active
        }
        if let currentLyric,
           !currentLyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ImmersiveStageLyric(
                id: Int.min + 1,
                text: currentLyric,
                isActive: true,
                offset: 0,
                fillProgress: 1
            )
        }
        let placeholder = lyricsPlaceholder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !placeholder.isEmpty else { return nil }
        return ImmersiveStageLyric(
            id: Int.min,
            text: placeholder,
            isActive: true,
            offset: 0,
            fillProgress: 1
        )
    }

    private var resolvedCurrentLyric: String {
        resolvedCurrentStageLyric?.text ?? ""
    }

    private var resolvedFocusLyrics: [ImmersiveStageLyric] {
        guard let current = resolvedCurrentStageLyric else { return [] }
        let currentKey = ImmersiveTypographyFieldPolicy.normalizedKey(current.text)
        var seen = Set([currentKey])
        let candidates = lyricWindow
            .filter { !$0.isActive && (-1...1).contains($0.offset) }
            .sorted { $0.offset < $1.offset }
            .filter { line in
                let key = ImmersiveTypographyFieldPolicy.normalizedKey(line.text)
                return !key.isEmpty && seen.insert(key).inserted
            }
        let previous = candidates.last { $0.offset < 0 }
        let next = candidates.first { $0.offset > 0 }
        return [previous, current, next].compactMap { $0 }
    }

    private var persistentOverlay: some View {
        ZStack {
            if showsClock {
                ImmersiveStageClock(
                    showsDate: metrics.isWide,
                    timeSize: metrics.font(platform == .tvOS ? 44 : 25, minimum: 18),
                    dateSize: metrics.font(platform == .tvOS ? 16 : 10, minimum: 9)
                )
                .padding(.top, max(metrics.safeArea.top, metrics.s(platform == .tvOS ? 66 : 24)))
                .padding(.trailing, max(metrics.safeArea.trailing, metrics.s(platform == .tvOS ? 92 : 28)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

}

/// 把一个场景的构造推迟到这一层自己的 `body` 里，由 SwiftUI 单独求值。
///
/// Debug（-Onone）构建不复用栈槽：`scene` 这个多路 switch 会给每个场景、每层
/// 条件包装都预留一份栈，没走到的分支也照样留。播放页同样形状的 switch 已经在 iPhone
/// 主线程 1MB 的栈上撞过保护页（见 `NowPlayingDeferredContent`）。包进这一层后
/// `scene` 只持有一个闭包大小的值，场景本身等这一层更新时才构造。
private struct ImmersiveStageDeferredScene<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}

/// Keeps the high-frequency playback clock inside the tiny progress layer.
/// Theme backgrounds, artwork and lyrics remain unchanged between real content
/// updates instead of being rebuilt for every engine time sample.
private struct ImmersiveHairlinePlaybackProgress: View {
    let initialElapsed: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    let playbackTime: (@MainActor () -> TimeInterval)?
    let height: CGFloat
    let accent: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !isPlaying)) { _ in
            ImmersiveHairlineProgress(
                fraction: ImmersivePlaybackClock.fraction(
                    elapsed: playbackTime?() ?? initialElapsed,
                    duration: duration
                ),
                height: height,
                accent: accent
            )
        }
    }
}

/// 频谱环的取数宿主：把 bandLevels 的读取限制在这一层，环本体仍收静态数组。
/// 量全屏效果 GPU 开销用的开关:启动环境 `PRIMUSE_IMMERSIVE_HIDE_LAYERS` 写要去掉的层(逗号分隔),
/// 环形声谱认 background、glow、vignette、ripples、blurredring(模糊的那层光环)、ring、artwork、text。同曲同温交替录原版和
/// 去掉某一层的版本,看 GPU 和系统画面交换怎么变。性能要在 Release 包里量(Debug 包里绘制慢十几倍),
/// 所以 Release 也读;只看启动环境,界面里碰不到。
enum ImmersiveLayerAblation {
    static let hidden: Set<String> = {
        let raw = ProcessInfo.processInfo.environment["PRIMUSE_IMMERSIVE_HIDE_LAYERS"] ?? ""
        let names = Set(raw.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }.filter { !$0.isEmpty })
        if !names.isEmpty {
            plog("🧪 Immersive layers hidden: \(names.sorted().joined(separator: ","))")
        }
        return names
    }()

    static func shows(_ layer: String) -> Bool {
        hidden.isEmpty || !hidden.contains(layer)
    }
}

private struct ImmersiveSpectrumRingHost: View {
    let levelsProvider: @MainActor () -> [CGFloat]
    let barWidth: CGFloat
    let isAnimating: Bool
    let tint: Color
    let isPlaying: Bool

    var body: some View {
        ImmersiveSpectrumRing(
            levels: levelsProvider(),
            barWidth: barWidth,
            isAnimating: isAnimating,
            tint: tint,
            isPlaying: isPlaying
        )
    }
}

private enum ImmersivePlaybackClock {
    static func elapsed(_ value: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return 0 }
        let clamped = max(0, value)
        return duration > 0 ? min(clamped, duration) : clamped
    }

    static func fraction(elapsed: TimeInterval, duration: TimeInterval) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return min(max(elapsed / duration, 0), 1)
    }

    static func timeString(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "0:00" }
        let value = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

// MARK: - 封面流(#191)

/// 封面流的几何：舞台画面与全屏页的拖动、点按判定（点抽出来的那张 = 播放 / 暂停或播放浏览中的那首，
/// 点书脊 = 把它抽出来）共用这一份，算法本身在 `AlbumFlowLayoutPolicy`。左右边距与舞台其他场景同一套取值。
enum ImmersiveAlbumFlowGeometry {
    /// 架子下面那块歌词的字号与行数。歌词区的高度按它固定下来，换句时唱片不跟着上下跳。
    struct LyricFonts {
        let current: CGFloat
        let next: CGFloat
        let currentLineLimit: Int
        /// 手机横屏高度紧，只放当前这句。
        let showsNextLine: Bool
        let spacing: CGFloat

        var height: CGFloat {
            let currentBlock = current * 1.25 * CGFloat(currentLineLimit)
            return showsNextLine ? currentBlock + spacing + next * 1.25 : currentBlock
        }
    }

    static func lyricFonts(metrics: ImmersiveStageMetrics, platform: ImmersiveStagePlatform) -> LyricFonts {
        switch metrics.layout {
        case .phonePortrait:
            LyricFonts(current: metrics.s(17), next: metrics.s(13), currentLineLimit: 2, showsNextLine: true, spacing: metrics.s(6))
        case .phoneLandscape:
            // Duo 内屏横握比手机横屏高出一大截，放得下两行当前句和下一句。
            metrics.isHandheldLandscape
                ? LyricFonts(current: metrics.s(17), next: metrics.s(13), currentLineLimit: 2, showsNextLine: true, spacing: metrics.s(6))
                : LyricFonts(current: metrics.font(15, minimum: 14), next: metrics.font(11, minimum: 11), currentLineLimit: 1, showsNextLine: false, spacing: 0)
        case .wide:
            platform == .tvOS
                ? LyricFonts(current: metrics.s(40), next: metrics.s(27), currentLineLimit: 2, showsNextLine: true, spacing: metrics.s(12))
                : LyricFonts(current: metrics.font(30, minimum: 17), next: metrics.font(20, minimum: 13), currentLineLimit: 2, showsNextLine: true, spacing: metrics.s(8))
        }
    }

    static func titleSize(metrics: ImmersiveStageMetrics, platform: ImmersiveStagePlatform) -> CGFloat {
        metrics.font(platform == .tvOS ? 44 : (metrics.isPortrait ? 26 : 21), minimum: 18)
    }

    static func subtitleSize(metrics: ImmersiveStageMetrics, platform: ImmersiveStagePlatform) -> CGFloat {
        max(titleSize(metrics: metrics, platform: platform) * 0.6, metrics.font(12, minimum: 12))
    }

    /// 书脊上歌名的字号。按抽出那张的边长画、随整张缩放，所以这里给的是缩放前的字号：
    /// 电视上缩进架子、再往外三张也不小于 20 点（电视文字的可读下限），别处不小于 9 点；
    /// 也不超过书脊宽，竖排的一行字放得下。
    static func spineFontSize(layout: AlbumFlowLayoutPolicy.Layout, platform: ImmersiveStagePlatform) -> CGFloat {
        let spineWidth = CGFloat(layout.centerSide * layout.spineFaceShare)
        let rackScale = CGFloat(layout.rackSide / max(layout.centerSide, 1))
        let floor: CGFloat = platform == .tvOS ? 20 / (rackScale * 0.9) : 9 / rackScale
        return min(max(spineWidth * 0.4, floor), spineWidth * 0.62)
    }

    static func layout(
        metrics: ImmersiveStageMetrics,
        platform: ImmersiveStagePlatform,
        controlsInset: CGFloat
    ) -> AlbumFlowLayoutPolicy.Layout {
        let baseHorizontalInset: CGFloat = switch metrics.layout {
        case .phonePortrait: metrics.s(24)
        case .phoneLandscape: metrics.s(36)
        case .wide: metrics.s(platform == .tvOS ? 118 : 76)
        }
        let horizontalInset = max(metrics.safeArea.leading, metrics.safeArea.trailing, baseHorizontalInset)
        let title = titleSize(metrics: metrics, platform: platform)
        let subtitle = subtitleSize(metrics: metrics, platform: platform)
        let titleHeight = title * 1.25 + subtitle * 1.3 + metrics.s(4)
        return AlbumFlowLayoutPolicy.layout(
            canvasWidth: Double(metrics.size.width),
            canvasHeight: Double(metrics.size.height),
            topInset: Double(metrics.stageContentTopInset(isTV: platform == .tvOS)),
            bottomInset: Double(max(metrics.safeArea.bottom, metrics.s(14)) + controlsInset),
            horizontalInset: Double(horizontalInset),
            titleHeight: Double(titleHeight),
            titleSpacing: Double(metrics.s(platform == .tvOS ? 26 : 12)),
            lyricHeight: Double(lyricFonts(metrics: metrics, platform: platform).height),
            lyricSpacing: Double(metrics.s(platform == .tvOS ? 14 : 8))
        )
    }
}

/// 架子下面那一块：歌词；停在别的唱片上、或提示露着时，歌词淡出，让给那行提示。
private struct ImmersiveAlbumFlowLyricBand: View {
    let lyrics: AnyView
    let hint: ImmersiveAlbumFlowHint?
    let hidesLyrics: Bool
    let width: CGFloat
    let height: CGFloat
    let hintSize: CGFloat
    let reduceMotion: Bool
    let isResting: Bool

    var body: some View {
        ZStack(alignment: .top) {
            lyrics
                .frame(width: width, height: height, alignment: .top)
                .opacity(hidesLyrics ? 0 : 1)
            if let hint {
                ImmersiveAlbumFlowHintView(hint: hint, fontSize: hintSize)
                    .frame(maxWidth: width)
                    .padding(.top, hintSize * 0.3)
                    .transition(.opacity)
                    .immersiveRestingText(isResting)
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .animation(.easeOut(duration: reduceMotion ? 0.01 : 0.25), value: hidesLyrics)
    }
}

/// 封面流的光与台面：抽出那张后面一团专辑色的光慢慢呼吸，唱片架底板上沿有一点高光从左往右缓缓扫过，
/// 像灯光掠过亚克力。和封面墙、唱片一组，只按时间走、不读频谱；暂停或减少动态效果时停成静止的样子。
private struct ImmersiveAlbumFlowAmbience: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    let tint: Color
    let glowCenter: UnitPoint
    let glowRadius: CGFloat
    /// 唱片架台面（书脊底边）在画布里的纵坐标。
    let baseline: CGFloat
    /// 台面下面那块底板有多厚。
    let shelfHeight: CGFloat
    let isAnimating: Bool

    /// 呼吸一次、高光扫过一趟各要几秒。
    private static let breathPeriod = 9.0
    private static let sweepPeriod = 14.0

    var body: some View {
        // 这层铺满整屏，它一动整屏都要重新合成（唱片的投影、光晕跟着重算）；
        // 电视上最快每秒 30 次，九秒一次的呼吸看不出差别。
        TimelineView(.animation(
            minimumInterval: frameRate.minimumInterval(base: 1.0 / 20, televisionFloor: 1.0 / 30),
            paused: !isAnimating
        )) { context in
            let time = context.date.timeIntervalSinceReferenceDate * motion.speed
            let breath = isAnimating ? sin(time / Self.breathPeriod * 2 * .pi) * motion.amplitude : 0
            let sweep = (time / Self.sweepPeriod).truncatingRemainder(dividingBy: 1)
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    RadialGradient(
                        colors: [tint.opacity(0.55 + 0.12 * breath), .clear],
                        center: glowCenter,
                        startRadius: 0,
                        endRadius: glowRadius * (1 + 0.06 * breath)
                    )
                    ImmersiveAlbumFlowFloor(tint: tint, shelfHeight: shelfHeight, glint: isAnimating ? sweep : nil)
                        .frame(
                            width: geometry.size.width,
                            height: max(geometry.size.height - baseline, 0)
                        )
                        .offset(y: baseline)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// 唱片立着的那块台面：上沿一道细高光，下面一块亚克力底板（两头淡出），再往下是渐淡的专辑色。
private struct ImmersiveAlbumFlowFloor: View {
    let tint: Color
    var shelfHeight: CGFloat = 0
    /// 扫过上沿的那点高光走到哪儿：0 在左边外面，1 在右边外面；nil 不画。
    var glint: Double? = nil

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                LinearGradient(
                    colors: [tint.opacity(0.34), tint.opacity(0.10), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                if shelfHeight > 0 {
                    LinearGradient(
                        colors: [.white.opacity(0.16), .white.opacity(0.05), .black.opacity(0.14)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: shelfHeight)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.22),
                                .init(color: .black, location: 0.78),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
                }
                LinearGradient(
                    colors: [.white.opacity(0), .white.opacity(0.22), .white.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 1)
                if let glint {
                    let width = geometry.size.width * 0.32
                    // 从左边外面进来、右边外面出去，回到起点那一下看不见。
                    let x = (glint * 1.4 - 0.2) * geometry.size.width
                    Ellipse()
                        .fill(
                            RadialGradient(
                                colors: [.white.opacity(0.14), .clear],
                                center: .center,
                                startRadius: 0,
                                endRadius: width / 2
                            )
                        )
                        .frame(width: width, height: width * 0.16)
                        .position(x: x, y: 0)
                    LinearGradient(
                        colors: [.white.opacity(0), .white.opacity(0.5), .white.opacity(0)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: width, height: 1)
                    .position(x: x, y: 0.5)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Dynamic scene renderers

private struct ImmersiveGalleryBackdrop: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    let count: Int
    let palette: ImmersiveArtworkPalette
    let isAnimating: Bool
    let artwork: (Int, CGFloat) -> AnyView

    var body: some View {
        GeometryReader { geometry in
            let columns = geometry.size.width > geometry.size.height ? 5 : 3
            let gap = max(geometry.size.width * 0.022, 10)
            let side = max((geometry.size.width - gap * CGFloat(columns + 1)) / CGFloat(columns), 72)
            let visualCount = count > 0 ? min(max(count, columns * 3), columns * 4) : 0
            let rows = max(1, Int(ceil(Double(max(visualCount, 1)) / Double(columns))))
            let loopHeight = max(CGFloat(rows) * (side * 1.22 + gap), geometry.size.height + side + gap)

            ZStack {
                LinearGradient(
                    colors: [palette.secondary.opacity(0.82), ImmersiveStagePalette.obsidian],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                // Resolve the artwork as reusable symbols. Animation only moves
                // rasterized tiles instead of laying out twenty image view trees.
                TimelineView(.animation(minimumInterval: frameRate.minimumInterval(base: 1.0 / 12), paused: !isAnimating)) { context in
                    Canvas(rendersAsynchronously: true) { canvas, _ in
                        let time = context.date.timeIntervalSinceReferenceDate * motion.speed
                        // 墙上的封面压得很暗,强度往上调时一并提亮,不然滚得再快也看不出。
                        canvas.opacity = min(0.80, 0.50 * motion.amplitude)
                        for index in 0..<visualCount {
                            guard let tile = canvas.resolveSymbol(id: index) else { continue }
                            let column = index % columns
                            let row = index / columns
                            let phase = isAnimating
                                ? CGFloat((time / (72 + Double(column) * 9)).truncatingRemainder(dividingBy: 1))
                                : 0.28
                            let direction: CGFloat = column.isMultiple(of: 2) ? 1 : -1
                            let baseY = CGFloat(row) * (side * 1.22 + gap) + side / 2
                            canvas.draw(tile, at: CGPoint(
                                x: gap + side / 2 + CGFloat(column) * (side + gap),
                                y: wrapped(baseY + phase * loopHeight * direction, modulus: loopHeight) - side / 2
                            ))
                        }
                    } symbols: {
                        ForEach(0..<visualCount, id: \.self) { index in
                            artwork(index % count, side)
                                .frame(width: side, height: side * 1.17)
                                .clipShape(RoundedRectangle(cornerRadius: side * 0.07, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: side * 0.07, style: .continuous)
                                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.7)
                                }
                                .tag(index)
                        }
                    }
                }
                .rotation3DEffect(
                    .degrees(geometry.size.width > geometry.size.height ? -12 : -7),
                    axis: (x: 0, y: 1, z: 0), perspective: 0.5
                )
                .scaleEffect(1.34)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
    }

    private func wrapped(_ value: CGFloat, modulus: CGFloat) -> CGFloat {
        guard modulus > 0 else { return value }
        let remainder = value.truncatingRemainder(dividingBy: modulus)
        return remainder < 0 ? remainder + modulus : remainder
    }
}

private struct ImmersiveLyricFillMask: View {
    let progress: Double
    let text: String
    let fontSize: CGFloat
    let isRightToLeft: Bool

    /// 和被遮的那句同一种字体,量出来的一行才一样高。
    @Environment(\.lyricsTypeface) private var lyricsTypeface

    /// 单行高度由探针量出,量到之前按一行处理(即退回旧行为,不会画错)。
    @State private var singleRowHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let rowCount = ImmersiveLyricRowFillPolicy.rowCount(
                totalHeight: Double(geometry.size.height),
                rowHeight: Double(singleRowHeight)
            )
            VStack(spacing: 0) {
                ForEach(0..<rowCount, id: \.self) { row in
                    let fill = ImmersiveLyricRowFillPolicy.fill(
                        progress: progress,
                        row: row,
                        rowCount: rowCount
                    )
                    HStack(spacing: 0) {
                        if isRightToLeft { Spacer(minLength: 0) }
                        Rectangle().frame(width: geometry.size.width * CGFloat(fill))
                        if !isRightToLeft { Spacer(minLength: 0) }
                    }
                    .frame(maxHeight: .infinity)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .background(alignment: .topLeading) { rowHeightProbe }
    }

    /// 用同一字号量一行文字的高度,据此判断整段被折成了几行。
    private var rowHeightProbe: some View {
        let sample = lyricsTypeface.languageFonts.isEmpty ? "M" : text.replacingOccurrences(of: "\n", with: " ")
        return lyricsTypeface.text(sample, size: fontSize, weight: .bold)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: true)
            .hidden()
            .background {
                GeometryReader { probe in
                    Color.clear
                        .onAppear { singleRowHeight = probe.size.height }
                        .onChange(of: probe.size.height) { _, height in
                            singleRowHeight = height
                        }
                }
            }
    }
}

private extension View {
    /// 休憩时淡出可读文字：布局位置保留，退出休憩时原地淡回来，VoiceOver 也不再读到它。
    func immersiveRestingText(_ isResting: Bool) -> some View {
        opacity(isResting ? 0 : 1)
            .accessibilityHidden(isResting)
    }
}

/// 竖排卷轴此刻的位置：`position` 是卷到第几句（可以是小数），一句离正中多远就往右挪多少个 `pitch`、按距离变淡。
private struct ImmersiveKineticScroll {
    let position: Double
    let pitch: CGFloat

    func offset(for line: ImmersiveStageLyric) -> CGFloat {
        CGFloat(position - Double(line.id)) * pitch
    }

    func opacity(for line: ImmersiveStageLyric) -> Double {
        ImmersiveKineticDirectionPolicy.scrollOpacity(distance: position - Double(line.id))
    }
}

/// 动态歌词台上的一句：它的字、镜头和进出场的时刻。
private struct ImmersiveKineticStageEntry: Identifiable {
    let line: ImmersiveStageLyric
    let tokens: [ImmersiveKineticLyricsPolicy.Token]
    let move: ImmersiveKineticDirector.LineMove
    let enterStart: TimeInterval?
    let exitStart: TimeInterval?

    var id: Int { line.id }
}
