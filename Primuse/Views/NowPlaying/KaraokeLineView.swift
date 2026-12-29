import SwiftUI
import PrimuseKit

struct LyricsFlowMeasurementKey: Equatable {
    var line: LyricLine?
    var fontSize: CGFloat
    var weight: Font.Weight
    /// 换了歌词字体(或要下载的字体刚下好)每个字的宽度都变了,不认它的话折行还按旧字体量的排。
    var typeface: LyricsTypeface
    var layoutDirection: LayoutDirection

    init(
        line: LyricLine? = nil,
        fontSize: CGFloat = 0,
        weight: Font.Weight = .regular,
        typeface: LyricsTypeface = .system,
        layoutDirection: LayoutDirection = .leftToRight
    ) {
        self.line = line
        self.fontSize = fontSize
        self.weight = weight
        self.typeface = typeface
        self.layoutDirection = layoutDirection
    }
}

/// 渲染单行 **激活态** 字级歌词。每个 syllable 是独立的 Text, 走自定义
/// flow layout 自动换行。支持传统逐帧渲染，以及把播放时钟隔离到纯绘制
/// progress mask 的布局稳定模式。
///
/// 字级动效细节:
/// - **字内 mask 扫光**: 底层逐字绘制 inactive 色，整行 active 填充通过
///   每个 syllable 的进度 mask 露出。这样既保留字内过渡，也能让渐变色
///   在整行坐标系连续绘制。
/// - **字级上浮**: 唱到的字随演唱浮起、略微放大并停在那里, 整句唱完再一起落回
///   (参照 Apple Music, 见 `LyricSyllableEmphasisPolicy`)。都是渲染层变换,
///   不影响行高与换行。
/// - **逐字波浪**(设置里打开时): 不再让唱过的字一直浮着, 而是唱到哪个字哪个字被一道浪托起、
///   唱完半秒内落回 (`LyricSyllableWavePolicy`)。逐帧排版时用同一个上浮变换; 布局隔离时(Mac)
///   暗字那层也改由时钟画, 两层一起浮起。
/// - **柔光**: 深色歌词上正在唱的字带一圈同色柔光, 唱完后散去。
/// - **扫光节奏**: 快字可提前预热，长音按演唱时间匀速推进。
struct KaraokeLineView: View {
    let line: LyricLine
    let fontSize: CGFloat
    let weight: Font.Weight
    let activeStyle: AnyShapeStyle
    let inactiveColor: Color
    let textAlignment: TextAlignment
    /// Document-level fallback resolved from metadata or aggregate lyric text.
    /// Each row refines that fallback from its own text so an English row in
    /// a Persian document keeps its natural reading order.
    let writingDirection: LyricWritingDirection
    /// 把 `TimelineView` 的 `context.date` 翻译为外推后的播放秒数。
    let timeAt: (Date) -> TimeInterval
    /// 外层已经有 TimelineView 时传入固定时间，避免嵌套 60Hz 刷新。
    let fixedTime: TimeInterval?
    /// Paused or detached playback keeps the current highlight snapshot without
    /// retaining a display-rate clock.
    let isPlaybackActive: Bool
    /// Inactive word-level rows keep the same flow layout without running a
    /// Timeline. This prevents active-row takeover from changing wrapping or
    /// measured height while still avoiding unnecessary 60 Hz updates.
    let isAnimationEnabled: Bool
    /// Progress can be rendered at a fixed playback time while the motion-only
    /// glow is disabled for paused, inactive, or Reduce Motion states. The
    /// raised size of sung words is state, not motion, so it stays put when
    /// paused and only Reduce Motion turns it off.
    let animatesSyllableBounce: Bool
    /// 正在唱的字带柔光。只适合浅色字压在深色底上（深色字的「光」读起来像污渍），
    /// 由调用方按当时的配色决定。
    let glowsSungSyllables: Bool
    /// 逐字波浪(`LyricSyllableWavePolicy`)。调用方已经看过设置、低电量与过热;减弱动态效果在这里看。
    let wavesSyllables: Bool
    /// 波浪的起伏:一字一下,还是连成一道缓坡。
    let waveFeel: LyricSyllableWaveFeel
    /// macOS lyrics keep both flow layouts outside TimelineView. Only a Canvas
    /// mask receives playback ticks, so glyph measurement and row placement do
    /// not become display-rate work.
    let isolatesAnimatedProgressFromLayout: Bool
    /// 布局隔离时扫光遮罩最快多久刷一次;nil 跟着屏幕刷新走(减弱动态效果时另有下限)。
    let minimumProgressInterval: TimeInterval?
    /// 超过该时间后，这一行已经让位给下一行；即使外层 active index 还没刷新，
    /// 也不要继续在旧行上扫光或弹动。
    let deactivationTime: TimeInterval?
    /// 外层以整行透明度渐隐（如 iOS/tvOS `dimmedByAmbient`）时，到达让位时刻后保持已完成扫光填充，
    /// 避免在切换成静态文本前先跳回未唱暗色再闪白。
    let holdsCompletedFillOnDeactivation: Bool
    /// 这一行自己的书写方向。body 里十几处要用;每次现算都要从头扫一遍字符属性,
    /// 文字稿上千行一起重画时就成了热点,建视图时算一次。
    private let resolvedWritingDirection: LyricWritingDirection
    /// 排版用的逐字块:整句或词组只打一个时间时拆到能折行的粒度,不然比歌词栏宽的
    /// 那一块会整句伸出右边(见 `LyricSyllableLayoutPolicy`)。同样建视图时算一次。
    private let layoutSyllables: [LyricSyllable]?
    private let transitions: [LyricSyllableTransition]
    private let sustainedEmphasis: [Double]
    private let cjkLanguage: LyricsFontLanguage

