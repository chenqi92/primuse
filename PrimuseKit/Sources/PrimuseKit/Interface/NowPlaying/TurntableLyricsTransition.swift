import CoreGraphics
import Foundation

/// 唱盘样式下从唱片切到歌词的动画。键名不带点号,见 `VinylPressingStyle`。
public enum TurntableLyricsTransitionStyle: String, CaseIterable, Identifiable, Sendable {
    /// 声槽一圈圈剥下来、拉直,落到每一行歌词的位置,字从线上浮出来。
    case groove
    /// 盘心的封面长成方形封套,唱片滑进去,整张封套飞到小封面位。
    case sleeve
    /// 唱片放大、放平,沉到歌词后面继续转。
    case horizon

    public static let storageKey = "playerTurntableLyricsTransition"
    public static let defaultValue: Self = .groove

    public var id: String { rawValue }

    public init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .defaultValue
    }

    public var titleKey: String { "turntable_lyrics_transition_\(rawValue)" }

    /// 从头到尾多久(秒)。中途反向时从当前位置往回走,用时按剩下的路程算。
    public var duration: Double {
        switch self {
        case .groove: 0.78
        case .sleeve: 0.66
        case .horizon: 0.84
        }
    }

    /// 标题、歌词页顶栏文字什么时候淡入(从切换那一刻起,秒):等飞过去的封面让开位置。
    /// `isLyricsPane` 是歌词页顶栏,否则是封面页的歌名。
    public func paneFadeIn(isLyricsPane: Bool) -> (delay: Double, duration: Double) {
        let start = isLyricsPane ? (self == .horizon ? 0.62 : self == .groove ? 0.7 : 0.78) : 0.72
        return (duration * start, 0.2)
    }
}

/// 一次转场里不变的那几样:唱盘和小封面在哪、歌词到哪一行为止。坐标都是整页的。
public struct TurntableLyricsGeometry: Equatable, Sendable {
    public var discCenter: CGPoint
    /// 看得见的盘沿。
    public var discRadius: CGFloat
    /// 盘心圆标。整张画片的唱片等于 `discRadius`。
    public var labelRadius: CGFloat
    public var compactRect: CGRect
    public var compactCornerRadius: CGFloat
    public var pageWidth: CGFloat
    /// 歌词区的下沿,再往下是播放控件。「推近唱片」沉到这里为止,不压在控件上。
    public var lyricsBottom: CGFloat

    public init(
        discCenter: CGPoint, discRadius: CGFloat, labelRadius: CGFloat,
        compactRect: CGRect, compactCornerRadius: CGFloat, pageWidth: CGFloat, lyricsBottom: CGFloat
    ) {
        self.discCenter = discCenter
        self.discRadius = discRadius
        self.labelRadius = labelRadius
        self.compactRect = compactRect
        self.compactCornerRadius = compactCornerRadius
        self.pageWidth = pageWidth
        self.lyricsBottom = lyricsBottom
    }

    public var isUsable: Bool {
        discRadius > 20 && labelRadius > 4 && compactRect.width > 4 && compactRect.height > 4 && pageWidth > 80
            && [discCenter.x, discCenter.y, lyricsBottom].allSatisfy(\.isFinite)
    }
}

/// 某一刻各样东西的样子。
public struct TurntableLyricsFrame: Equatable, Sendable {
    public struct Disc: Equatable, Sendable {
        public var center: CGPoint
        public var scaleX: CGFloat = 1
        public var scaleY: CGFloat = 1
        public var opacity: Double = 1
        /// 从外往里还剩多大,1 是整张。
        public var keep: CGFloat = 1
        /// 圆标已经飞走了,盘心留一块空白。
        public var hidesLabel = false
    }

    public struct Arm: Equatable, Sendable {
        /// 0 照常,1 抬起停回臂架。
        public var park: Double = 0
        public var opacity: Double = 1
    }

