import PrimuseKit
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

// 唱盘样式下「唱片 ⇄ 歌词」的转场(iPhone、iPad)。编排在 Kit 的 `TurntableLyricsChoreography`,这里只管推进度、
// 把算出来的样子写到图层上。
//
// 唱片、唱臂、飞行的封面和声槽都是图层:每一帧由 `CADisplayLink` 直接改位置、缩放和透明度,不经过 SwiftUI。
// 只有歌词的显现走 SwiftUI,而且只在露出来的那一段里改(`TurntableLyricsReveal`、`TurntableLyricsWipe`)。

/// 转场的状态。挂在 `NowPlayingLyricsPresentation` 上:大封面那一层和歌词那一层要看同一份。
@MainActor @Observable
final class TurntableLyricsMotion {
    /// 正在动,歌词露多少由 `lyrics` 说了算。
    var drivesLyrics = false
    var lyrics = TurntableLyricsFrame.Lyrics.settled
    /// 停在歌词页:唱盘收起来,顶上画真的小封面。
    var restsInLyrics = false
    /// 「推近唱片」时唱盘画在歌词下面那一层,要画的东西放在这里(`TurntableDeckBehindLyrics`)。
    var deckBehindLyrics: TurntableDeckInputs?
    @ObservationIgnored let surfaces = ImmersiveVinylRotation()
    @ObservationIgnored weak var interaction: TurntableTonearmInteraction?
    /// 唱盘和小封面换手时要不要淡一下:没有转场可走(减少动态效果、版面不合适)时才淡。
    @ObservationIgnored var restFade: Animation?
    @ObservationIgnored var setup: TurntableLyricsSetup?
    @ObservationIgnored var coverImage: CGImage?
    /// 歌词区在整页里的位置,和每一行排在哪。
    @ObservationIgnored var lyricsRect = CGRect.zero
    @ObservationIgnored weak var rows: LyricRowAnchorYs?
    @ObservationIgnored var progress: Double = 0
    @ObservationIgnored var target: Double = 0
    @ObservationIgnored var speed: Double = 0
    @ObservationIgnored var isRunning = false
    #if os(iOS)
    @ObservationIgnored weak var stage: TurntableLyricsStageView?
    @ObservationIgnored var run: TurntableLyricsRun?
    @ObservationIgnored var link: CADisplayLink?
    @ObservationIgnored var lastTimestamp: CFTimeInterval?
    @ObservationIgnored var clock: CFTimeInterval = 0
    @ObservationIgnored var frames = TurntableLyricsFrameLog()
    #endif

    init() {}
}

/// 转场要的输入。版面、设置变了就换一份。
struct TurntableLyricsSetup: Equatable {
    var coverRect: CGRect
    var compactRect: CGRect?
    var compactCornerRadius: CGFloat
    var isCoverPlacement: Bool
    /// 歌词一直挂着、和唱盘同一页(手机竖屏)。别的版面里歌词自己进出,只动唱片和封面。
    var sharesLyrics: Bool
    var style: TurntableLyricsTransitionStyle
    /// 盘心圆标占盘沿的比例。
    var labelRatio: CGFloat
    var isAwake: Bool
    var isPlaying: Bool
    var isLight: Bool
    var reduceMotion: Bool
    var lead: SIMD3<Float>
    var tail: SIMD3<Float>
}

/// 画唱盘要的那几样。
struct TurntableDeckInputs: Equatable {
    var subject: NowPlayingArtworkSwapSubject
    var rect: CGRect
    var isPlaying: Bool
    var isSurfaceAwake: Bool
    var loadsHighResolution: Bool
    var isLightAppearance: Bool
}

/// 每行歌词排在哪。普通引用:滚动、排版时都在写,不能引起重绘。
@MainActor
final class LyricRowAnchorYs {
    struct Row {
        var frame: CGRect
        var text: String
        var fontSize: CGFloat
        /// 文字贴左是 0,居中 0.5,贴右 1。
        var alignment: CGFloat
    }

    private(set) var values: [Int: CGFloat] = [:]
    private(set) var lowestBuiltRow: Int?
    private(set) var rows: [Int: Row] = [:] // bounded: the lyric rows of the current song
    private(set) var metrics: LyricScrollMetrics?
}

extension LyricRowAnchorYs {
    func record(_ row: Row, index: Int, anchorY: CGFloat) {
        if index < (lowestBuiltRow ?? Int.max) { lowestBuiltRow = index }
        values[index] = anchorY
        rows[index] = row
    }

