#if os(tvOS)
import SwiftUI
import PrimuseKit

// 沉浸风格选择页（展示窗版式）上的效果预览：预览窗里那套动着的舞台（什么时候换、怎么换、跟声音动的合成频谱）、
// 静止的暗底、各块的位置，和底下那排缩略图。页面本身（焦点、设置栏）在 TVImmersiveStylePicker.swift。

// MARK: - 预览窗里的舞台

/// 预览窗里那套舞台：按窗口自己的尺寸画焦点停稳的那一种（构图和全屏时一样，只是小一号），照设置里的帧率与动效强度动。
/// 整页只有它一套舞台在动（底下那排缩略图都是静止的一帧，暗底也不动）；换一种时新旧两块按 `switchTransition` 交叉着换，
/// 换完旧的那块就拆掉。输入不变时不重算：焦点在缩略图之间挪动、设置栏的说明出现又收起，都不该带着舞台重建。
struct TVImmersiveStyleLiveStage: View, @MainActor Equatable {
    let effect: FullscreenPlayerEffect
    let palette: ImmersiveArtworkPalette
    let song: ImmersivePreviewSong?
    let frameRate: ImmersiveFrameRateMode
    let motionIntensity: ImmersiveMotionIntensity
    /// 「减弱动态效果」打开时停在静态的一帧。
    let animates: Bool

    @Environment(\.scenePhase) private var scenePhase
    @State private var spectrum = TVImmersiveStyleSpectrum()

    /// 原生全屏的示意按这个画布画，整块缩放到窗口大小。
    private static let nativeCanvas = CGSize(width: 960, height: 540)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.effect == rhs.effect
            && lhs.frameRate == rhs.frameRate
            && lhs.motionIntensity == rhs.motionIntensity
            && lhs.animates == rhs.animates
            && TVImmersiveStylePreviewInputs.same(lhs.palette, rhs.palette)
            && TVImmersiveStylePreviewInputs.same(lhs.song, rhs.song)
    }

    var body: some View {
        GeometryReader { geometry in
            stage(size: geometry.size)
        }
        .environment(\.immersiveFrameRate, frameRate)
        .environment(\.immersiveMotionIntensity, motionIntensity)
        .task(id: spectrumInterval) {
            guard let spectrumInterval else { return }
            await spectrum.run(interval: spectrumInterval)
        }
    }

    private var stageAnimates: Bool {
        animates && scenePhase == .active
    }

    @ViewBuilder
    private func stage(size: CGSize) -> some View {
        if effect.isNative {
            let canvas = Self.nativeCanvas
            ImmersiveNativeEffectPreview(isAnimating: stageAnimates, palette: palette, song: song)
                .frame(width: canvas.width, height: canvas.height)
                .scaleEffect(max(size.width / canvas.width, size.height / canvas.height, 0.01))
                .frame(width: size.width, height: size.height)
                .clipped()
        } else {
            let metrics = ImmersiveStageMetrics(size: size, prefersWide: true)
            ImmersiveDemoStage.make(
                effect: effect,
                metrics: metrics,
                palette: palette,
                levels: ImmersiveDemoStage.baseLevels,
                levelsProvider: levelsProvider,
                scheduledLevelsProvider: scheduledLevelsProvider,
                elapsed: 108,
                animates: stageAnimates,
                // 和全屏页一样给底下的控件排让出位置，构图和真正放的时候一致。
                controlsInset: metrics.s(150),
                frameRate: frameRate,
                motionIntensity: motionIntensity,
                song: song
            )
        }
    }

    /// 跟着声音动的效果读合成频谱；别的照设置页预览，停在演示频谱上。
    private var listensToSpectrum: Bool {
        effect.readsRealtimeSpectrum && stageAnimates
    }

    /// 画频谱的层在自己的 body 里读它，发布一次重画一次，和全屏页读引擎频谱一样；整套舞台不跟着重算。
    private var levelsProvider: (@MainActor () -> [CGFloat])? {
        guard listensToSpectrum else { return nil }
        let spectrum = spectrum
        return { spectrum.levels }
    }

    /// 自己按时间表取频谱的层（沙画、萤火、神经共鸣）读这一份，不建立观察。
    private var scheduledLevelsProvider: (@MainActor () -> [CGFloat])? {
        guard listensToSpectrum else { return nil }
        let spectrum = spectrum
        return { spectrum.scheduledLevels }
    }

    /// 合成频谱多久发一次；不用发（不跟声音、减弱动态效果、退到后台）时为 nil。
    private var spectrumInterval: TimeInterval? {
        guard listensToSpectrum, scenePhase == .active else { return nil }
        return TVImmersiveStyleSpectrum.publishInterval(
            for: effect,
            frameRate: frameRate,
            displayMaximumFramesPerSecond: ImmersiveDisplayRefresh.maximumFramesPerSecond
        )
    }
}

