import Foundation

/// iPhone Duo 这类折叠屏合上、展开时（窗口从外屏换到内屏，或反过来），整屏做一次归位过渡：
/// 内容从轻微模糊、沿开合方向略微拉伸、略微变淡的样子平滑回到原样，像系统自己的开合效果那样
/// 「锁定在空间里」；页面里的元素照旧各自滑到新位置。
///
/// 只认「换了一块屏幕」：窗口所在的屏幕变了，或者 iPhone 上的画布在「常规宽 + 常规高」（Duo 内屏）
/// 与其它之间翻转、而且前后都铺满整块屏幕。普通 iPhone 转屏（Pro Max 横屏是常规宽 + 紧凑高）、
/// Duo 同一块屏幕上转屏、分屏多任务里拖宽拖窄、iPad 都不算。
public enum ScreenChangeTransitionPolicy {
    /// 某一刻窗口所在的画布。
    public struct Canvas: Equatable, Sendable {
        /// 窗口所在屏幕的标识；拿不到时为 nil（只按画布翻转判定）。
        public var screenID: Int?
        public var width: Double
        public var height: Double
        public var screenWidth: Double
        public var screenHeight: Double
        public var isRegularWidth: Bool
        public var isRegularHeight: Bool
        public var isPhone: Bool

        public init(
            screenID: Int?,
            width: Double,
            height: Double,
            screenWidth: Double,
            screenHeight: Double,
            isRegularWidth: Bool,
            isRegularHeight: Bool,
            isPhone: Bool
        ) {
            self.screenID = screenID
            self.width = width
            self.height = height
            self.screenWidth = screenWidth
            self.screenHeight = screenHeight
            self.isRegularWidth = isRegularWidth
            self.isRegularHeight = isRegularHeight
            self.isPhone = isPhone
        }

        /// iPhone 上常规宽 + 常规高的画布：只有折叠屏展开（Duo 内屏）才会这样，普通 iPhone 横屏是紧凑高。
        public var isExpanded: Bool {
            isPhone && isRegularWidth && isRegularHeight
        }

        /// 窗口铺满了整块屏幕（不在分屏里）。屏幕尺寸可能按另一个朝向报，宽高互换也算。
        public var fillsScreen: Bool {
            guard width > 0, height > 0, screenWidth > 0, screenHeight > 0 else { return false }
            let tolerance = 1.0
            let same = abs(width - screenWidth) <= tolerance && abs(height - screenHeight) <= tolerance
            let swapped = abs(width - screenHeight) <= tolerance && abs(height - screenWidth) <= tolerance
            return same || swapped
        }
    }

    public enum Axis: Equatable, Sendable {
        /// 书本式开合（Duo 的铰链是竖的）：画布横向变宽或变窄。
        case horizontal
        case vertical
    }

    public struct Change: Equatable, Sendable {
        /// 沿哪个方向拉伸：画布变化大的那一边。
        public var axis: Axis
        /// 换到了更大的屏幕（展开）。
        public var isUnfolding: Bool
    }

    /// 从上一次的画布换到这一次，算不算换了一块屏幕；算的话给出拉伸方向。
    public static func change(from previous: Canvas?, to current: Canvas) -> Change? {
        guard let previous, previous.isPhone, current.isPhone else { return nil }
        let screenChanged = previous.screenID != nil
            && current.screenID != nil
            && previous.screenID != current.screenID
        let canvasFlipped = previous.isExpanded != current.isExpanded
            && previous.fillsScreen
            && current.fillsScreen
        guard screenChanged || canvasFlipped else { return nil }
        let widthChange = abs(current.width - previous.width)
        let heightChange = abs(current.height - previous.height)
        return Change(
            axis: widthChange >= heightChange ? .horizontal : .vertical,
            isUnfolding: current.width * current.height > previous.width * previous.height
        )
    }

    // MARK: - 过渡的样子