    /// `isDuet`: 整首歌词有两个声部（`KaraokeDuetGatePolicy.hasDuetParts`）。对唱时不做长音强调，
    /// 见 `LyricSyllableEmphasisPolicy.sustainedEmphasis(in:isDuet:)`；不给默认值，调用处必须自己判断。
    init(
        line: LyricLine,
        isDuet: Bool,
        fontSize: CGFloat,
        weight: Font.Weight,
        activeStyle: AnyShapeStyle,
        inactiveColor: Color,
        textAlignment: TextAlignment = .leading,
        writingDirection: LyricWritingDirection = .natural,
        timeAt: @escaping (Date) -> TimeInterval,
        fixedTime: TimeInterval? = nil,
        isPlaybackActive: Bool = true,
        isAnimationEnabled: Bool = true,
        animatesSyllableBounce: Bool = true,
        isolatesAnimatedProgressFromLayout: Bool = false,
        minimumProgressInterval: TimeInterval? = nil,
        deactivationTime: TimeInterval? = nil,
        holdsCompletedFillOnDeactivation: Bool = false,
        glowsSungSyllables: Bool = false,
        wavesSyllables: Bool = false,
        waveFeel: LyricSyllableWaveFeel = .lively
    ) {
        self.line = line
        self.fontSize = fontSize
        self.weight = weight
        self.activeStyle = activeStyle
        self.inactiveColor = inactiveColor
        self.textAlignment = textAlignment
        self.writingDirection = writingDirection
        self.timeAt = timeAt
        self.fixedTime = fixedTime
        self.isPlaybackActive = isPlaybackActive
        self.isAnimationEnabled = isAnimationEnabled
        self.animatesSyllableBounce = animatesSyllableBounce
        self.isolatesAnimatedProgressFromLayout = isolatesAnimatedProgressFromLayout
        self.minimumProgressInterval = minimumProgressInterval
        self.deactivationTime = deactivationTime
        self.holdsCompletedFillOnDeactivation = holdsCompletedFillOnDeactivation
        self.glowsSungSyllables = glowsSungSyllables
        self.wavesSyllables = wavesSyllables
        self.waveFeel = waveFeel
        self.resolvedWritingDirection = LyricWritingDirectionPolicy.resolvePresentationDirection(
            for: line,
            documentFallback: writingDirection
        )
        let syllables = line.syllables.map(LyricSyllableLayoutPolicy.layoutSyllables)
        self.layoutSyllables = syllables
        self.transitions = isAnimationEnabled && minimumProgressInterval == nil
            ? LyricSyllableTransition.plan(for: syllables ?? [], completingBy: deactivationTime)
            : []
        let originalSyllables = line.syllables ?? []
        let emphasis = LyricSyllableEmphasisPolicy.sustainedEmphasis(in: originalSyllables, isDuet: isDuet)
        self.sustainedEmphasis = zip(originalSyllables, emphasis).flatMap { syllable, amount in
            Array(repeating: amount, count: LyricSyllableLayoutPolicy.layoutSyllables([syllable]).count)
        }
        self.cjkLanguage = LyricsFontLanguage.cjkLanguage(in: line.text)
    }