extension TVImmersiveStyleLiveStage {
    /// 换场：退下的那块放大到 1.06、虚化、淡出；换上的那块从 1.04、虚着的样子落定。两块同时走完
    /// （`TVImmersiveStylePreviewSchedule.transitionDuration`）。`blur` 是虚化到底的半径，整屏时 30 点，
    /// 窗口小一号就按比例收。「减弱动态效果」时页面换成只淡入淡出。
    static func switchTransition(blur: CGFloat) -> AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: TVImmersiveStyleStageFocus(blur: blur, scale: 1.04, opacity: 0),
                identity: TVImmersiveStyleStageFocus(blur: 0, scale: 1, opacity: 1)
            ),
            removal: .modifier(
                active: TVImmersiveStyleStageFocus(blur: blur, scale: 1.06, opacity: 0),
                identity: TVImmersiveStyleStageFocus(blur: 0, scale: 1, opacity: 1)
            )
        )
    }
}

/// 换场时一块舞台的样子：放大、虚化、变淡。清楚的时候三样都是原样，舞台不会多走一遍模糊。
struct TVImmersiveStyleStageFocus: ViewModifier {
    let blur: CGFloat
    let scale: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .blur(radius: blur)
            .opacity(opacity)
    }
}

/// 预览的输入能不能当成没变：取色按两种颜色比，正在听的歌按显示出来的字比（封面闭包比不了）。
enum TVImmersiveStylePreviewInputs {
    static func same(_ lhs: ImmersiveArtworkPalette, _ rhs: ImmersiveArtworkPalette) -> Bool {
        lhs.primary == rhs.primary && lhs.secondary == rhs.secondary
    }

    static func same(_ lhs: ImmersivePreviewSong?, _ rhs: ImmersivePreviewSong?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): true
        case let (lhs?, rhs?): lhs.showsSameContent(as: rhs)
        default: false
        }
    }
}

// MARK: - 什么时候换

/// 预览窗放哪一种、什么时候换。遥控器一路按过去时一张也不换，焦点在一种上停够 `restDelay` 才换过去；
/// 上一次换场还没走完不开始下一次，所以同一时刻最多新旧两套舞台。
struct TVImmersiveStylePreviewSchedule: Equatable {
    static let restDelay: TimeInterval = 0.35
    /// 换场的时长：新旧两块交叉着换（`TVImmersiveStyleLiveStage.switchTransition`）。
    static let transitionDuration: TimeInterval = 0.55
    /// 两次换场的开头至少隔这么久：上一次的旧舞台走完、拆掉以后才开始下一次。
    static let minimumSpacing: TimeInterval = transitionDuration + 0.05
    /// 「减弱动态效果」打开时只淡入淡出，短一些。
    static let reducedTransitionDuration: TimeInterval = 0.25

    /// 预览窗里正在放的那一种。
    private(set) var previewed: FullscreenPlayerEffect
    /// 换过几次：新换上的那块叠在正在退下的那块上面。
    private(set) var switchCount = 0
    /// 上一次换场开始的时刻（`ProcessInfo.systemUptime`）。
    private(set) var lastSwitch: TimeInterval?

    init(previewed: FullscreenPlayerEffect) {
        self.previewed = previewed
    }

    /// 焦点刚落到 `focused` 上（nil：焦点不在效果上），过多久把预览换成它；不用换时为 nil。
    func delay(toward focused: FullscreenPlayerEffect?, now: TimeInterval) -> TimeInterval? {
        guard let focused, focused != previewed else { return nil }
        guard let lastSwitch else { return Self.restDelay }
        return max(Self.restDelay, lastSwitch + Self.minimumSpacing - now)
    }

    /// 焦点停够了，换过去。换成正在放的那一种不算一次换场。
    mutating func commit(_ effect: FullscreenPlayerEffect, at now: TimeInterval) {
        guard effect != previewed else { return }
        previewed = effect
        switchCount += 1
        lastSwitch = now
    }
}