    /// 从开始归位到回到原样的时长（秒）。有铰链读数时归位接在系统的开合过渡之后，略放慢一点看得出来。
    public static let duration: Double = 0.55
    /// 接在系统过渡之后开始时（内容已经是清楚的），先用这么久（秒）淡进起点，不硬切到模糊。
    public static let rampInDuration: Double = 0.07
    /// 起点的模糊半径（点）。
    public static let blurRadius: Double = 14
    /// 起点沿开合方向多拉伸的比例。
    public static let stretch: Double = 0.05
    /// 起点的不透明度。
    public static let dimmedOpacity: Double = 0.88
    /// 开了减弱动态效果：不模糊、不拉伸，只做这么短的一次淡入。
    public static let reducedMotionDuration: Double = 0.2
    public static let reducedMotionOpacity: Double = 0.55

    /// 过渡走到 `progress`（1 是换屏那一刻，0 是回到原样）时的样子。
    public struct Frame: Equatable, Sendable {
        public var scaleX: Double
        public var scaleY: Double
        public var blurRadius: Double
        public var opacity: Double
    }

    public static func frame(progress: Double, axis: Axis, reduceMotion: Bool) -> Frame {
        let p = progress.isFinite ? min(max(progress, 0), 1) : 0
        if reduceMotion {
            return Frame(scaleX: 1, scaleY: 1, blurRadius: 0, opacity: 1 - (1 - reducedMotionOpacity) * p)
        }
        let scale = 1 + stretch * p
        return Frame(
            scaleX: axis == .horizontal ? scale : 1,
            scaleY: axis == .vertical ? scale : 1,
            blurRadius: blurRadius * p,
            opacity: 1 - (1 - dimmedOpacity) * p
        )
    }

    /// 屏幕的物理像素宽高比够方（长边 / 短边 < 1.6）才可能是折叠屏：Duo 内外屏都在 1.45 上下，
    /// 普通 iPhone 都在 1.7 以上（SE 1.78，其余 2.1 以上）。只在 iPhone 上用（iPad 本来就方）。
    public static func isFoldableScreen(nativeWidth: Double, nativeHeight: Double) -> Bool {
        let longSide = max(nativeWidth, nativeHeight)
        let shortSide = min(nativeWidth, nativeHeight)
        guard shortSide > 0, longSide.isFinite else { return false }
        return longSide / shortSide < 1.6
    }
}

// MARK: - 按铰链决定什么时候开始（iOS 27.1 起）

extension ScreenChangeTransitionPolicy {
    /// 有铰链读数时（iOS 27.1 起的 iPhone Duo），整屏归位等「铰链停稳在另一端、窗口也已经换了屏」
    /// 之后才开始：系统自己的开合过渡（整窗模糊、拉伸）在铰链停稳前播完，归位接在它后面，不和它
    /// 叠在一起被盖住。窗口可能分几步改尺寸、中间态不铺满整屏，所以铰链这条路不要求画布判定成立，
    /// 只要打开 / 合上期间窗口的尺寸或屏幕变过就算。
    ///
    /// 没有铰链读数（Xcode 27.0 构建、iOS 27.1 以前、拿不到铰链的设备）时退回尺寸判定
    /// （`change(from:to:)`），换屏那一刻立刻开始，和原来一样。
    ///
    /// 纯状态机：调用方把铰链状态变化、窗口画布变化和到点的复查按时间顺序喂进来，照返回的决定办
    /// （开始归位 / 过一会儿再 `tick` / 什么都不做），原因写进诊断日志。
    public struct HingeSequencer: Sendable {
        public enum HingeStatus: String, Sendable, Equatable {
            case closed, partiallyOpen, fullyOpen

            /// 停在一端（合上或完全打开）。
            public var isResting: Bool { self != .partiallyOpen }
        }

        public enum Decision: Equatable, Sendable {
            /// 现在开始整屏归位。
            case fire(axis: Axis, reason: String)
            /// 过这么多秒再调一次 `tick(at:)`。
            case recheck(after: Double, reason: String)
            /// 什么都不做。
            case skip(reason: String)
        }

        /// 铰链停在一端这么久才算停稳（秒）。
        public static let settleDelay: Double = 0.18
        /// 铰链停稳之后最多再等窗口换屏这么久；过了还没换就不做归位。
        public static let windowWait: Double = 1.5
        /// 铰链还停着、窗口先变了：等铰链读数这么久，一直没动就按尺寸判定处理（转屏、分屏拖动都不算换屏）。
        public static let hingeGrace: Double = 0.4