    public struct Cover: Equatable, Sendable {
        public var center: CGPoint
        public var side: CGFloat
        /// 圆角占边长的比例,0.5 是圆。
        public var cornerRatio: CGFloat
        /// 圆标当时转到的角度还剩多少,1 是原样,0 是摆正。
        public var spin: Double
        public var tilt: Double = 0
        public var shadow: Double = 0
        public var isVisible = true
    }

    public struct Lyrics: Equatable, Sendable {
        public var opacity: Double = 1
        public var offsetY: CGFloat = 0
        /// 从左往右露出多少,1 是全部。
        public var wipe: Double = 1

        public static let settled = Self()

        public init(opacity: Double = 1, offsetY: CGFloat = 0, wipe: Double = 1) {
            self.opacity = opacity
            self.offsetY = offsetY
            self.wipe = wipe
        }
    }

    public var disc: Disc
    public var arm = Arm()
    public var cover: Cover
    public var lyrics = Lyrics()
}

/// 编排:进度 0 是唱片,1 是歌词。同一个进度永远是同一个样子,所以随时能反向,也能逐帧核对。
public enum TurntableLyricsChoreography {
    public static func frame(
        style: TurntableLyricsTransitionStyle, progress: Double, geometry: TurntableLyricsGeometry, isLight: Bool = false
    ) -> TurntableLyricsFrame {
        let p = clamp(progress)
        return switch style {
        case .groove: groove(p, geometry)
        case .sleeve: sleeve(p, geometry)
        case .horizon: horizon(p, geometry, isLight: isLight)
        }
    }

    private static func groove(_ p: Double, _ g: TurntableLyricsGeometry) -> TurntableLyricsFrame {
        let flight = easeInOut(window(p, 0.2, 0.74))
        // 一圈圈剥到只剩盘心。整张画片的唱片没有盘心,缩到差不多大再交给封面。
        let core = Double(min(g.labelRadius / g.discRadius, 0.9)) * 0.94
        let lift = 1 + 0.12 * sin(.pi * window(p, 0.2, 0.5)) * (1 - flight)
        var disc = TurntableLyricsFrame.Disc(center: g.discCenter)
        disc.keep = CGFloat(mix(1, core, smooth(window(p, 0.06, 0.34))))
        disc.opacity = 1 - window(p, 0.24, 0.33)
        return TurntableLyricsFrame(
            disc: disc,
            arm: .init(park: easeOut(smooth(window(p, 0, 0.2))), opacity: 1 - window(p, 0.12, 0.3)),
            cover: .init(
                center: arc(from: g.discCenter, to: g.compactCenter, flight, lift: g.pageWidth * 0.067),
                side: mix(g.labelRadius * 2, g.compactRect.width, CGFloat(flight)) * CGFloat(lift),
                cornerRatio: mix(0.5, g.compactCornerRatio, CGFloat(smooth(window(p, 0.26, 0.58)))),
                spin: 1 - smooth(window(p, 0.2, 0.62)),
                shadow: window(p, 0.2, 0.34),
                isVisible: p >= 0.2
            ),
            lyrics: .init(opacity: p >= 0.54 ? 1 : 0, wipe: window(p, 0.54, 0.94))
        )
    }

