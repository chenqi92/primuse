import Foundation

/// 全屏「封面流」(#191)的三种陈列样式：共用同一套浏览、吸附与选中播放规则，只换唱片在舞台上的排法。
public enum AlbumFlowStyle: String, CaseIterable, Identifiable, Sendable {
    /// 晶透斜立：两侧唱片朝中间透视斜立叠开，露出大半幅真实封面与台面倒影。
    case coverFlow
    /// 水晶书脊：两侧唱片收进半透明亚克力盒，侧露真实封面切片与磨砂竖排歌名。
    case crystalRack
    /// 错落叠影：两侧唱片正面微倾平行层叠，像黑胶画廊一样逐层透出封面局部与折光描边。
    case layeredFan

    public static let storageKey = "primuse.immersiveAlbumFlowStyle"
    public static let defaultValue = Self.coverFlow

    public var id: String { rawValue }

    public var titleKey: String {
        switch self {
        case .coverFlow: "immersive_flow_style_tilt"
        case .crystalRack: "immersive_flow_style_rack"
        case .layeredFan: "immersive_flow_style_fan"
        }
    }

    public var symbol: String {
        switch self {
        case .coverFlow: "square.stack.3d.forward.dottedline"
        case .crystalRack: "books.vertical"
        case .layeredFan: "rectangle.stack"
        }
    }

    /// 沿顺序切到下一种或上一种样式，首尾相接。
    public func advanced(by steps: Int = 1) -> Self {
        let all = Self.allCases
        guard !all.isEmpty, let current = all.firstIndex(of: self) else { return .defaultValue }
        let next = (current + steps % all.count + all.count) % all.count
        return all[next]
    }
}

/// 全屏「封面流」(#191)的几何、浏览拖动、点按判定与封面局部切片规则。
///
/// 选中的那张（没在浏览时就是正在播的这首）居中正对、微微抬起；刚放过的排在左边，接下来的排在右边。
/// 三种陈列样式（晶透斜立 / 水晶书脊 / 错落叠影）共用同一套连续坐标：左右拨动只是浏览，拖动时阵型收拢、
/// 唱片跟着手走，停住时两侧让开、停住的那张完整展开。舞台画面与各端手势共用同一份几何，画在哪就点在哪。
public enum AlbumFlowLayoutPolicy {
    public struct Layout: Equatable, Sendable {
        public var style: AlbumFlowStyle
        /// 舞台画布宽度，用于按可见视野跳过屏外卡片的封面与阴影构建。
        public var canvasWidth: Double = 0
        /// 选中封面的边长与左上角（画布坐标）。
        public var centerSide: Double
        public var centerOriginX: Double
        public var centerOriginY: Double
        /// 紧邻选中卡片的第一张邻居有多高（再往外逐张递减）。
        public var rackSide: Double
        /// 水晶书脊样式里单张透明盒露出的宽度；其余样式表示单步露出的封面侧宽参考值。
        public var spineWidth: Double
        /// 阵型合拢或往外排开时相邻两张中心的基准间距。
        public var spinePitch: Double
        /// 选中卡片完全展开时，第一张邻居中心离画布中线的距离。
        public var firstSpineOffset: Double
        /// 选中卡片底边比玻璃台面高出多少。
        public var liftHeight: Double
        /// 台面以下留给玻璃折光与倒影过渡的高度，歌词排在它下面。
        public var shelfDepth: Double
        /// 两侧卡片绕竖轴朝向中心转动的角度（度）；水晶书脊为 0。
        public var tiltDegrees: Double
        /// 错落叠影样式里两侧卡片绕平面轻轻扇开的基准角（度）；其余样式为 0。
        public var fanCantDegrees: Double
        /// 歌名区块的上沿与高度：位于选中封面之上。
        public var titleOriginY: Double
        public var titleHeight: Double
        /// 歌词区块的上沿与高度：位于台面折光带之下；不显示歌词时高度为 0。
        public var lyricOriginY: Double
        public var lyricHeight: Double