    func noteScroll(_ metrics: LyricScrollMetrics, motion: TurntableLyricsMotion?) {
        self.metrics = metrics
        if let motion, motion.rows !== self { motion.rows = self }
    }

    func removeAll() {
        lowestBuiltRow = nil
        values.removeAll()
        rows.removeAll()
    }
}

extension EnvironmentValues {
    @Entry var turntableLyricsMotion: TurntableLyricsMotion? = nil
}

// MARK: - 歌词那一层

extension TurntableLyricsMotion {
    /// 标题和歌词页顶栏跟着转场的节拍淡入;不归它管时照原来的。
    func paneAnimation(appearing: Bool, isLyricsPane: Bool, reduceMotion: Bool) -> Animation {
        guard drivesLyrics, appearing, !reduceMotion, let setup else {
            return NowPlayingLyricsHandoffAnimation.opacity(appearing: appearing, reduceMotion: reduceMotion)
        }
        let fade = setup.style.paneFadeIn(isLyricsPane: isLyricsPane)
        return .easeOut(duration: fade.duration).delay(fade.delay)
    }
}

#if !os(iOS)
// Mac 的播放页唱盘和歌词各占一边,没有这段转场。
extension TurntableLyricsMotion {
    func lyricsWillChange(to isVisible: Bool) {}
    func lyricsRectChanged(to rect: CGRect) {}
}
#endif

/// 转场途中歌词露多少、往下偏多少。停着时是 1 和 0,和没有这一层一样。
struct TurntableLyricsReveal: ViewModifier {
    let motion: TurntableLyricsMotion?

    func body(content: Content) -> some View {
        let pose = motion?.drivesLyrics == true ? motion?.lyrics ?? .settled : .settled
        content
            .opacity(pose.opacity)
            .offset(y: pose.offsetY)
            // 开关是包在动画里变的,这两样自己逐帧走。
            .animation(nil, value: pose)
    }
}

/// 「声纹化词」:字从左往右擦出来,上面的行稍早一点。画在歌词本来就有的那层遮罩里,停着时不多一层。
struct TurntableLyricsWipe: ViewModifier {
    @Environment(\.turntableLyricsMotion) private var motion

    func body(content: Content) -> some View {
        let wipe = motion?.drivesLyrics == true ? motion?.lyrics.wipe ?? 1 : 1
        if wipe < 1 {
            content.mask {
                GeometryReader { geometry in
                    let width = geometry.size.width * 1.9
                    LinearGradient(stops: [
                        .init(color: .black, location: 0), .init(color: .black, location: 0.62), .init(color: .clear, location: 1),
                    ], startPoint: .leading, endPoint: .trailing)
                        .frame(width: width, height: geometry.size.height * 1.5)
                        .rotationEffect(.degrees(9))
                        .position(x: -width * 0.58 + width * 1.06 * wipe, y: geometry.size.height / 2)
                }
            }
        } else {
            content
        }
    }
}

/// 「推近唱片」的唱盘画在歌词下面:转场途中和停下来以后,歌词都压在唱片上。
struct TurntableDeckBehindLyrics: View {
    let motion: TurntableLyricsMotion?

    var body: some View {
        if let motion, let deck = motion.deckBehindLyrics {
            TurntableDeckLayer(motion: motion, deck: deck)
        }
    }
}

struct TurntableDeckLayer: View {
    let motion: TurntableLyricsMotion
    let deck: TurntableDeckInputs

    var body: some View {
        let side = max(min(deck.rect.width, deck.rect.height), 1)
        let staysVisible = motion.deckBehindLyrics != nil
        NowPlayingTurntableDeckView(
            subject: deck.subject, renderSize: side, isCoverPlacement: true, isPlaying: deck.isPlaying,
            isSurfaceAwake: deck.isSurfaceAwake && (staysVisible || !motion.restsInLyrics),
            loadsHighResolution: deck.loadsHighResolution, isLightAppearance: deck.isLightAppearance,
            tonearmInteraction: motion.interaction, lyricsMotion: motion
        )
        // 停在歌词后面时转得很慢,30 帧就够。
        .environment(\.immersiveVinylFramesPerSecond, staysVisible && motion.restsInLyrics ? 30 : nil)
        .frame(width: side, height: side)
        .position(x: deck.rect.midX, y: deck.rect.midY)
        .transaction { $0.animation = nil }
        .opacity(motion.restsInLyrics && !staysVisible ? 0 : 1)
        .animation(motion.restFade, value: motion.restsInLyrics)
        .allowsHitTesting(false)
    }
}