        private struct CanvasMove: Sendable {
            var axis: Axis
            var at: Double
            /// 尺寸判定也认这是一次换屏。
            var isScreenChange: Bool
        }

        /// 收到过铰链读数（而且没有被告知不可用）。
        public private(set) var hasHinge = false
        public private(set) var status: HingeStatus?
        /// 上一次停稳在哪一端。
        private var restingStatus: HingeStatus?
        /// 这次离开那一端的时刻。
        private var leftRestAt: Double?
        /// 到了另一端的时刻（在等它停稳）。
        private var arrivedAt: Double?
        /// 铰链已经停稳、窗口还没换屏时，最多等到这一刻。
        private var awaitingWindowUntil: Double?
        /// 最近一次窗口画布的变化（还没被一次归位用掉）。
        private var canvasMove: CanvasMove?

        public init() {}

        /// 铰链状态变了（只在状态变化时调，角度变化不用）；`nil` 是拿不到铰链读数。
        public mutating func hingeChanged(to newStatus: HingeStatus?, at time: Double) -> Decision {
            guard let newStatus else {
                self = HingeSequencer()
                return .skip(reason: "hinge unavailable, size-based fallback")
            }
            hasHinge = true
            let previous = status
            status = newStatus
            guard let previous else {
                if newStatus.isResting { restingStatus = newStatus }
                return .skip(reason: "initial hinge \(newStatus.rawValue)")
            }
            guard previous != newStatus else { return .skip(reason: "hinge still \(newStatus.rawValue)") }
            if newStatus == .partiallyOpen {
                if leftRestAt == nil { leftRestAt = time }
                arrivedAt = nil
                awaitingWindowUntil = nil
                return .skip(reason: "hinge moving")
            }
            if let restingStatus, restingStatus == newStatus {
                // 打开一半又合回去（或反过来）：没换屏。窗口若中途换过又换回来，净变化也是零。
                clearMotion()
                canvasMove = nil
                return .skip(reason: "hinge back to \(newStatus.rawValue), no fold")
            }
            if leftRestAt == nil { leftRestAt = time }
            arrivedAt = time
            return .recheck(after: Self.settleDelay, reason: "hinge reached \(newStatus.rawValue), waiting to settle")
        }

        /// 窗口的画布变了（尺寸、所在屏幕或尺寸等级）。
        public mutating func canvasChanged(from previous: Canvas, to current: Canvas, at time: Double) -> Decision {
            let sizeChange = ScreenChangeTransitionPolicy.change(from: previous, to: current)
            guard previous.screenID != current.screenID
                || previous.width != current.width
                || previous.height != current.height
                || sizeChange != nil
            else { return .skip(reason: "canvas unchanged") }
            guard hasHinge else {
                if let sizeChange {
                    return .fire(axis: sizeChange.axis, reason: "screen change, no hinge data")
                }
                return .skip(reason: "canvas changed, not a screen change")
            }
            let axis = sizeChange?.axis
                ?? (abs(current.width - previous.width) >= abs(current.height - previous.height) ? .horizontal : .vertical)
            canvasMove = CanvasMove(axis: axis, at: time, isScreenChange: sizeChange != nil)
            if let arrivedAt, status?.isResting == true {
                if awaitingWindowUntil != nil || time - arrivedAt >= Self.settleDelay {
                    return complete(axis: axis, reason: "window moved after hinge settled at \(status?.rawValue ?? "?")")
                }
                return .recheck(
                    after: Self.settleDelay - (time - arrivedAt),
                    reason: "window moved, hinge still settling"
                )
            }
            if status == .partiallyOpen || leftRestAt != nil {
                return .skip(reason: "window moved while hinge is moving, wait for it to settle")
            }
            return .recheck(after: Self.hingeGrace, reason: "window changed with hinge at rest, waiting for hinge")
        }