        public var centerMidX: Double { centerOriginX + centerSide / 2 }
        public var centerMidY: Double { centerOriginY + centerSide / 2 }
        /// 玻璃台面上沿：未抬起的邻居唱片都立在这条线上，倒影从这里往下映出。
        public var baseline: Double { centerOriginY + centerSide + liftHeight }
        /// 每张都按选中边长画好再整体缩放；水晶书脊在牌面坐标里占的宽度比例。
        public var spineFaceShare: Double { spineWidth / max(rackSide, 1) }

        /// 离浏览中心 `position` 格的那一张画在哪、多大、转多少度；负数在左，拖动途中是小数。
        public func placement(at position: Double, settle: Double = 1) -> Placement {
            let openness = min(max(settle, 0), 1)
            let distance = abs(position)
            let direction: Double = position < 0 ? -1 : 1
            let closedFirst = style == .crystalRack ? spinePitch : max(spinePitch * 1.15, firstSpineOffset * 0.62)
            let opening = closedFirst + (firstSpineOffset - closedFirst) * openness
            let shrink = AlbumFlowLayoutPolicy.depthShrink(for: style)
            let reach = distance <= 1
                ? distance * opening
                : opening + AlbumFlowLayoutPolicy.spineRun(distance - 1, shrink: shrink) * spinePitch
            let closeness = distance >= 1 ? 0 : 1 - AlbumFlowLayoutPolicy.smoothstep(distance)
            let passing = AlbumFlowLayoutPolicy.passingPull
            let pull = closeness * (passing + (1 - passing) * openness)
            let rackScale = rackSide / max(centerSide, 1) * AlbumFlowLayoutPolicy.depthScale(distance, shrink: shrink)
            let grow = AlbumFlowLayoutPolicy.smoothstep((pull - 0.22) / 0.78)
            let steps = max(distance - 1, 0)
            let shade = min(
                AlbumFlowLayoutPolicy.rackShade + AlbumFlowLayoutPolicy.depthShade * steps,
                AlbumFlowLayoutPolicy.maximumShade
            ) * (1 - pull)
            let fade = max(distance - AlbumFlowLayoutPolicy.fadeStart, 0) * AlbumFlowLayoutPolicy.fadeRate
            let turnFactor = distance == 0 ? 0 : (1 - grow)
            let tilt = -direction * tiltDegrees * turnFactor
            let cant = direction * min(fanCantDegrees * (1 + min(steps, 4) * 0.28), 8.5) * turnFactor
            return Placement(
                style: style,
                midX: centerMidX + direction * reach,
                bottomY: baseline - liftHeight * sin(pull * .pi / 2),
                scale: rackScale + (1 - rackScale) * grow,
                pull: pull,
                tiltDegrees: tilt,
                cantDegrees: cant,
                shade: shade,
                opacity: min(max(1 - fade, 0), 1)
            )
        }

        /// 点在不在选中的那张封面上。`tolerance` 往外放宽一圈，手指点偏一点也算。
        public func centerContains(x: Double, y: Double, tolerance: Double = 0) -> Bool {
            x >= centerOriginX - tolerance
                && x <= centerOriginX + centerSide + tolerance
                && y >= centerOriginY - tolerance
                && y <= centerOriginY + centerSide + tolerance
        }

