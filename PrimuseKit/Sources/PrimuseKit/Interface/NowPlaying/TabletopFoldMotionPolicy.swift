import Foundation

/// iPhone Duo 内屏竖握，从摊平折到桌面半折（或反过来）途中播放页的立体动效。只改变换（后仰、缩放、下沉、
/// 投影），从不改版面：版面照旧在系统报出折痕（`reservedRegions(kind: .division)`）的那一刻离散地换。
///
/// 铰链角度换成折叠量 `u`（0 摊平，1 到了桌面），乘上「手在动」的活跃度 `e`。装饰量都按 `sin(π·u)·e` 取值：
/// 摊平、半折两端和停手以后都回到 0，所以版式切换那一刻和停稳以后画面都不跳，停稳后就是半折版面本身。
/// 封面以底边为轴后仰、往折痕沉，影子落在下半屏，像一张立在桌上的卡片随屏幕立起来。
public enum TabletopFoldMotionPolicy {
    public typealias HingeStatus = ScreenChangeTransitionPolicy.HingeSequencer.HingeStatus

    // MARK: - 常量（真机上再调）

    /// 离摊平这么多度以内算平：手持时屏幕轻微弯一点不触发。
    public static let flatDeadZone = 6.0
    /// 离摊平这么多度算到了桌面（约 105°）。
    public static let tableSpan = 75.0
    /// 角度至少变这么多（度）、两次至少隔这么久（秒）才发布一次读数。
    public static let minimumAngleStep = 0.5
    public static let minimumInterval = 1.0 / 60
    /// 离上一次算「手在动」的角度变了这么多（度）才再算一次：手稳着时传感器的抖动不让画面一直仰着。
    public static let motionStep = 2.0
    /// 每次发布读数用的补间弹簧：读数稀的时候在两次之间补出连续的动作。
    public static let readingResponse = 0.16
    public static let readingDamping = 0.86
    /// 活跃度：有动静时这么快升到 1；停手这么久以后（秒）再用这么久落回 0。
    public static let energyRise = 0.15
    public static let idleDelay = 0.22
    public static let energyDecay = 0.45
    /// 封面（近景）最多往后仰几度、缩多少、往折痕沉多少点。
    public static let maximumTilt = 9.0
    public static let maximumShrink = 0.03
    public static let maximumSink = 14.0
    /// 歌词那一栏（中景）只沉封面的这么几成，不仰；背景（远景）不动，三层之间就有了视差。
    public static let lyricsSinkFraction = 0.5
    /// 下半屏上的投影：最浓多少、静止时多高、随后仰再长多高、宽为封面宽的几成、离折痕下沿多远。
    public static let shadowMaximumOpacity = 0.26
    public static let shadowRestHeight = 10.0
    public static let shadowGrowth = 24.0
    public static let shadowWidthFraction = 0.9
    public static let shadowGap = 4.0
    /// 透视：眼睛离屏幕多远（点）。越小透视越强。
    public static let perspectiveDistance = 700.0
    /// 摊平 ⇄ 半折换构图那一次的弹簧（平时换构图是 0.25 秒的面板档），比面板档更像跟着手走。
    public static let switchResponse = 0.5
    public static let switchDamping = 0.88
    /// 减弱动态效果时这一次换构图不用弹簧，只用这么短的缓动（同封面 ⇄ 歌词在减弱动态效果下的做法），
    /// 其余元素照常淡入；铰链动效整个关掉。
    public static let reducedMotionSwitchDuration = 0.2

    // MARK: - 标定

    /// 铰链角度怎么换成「离摊平合上了多少度」。系统报的角度哪一头是摊平没有写明，按读数学：完全打开时报的
    /// 就是摊平那一端，合上时报的在哪一边，往那边走就是在合。没学到之前按 180 是摊平、角度越小越合。
    public struct Calibration: Equatable, Sendable {
        public private(set) var flatAngle = 180.0
        /// 往合上的方向角度是变小（-1）还是变大（+1）。
        public private(set) var closingSign = -1.0
        private var closedAngle: Double?