    init(
        line: LyricLine,
        isDuet: Bool,
        fontSize: CGFloat,
        weight: Font.Weight,
        activeColor: Color,
        inactiveColor: Color,
        textAlignment: TextAlignment = .leading,
        writingDirection: LyricWritingDirection = .natural,
        timeAt: @escaping (Date) -> TimeInterval,
        fixedTime: TimeInterval? = nil,
        isPlaybackActive: Bool = true,
        isAnimationEnabled: Bool = true,
        animatesSyllableBounce: Bool = true,
        isolatesAnimatedProgressFromLayout: Bool = false,
        minimumProgressInterval: TimeInterval? = nil,
        deactivationTime: TimeInterval? = nil,
        holdsCompletedFillOnDeactivation: Bool = false,
        glowsSungSyllables: Bool = false,
        wavesSyllables: Bool = false,
        waveFeel: LyricSyllableWaveFeel = .lively
    ) {
        self.init(
            line: line,
            isDuet: isDuet,
            fontSize: fontSize,
            weight: weight,
            activeStyle: AnyShapeStyle(activeColor),
            inactiveColor: inactiveColor,
            textAlignment: textAlignment,
            writingDirection: writingDirection,
            timeAt: timeAt,
            fixedTime: fixedTime,
            isPlaybackActive: isPlaybackActive,
            isAnimationEnabled: isAnimationEnabled,
            animatesSyllableBounce: animatesSyllableBounce,
            isolatesAnimatedProgressFromLayout: isolatesAnimatedProgressFromLayout,
            minimumProgressInterval: minimumProgressInterval,
            deactivationTime: deactivationTime,
            holdsCompletedFillOnDeactivation: holdsCompletedFillOnDeactivation,
            glowsSungSyllables: glowsSungSyllables,
            wavesSyllables: wavesSyllables,
            waveFeel: waveFeel
        )
    }

    /// 柔光半径与字号之比、最亮时的不透明度。
    private static let glowRadiusRatio: CGFloat = 0.22
    private static let glowOpacity: Double = 0.85