        /// 点中了哪一张真实可播唱片：返回它离正在播这张的格数（0 是正在播的，负数在左）；点在空白或装饰虚影上为 nil。
        /// 先认选中的那张；斜立与叠影里卡片彼此层叠、靠中心的压在外侧上面，按由近到远的遮挡顺序匹配可见宽幅。
        public func offset(
            atX x: Double,
            y: Double,
            browsePosition: Double,
            before: Int,
            after: Int,
            tolerance: Double = 0
        ) -> Int? {
            guard x.isFinite, y.isFinite, tolerance.isFinite, browsePosition.isFinite else { return nil }
            let selected = AlbumFlowBrowsePolicy.detent(at: browsePosition, before: before, after: after)
            if centerContains(x: x, y: y, tolerance: tolerance) { return selected }
            guard y >= baseline - rackSide - tolerance, y <= baseline + tolerance else { return nil }

            // 淡出到不可见后无需再命中。选中格按最近整数取整，拖动中多留半格。
            let radius = Int(ceil(AlbumFlowLayoutPolicy.fadeStart + 1 / AlbumFlowLayoutPolicy.fadeRate + 0.5))
            let lower = AlbumFlowBrowsePolicy.step(from: selected, by: -radius, before: before, after: after)
            let upper = AlbumFlowBrowsePolicy.step(from: selected, by: radius, before: before, after: after)
            if style == .crystalRack {
                var best: (offset: Int, gap: Double)?
                let shrink = AlbumFlowLayoutPolicy.depthShrink(for: style)
                for offset in lower...upper where offset != selected {
                    let distance = Double(offset) - browsePosition
                    let card = placement(at: distance)
                    guard card.opacity > 0.05 else { continue }
                    let halfCell = spinePitch * AlbumFlowLayoutPolicy.depthScale(abs(distance), shrink: shrink) / 2 + tolerance
                    let gap = abs(x - card.midX)
                    guard gap <= halfCell, gap < (best?.gap ?? .infinity) else { continue }
                    best = (offset, gap)
                }
                return best?.offset
            }

            let candidates = (lower...upper)
                .filter { $0 != selected }
                .sorted { abs(Double($0) - browsePosition) < abs(Double($1) - browsePosition) }
            for offset in candidates {
                let distance = Double(offset) - browsePosition
                let card = placement(at: distance)
                guard card.opacity > 0.05 else { continue }
                let halfWidth = drawnHalfWidth(for: card) + tolerance
                if abs(x - card.midX) <= halfWidth {
                    return offset
                }
            }
            return nil
        }

        private func drawnHalfWidth(for card: Placement) -> Double {
            let cardSide = centerSide * card.scale
            switch style {
            case .crystalRack:
                let reveal = spineFaceShare + (1 - spineFaceShare) * card.faceReveal
                return cardSide * reveal / 2
            case .coverFlow:
                let radians = abs(card.tiltDegrees) * .pi / 180
                // 透视投影近边略放大，水平投影约为 cos(θ) 加一点透视余量。
                let projected = max(cos(radians) * 1.08, 0.42)
                return cardSide * min(projected, 1) / 2
            case .layeredFan:
                return cardSide / 2
            }
        }

        /// 当前插值位置 `card` 的可见外沿（含阴影与透视余量）是否落在画布水平视野内。
        public func isVisibleOnCanvas(_ card: Placement) -> Bool {
            guard card.opacity > 0.005 else { return false }
            guard canvasWidth > 0 else { return true }
            let margin = max(centerSide * 0.12, 24)
            let halfSpan = drawnHalfWidth(for: card) + margin
            return card.midX + halfSpan >= 0 && card.midX - halfSpan <= canvasWidth
        }

        /// 横向拖满多少点算浏览过一张唱片：斜立与叠影里卡片跨度大，步幅与视觉位移对齐；
        /// 水晶书脊收窄至真实 CD 盒厚度后仍保持舒缓的跟手步幅，避免一碰滑过太多张。
        public var dragStep: Double {
            switch style {
            case .crystalRack:
                max(spinePitch * 1.35, centerSide * 0.13)
            case .coverFlow, .layeredFan:
                max(firstSpineOffset * 0.56, spinePitch * 1.75)
            }
        }

        /// 手指横向拖了 `translation` 点之后浏览到哪：向左拖往右边（接下来的）走，拖过两头按橡皮筋收住。
        public func browsePosition(from anchor: Double, translation: Double, before: Int, after: Int) -> Double {
            let raw = anchor - translation / max(dragStep, 1)
            let lower = -Double(max(before, 0))
            let upper = Double(max(after, 0))
            if raw > upper {
                return upper + AlbumFlowLayoutPolicy.rubberBand(raw - upper, limit: AlbumFlowLayoutPolicy.endStretch)
            }
            if raw < lower {
                return lower - AlbumFlowLayoutPolicy.rubberBand(lower - raw, limit: AlbumFlowLayoutPolicy.endStretch)
            }
            return raw
        }
    }