// MARK: - 合成频谱

/// 预览窗里跟着声音动的效果没有真的频谱可读：按全屏页给引擎定的发布节奏发一份演示频谱
/// （`ImmersiveDemoStage.beatLevels`：每分钟 120 拍的底鼓、反拍和慢慢起伏的旋律，会找鼓点的效果也看得出反应）。
/// 画频谱的层读 `levels`，发布一次重画一次；整套舞台不跟着每一拍重算。
@MainActor
@Observable
final class TVImmersiveStyleSpectrum {
    private(set) var levels: [CGFloat] = ImmersiveDemoStage.baseLevels
    /// 同一份频谱，读它不建立观察：给自己按时间表取频谱的层。
    @ObservationIgnored private(set) var scheduledLevels: [CGFloat] = ImmersiveDemoStage.baseLevels
}

extension TVImmersiveStyleSpectrum {
    /// 发布间隔：按帧率档算出全屏页给引擎定的间隔（`TVImmersivePlayerView.updateSpectrumAnalysis`，省电档每 0.04 秒
    /// 一批、环形声谱在电视上每秒最多 30 次），预览窗里再封顶到每秒 15 次。真机上跟声音动的几种按全屏页的节奏每秒重画
    /// 25 次时一直掉帧(每秒 5–8 次);预览只要看出跟着节拍动,匀速的 15 次比掉着帧的 25 次顺。
    static func publishInterval(
        for effect: FullscreenPlayerEffect,
        frameRate: ImmersiveFrameRateMode,
        displayMaximumFramesPerSecond: Int
    ) -> TimeInterval {
        var pacing = frameRate.spectrumPacing(displayMaximumFramesPerSecond: displayMaximumFramesPerSecond)
        if effect == .radialPulse {
            pacing = pacing.limited(toFramesPerSecond: 30)
        }
        return max(pacing.pollInterval, previewMinimumInterval)
    }

    /// 预览窗里合成频谱最快多久发一次。
    static let previewMinimumInterval: TimeInterval = 1.0 / 15

    /// 一直发，直到任务被取消（换了一种、换了帧率档、预览拆掉、退到后台）。
    func run(interval: TimeInterval) async {
        let start = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            let next = ImmersiveDemoStage.beatLevels(at: ProcessInfo.processInfo.systemUptime - start)
            levels = next
            scheduledLevels = next
            try? await Task.sleep(for: .seconds(interval))
        }
    }
}

// MARK: - 底下那排

/// 底下那排的一格。
struct TVImmersiveStyleStripEntry: Identifiable, Equatable, Sendable {
    let effect: FullscreenPlayerEffect
    let collection: FullscreenEffectCollection
    /// 这一组的第一张：上面写组名。
    let startsGroup: Bool
    /// 不是第一组的第一张：前面多留一截空，和上一组分开。
    let hasGroupGap: Bool

    var id: FullscreenPlayerEffect { effect }
}

/// 底下那排：按分组的顺序排开全部效果（和手机效果抽屉的顺序一样），每组第一张上面写组名。
enum TVImmersiveStyleStrip {
    static let entries: [TVImmersiveStyleStripEntry] = arrange(FullscreenEffectCollection.allCases)

    static func arrange(_ collections: [FullscreenEffectCollection]) -> [TVImmersiveStyleStripEntry] {
        var result: [TVImmersiveStyleStripEntry] = []
        for collection in collections {
            for (index, effect) in collection.effects.enumerated() {
                result.append(TVImmersiveStyleStripEntry(
                    effect: effect,
                    collection: collection,
                    startsGroup: index == 0,
                    hasGroupGap: index == 0 && !result.isEmpty
                ))
            }
        }
        return result
    }
}

/// 底下那排的一张：效果的缩略图（只有画面，不带字）和名字，正在用的那张右上角一个勾。只认自己的焦点与选中，
/// 焦点挪一格只重画离开和落下的两张。只有落着焦点的那张放大、浮起、描封面色的边、带光晕，落上去时斜着扫过一道光。
struct TVImmersiveStyleTile: View, @MainActor Equatable {
    private static let size = TVImmersiveStyleShowcaseLayout.tileSize
    private static let radius: CGFloat = 12
    private static let focusScale: CGFloat = 1.12
    private static let focusLift: CGFloat = 8