    private static func sleeve(_ p: Double, _ g: TurntableLyricsGeometry) -> TurntableLyricsFrame {
        // 缓起:圆标先是原样的一瞬,再长开。
        let grow = overshoot(pow(window(p, 0, 0.46), 1.35))
        let flight = easeInOut(window(p, 0.34, 0.96))
        let sleeveSide = g.discRadius * 1.43
        let side = mix(mix(g.labelRadius * 2, sleeveSide, CGFloat(grow)), g.compactRect.width, CGFloat(flight))
        let start = CGPoint(x: g.discCenter.x - g.discRadius * 0.174 * CGFloat(min(grow, 1)), y: g.discCenter.y)
        let center = arc(from: start, to: g.compactCenter, flight, lift: g.pageWidth * 0.046)
        let tilt = -0.11 * sin(.pi * window(p, 0.3, 0.92))
        // 先露出小半张,飞到一半全滑进去。
        let peek = CGFloat((smooth(window(p, 0.06, 0.36)) - easeInOut(window(p, 0.4, 0.84))) * 0.46) * side
        let follow = CGFloat(smooth(window(p, 0, 0.3)))
        let radius = mix(g.discRadius, side * 0.475, CGFloat(smooth(window(p, 0.06, 0.42))))
        var disc = TurntableLyricsFrame.Disc(center: CGPoint(
            x: mix(g.discCenter.x, center.x + CGFloat(cos(tilt)) * peek, follow),
            y: mix(g.discCenter.y, center.y + CGFloat(sin(tilt)) * peek, follow)
        ))
        disc.scaleX = radius / g.discRadius
        disc.scaleY = disc.scaleX
        disc.opacity = 1 - window(p, 0.84, 0.92)
        let reveal = easeOut(window(p, 0.52, 0.92))
        return TurntableLyricsFrame(
            disc: disc,
            arm: .init(park: easeOut(smooth(window(p, 0, 0.22))), opacity: 1 - window(p, 0.14, 0.3)),
            cover: .init(
                center: center, side: side,
                cornerRatio: mix(0.5, mix(0.035, g.compactCornerRatio, CGFloat(flight)), CGFloat(smooth(window(p, 0.02, 0.3)))),
                spin: 1 - smooth(window(p, 0, 0.34)), tilt: tilt,
                shadow: window(p, 0.04, 0.24), isVisible: p > 0
            ),
            lyrics: .init(opacity: reveal, offsetY: CGFloat(1 - reveal) * 40)
        )
    }

    private static func horizon(_ p: Double, _ g: TurntableLyricsGeometry, isLight: Bool) -> TurntableLyricsFrame {
        let sink = easeInOut(window(p, 0.06, 0.86))
        let flight = easeInOut(window(p, 0.14, 0.74))
        let lift = 1 + 0.16 * sin(.pi * window(p, 0.14, 0.5)) * (1 - flight)
        let rest = horizonRest(g)
        var disc = TurntableLyricsFrame.Disc(center: CGPoint(
            x: mix(g.discCenter.x, rest.center.x, CGFloat(sink)), y: mix(g.discCenter.y, rest.center.y, CGFloat(sink))
        ))
        disc.scaleX = mix(1, rest.scale, CGFloat(sink))
        disc.scaleY = disc.scaleX * mix(1, horizonFlatness, CGFloat(sink))
        disc.opacity = mix(1, isLight ? 0.36 : 0.56, window(p, 0.45, 0.95))
        disc.hidesLabel = p >= 0.14
        let reveal = easeOut(window(p, 0.42, 0.88))
        return TurntableLyricsFrame(
            disc: disc,
            arm: .init(park: easeOut(smooth(window(p, 0, 0.18))), opacity: 1 - window(p, 0.08, 0.24)),
            cover: .init(
                center: arc(from: g.discCenter, to: g.compactCenter, flight, lift: g.pageWidth * 0.077),
                side: mix(g.labelRadius * 2, g.compactRect.width, CGFloat(flight)) * CGFloat(lift),
                cornerRatio: mix(0.5, g.compactCornerRatio, CGFloat(smooth(window(p, 0.2, 0.56)))),
                spin: 1 - smooth(window(p, 0.14, 0.6)),
                shadow: window(p, 0.14, 0.3), isVisible: p >= 0.14
            ),
            lyrics: .init(opacity: reveal, offsetY: CGFloat(1 - reveal) * 72)
        )
    }

    public static let horizonFlatness: CGFloat = 0.5

    /// 停在歌词后面时的位置:比屏幕宽一圈,只露出上沿那一道弧。
    static func horizonRest(_ g: TurntableLyricsGeometry) -> (center: CGPoint, scale: CGFloat) {
        let radius = max(g.pageWidth * 1.34, g.discRadius)
        let top = max(g.lyricsBottom - 150, g.compactRect.maxY + 60)
        return (CGPoint(x: g.pageWidth / 2, y: top + radius * horizonFlatness), radius / g.discRadius)
    }

    // MARK: - 曲线