        /// 到了上一次决定里约好的复查时间。
        public mutating func tick(at time: Double) -> Decision {
            if let arrivedAt, let status, status.isResting {
                let settledFor = time - arrivedAt
                if settledFor < Self.settleDelay - 0.001 {
                    return .recheck(after: Self.settleDelay - settledFor, reason: "hinge still settling")
                }
                if let move = canvasMove, move.at >= (leftRestAt ?? arrivedAt) - Self.hingeGrace {
                    return complete(axis: move.axis, reason: "hinge settled at \(status.rawValue), window already moved")
                }
                guard let until = awaitingWindowUntil else {
                    awaitingWindowUntil = time + Self.windowWait
                    return .recheck(after: Self.windowWait, reason: "hinge settled at \(status.rawValue), waiting for the window")
                }
                if time >= until - 0.001 {
                    restingStatus = status
                    clearMotion()
                    return .skip(reason: "hinge settled at \(status.rawValue) but the window never moved")
                }
                return .skip(reason: "still waiting for the window")
            }
            if let move = canvasMove, leftRestAt == nil, status?.isResting != false {
                let waited = time - move.at
                if waited < Self.hingeGrace - 0.001 {
                    return .recheck(after: Self.hingeGrace - waited, reason: "waiting for hinge")
                }
                canvasMove = nil
                if move.isScreenChange {
                    return .fire(axis: move.axis, reason: "screen change without hinge motion")
                }
                return .skip(reason: "window resized without hinge motion")
            }
            return .skip(reason: "nothing pending")
        }

        private mutating func complete(axis: Axis, reason: String) -> Decision {
            if let status, status.isResting { restingStatus = status }
            clearMotion()
            canvasMove = nil
            return .fire(axis: axis, reason: reason)
        }

        private mutating func clearMotion() {
            leftRestAt = nil
            arrivedAt = nil
            awaitingWindowUntil = nil
        }
    }
}


// MARK: - Fluent 封面飞行与钻取过渡

/// Windows Fluent 2 风格的连贯封面飞行与钻取（Drill-In / Drill-Out / Continuum）过渡规则。
///
/// 桌面端（macOS 各专辑入口 ↔ 专辑详情页）与移动端（iOS 封面缩放与头图下拉弹性）共用这份纯数值规则：
/// - 进入详情时：底层总览以被点击封面为锚点轻度放大潜入淡出（始终 >= 1.0 不露边缘黑框），封面按 Fluent 2
///   指数缓出曲线零过冲飞向详情头图，详情氛围底满幅柔和浮现，标题/按钮从封面右侧顺势横滑展开，曲目表错峰上浮；
/// - 返回总览时：详情文字与曲目表在前 1/3 内迅速清场，单张封面逆向飞回原卡片格位，底层总览由潜入态平滑收拢复原；
/// - 进场中途按返回时从封面此刻的空中实时坐标无缝折返，源/目标离屏或减弱动态效果时自动退化。
public enum FluentDrillTransitionPolicy {
    public struct Rect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public var minX: Double { x }
        public var minY: Double { y }
        public var maxX: Double { x + width }
        public var maxY: Double { y + height }
        public var midX: Double { x + width / 2 }
        public var midY: Double { y + height / 2 }