    let effect: FullscreenPlayerEffect
    let isFocused: Bool
    let isSelected: Bool
    let palette: ImmersiveArtworkPalette
    let song: ImmersivePreviewSong?
    let motionIntensity: ImmersiveMotionIntensity

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 扫过缩略图的那道光：false 停在左边外面，true 扫到右边外面。
    @State private var glintSwept = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.effect == rhs.effect
            && lhs.isFocused == rhs.isFocused
            && lhs.isSelected == rhs.isSelected
            && lhs.motionIntensity == rhs.motionIntensity
            && TVImmersiveStylePreviewInputs.same(lhs.palette, rhs.palette)
            && TVImmersiveStylePreviewInputs.same(lhs.song, rhs.song)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let lifted = isFocused && !reduceMotion
        VStack(alignment: .leading, spacing: TVImmersiveStyleShowcaseLayout.tileNameGap) {
            TVImmersiveStyleThumbnail(effect: effect, palette: palette, song: song, motionIntensity: motionIntensity)
                .equatable()
                .frame(width: Self.size.width, height: Self.size.height)
                .overlay { glint }
                .clipShape(shape)
                .overlay(alignment: .topTrailing) {
                    if isSelected { selectedBadge }
                }
                .overlay {
                    shape.strokeBorder(
                        isFocused ? palette.primary : Color.white.opacity(0.16),
                        lineWidth: isFocused ? 3 : 1
                    )
                }
                .background {
                    // 光晕画在一块同形的底上，不对整张缩略图求阴影；只有落着焦点的这一张有。
                    if isFocused {
                        shape.fill(palette.primary)
                            .shadow(color: palette.primary.opacity(0.75), radius: 22)
                    }
                }
                .scaleEffect(lifted ? Self.focusScale : 1)
                .offset(y: lifted ? -Self.focusLift : 0)
            Text(verbatim: effect.localizedTitle)
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(.white.opacity(isFocused ? 1 : 0.62))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: Self.size.width, alignment: .leading)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.78), value: isFocused)
        .onChange(of: isFocused) { _, focused in
            sweepGlint(focused)
        }
    }

    /// 落上焦点那一下斜着扫过的一道光。只动位移，老款 Apple TV 上也只是多一层合成。
    private var glint: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.36),
                .init(color: .white.opacity(0.32), location: 0.5),
                .init(color: .clear, location: 0.64),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .offset(x: glintSwept ? Self.size.width : -Self.size.width)
        .opacity(isFocused ? 1 : 0)
        .allowsHitTesting(false)
    }

    private var selectedBadge: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 14, weight: .heavy))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(palette.primary, in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2) }
            .padding(8)
            .accessibilityHidden(true)
    }

    /// 聚焦时扫一次；离开时不带动画地放回左边，下次聚焦再扫。「减弱动态效果」打开时不扫。
    private func sweepGlint(_ focused: Bool) {
        guard focused, !reduceMotion else {
            var reset = Transaction()
            reset.disablesAnimations = true
            withTransaction(reset) { glintSwept = false }
            return
        }
        withAnimation(.easeInOut(duration: 0.85).delay(0.05)) { glintSwept = true }
    }
}

/// 一张缩略图：整套舞台静止的一帧，按设置页预览那块 960×540 的画布排好再整块缩到卡片大小（直接按卡片尺寸排，
/// 字号和间距会被下限卡住）。舞台用休憩态（`isResting`）：歌名、规格、歌词这些字都收起，只留画面；本来就是
/// 静止的一帧，休憩态只淡出文字、不压暗，看不出差别。原生全屏的示意没有休憩态，用不写字的 `TVImmersiveStyleNativeSketch`。
/// 输入不变时不重算：焦点挪到别的卡片上、设置栏的说明出现又收起，都不该带着十几套舞台一起重建。
private struct TVImmersiveStyleThumbnail: View, @MainActor Equatable {
    private static let canvas = CGSize(width: 960, height: 540)