    static func clamp(_ value: Double) -> Double { value.isFinite ? min(max(value, 0), 1) : 0 }
    static func window(_ p: Double, _ start: Double, _ end: Double) -> Double { clamp((p - start) / max(end - start, 0.0001)) }
    static func easeInOut(_ t: Double) -> Double { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
    static func easeOut(_ t: Double) -> Double { 1 - pow(1 - t, 3) }
    static func smooth(_ t: Double) -> Double { 0.5 - 0.5 * cos(.pi * t) }
    static func overshoot(_ t: Double) -> Double { 1 + 2.25 * pow(t - 1, 3) + 1.25 * pow(t - 1, 2) }

    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    private static func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

    private static func arc(from a: CGPoint, to b: CGPoint, _ t: Double, lift: CGFloat) -> CGPoint {
        CGPoint(x: mix(a.x, b.x, CGFloat(t)), y: mix(a.y, b.y, CGFloat(t)) - CGFloat(sin(.pi * t)) * lift)
    }
}

extension TurntableLyricsGeometry {
    var compactCenter: CGPoint { CGPoint(x: compactRect.midX, y: compactRect.midY) }
    var compactCornerRatio: CGFloat { min(0.5, max(0, compactCornerRadius) / max(compactRect.width, 1)) }
}

// MARK: - 声槽

/// 一行歌词最后要落上去的那条线。
public struct TurntableLyricLine: Equatable, Sendable {
    public var centerX: CGFloat
    public var y: CGFloat
    public var width: CGFloat
    public var isActive: Bool

    public init(centerX: CGFloat, y: CGFloat, width: CGFloat, isActive: Bool) {
        self.centerX = centerX
        self.y = y
        self.width = width
        self.isActive = isActive
    }
}

/// 一道声槽:从半径 `radius` 的整圈,展开成 `target` 那条直线。
public struct TurntableGrooveStrand: Equatable, Sendable {
    /// 圈底贴着不动的那一点,从圈顶松开。
    public var anchor: CGPoint
    public var radius: CGFloat
    public var target: CGPoint
    public var halfLength: CGFloat
    public var delay: Double
    public var weight: Double
    public var endWidth: CGFloat
    public var phase: Double
}

public enum TurntableGroovePlan {
    /// 一次最多这么多行,再多的行也只露一点。
    public static let maximumLines = 9
    public static let strandsPerLine = 3

    /// 从上到下的行配从里到外的圈,都托在圈底往上翻开,展开时互不交叉。
    /// 上半张、下半张对着弯的话,中间夹着封面,看上去像一只眼睛。
    public static func strands(for lines: [TurntableLyricLine], geometry g: TurntableLyricsGeometry) -> [TurntableGrooveStrand] {
        let sorted = Array(lines.sorted { $0.y < $1.y }.prefix(maximumLines))
        let outer: CGFloat = 0.93
        let inner = min(max(0.45, g.labelRadius / g.discRadius + 0.06), 0.9)
        let gap = sorted.count > 1 ? (outer - inner) / CGFloat(sorted.count - 1) : 0.1
        var result: [TurntableGrooveStrand] = []
        for (index, line) in sorted.enumerated() {
            let ring = sorted.count > 1 ? inner + gap * CGFloat(index) : 0.77
            for strand in 0 ..< strandsPerLine {
                let radius = g.discRadius * max(0.2, ring + CGFloat(strand - 1) * min(0.04, gap * 0.36))
                result.append(TurntableGrooveStrand(
                    anchor: CGPoint(x: g.discCenter.x, y: g.discCenter.y + radius), radius: radius,
                    target: CGPoint(x: line.centerX, y: line.y), halfLength: max(12, line.width / 2),
                    delay: Double(index) * 0.02 - 0.03 + Double(strand) * 0.012,
                    weight: strand == 1 ? 1 : 0.55, endWidth: line.isActive ? 2.6 : 1.7,
                    phase: Double(index) * 1.3 + Double(strand) * 0.5
                ))
            }
        }
        return result
    }
}