    /// 一张唱片在连续位置上的几何与光学权重。
    public struct Placement: Equatable, Sendable {
        public var style: AlbumFlowStyle
        public var midX: Double
        public var bottomY: Double
        public var scale: Double
        /// 抽出/展开程度：0 在侧翼队列中，1 居中正对。
        public var pull: Double
        /// 绕竖轴转角（度）：晶透斜立里左侧为正、右侧为负，朝向中心。
        public var tiltDegrees: Double
        /// 绕平面扇开角（度）：错落叠影里两侧微微外倾。
        public var cantDegrees: Double
        /// 远端景深压暗比例：保持轻透，不再压成死黑。
        public var shade: Double
        /// 最外圈自然渐隐，不生硬截断。
        public var opacity: Double

        /// 正面展开比例：斜立与叠影始终露完整方卡（1），水晶书脊从侧切窄窗平滑展开到整面。
        public var faceReveal: Double {
            style == .crystalRack ? AlbumFlowLayoutPolicy.smoothstep((pull - 0.26) / 0.74) : 1
        }

        /// 封面图层不透明度：水晶书脊在架子里也透出真实封面切片，不再盖成实心纯色柱。
        public var faceOpacity: Double {
            style == .crystalRack ? 0.88 + 0.12 * faceReveal : 1
        }

        /// 水晶书脊外层的磨砂玻璃条与竖排歌名不透明度：抽出时化开让位给完整封面；其余样式恒为 0。
        public var spineOpacity: Double {
            guard style == .crystalRack else { return 0 }
            return 1 - AlbumFlowLayoutPolicy.smoothstep((pull - 0.36) / 0.36)
        }

        /// 正在播那张叠加的成品主卡（动态封面、高光描边、主投影）：完全到位时浮现。
        public var heroOpacity: Double { AlbumFlowLayoutPolicy.smoothstep((pull - 0.75) / 0.25) }

        /// 朝向中心主封面的那条玻璃棱受光强度：离中心越近越透亮，到位成正面后收起侧棱光。
        public var innerRimGlow: Double {
            (1 - AlbumFlowLayoutPolicy.smoothstep((pull - 0.65) / 0.35)) * max(0.22, opacity)
        }

        /// 台面镜面倒影的权重：居中主封面最清晰，两侧唱片随景深轻轻映在台面上。
        public var reflectionOpacity: Double {
            let base = style == .crystalRack ? 0.20 : 0.28
            return (base + (0.34 - base) * pull) * opacity
        }
    }

    /// 两侧每边最多取多少首真实队列邻居：连同中间那张最多 21 张，宽屏也能铺满整条地平线。
    public static let maximumNeighborsPerSide = 10
    public static let liftShare = 0.085
    public static let shelfShare = 0.075
    public static let passingPull = 0.30
    /// 景深遮罩保持克制，避免把彩色封面压成浑浊黑块。
    static let rackShade = 0.03
    static let depthShade = 0.035
    static let maximumShade = 0.24
    /// 第 7 张之后再柔和淡出，让宽屏两侧能稳稳立住 7–9 张唱片。
    static let fadeStart = 7.0
    static let fadeRate = 0.24
    public static let minimumCenterSide = 96.0
    static let endStretch = 0.35
    static let maximumDepthSteps = 8

    static func depthShrink(for style: AlbumFlowStyle) -> Double {
        switch style {
        case .coverFlow: 0.024
        case .crystalRack: 0.028
        case .layeredFan: 0.034
        }
    }

    static func depthScale(_ distance: Double, shrink: Double) -> Double {
        1 - shrink * min(max(distance - 1, 0), Double(maximumDepthSteps))
    }

    static func spineRun(_ steps: Double, shrink: Double) -> Double {
        let shrinking = min(max(steps, 0), Double(maximumDepthSteps))
        let beyond = max(steps - Double(maximumDepthSteps), 0)
        return shrinking - shrink * shrinking * shrinking / 2
            + beyond * (1 - shrink * Double(maximumDepthSteps))
    }

    static func smoothstep(_ value: Double) -> Double {
        let x = min(max(value, 0), 1)
        return x * x * (3 - 2 * x)
    }

    static func rubberBand(_ distance: Double, limit: Double) -> Double {
        guard distance > 0, limit > 0 else { return 0 }
        return distance / (distance / limit + 1)
    }