    let effect: FullscreenPlayerEffect
    let palette: ImmersiveArtworkPalette
    let song: ImmersivePreviewSong?
    let motionIntensity: ImmersiveMotionIntensity

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.effect == rhs.effect
            && lhs.motionIntensity == rhs.motionIntensity
            && TVImmersiveStylePreviewInputs.same(lhs.palette, rhs.palette)
            && TVImmersiveStylePreviewInputs.same(lhs.song, rhs.song)
    }

    var body: some View {
        // 先各自合成一张图再贴:预览窗每动一帧整屏都要重新合成,不合成的话这一排七八套舞台的图层
        // (模糊、阴影)每帧跟着重算,真机上一直掉帧(每秒 2.5–3.8 次,合成后为 0)。「动态歌词」的预览里
        // 有系统视图,合成图画不出来(会变成一块占位图),它这一张照旧。
        if effect == .kineticLyrics {
            scaledStage
        } else {
            scaledStage.drawingGroup()
        }
    }

    private var scaledStage: some View {
        let tile = TVImmersiveStyleShowcaseLayout.tileSize
        return stage
            .frame(width: Self.canvas.width, height: Self.canvas.height)
            .scaleEffect(tile.width / Self.canvas.width)
            .frame(width: tile.width, height: tile.height)
            .background(ImmersiveStagePalette.obsidian)
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var stage: some View {
        if effect.isNative {
            TVImmersiveStyleNativeSketch(palette: palette, song: song)
        } else {
            ImmersiveDemoStage.make(
                effect: effect,
                metrics: ImmersiveStageMetrics(size: Self.canvas, prefersWide: true),
                palette: palette,
                levels: ImmersiveDemoStage.baseLevels,
                elapsed: 108,
                animates: false,
                isResting: true,
                motionIntensity: motionIntensity,
                song: song
            )
        }
    }
}

/// 原生全屏在缩略图里的样子：和设置页原生示意（`ImmersiveNativeEffectPreview`）同一个构图——左边封面，右边歌名、
/// 进度条和三颗键——歌名和歌手画成两道圆角条，不写字。按 960×540 画。
private struct TVImmersiveStyleNativeSketch: View {
    let palette: ImmersiveArtworkPalette
    let song: ImmersivePreviewSong?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [palette.secondary.opacity(0.96), ImmersiveStagePalette.obsidian],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            HStack(spacing: 54) {
                artwork
                    .frame(width: 286, height: 286)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .shadow(color: palette.primary.opacity(0.32), radius: 34, y: 18)
                VStack(alignment: .leading, spacing: 22) {
                    Capsule()
                        .fill(ImmersiveStagePalette.ink.opacity(0.9))
                        .frame(width: 300, height: 34)
                    Capsule()
                        .fill(ImmersiveStagePalette.text.opacity(0.4))
                        .frame(width: 210, height: 18)
                    ImmersiveHairlineProgress(fraction: 0.43, height: 5, accent: palette.primary, trackOpacity: 0.18)
                        .frame(width: 420)
                    HStack(spacing: 34) {
                        Image(systemName: "backward.fill")
                        Image(systemName: "pause.fill")
                            .font(.system(size: 29, weight: .semibold))
                            .frame(width: 68, height: 68)
                            .background(.white.opacity(0.11), in: Circle())
                        Image(systemName: "forward.fill")
                    }
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(ImmersiveStagePalette.ink.opacity(0.92))
                }
            }
            .padding(.horizontal, 66)
        }
        .overlay(alignment: .bottom) {
            ImmersiveHairlineProgress(fraction: 0.43, height: 3, accent: palette.primary)
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let song {
            ImmersiveDemoStage.heroArtwork(song, palette: palette, side: 286)
        } else {
            ZStack {
                LinearGradient(
                    colors: [palette.primary.opacity(0.92), palette.secondary, ImmersiveStagePalette.obsidian],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image("BrandMark")
                    .resizable()
                    .scaledToFill()
            }
        }
    }
}

// MARK: - 版式与暗底