        public init() {}

        public mutating func learn(status: HingeStatus, angle: Double) {
            guard angle.isFinite else { return }
            switch status {
            case .fullyOpen: flatAngle = angle
            case .closed: closedAngle = angle
            case .partiallyOpen: break
            }
            if let closedAngle, abs(closedAngle - flatAngle) > 1 {
                closingSign = closedAngle < flatAngle ? -1 : 1
            }
        }

        /// 离摊平合上了多少度，不会是负数。
        public func foldedDegrees(at angle: Double) -> Double {
            guard angle.isFinite else { return 0 }
            return max(0, (angle - flatAngle) * closingSign)
        }
    }

    /// 折叠量：死区以内是 0，到了桌面（`tableSpan`）及更合是 1，中间按 smoothstep，起止都是平的。
    public static func foldAmount(angle: Double, calibration: Calibration) -> Double {
        let folded = calibration.foldedDegrees(at: angle)
        return smoothstep((folded - flatDeadZone) / max(1, tableSpan - flatDeadZone))
    }

    // MARK: - 读数过滤

    /// 读数要不要发布：状态变了一定发；角度变不到 `minimumAngleStep`、或离上次发布不到 `minimumInterval` 的丢掉，
    /// 读数频率再高，一秒也只改几十次模型。
    public struct ReadingFilter: Equatable, Sendable {
        private var lastAngle: Double?
        private var lastStatus: HingeStatus?
        private var lastTime: Double?

        public init() {}

        public mutating func accepts(angle: Double, status: HingeStatus, at time: Double) -> Bool {
            guard angle.isFinite, time.isFinite else { return false }
            if let lastAngle, status == lastStatus {
                guard abs(angle - lastAngle) >= minimumAngleStep else { return false }
                if let lastTime, time - lastTime < minimumInterval - 0.000_001 { return false }
            }
            lastAngle = angle
            lastStatus = status
            lastTime = time
            return true
        }
    }

    /// 手算不算在动：离上一次算「在动」时的角度变了 `motionStep` 以上才算，第一笔读数只记下起点。
    public struct MotionGate: Equatable, Sendable {
        private var anchor: Double?

        public init() {}

        public mutating func registers(angle: Double) -> Bool {
            guard angle.isFinite else { return false }
            guard let anchor else {
                self.anchor = angle
                return false
            }
            guard abs(angle - anchor) >= motionStep else { return false }
            self.anchor = angle
            return true
        }
    }

    // MARK: - 姿态

    /// 某一刻各层的样子。`tilt` 为负是上沿往后仰；`sink` 往折痕方向（向下）沉。
    public struct Pose: Equatable, Sendable {
        public var tilt: Double
        public var scale: Double
        public var sink: Double
        public var lyricsSink: Double
        public var shadowOpacity: Double
        public var shadowHeight: Double

        public static let rest = Pose(
            tilt: 0, scale: 1, sink: 0, lyricsSink: 0, shadowOpacity: 0, shadowHeight: shadowRestHeight
        )
    }

    /// 钟形：0 和 1 两端是 0，一半时是 1。
    public static func bell(_ amount: Double) -> Double {
        sin(.pi * unit(amount))
    }

    /// 折叠量 `amount`、活跃度 `energy` 时的姿态；两端或 `energy` 为 0 时就是 `Pose.rest`。
    public static func pose(amount: Double, energy: Double) -> Pose {
        let weight = bell(amount) * unit(energy)
        guard weight > 0.000_001 else { return .rest }
        return Pose(
            tilt: -maximumTilt * weight,
            scale: 1 - maximumShrink * weight,
            sink: maximumSink * weight,
            lyricsSink: maximumSink * lyricsSinkFraction * weight,
            shadowOpacity: shadowMaximumOpacity * weight,
            shadowHeight: shadowRestHeight + shadowGrowth * weight
        )
    }

    // MARK: - 什么时候动