    /// 短队列、刚播第一首或快播完时，两侧至少补足多少张流光虚影槽位，避免半屏空旷塌陷。
    public static func minimumVisualSlotsPerSide(isLandscape: Bool, style: AlbumFlowStyle) -> Int {
        if isLandscape {
            switch style {
            case .layeredFan: return 6
            case .coverFlow: return 7
            case .crystalRack: return 8
            }
        }
        return style == .crystalRack ? 4 : 3
    }

    /// 计算一张唱片在封面上的水平局部取景相位（0.08…0.92，0.5 为正中）。
    /// - 同专辑连排（`runCount > 1`）时按 `runIndex` 依次横移取景窗，把同一张封面的不同局部映射到相邻唱片上；
    /// - 虚影补位卡（`isEcho`）按偏移错开取景，避免重复同一条纹；
    /// - 独立封面邻居按左右侧轻微偏心，保留主体同时增加视差层次。
    public static func slicePhase(
        offset: Int,
        runIndex: Int = 0,
        runCount: Int = 1,
        isEcho: Bool = false
    ) -> Double {
        guard offset != 0 else { return 0.5 }
        if runCount > 1 {
            let clamped = min(max(runIndex, 0), runCount - 1)
            let progress = Double(clamped) / Double(runCount - 1)
            return 0.12 + progress * 0.76
        }
        if isEcho {
            let seed = abs(offset * 37 + (offset < 0 ? 13 : 29)) % 100
            return 0.12 + (Double(seed) / 99.0) * 0.76
        }
        return offset < 0 ? 0.38 : 0.62
    }

    public static func layout(
        canvasWidth: Double,
        canvasHeight: Double,
        topInset: Double,
        bottomInset: Double,
        horizontalInset: Double,
        titleHeight: Double,
        titleSpacing: Double,
        lyricHeight: Double = 0,
        lyricSpacing: Double = 0,
        style: AlbumFlowStyle = .crystalRack
    ) -> Layout {
        let width = max(canvasWidth, 1)
        let height = max(canvasHeight, 1)
        let isLandscape = width > height
        let contentTop = max(topInset, 0) + max(titleHeight, 0) + max(titleSpacing, 0)
        let contentBottom = height - max(bottomInset, 0)
        let lyricBlock = lyricHeight > 0 ? lyricHeight + max(lyricSpacing, 0) : 0
        let availableHeight = max(contentBottom - contentTop, 0)
        let verticalShare = 1 + liftShare + shelfShare
        let widthCap = (width - 2 * max(horizontalInset, 0)) * (isLandscape ? 0.35 : 0.64)
        let side = max(min((availableHeight - lyricBlock) / verticalShare, widthCap), minimumCenterSide)
        let originX = (width - side) / 2
        let groupHeight = side * verticalShare + lyricBlock
        let originY = contentTop + max((availableHeight - groupHeight) / 2, 0)
        let baseline = originY + side * (1 + liftShare)

        let rackScale: Double
        let spineWidth: Double
        let spinePitch: Double
        let firstSpineOffset: Double
        let tiltDegrees: Double
        let fanCantDegrees: Double

        switch style {
        case .coverFlow:
            rackScale = 0.80
            spineWidth = side * (isLandscape ? 0.21 : 0.18)
            spinePitch = side * (isLandscape ? 0.185 : 0.16)
            firstSpineOffset = side * (isLandscape ? 0.64 : 0.56)
            tiltDegrees = isLandscape ? 50 : 46
            fanCantDegrees = 0
        case .crystalRack:
            rackScale = 0.80
            let targetSpine = side * (isLandscape ? 0.092 : 0.086)
            spineWidth = min(max(targetSpine, 16.5), side * 0.115)
            spinePitch = spineWidth * (isLandscape ? 1.18 : 1.14)
            firstSpineOffset = side / 2 + side * 0.048 + spineWidth / 2
            tiltDegrees = 0
            fanCantDegrees = 0
        case .layeredFan:
            rackScale = 0.82
            spineWidth = side * (isLandscape ? 0.22 : 0.17)
            spinePitch = side * (isLandscape ? 0.205 : 0.155)
            firstSpineOffset = side * (isLandscape ? 0.58 : 0.52)
            tiltDegrees = 0
            fanCantDegrees = isLandscape ? 2.4 : 1.8
        }

        return Layout(
            style: style,
            canvasWidth: width,
            centerSide: side,
            centerOriginX: originX,
            centerOriginY: originY,
            rackSide: side * rackScale,
            spineWidth: spineWidth,
            spinePitch: spinePitch,
            firstSpineOffset: firstSpineOffset,
            liftHeight: side * liftShare,
            shelfDepth: side * shelfShare,
            tiltDegrees: tiltDegrees,
            fanCantDegrees: fanCantDegrees,
            titleOriginY: max(originY - max(titleSpacing, 0) - max(titleHeight, 0), max(topInset, 0)),
            titleHeight: max(titleHeight, 0),
            lyricOriginY: baseline + side * shelfShare + (lyricHeight > 0 ? max(lyricSpacing, 0) : 0),
            lyricHeight: max(lyricHeight, 0)
        )
    }
}