        public var isValid: Bool {
            x.isFinite && y.isFinite && width.isFinite && height.isFinite
                && width > 1 && height > 1
        }
    }

    public struct Size: Equatable, Sendable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }

        public var isValid: Bool {
            width.isFinite && height.isFinite && width > 1 && height > 1
        }
    }

    public struct Anchor: Equatable, Sendable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }

        public static let center = Anchor(x: 0.5, y: 0.5)
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case entering
        case presented
        case exiting
    }

    public enum Direction: Equatable, Sendable {
        case drillIn
        case drillOut
    }

    public struct CoverFrame: Equatable, Sendable {
        public var rect: Rect
        public var cornerRadius: Double
        public var shadowRadius: Double
        public var shadowOpacity: Double
        public var borderHighlightOpacity: Double
    }

    public struct LayerFrame: Equatable, Sendable {
        public var overviewScale: Double
        public var overviewOpacity: Double
        public var detailBackdropOpacity: Double
        public var detailHeaderOpacity: Double
        public var detailHeaderOffsetX: Double
        public var detailContentOpacity: Double
        public var detailContentOffsetY: Double
        public var hidesSourceArtwork: Bool
        public var hidesDestinationArtwork: Bool
    }

    public struct HeroOverscrollFrame: Equatable, Sendable {
        public var scale: Double
        public var offsetY: Double
    }

    // MARK: - Fluent 2 档位参数

    /// 钻入时长（秒）：Fluent 2 Connected Animation 指数缓出，首帧高速离地、后段丝绒落位零过冲。
    public static let enterDuration: Double = 0.40
    /// 返回时长（秒）：较钻入干脆约 25%，退场利落不拖泥带水。
    public static let exitDuration: Double = 0.30
    /// 减弱动态效果时的纯交叉淡入时长（秒）。
    public static let reducedMotionDuration: Double = 0.18

    /// 总览页潜入时的放大比例（始终 >= 1.0，不露画布外边框）。
    public static let overviewZoomInScale: Double = 1.032
    /// 详情页页头（标题与操作按钮）从封面右侧滑入的起始偏移（点）。
    public static let detailHeaderEnterOffsetX: Double = -16
    /// 详情页页头退场时的轻微左收偏移（点）。
    public static let detailHeaderExitOffsetX: Double = -8
    /// 详情页曲目表进场时轻度上浮的起点距离（点）。
    public static let detailEnterOffsetY: Double = 22
    /// 详情页曲目表退场时轻度下沉的终点距离（点）。
    public static let detailExitOffsetY: Double = 10

    /// 封面飞行中点的最大向上重力弧线抬升量（点）。
    public static let maxGravityArcLift: Double = 16
    /// 飞行距离折算成弧线抬升量的比例。
    public static let gravityArcRatio: Double = 0.06

    public static let restingShadowRadius: Double = 10
    public static let restingShadowOpacity: Double = 0.22
    public static let flightShadowRadius: Double = 26
    public static let flightShadowOpacity: Double = 0.38
    /// 飞行中段的 Fluent Elevation 细高光描边透明度。
    public static let flightBorderHighlightOpacity: Double = 0.24

    /// iOS 详情页下拉过卷时的最大头图拉伸比例。
    public static let heroOverscrollMaxStretch: Double = 0.24

    // MARK: - Fluent 2 三次贝塞尔曲线

    /// 求值标准 CSS/Fluent 三次贝塞尔 `cubic-bezier(x1, y1, x2, y2)` 在归一化时间 `t ∈ [0, 1]` 处的输出。
    public static func cubicBezier(
        x1: Double, y1: Double, x2: Double, y2: Double, t: Double
    ) -> Double {
        guard t.isFinite else { return 0 }
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }

        let ax = 3 * x1 - 3 * x2 + 1
        let bx = 3 * x2 - 6 * x1
        let cx = 3 * x1
        let ay = 3 * y1 - 3 * y2 + 1
        let by = 3 * y2 - 6 * y1
        let cy = 3 * y1

        func sampleX(_ u: Double) -> Double { ((ax * u + bx) * u + cx) * u }
        func sampleY(_ u: Double) -> Double { ((ay * u + by) * u + cy) * u }
        func derivativeX(_ u: Double) -> Double { (3 * ax * u + 2 * bx) * u + cx }

        var u = t
        for _ in 0..<6 {
            let err = sampleX(u) - t
            if abs(err) < 1e-6 { return sampleY(u) }
            let d = derivativeX(u)
            if abs(d) < 1e-6 { break }
            u = min(max(u - err / d, 0), 1)
        }
        var lo = 0.0
        var hi = 1.0
        u = t
        for _ in 0..<12 {
            let x = sampleX(u)
            if abs(x - t) < 1e-6 { break }
            if x < t { lo = u } else { hi = u }
            u = 0.5 * (lo + hi)
        }
        return sampleY(u)
    }

    /// Fluent 2 钻入缓动：极快起速 + 长尾平滑减速，零过冲。
    public static func enterEase(_ rawProgress: Double) -> Double {
        cubicBezier(x1: 0.10, y1: 0.90, x2: 0.20, y2: 1.0, t: rawProgress)
    }

    /// Fluent 2 钻出缓动：迅捷离位 + 干脆回落原格位，零过冲。
    public static func exitEase(_ rawProgress: Double) -> Double {
        cubicBezier(x1: 0.16, y1: 0.88, x2: 0.26, y2: 1.0, t: rawProgress)
    }

    /// 详情页内容柔和缓出曲线。
    private static func contentEase(_ rawProgress: Double) -> Double {
        cubicBezier(x1: 0.15, y1: 0.85, x2: 0.30, y2: 1.0, t: rawProgress)
    }

    private static func remap(_ value: Double, start: Double, end: Double) -> Double {
        guard end > start else { return value >= end ? 1 : 0 }
        return min(max((value - start) / (end - start), 0), 1)
    }

    // MARK: - 几何判定与插值

    /// 封面区域是否仍在可见视口内（允许略微超出边缘 `margin`）。
    public static func isRectVisible(
        _ rect: Rect,
        in viewport: Size,
        margin: Double = 24
    ) -> Bool {
        guard rect.isValid, viewport.isValid else { return false }
        let safeMargin = max(0, margin)
        return rect.maxX > -safeMargin
            && rect.minX < viewport.width + safeMargin
            && rect.maxY > -safeMargin
            && rect.minY < viewport.height + safeMargin
    }

    /// 这次钻取是否具备执行共享封面飞行的条件；否则无缝退化为纯钻取淡入淡出。
    public static func shouldFlyCover(
        source: Rect?,
        destination: Rect?,
        viewport: Size,
        reduceMotion: Bool
    ) -> Bool {
        guard !reduceMotion, let source, let destination else { return false }
        return isRectVisible(source, in: viewport)
            && isRectVisible(destination, in: viewport)
    }

    /// 计算底层总览潜入/收拢的缩放锚点：锁定在被点击封面的中心，边缘夹在 [0.15, 0.85] 避免极端偏心。
    public static func overviewAnchor(source: Rect?, viewport: Size) -> Anchor {
        guard let source, source.isValid, viewport.isValid else { return .center }
        let x = min(max(source.midX / viewport.width, 0.15), 0.85)
        let y = min(max(source.midY / viewport.height, 0.15), 0.85)
        return Anchor(x: x, y: y)
    }

    /// 飞行封面在已缓动进度 `progress`（0 = 起点，1 = 终点）处的几何、圆角、阴影与高光描边。
    public static func coverFrame(
        from: Rect,
        to: Rect,
        fromCornerRadius: Double,
        toCornerRadius: Double,
        progress: Double
    ) -> CoverFrame {
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        let width = max(1, from.width + (to.width - from.width) * clamped)
        let height = max(1, from.height + (to.height - from.height) * clamped)
        let x = from.x + (to.x - from.x) * clamped
        let linearY = from.y + (to.y - from.y) * clamped

        let distance = hypot(to.midX - from.midX, to.midY - from.midY)
        let arcWave = (clamped <= 0 || clamped >= 1) ? 0 : sin(Double.pi * clamped)
        let arcLift = min(maxGravityArcLift, distance * gravityArcRatio) * arcWave

        let radius = max(0, fromCornerRadius + (toCornerRadius - fromCornerRadius) * clamped)
        let shadowRadius = restingShadowRadius + (flightShadowRadius - restingShadowRadius) * arcWave
        let shadowOpacity = restingShadowOpacity + (flightShadowOpacity - restingShadowOpacity) * arcWave
        let borderOpacity = flightBorderHighlightOpacity * arcWave

        return CoverFrame(
            rect: Rect(x: x, y: linearY - arcLift, width: width, height: height),
            cornerRadius: radius,
            shadowRadius: shadowRadius,
            shadowOpacity: shadowOpacity,
            borderHighlightOpacity: borderOpacity
        )
    }

    /// 总览层与详情三层（氛围底图、页头信息、曲目内容）在归一化时间 `rawProgress ∈ [0, 1]` 时的变换。
    public static func layerFrame(
        direction: Direction,
        progress rawProgress: Double,
        hasCoverFlight: Bool,
        reduceMotion: Bool
    ) -> LayerFrame {
        let t = rawProgress.isFinite ? min(max(rawProgress, 0), 1) : 0
        if reduceMotion {
            let fade = direction == .drillIn ? t : (1 - t)
            return LayerFrame(
                overviewScale: 1,
                overviewOpacity: 1 - fade,
                detailBackdropOpacity: fade,
                detailHeaderOpacity: fade,
                detailHeaderOffsetX: 0,
                detailContentOpacity: fade,
                detailContentOffsetY: 0,
                hidesSourceArtwork: false,
                hidesDestinationArtwork: false
            )
        }

        let inFlight = hasCoverFlight && t < 1
        switch direction {
        case .drillIn:
            let eased = enterEase(t)
            let overviewScale = 1 + (overviewZoomInScale - 1) * eased
            let overviewOpacity = 1 - remap(t, start: 0.0, end: 0.48)

            let backdropOpacity = contentEase(remap(t, start: 0.0, end: 0.56))
            let headerT = contentEase(remap(t, start: 0.14, end: 0.78))
            let contentT = contentEase(remap(t, start: 0.22, end: 0.96))
            return LayerFrame(
                overviewScale: overviewScale,
                overviewOpacity: overviewOpacity,
                detailBackdropOpacity: backdropOpacity,
                detailHeaderOpacity: headerT,
                detailHeaderOffsetX: detailHeaderEnterOffsetX * (1 - headerT),
                detailContentOpacity: contentT,
                detailContentOffsetY: detailEnterOffsetY * (1 - contentT),
                hidesSourceArtwork: inFlight,
                hidesDestinationArtwork: inFlight
            )

        case .drillOut:
            let eased = exitEase(t)
            let overviewScale = overviewZoomInScale - (overviewZoomInScale - 1) * eased
            let overviewOpacity = contentEase(remap(t, start: 0.10, end: 0.70))

            let backdropOpacity = 1 - remap(t, start: 0.0, end: 0.44)
            let headerOut = remap(t, start: 0.0, end: 0.30)
            let contentOut = remap(t, start: 0.0, end: 0.34)
            return LayerFrame(
                overviewScale: overviewScale,
                overviewOpacity: overviewOpacity,
                detailBackdropOpacity: backdropOpacity,
                detailHeaderOpacity: 1 - headerOut,
                detailHeaderOffsetX: detailHeaderExitOffsetX * headerOut,
                detailContentOpacity: 1 - contentOut,
                detailContentOffsetY: detailExitOffsetY * contentOut,
                hidesSourceArtwork: inFlight,
                hidesDestinationArtwork: inFlight
            )
        }
    }

    /// iOS 详情页下拉过卷时的弹性头图变换：顶部紧贴屏顶不露缝，封面随下拉阻力放大延伸。
    public static func heroOverscrollFrame(
        pullOffset: Double,
        heroHeight: Double,
        reduceMotion: Bool
    ) -> HeroOverscrollFrame {
        guard !reduceMotion,
              pullOffset.isFinite, heroHeight.isFinite,
              pullOffset > 0, heroHeight > 1 else {
            return HeroOverscrollFrame(scale: 1, offsetY: 0)
        }
        let maxExtra = heroHeight * heroOverscrollMaxStretch
        // 阻尼曲线：前段跟手 1:1，继续拉时柔和趋近上限。
        let dampedExtra = maxExtra * (1 - exp(-pullOffset / maxExtra))
        let scale = 1 + dampedExtra / heroHeight
        return HeroOverscrollFrame(scale: scale, offsetY: -pullOffset)
    }

    /// 静止、入场、退场状态机：支持进场中途按实时空中坐标无缝折返，并防止过期完成回调串台。
    public struct State: Equatable, Sendable {
        public private(set) var presentedID: String?
        public private(set) var phase: Phase = .idle
        public private(set) var flightID: String?
        public private(set) var sourceRect: Rect?
        public private(set) var destinationRect: Rect?
        public private(set) var exitStartRect: Rect?
        public private(set) var sourceCornerRadius: Double = 8
        public private(set) var destinationCornerRadius: Double = 12
        public private(set) var exitStartCornerRadius: Double = 12
        public private(set) var generation: UInt64 = 0

        public init() {}

        public var isShowingDetail: Bool {
            presentedID != nil && phase != .idle
        }

        public var isTransitioning: Bool {
            phase == .entering || phase == .exiting
        }

        /// 当前阶段实际用于飞行插值的起点矩形。
        public var activeFlightFromRect: Rect? {
            phase == .entering ? sourceRect : (exitStartRect ?? destinationRect)
        }

        /// 当前阶段实际用于飞行插值的终点矩形。
        public var activeFlightToRect: Rect? {
            phase == .entering ? destinationRect : sourceRect
        }

        public var activeFlightFromRadius: Double {
            phase == .entering ? sourceCornerRadius : exitStartCornerRadius
        }

        public var activeFlightToRadius: Double {
            phase == .entering ? destinationCornerRadius : sourceCornerRadius
        }

        @discardableResult
        public mutating func beginEnter(
            id: String,
            sourceRect: Rect?,
            destinationRect: Rect? = nil,
            sourceCornerRadius: Double = 8,
            destinationCornerRadius: Double = 12
        ) -> UInt64 {
            generation &+= 1
            presentedID = id
            flightID = id
            phase = .entering
            self.sourceRect = sourceRect
            self.destinationRect = destinationRect
            self.exitStartRect = nil
            self.sourceCornerRadius = sourceCornerRadius
            self.destinationCornerRadius = destinationCornerRadius
            self.exitStartCornerRadius = destinationCornerRadius
            return generation
        }

        public mutating func updateDestinationRect(_ rect: Rect, for id: String) {
            guard flightID == id || presentedID == id, rect.isValid else { return }
            destinationRect = rect
        }

        @discardableResult
        public mutating func completeEnter(generation: UInt64) -> Bool {
            guard self.generation == generation, phase == .entering else { return false }
            phase = .presented
            flightID = nil
            return true
        }

        @discardableResult
        public mutating func beginExit(
            fromCurrentCoverRect: Rect? = nil,
            fromCurrentCornerRadius: Double? = nil,
            sourceRect: Rect?,
            destinationRect: Rect?,
            sourceCornerRadius: Double? = nil,
            destinationCornerRadius: Double? = nil
        ) -> (id: String, generation: UInt64)? {
            guard let id = presentedID, phase == .presented || phase == .entering else { return nil }
            let wasEntering = phase == .entering
            generation &+= 1
            phase = .exiting
            flightID = id
            if let sourceRect { self.sourceRect = sourceRect }
            if let destinationRect { self.destinationRect = destinationRect }
            if let sourceCornerRadius { self.sourceCornerRadius = sourceCornerRadius }
            if let destinationCornerRadius { self.destinationCornerRadius = destinationCornerRadius }
            if wasEntering, let liveRect = fromCurrentCoverRect, liveRect.isValid {
                self.exitStartRect = liveRect
                self.exitStartCornerRadius = fromCurrentCornerRadius ?? self.destinationCornerRadius
            } else {
                self.exitStartRect = self.destinationRect
                self.exitStartCornerRadius = self.destinationCornerRadius
            }
            return (id, generation)
        }

        @discardableResult
        public mutating func completeExit(generation: UInt64) -> Bool {
            guard self.generation == generation, phase == .exiting else { return false }
            reset()
            return true
        }

        public mutating func reset() {
            generation &+= 1
            presentedID = nil
            phase = .idle
            flightID = nil
            sourceRect = nil
            destinationRect = nil
            exitStartRect = nil
        }

        public func shouldHideArtwork(
            id: String,
            viewport: Size,
            reduceMotion: Bool
        ) -> Bool {
            guard isTransitioning, flightID == id else { return false }
            return FluentDrillTransitionPolicy.shouldFlyCover(
                source: activeFlightFromRect,
                destination: activeFlightToRect,
                viewport: viewport,
                reduceMotion: reduceMotion
            )
        }
    }
}