    public struct Conditions: Equatable, Sendable {
        /// 内屏竖握的 iPhone 画布（会出现桌面半折的那种）。
        public var isFoldableCanvas: Bool
        /// 播放页露着（没收在迷你条、场景在前台、没被全屏效果页盖着）。
        public var isVisible: Bool
        public var reduceMotion: Bool
        public var isLowPower: Bool
        /// 发热到 serious 及以上。
        public var isHot: Bool

        public init(isFoldableCanvas: Bool, isVisible: Bool, reduceMotion: Bool, isLowPower: Bool, isHot: Bool) {
            self.isFoldableCanvas = isFoldableCanvas
            self.isVisible = isVisible
            self.reduceMotion = reduceMotion
            self.isLowPower = isLowPower
            self.isHot = isHot
        }
    }

    /// 连续动效开不开：减弱动态效果、低电量、发热时都关，只留换构图。
    public static func isEnabled(_ conditions: Conditions) -> Bool {
        conditions.isFoldableCanvas && conditions.isVisible && !conditions.reduceMotion
            && !conditions.isLowPower && !conditions.isHot
    }

    // MARK: - 调试扫角度

    /// `PRIMUSE_DEBUG_HINGE_SWEEP`：没有真机时合成一来一回的铰链读数（折下去、停、展开、停），
    /// 角度过了 `foldAt` 时模拟系统报出折痕。
    public struct DebugSweep: Equatable, Sendable {
        public var from = 180.0
        public var to = 95.0
        public var duration = 1.2
        public var hold = 1.5
        public var rate = 60.0
        /// 扫几遍，0 是一直扫。
        public var count = 0
        public var foldAt = 168.0

        public init() {}

        /// 「1」用默认值；也可以写 `from=180,to=95,dur=1.2,hold=1.5,rate=10,count=3,fold=168`。
        /// 没设、「0」或者一项都认不出时返回 nil（不扫）。
        public init?(specification: String?) {
            guard let specification = specification?.trimmingCharacters(in: .whitespaces),
                  !specification.isEmpty, specification != "0" else { return nil }
            self.init()
            guard specification != "1" else { return }
            var recognized = false
            for part in specification.split(separator: ",") {
                let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard pair.count == 2, let value = Double(pair[1]), value.isFinite else { continue }
                switch pair[0] {
                case "from": from = value
                case "to": to = value
                case "dur": duration = max(0.05, value)
                case "hold": hold = max(0, value)
                case "rate": rate = min(max(value, 1), 240)
                case "count": count = Int(min(max(value, 0), 10_000))
                case "fold": foldAt = value
                default: continue
                }
                recognized = true
            }
            guard recognized else { return nil }
        }

        /// 一来一回多长（秒）。
        public var cycleDuration: Double { 2 * (duration + hold) }
        /// 两次读数之间隔多久（秒）。
        public var interval: Double { 1 / rate }

        /// 开始以后第 `elapsed` 秒的角度。
        public func angle(at elapsed: Double) -> Double {
            guard elapsed.isFinite, elapsed > 0 else { return from }
            let phase = elapsed.truncatingRemainder(dividingBy: cycleDuration)
            if phase < duration { return from + (to - from) * smoothstep(phase / duration) }
            if phase < duration + hold { return to }
            if phase < 2 * duration + hold {
                return to + (from - to) * smoothstep((phase - duration - hold) / duration)
            }
            return from
        }

        public func isFinished(at elapsed: Double) -> Bool {
            count > 0 && elapsed >= Double(count) * cycleDuration
        }

        /// 合成读数的状态：在起点是完全打开，其余是半开。
        public func status(at angle: Double) -> HingeStatus {
            abs(angle - from) < 0.5 ? .fullyOpen : .partiallyOpen
        }

        /// 这个角度时要不要模拟系统报出的折痕。
        public func foldsCanvas(at angle: Double) -> Bool {
            from > to ? angle <= foldAt : angle >= foldAt
        }
    }

    // MARK: - 小工具

    static func unit(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }

    static func smoothstep(_ value: Double) -> Double {
        let t = unit(value)
        return t * t * (3 - 2 * t)
    }
}