/// 封面流的浏览：左右拨动只是看看，停住的那张抽出来，选它才换歌；一阵子没动静就回到正在播的那张。
public enum AlbumFlowBrowsePolicy {
    public static let idleReturnDelay = 3.0
    public static let hintDuration = 2.0
    public static let confirmationDuration = 1.6
    public static let styleToastDuration = 1.5
    public static let maximumFlingSteps = 3.0

    public static func detent(at position: Double, before: Int, after: Int) -> Int {
        guard position.isFinite else { return 0 }
        let index = position.rounded().finiteInt(or: position > 0 ? .max : .min)
        return min(max(index, -max(before, 0)), max(after, 0))
    }

    public static func releaseTarget(position: Double, predictedPosition: Double, before: Int, after: Int) -> Int {
        let momentum = predictedPosition.isFinite ? predictedPosition - position : 0
        let limited = position + min(max(momentum, -maximumFlingSteps), maximumFlingSteps)
        return detent(at: limited, before: before, after: after)
    }

    public static func step(from index: Int, by delta: Int, before: Int, after: Int) -> Int {
        let (sum, overflow) = index.addingReportingOverflow(delta)
        let next = overflow ? (delta > 0 ? Int.max : Int.min) : sum
        return min(max(next, -max(before, 0)), max(after, 0))
    }

    public static let collapseDistance = 0.5

    public static func dragSettle(from start: Double, travelled: Double) -> Double {
        let progress = travelled.isFinite ? abs(travelled) / collapseDistance : 1
        return min(max(start, 0), 1) * (1 - AlbumFlowLayoutPolicy.smoothstep(progress))
    }

    public static func shouldReturnToPlaying(browseIndex: Int, isInteracting: Bool, idle: Double) -> Bool {
        browseIndex != 0 && !isInteracting && idle >= idleReturnDelay
    }

    public struct Motion: Equatable, Sendable {
        public var collapse: Double
        public var travel: Double
        public var expand: Double

        public var isInstant: Bool { collapse == 0 && travel == 0 && expand == 0 }
    }

    public static func motion(distance: Double, reduceMotion: Bool) -> Motion {
        guard !reduceMotion, distance.isFinite, distance > 0.001 else {
            return Motion(collapse: 0, travel: 0, expand: 0)
        }
        if distance <= 1.25 {
            return Motion(collapse: 0, travel: 0.50, expand: 0)
        }
        let travel = min(0.36 + distance * 0.065, 0.78)
        return Motion(collapse: 0.18, travel: travel, expand: 0.38)
    }

    public static func queueLiftThreshold(centerSide: Double) -> Double {
        max(centerSide * 0.22, 44)
    }

    public static func queueLiftOffset(translation: Double, centerSide: Double) -> Double {
        let raised = max(-translation, 0)
        let threshold = queueLiftThreshold(centerSide: centerSide)
        guard raised > threshold else { return raised }
        return threshold + AlbumFlowLayoutPolicy.rubberBand(raised - threshold, limit: max(centerSide, 1) * 0.12)
    }

    public static func queueLiftCommits(translation: Double, predictedTranslation: Double, centerSide: Double) -> Bool {
        let threshold = queueLiftThreshold(centerSide: centerSide)
        let raised = -translation
        let predicted = predictedTranslation.isFinite ? -predictedTranslation : raised
        return raised >= threshold || (raised >= threshold * 0.35 && predicted >= threshold * 2.2)
    }
}