    @Environment(\.layoutDirection) private var inheritedLayoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lyricsTypeface) private var typeface
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var motionGlyphs = MotionGlyphs()
    @State private var isClockPaused = false
    @State private var pausedPlaybackTime: TimeInterval?

    private var showsSyllableLift: Bool { !reduceMotion }

    private var showsSyllableWave: Bool { wavesSyllables && !reduceMotion }

    private func lyricText(_ text: String) -> Text {
        typeface.text(text, size: fontSize, weight: weight, cjkLanguage: cjkLanguage)
    }

    private var showsSyllableGlow: Bool {
        glowsSungSyllables && animatesSyllableBounce && !reduceMotion
    }

    /// 字形下沉（g/y/j/p/q）、上伸与斜体出框会超出 Text 排版框，遮罩和外层染色矩形都按此留出血。
    private var glyphMaskBleed: CGFloat {
        (fontSize * 0.5).rounded(.up)
    }

    /// 柔光、上浮和字形出框都会画到行框外面，扫光那层要比行框大一圈才不会被裁掉。只随参数变，
    /// 暂停/继续不改它，渐变色歌词的色带位置也就不会跟着跳。
    private var activeLayerOverhang: CGFloat {
        let extent = LyricSyllableEmphasisPolicy.raisedLiftRatio
            + LyricSyllableEmphasisPolicy.sustainedLiftRatio + LyricSyllableEmphasisPolicy.sustainedStretch
        let lift = (fontSize * extent).rounded(.up) + 1
        let base = max(lift, glyphMaskBleed)
        return glowsSungSyllables ? max(base, (fontSize * Self.glowRadiusRatio * 2).rounded(.up)) : base
    }


    private var lyricLayoutDirection: LayoutDirection {
        switch resolvedWritingDirection {
        case .natural:
            inheritedLayoutDirection
        case .leftToRight:
            .leftToRight
        case .rightToLeft:
            .rightToLeft
        }
    }

    private var flowMeasurementKey: LyricsFlowMeasurementKey {
        LyricsFlowMeasurementKey(
            line: line,
            fontSize: fontSize,
            weight: weight,
            typeface: typeface,
            layoutDirection: lyricLayoutDirection
        )
    }

    // Canvas 会把 Text 的绘制原点对齐像素，即使投影矩阵有小数位。只为当前动画行
    // 按原字号画一次白色字形，底字和高亮共用；时钟只移动图像，不重新栅格化文字。
    private final class MotionGlyphs {
        struct Key: Equatable {
            let layout: LyricsFlowMeasurementKey
            let bleed: CGFloat
            let scale: CGFloat
            let locale: Locale
            let legibility: LegibilityWeight?
            let dynamicType: DynamicTypeSize
        }
        var key: Key?
        var images: [String: Image] = [:]
    }

    private func glyphImages(_ syllables: [LyricSyllable], bleed: CGFloat) -> [String: Image] {
        guard !reduceMotion else { return [:] }
        let scale = max(2, displayScale)
        let key = MotionGlyphs.Key(layout: flowMeasurementKey, bleed: bleed, scale: scale,
                                   locale: locale, legibility: legibilityWeight, dynamicType: dynamicTypeSize)
        if motionGlyphs.key == key { return motionGlyphs.images }
        var images: [String: Image] = [:]
        var remainingPixels = 4 * 1024 * 1024
        for syllable in syllables where images[syllable.text] == nil {
            let glyph = lyricText(syllable.text).foregroundStyle(.white).fixedSize().padding(bleed)
                .environment(\.layoutDirection, lyricLayoutDirection)
                .environment(\.locale, locale)
                .environment(\.legibilityWeight, legibilityWeight)
                .environment(\.dynamicTypeSize, dynamicTypeSize)
                .environment(\.displayScale, displayScale)
            // 扫光只需要透明度。按行限制到 4 MiB，异常长的段落仍可用原文字绘制。
            ImageRenderer(content: glyph).render(rasterizationScale: scale) { size, draw in
                guard size.width * scale <= 16_384, size.height * scale <= 16_384 else { return }
                let width = Int(ceil(size.width * scale))
                let height = Int(ceil(size.height * scale))
                guard width > 0, height > 0, width <= remainingPixels / height,
                      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                context.clear(CGRect(x: 0, y: 0, width: width, height: height))
                context.scaleBy(x: scale, y: scale)
                draw(context)
                guard let data = context.makeImage()?.dataProvider,
                      let image = CGImage(maskWidth: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                          bytesPerRow: width, provider: data, decode: [1, 0], shouldInterpolate: true)
                else { return }
                remainingPixels -= width * height
                images[syllable.text] = Image(decorative: image, scale: scale).renderingMode(.template).resizable()
            }
        }
        motionGlyphs.key = key
        motionGlyphs.images = images
        return images
    }

    @ViewBuilder
    private func glyphSymbol(_ text: String, image: Image?, color: Color, bleed: CGFloat) -> some View {
        // 位图的宽高取整到像素，仍由原文字占位，否则连续几个字的舍入误差会改变折行。
        let glyph = lyricText(text).fixedSize().padding(bleed).environment(\.layoutDirection, lyricLayoutDirection)
        if let image {
            glyph.hidden().overlay { image.foregroundStyle(color) }
        } else {
            glyph.foregroundStyle(color)
        }
    }

    var body: some View {
        Group {
            if isolatesAnimatedProgressFromLayout {
                layoutIsolatedBody
            } else {
                layoutDrivenBody
            }
        }
        .environment(\.layoutDirection, lyricLayoutDirection)
    }

    @ViewBuilder
    private var layoutDrivenBody: some View {
        let plan = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: isAnimationEnabled,
            isPlaybackActive: isPlaybackActive,
            hasFixedPlaybackTime: fixedTime != nil,
            reduceMotion: reduceMotion
        )
        if plan.rendersSyllableProgress,
           let syllables = layoutSyllables,
           !syllables.isEmpty {
            canvasDrivenSyllableLine(syllables, plan: plan, raisesDefaultSyllables: true)
        } else if isAnimationEnabled, !isPlaybackActive || reduceMotion || fixedTime != nil {
            renderFallbackTextLine()
        } else {
            renderInactiveLine()
        }
    }

    @ViewBuilder
    private var layoutIsolatedBody: some View {
        let plan = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: isAnimationEnabled,
            isPlaybackActive: isPlaybackActive,
            hasFixedPlaybackTime: fixedTime != nil,
            reduceMotion: reduceMotion
        )

        if plan.rendersSyllableProgress,
           let syllables = layoutSyllables,
           !syllables.isEmpty {
            if showsSyllableWave {
                canvasDrivenSyllableLine(syllables, plan: plan, raisesDefaultSyllables: false)
            } else {
                layoutIsolatedStaticInactiveLine(syllables, plan: plan)
            }
        } else {
            renderInactiveLine()
        }
    }

    private func renderFallbackTextLine() -> some View {
        lyricText(line.text)
            .foregroundStyle(inactiveColor)
            .multilineTextAlignment(textAlignment)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func renderInactiveLine() -> some View {
        if let syllables = layoutSyllables, !syllables.isEmpty {
            LyricsFlowLayout(
                measurementKey: flowMeasurementKey,
                layoutDirection: lyricLayoutDirection,
                textAlignment: textAlignment
            ) {
                ForEach(syllables.indices, id: \.self) { i in
                    lyricText(syllables[i].text)
                        .foregroundStyle(inactiveColor)
                        .fixedSize()
                        .environment(\.layoutDirection, lyricLayoutDirection)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        } else {
            renderFallbackTextLine()
        }
    }

    private struct MotionActivityTaskID: Equatable {
        let lineID: String
        let runsTimeline: Bool
        let deactivationTime: TimeInterval?
        let holdsCompletedFill: Bool
        let showsLift: Bool
        let showsGlow: Bool
        let showsWave: Bool
    }

    private func motionActivityTaskID(runsTimeline: Bool, raisesDefaultSyllables: Bool) -> MotionActivityTaskID {
        MotionActivityTaskID(
            lineID: line.id,
            runsTimeline: runsTimeline,
            deactivationTime: deactivationTime,
            holdsCompletedFill: holdsCompletedFillOnDeactivation,
            showsLift: raisesDefaultSyllables && showsSyllableLift,
            showsGlow: raisesDefaultSyllables && showsSyllableGlow,
            showsWave: showsSyllableWave
        )
    }

    /// 静态 `LyricsFlowLayout` 留在 `TimelineView` 之外一次性完成字形测量与折行占位；
    /// 单一时钟在有字扫光/上浮/波浪/柔光变化时驱动双层 `Canvas` 绘制，整句落稳后自动暂停时钟避免 60Hz 空转。
    private func canvasDrivenSyllableLine(
        _ syllables: [LyricSyllable],
        plan: KaraokeTimelineUpdatePlan,
        raisesDefaultSyllables: Bool
    ) -> some View {
        let overhang = raisesDefaultSyllables ? activeLayerOverhang : glyphMaskBleed
        let images = glyphImages(syllables, bleed: overhang)
        return isolatedInactiveSyllableLayer(syllables)
            .opacity(0)
            .overlay {
                managedClock(plan, syllables: syllables, raisesDefaultSyllables: raisesDefaultSyllables) { now in
                    ZStack {
                        animatedInactiveCanvas(
                            syllables,
                            images: images,
                            bleed: overhang,
                            raisesDefaultSyllables: raisesDefaultSyllables,
                            at: now
                        )
                        .padding(-overhang)

                        Rectangle()
                            .fill(activeStyle)
                            .mask {
                                animatedActiveMaskCanvas(
                                    syllables,
                                    images: images,
                                    bleed: overhang,
                                    raisesDefaultSyllables: raisesDefaultSyllables,
                                    at: now
                                )
                            }
                            .padding(-overhang)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .onDisappear {
                    motionGlyphs.key = nil
                    motionGlyphs.images.removeAll()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(line.text))
    }

    private func layoutIsolatedStaticInactiveLine(
        _ syllables: [LyricSyllable],
        plan: KaraokeTimelineUpdatePlan
    ) -> some View {
        let bleed = glyphMaskBleed
        return isolatedInactiveSyllableLayer(syllables)
            .overlay {
                Rectangle()
                    .fill(activeStyle)
                    .mask {
                        managedClock(plan, syllables: syllables, raisesDefaultSyllables: false) { now in
                            animatedActiveMaskCanvas(
                                syllables,
                                bleed: bleed,
                                raisesDefaultSyllables: false,
                                at: now
                            )
                        }
                    }
                    .padding(-bleed)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(line.text))
    }

    private func isolatedInactiveSyllableLayer(
        _ syllables: [LyricSyllable]
    ) -> some View {
        LyricsFlowLayout(
            measurementKey: flowMeasurementKey,
            layoutDirection: lyricLayoutDirection,
            textAlignment: textAlignment
        ) {
            ForEach(syllables.indices, id: \.self) { index in
                lyricText(syllables[index].text)
                    .foregroundStyle(inactiveColor)
                    .fixedSize()
                    .environment(\.layoutDirection, lyricLayoutDirection)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    @ViewBuilder
    private func managedClock<Content: View>(
        _ plan: KaraokeTimelineUpdatePlan,
        syllables: [LyricSyllable],
        raisesDefaultSyllables: Bool,
        @ViewBuilder content: @escaping (TimeInterval) -> Content
    ) -> some View {
        if plan.runsTimeline {
            TimelineView(.animation(minimumInterval: progressInterval(plan), paused: isClockPaused)) { context in
                let liveTime = isClockPaused ? (pausedPlaybackTime ?? timeAt(context.date)) : timeAt(context.date)
                content(liveTime)
            }
            .task(id: motionActivityTaskID(runsTimeline: true, raisesDefaultSyllables: raisesDefaultSyllables)) {
                isClockPaused = false
                pausedPlaybackTime = nil
                while !Task.isCancelled {
                    let now = timeAt(Date())
                    let state = KaraokeLineMotionActivityPolicy.evaluate(
                        syllables: syllables,
                        at: now,
                        deactivationTime: deactivationTime,
                        holdsCompletedFillOnDeactivation: holdsCompletedFillOnDeactivation,
                        showsLift: raisesDefaultSyllables && showsSyllableLift,
                        showsGlow: raisesDefaultSyllables && showsSyllableGlow,
                        showsWave: showsSyllableWave
                    )
                    if state.isAnimating {
                        if isClockPaused {
                            pausedPlaybackTime = nil
                            isClockPaused = false
                        }
                    } else {
                        pausedPlaybackTime = now
                        if !isClockPaused {
                            isClockPaused = true
                        }
                    }
                    guard let wait = state.nextWakeDelay else { return }
                    do {
                        try await Task.sleep(for: .seconds(wait))
                    } catch {
                        return
                    }
                }
            }
        } else {
            content(fixedTime ?? timeAt(Date()))
        }
    }

    /// 两层 Canvas 共用的排位:各字画出来的大小去掉四周留的 bleed,和静态那层同一套折行规则。
    private func isolatedPlacements(
        _ symbols: [GraphicsContext.ResolvedSymbol?],
        size: CGSize,
        bleed: CGFloat
    ) -> [LyricFlowItemPlacement] {
        LyricFlowPlacementPolicy.placements(
            itemSizes: symbols.map { symbol in
                guard let symbol else { return LyricFlowItemSize(width: 0, height: 0) }
                return LyricFlowItemSize(
                    width: max(0, Double(symbol.size.width - bleed * 2)),
                    height: max(0, Double(symbol.size.height - bleed * 2))
                )
            },
            containerWidth: Double(max(0, size.width - bleed * 2)),
            spacing: 0,
            isRightToLeft: lyricLayoutDirection == .rightToLeft,
            alignment: flowAlignment
        )
    }

    /// 减弱动态效果的下限和调用方给的上限取慢的那个。
    private func progressInterval(_ plan: KaraokeTimelineUpdatePlan) -> TimeInterval? {
        [plan.minimumInterval, minimumProgressInterval].compactMap { $0 }.max()
    }

    private func applySyllableTransform(
        to context: inout GraphicsContext,
        baseline: CGFloat,
        motion: (raise: Double, sustained: Double),
        scalesGlyph: Bool
    ) {
        guard motion.raise > 0 else { return }
        let growth = scalesGlyph ? CGFloat(
            LyricSyllableEmphasisPolicy.raisedScale * motion.raise
                + LyricSyllableEmphasisPolicy.sustainedStretch * motion.sustained
        ) : 0
        let lift = fontSize * CGFloat(
            LyricSyllableEmphasisPolicy.raisedLiftRatio * motion.raise
                + LyricSyllableEmphasisPolicy.sustainedLiftRatio * motion.sustained
        )
        // 保持字宽和横坐标不变。纵向以字框底边为锚点，升到顶点也沿用同一变换。
        context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: 1 + growth,
                                              tx: 0, ty: -lift - baseline * growth))
    }

    private func lineHold(_ syllables: [LyricSyllable], at time: TimeInterval) -> Double {
        transitions.first?.lineHold(at: time) ?? LyricSyllableEmphasisPolicy.lineHold(
            syllables: syllables, deactivationTime: deactivationTime, at: time
        )
    }

    private func syllableMotionAmounts(
        syllables: [LyricSyllable],
        index: Int,
        lineHold: Double,
        raisesDefaultSyllables: Bool,
        at now: TimeInterval
    ) -> (raise: Double, sustained: Double) {
        let prevStart = index > 0 ? syllables[index - 1].start : nil
        let nextStart = syllables.indices.contains(index + 1) ? syllables[index + 1].start : nil
        if showsSyllableWave {
            guard lineHold > 0 else { return (0, 0) }
            let attack = waveFeel == .gentle ? LyricSyllableWavePolicy.gentleAttack : ImmersiveSyllableCrestPolicy.crestAttack
            let waveTime = lineMotionEnabled
                ? transitions[index].emphasisTime(at: now, start: syllables[index].start, attack: attack)
                : now
            let crest = LyricSyllableWavePolicy.crest(
                for: syllables[index],
                previousSyllableStart: prevStart,
                nextSyllableStart: nextStart,
                feel: waveFeel,
                at: waveTime
            )
            return (crest * lineHold, 0)
        }
        guard raisesDefaultSyllables else { return (0, 0) }
        let raise = (lineMotionEnabled
            ? transitions[index].rise(at: now, settlingWithLine: true)
            : LyricSyllableEmphasisPolicy.rise(for: syllables[index], nextSyllableStart: nextStart, at: now)
        ) * lineHold
        let emphasis = sustainedEmphasis.indices.contains(index) ? sustainedEmphasis[index] : 0
        // 上浮已包含起落缓动，长音拉伸跟随同一进度，避免前半段几乎不动、尾部再加速。
        return (raise, emphasis * raise)
    }

    private func animatedInactiveCanvas(
        _ syllables: [LyricSyllable],
        images: [String: Image],
        bleed: CGFloat,
        raisesDefaultSyllables: Bool,
        at now: TimeInterval
    ) -> some View {
        Canvas { context, size in
            let deactivated = deactivationTime.map { now >= $0 } ?? false
            let effectiveNow: TimeInterval? = if deactivated {
                holdsCompletedFillOnDeactivation ? deactivationTime : nil
            } else {
                now
            }
            let hold: Double = if let effectiveNow, (raisesDefaultSyllables && showsSyllableLift) || showsSyllableWave {
                lineHold(syllables, at: effectiveNow)
            } else {
                0
            }
            let resolvedSymbols = syllables.indices.map { context.resolveSymbol(id: $0) }
            let placements = isolatedPlacements(resolvedSymbols, size: size, bleed: bleed)
            for placement in placements {
                let index = placement.itemIndex
                guard let symbol = resolvedSymbols[index] else { continue }
                let origin = CGPoint(x: CGFloat(placement.x), y: CGFloat(placement.y))
                var itemContext = context
                if let effectiveNow, hold > 0 {
                    let motion = syllableMotionAmounts(
                        syllables: syllables,
                        index: index,
                        lineHold: hold,
                        raisesDefaultSyllables: raisesDefaultSyllables,
                        at: effectiveNow
                    )
                    applySyllableTransform(
                        to: &itemContext,
                        baseline: origin.y + symbol.size.height - bleed,
                        motion: motion,
                        scalesGlyph: raisesDefaultSyllables
                    )
                }
                itemContext.draw(symbol, at: origin, anchor: .topLeading)
            }
        } symbols: {
            ForEach(syllables.indices, id: \.self) { index in
                let text = syllables[index].text
                glyphSymbol(text, image: images[text], color: inactiveColor, bleed: bleed).tag(index)
            }
        }
    }

    private func animatedActiveMaskCanvas(
        _ syllables: [LyricSyllable],
        images: [String: Image] = [:],
        bleed: CGFloat,
        raisesDefaultSyllables: Bool,
        at now: TimeInterval
    ) -> some View {
        let isRTL = lyricLayoutDirection == .rightToLeft
        return Canvas { context, size in
            let effectiveNow: TimeInterval
            if let deactivationTime, now >= deactivationTime {
                guard holdsCompletedFillOnDeactivation else { return }
                effectiveNow = deactivationTime
            } else {
                effectiveNow = now
            }

            let hold: Double = if (raisesDefaultSyllables && showsSyllableLift) || showsSyllableWave {
                lineHold(syllables, at: effectiveNow)
            } else {
                0
            }

            let resolvedSymbols = syllables.indices.map { index in
                context.resolveSymbol(id: index)
            }
            let placements = isolatedPlacements(resolvedSymbols, size: size, bleed: bleed)

            for placement in placements {
                let index = placement.itemIndex
                guard let symbol = resolvedSymbols[index] else { continue }
                let nextStart = syllables.indices.contains(index + 1)
                    ? syllables[index + 1].start
                    : nil
                let sweep = lineMotionEnabled ? transitions[index].sweep(at: effectiveNow) : nil
                let progress = sweep?.clearStart ?? computeSweepProgress(
                    syl: syllables[index], nextSyllableStart: nextStart, now: effectiveNow
                )
                guard progress > 0 else { continue }

                let origin = CGPoint(x: CGFloat(placement.x), y: CGFloat(placement.y))
                var itemContext = context
                if hold > 0 {
                    let motion = syllableMotionAmounts(
                        syllables: syllables,
                        index: index,
                        lineHold: hold,
                        raisesDefaultSyllables: raisesDefaultSyllables,
                        at: effectiveNow
                    )
                    applySyllableTransform(
                        to: &itemContext,
                        baseline: origin.y + symbol.size.height - bleed,
                        motion: motion,
                        scalesGlyph: raisesDefaultSyllables
                    )
                }

                if raisesDefaultSyllables, showsSyllableGlow {
                    let glowTime = lineMotionEnabled ? transitions[index].emphasisTime(
                        at: effectiveNow, start: syllables[index].start, attack: LyricSyllableEmphasisPolicy.glowAttack
                    ) : effectiveNow
                    let glow = LyricSyllableEmphasisPolicy.glow(
                        for: syllables[index],
                        nextSyllableStart: nextStart,
                        at: glowTime
                    ) * Self.glowOpacity
                    if glow > 0.01 {
                        itemContext.addFilter(
                            .shadow(
                                color: .white.opacity(min(1, glow)),
                                radius: fontSize * Self.glowRadiusRatio,
                                x: 0,
                                y: 0
                            )
                        )
                    }
                }

                if (sweep?.solidEnd ?? progress) >= 1 {
                    itemContext.draw(symbol, at: origin, anchor: .topLeading)
                    continue
                }

                let textWidth = max(0, symbol.size.width - bleed * 2)
                let leadingEnd = sweep?.solidEnd ?? max(0, progress - 0.06)
                let trailingStart = sweep?.clearStart ?? min(1, progress + 0.06)
                let bright = Color.white.opacity(sweep?.leadingOpacity ?? 1)
                let dim = Color.white.opacity(sweep?.trailingOpacity ?? 0)
                let gradient = Gradient(stops: [
                    .init(color: bright, location: 0),
                    .init(color: bright, location: leadingEnd),
                    .init(color: dim, location: trailingStart),
                    .init(color: dim, location: 1),
                ])
                let sweepRect = CGRect(
                    x: origin.x + bleed,
                    y: origin.y,
                    width: textWidth,
                    height: symbol.size.height
                )
                let startPoint = isRTL
                    ? CGPoint(x: sweepRect.maxX, y: sweepRect.midY)
                    : CGPoint(x: sweepRect.minX, y: sweepRect.midY)
                let endPoint = isRTL
                    ? CGPoint(x: sweepRect.minX, y: sweepRect.midY)
                    : CGPoint(x: sweepRect.maxX, y: sweepRect.midY)
                itemContext.drawLayer { layerContext in
                    layerContext.draw(symbol, at: origin, anchor: .topLeading)
                    layerContext.blendMode = .sourceIn
                    layerContext.fill(
                        Path(sweepRect.insetBy(dx: -bleed, dy: 0)),
                        with: .linearGradient(
                            gradient,
                            startPoint: startPoint,
                            endPoint: endPoint
                        )
                    )
                }
            }
        } symbols: {
            ForEach(syllables.indices, id: \.self) { index in
                let text = syllables[index].text
                glyphSymbol(text, image: images[text], color: .white, bleed: bleed).tag(index)
            }
        }
    }

    private var flowAlignment: LyricFlowHorizontalAlignment {
        switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private var lineMotionEnabled: Bool { !transitions.isEmpty && !reduceMotion }

    private func computeSweepProgress(
        syl: LyricSyllable,
        nextSyllableStart: TimeInterval?,
        now: TimeInterval
    ) -> Double {
        LyricSyllableSweepPolicy.progress(
            for: syl,
            nextSyllableStart: nextSyllableStart,
            at: now,
            completingBy: holdsCompletedFillOnDeactivation ? deactivationTime : nil
        )
    }
}

// MARK: - Custom flow layout

/// 字级歌词专用的 flow layout: 子 view 按逻辑顺序沿书写方向排布，一行排不下就换行。
/// SwiftUI 没有内置的 wrapping HStack, 自己用 Layout protocol 实现。
///
/// 注意: 子 view 的 scaleEffect 不影响占位 (scaleEffect 只是渲染层缩放),
/// 所以放大不会让布局抖动。
struct LyricsFlowLayout: Layout {
    var spacing: CGFloat = 0
    var measurementKey = LyricsFlowMeasurementKey()
    var layoutDirection: LayoutDirection = .leftToRight
    var textAlignment: TextAlignment = .leading

    struct PlacementCacheKey: Equatable {
        let sizes: [CGSize]
        let containerWidth: CGFloat
        let spacing: CGFloat
        let layoutDirection: LayoutDirection
        let textAlignment: TextAlignment
    }

    struct Cache {
        var sizes: [CGSize] = []
        var measurementKey = LyricsFlowMeasurementKey()
        var placementKey: PlacementCacheKey?
        var placements: [LyricFlowItemPlacement] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: measure(subviews), measurementKey: measurementKey)
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        guard cache.sizes.count != subviews.count || cache.measurementKey != measurementKey else {
            return
        }
        cache.sizes = measure(subviews)
        cache.measurementKey = measurementKey
        cache.placementKey = nil
        cache.placements = []
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        ensureMeasurements(in: &cache, subviews: subviews)
        // 和 placeSubviews 用同一套换行规则：扫光层按这里报出的整行宽度再排一次，
        // 两边算出的行数不一致时扫光会整体错开。
        let size = LyricFlowPlacementPolicy.contentSize(
            itemSizes: flowItemSizes(cache.sizes),
            containerWidth: Double(proposal.width ?? .greatestFiniteMagnitude),
            spacing: Double(spacing)
        )
        return CGSize(width: size.width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        ensureMeasurements(in: &cache, subviews: subviews)
        let placementKey = PlacementCacheKey(
            sizes: cache.sizes,
            containerWidth: bounds.width,
            spacing: spacing,
            layoutDirection: layoutDirection,
            textAlignment: textAlignment
        )
        if cache.placementKey != placementKey {
            cache.placements = LyricFlowPlacementPolicy.placements(
                itemSizes: flowItemSizes(cache.sizes),
                containerWidth: Double(bounds.width),
                spacing: Double(spacing),
                isRightToLeft: layoutDirection == .rightToLeft,
                alignment: flowAlignment
            )
            cache.placementKey = placementKey
        }

        for placement in cache.placements {
            let index = subviews.index(subviews.startIndex, offsetBy: placement.itemIndex)
            let view = subviews[index]
            view.place(
                at: CGPoint(
                    x: bounds.minX + CGFloat(placement.x),
                    y: bounds.minY + CGFloat(placement.y)
                ),
                anchor: UnitPoint(x: 0, y: 0),
                // 缓存的理想尺寸只负责换行与坐标。放置时再次给出精确宽度会让
                // RTL 连写字形重新塑形，并在像素取整后被 Text 截断为省略号。
                proposal: .unspecified
            )
        }
    }

    private func ensureMeasurements(in cache: inout Cache, subviews: Subviews) {
        if cache.sizes.count != subviews.count || cache.measurementKey != measurementKey {
            cache.sizes = measure(subviews)
            cache.measurementKey = measurementKey
            cache.placementKey = nil
            cache.placements = []
        }
    }

    private func measure(_ subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func flowItemSizes(_ sizes: [CGSize]) -> [LyricFlowItemSize] {
        sizes.map { LyricFlowItemSize(width: Double($0.width), height: Double($0.height)) }
    }

    private var flowAlignment: LyricFlowHorizontalAlignment {
        switch textAlignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}