/// 展示窗版式在画布（1920×1080）上的位置：右上角一条设置栏，左边一栏写名字，右边一扇 16:9 的预览窗，底下一排缩略图。
/// 预览窗取设置栏下沿到那排上沿之间放得下的最大 16:9，左边那栏至少留 `minimumColumnWidth`；四块互不重叠。
struct TVImmersiveStyleShowcaseLayout: Equatable {
    static let horizontalInset: CGFloat = 80
    static let topInset: CGFloat = 52
    static let bottomInset: CGFloat = 46
    static let toolbarHeight: CGFloat = 56
    /// 设置栏下沿到预览窗上沿。
    static let windowTopGap: CGFloat = 14
    /// 预览窗下沿到底下那排上沿：落着焦点的缩略图放大、浮起时碰不到预览窗。
    static let windowBottomGap: CGFloat = 20
    static let columnGap: CGFloat = 44
    static let minimumColumnWidth: CGFloat = 440
    static let windowCornerRadius: CGFloat = 28
    /// 焦点落在设置栏上时写出的说明最宽多少。
    static let captionMaxWidth: CGFloat = 640
    /// 底下那排的一张：16:9，和电视画面一样。
    static let tileSize = CGSize(width: 256, height: 144)
    static let tileSpacing: CGFloat = 26
    /// 两组之间多留的空。
    static let groupGap: CGFloat = 36
    /// 缩略图和名字之间。
    static let tileNameGap: CGFloat = 10
    /// 底下那排：组名一行、组名和缩略图之间的空（比放大、浮起多出来的那截宽）、缩略图、名字一行，加上下留的空。
    static let groupLabelHeight: CGFloat = 22
    static let groupLabelGap: CGFloat = 18
    static let nameLineHeight: CGFloat = 28
    static let stripTopPadding: CGFloat = 10
    static let stripBottomPadding: CGFloat = 6
    static let stripHeight: CGFloat = stripTopPadding + groupLabelHeight + groupLabelGap + tileSize.height
        + tileNameGap + nameLineHeight + stripBottomPadding

    let canvas: CGSize
    let window: CGRect
    let column: CGRect
    let strip: CGRect

    init(canvas: CGSize) {
        self.canvas = canvas
        let stripTop = canvas.height - Self.bottomInset - Self.stripHeight
        strip = CGRect(x: 0, y: stripTop, width: canvas.width, height: Self.stripHeight)
        let windowTop = Self.topInset + Self.toolbarHeight + Self.windowTopGap
        let availableHeight = max(stripTop - Self.windowBottomGap - windowTop, 0)
        let availableWidth = max(
            canvas.width - Self.horizontalInset * 2 - Self.minimumColumnWidth - Self.columnGap,
            0
        )
        let width = min(availableWidth, availableHeight * 16 / 9)
        let height = width * 9 / 16
        window = CGRect(x: canvas.width - Self.horizontalInset - width, y: windowTop, width: width, height: height)
        column = CGRect(
            x: Self.horizontalInset,
            y: windowTop,
            width: max(window.minX - Self.columnGap - Self.horizontalInset, 0),
            height: height
        )
    }

    /// 预览窗比整屏小了多少，换场时的虚化跟着按比例收。
    var windowScale: CGFloat {
        window.width / max(canvas.width, 1)
    }
}

/// 静止的暗底：近黑的底上，封面两种颜色晕开的几团柔光，预览窗后面一圈同色的光晕。不放动的东西、不写字；
/// 打开期间只在取色变了时重画，合成成一张图贴着（`drawingGroup`），预览窗每动一帧也不跟着重算。
struct TVImmersiveStyleAmbience: View, @MainActor Equatable {
    let palette: ImmersiveArtworkPalette
    let window: CGRect

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.window == rhs.window && TVImmersiveStylePreviewInputs.same(lhs.palette, rhs.palette)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                Color(red: 0.035, green: 0.035, blue: 0.05)
                RadialGradient(
                    colors: [palette.secondary.opacity(0.55), palette.secondary.opacity(0)],
                    center: UnitPoint(x: 0.06, y: 0.96),
                    startRadius: 0,
                    endRadius: size.width * 0.5
                )
                RadialGradient(
                    colors: [palette.primary.opacity(0.18), palette.primary.opacity(0)],
                    center: UnitPoint(x: 0.12, y: 0.12),
                    startRadius: 0,
                    endRadius: size.width * 0.36
                )
                RadialGradient(
                    colors: [palette.primary.opacity(0.22), palette.primary.opacity(0)],
                    center: UnitPoint(
                        x: window.midX / max(size.width, 1),
                        y: window.midY / max(size.height, 1)
                    ),
                    startRadius: window.height * 0.3,
                    endRadius: window.width * 0.85
                )
                // 预览窗后面的光晕：一块同形的色块晕开，衬在窗口底下，不是挂在动着的舞台上的阴影。
                RoundedRectangle(cornerRadius: TVImmersiveStyleShowcaseLayout.windowCornerRadius, style: .continuous)
                    .fill(palette.primary.opacity(0.42))
                    .frame(width: window.width, height: window.height)
                    .position(x: window.midX, y: window.midY)
                    .blur(radius: 60)
            }
            .frame(width: size.width, height: size.height)
        }
        .drawingGroup()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
