import Foundation

/// 小猴的一个姿势：两张对齐过的整图，同一个位置直接换图。
public enum MascotPose: Equatable, Sendable {
    /// P1：跳在半空、双手举高。
    case jump
    /// P2：坐着、双手扶耳机、闭眼听歌。
    case listen
}

/// 从耳罩冒出来的一个音符。
public struct MascotNote: Equatable, Sendable {
    public enum Side: Equatable, Sendable {
        case left
        case right
    }

    /// 第几拍冒出来的，界面用它当身份、交替换符号。
    public let beat: Int
    public let side: Side
    /// 0 刚冒出来，1 飘到顶、淡完。
    public let progress: Double

    public init(beat: Int, side: Side, progress: Double) {
        self.beat = beat
        self.side = side
        self.progress = progress
    }

    /// 放大：从 0.5 倍长到 1.2 倍。
    public var scale: Double { 0.5 + 0.7 * MascotEasing.easeOut(progress) }
    /// 上飘的距离占满程的比例。
    public var rise: Double { MascotEasing.easeOut(progress) }
    /// 前 15% 淡入，之后慢慢淡出。
    public var opacity: Double {
        progress < 0.15 ? progress / 0.15 : max(0, 1 - (progress - 0.15) / 0.85)
    }
}

/// 待机和加载共用的「听歌摇摆」：以底边中点为轴左右摇 ±6°，每 0.5 秒摇一边（约 120 拍每分钟），
/// 每拍从左右耳罩交替冒一个音符，音符 1 秒内放大、上飘、淡出。
public enum MascotGroove {
    public static let swingDegrees = 6.0
    public static let beat: TimeInterval = 0.5
    public static let noteLifetime: TimeInterval = 1.0

    /// 摇摆开始 `elapsed` 秒时的角度（度）：从 0 起摇，0.25 秒摇到右边、0.75 秒摇到左边。
    public static func tilt(at elapsed: TimeInterval) -> Double {
        guard elapsed > 0 else { return 0 }
        return swingDegrees * sin(2 * Double.pi * elapsed / (2 * beat))
    }

    /// 摇摆开始 `elapsed` 秒时还看得见的音符。`stopEmittingAt` 之后不再冒新的（已经冒出的照样飘完）。
    public static func notes(at elapsed: TimeInterval, stopEmittingAt: TimeInterval? = nil) -> [MascotNote] {
        guard elapsed >= 0 else { return [] }
        let newest = Int((elapsed / beat).rounded(.down))
        let oldest = max(0, Int(((elapsed - noteLifetime) / beat).rounded(.up)))
        guard oldest <= newest else { return [] }
        return (oldest...newest).compactMap { index -> MascotNote? in
            let emitted = Double(index) * beat
            if let stop = stopEmittingAt, emitted >= stop { return nil }
            let age = elapsed - emitted
            guard age >= 0, age < noteLifetime else { return nil }
            return MascotNote(beat: index, side: index.isMultiple(of: 2) ? .left : .right,
                              progress: age / noteLifetime)
        }
    }

    /// 「减弱动态效果」时只做的透明度呼吸：不位移，2.4 秒一个来回，在 0.72 到 1 之间。
    public static func breathingOpacity(at elapsed: TimeInterval) -> Double {
        let phase = (1 - cos(2 * Double.pi * max(0, elapsed) / 2.4)) / 2
        return 1 - 0.28 * phase
    }
}

/// Primuse 冷启动开场每一帧的样子，按「开始后多少秒」和「退场后多少秒」算出来。
///
/// 0. 第一帧和系统启动图一样（启动图没有改，仍是系统底色），0.2 秒交叉淡入到萌宠的底色；
/// 1. 0～0.45 秒：P1 从屏幕上方外面加速掉下来；
/// 2. 0.45 秒落地换 P2，以底边中点压扁（scaleY 0.86、scaleX 1.10），0.25 秒弹回；两脚冒灰尘；名字 0.3 秒淡入；
/// 3. 待机：`MascotGroove` 的摇摆和音符；
/// 4. 退场：换回 P1 往上跳 40pt（0.18 秒），跳到最高点开唱片光圈，0.55 秒缓入缓出盖满全屏。
public struct MascotLaunchFrame: Equatable, Sendable {
    public var pose: MascotPose
    /// 离地高度（点，向上为正）。掉落时是到落点的剩余距离。
    public var lift: Double
    public var scaleX: Double
    public var scaleY: Double
    /// 摇摆角度（度），以底边中点为轴。
    public var tilt: Double
    /// 小猴和音符的不透明度（光圈开到一半前淡掉）。
    public var mascotOpacity: Double
    /// 小猴额外的放大（光圈打开时往前凑一点）。
    public var mascotZoom: Double
    /// 名字字样的不透明度。
    public var titleOpacity: Double
    /// 落地灰尘的进度（0...1），不在播时为 nil。
    public var dustProgress: Double?
    /// 唱片光圈打开的进度（已经过缓入缓出），0 = 还没开。
    public var irisProgress: Double
    public var notes: [MascotNote]
    /// 底色从系统启动图的颜色（0）淡到萌宠底色（1）的进度。
    public var backdropProgress: Double
}

public enum MascotLaunchChoreography {
    /// 系统启动图的底色交叉淡入到萌宠底色用的时间。
    public static let backdropFadeDuration: TimeInterval = 0.2
    public static let dropDuration: TimeInterval = 0.45
    public static let reboundDuration: TimeInterval = 0.25
    public static let titleFadeDuration: TimeInterval = 0.3
    public static let dustDuration: TimeInterval = 0.35
    /// 入场 = 掉落 + 名字淡入，约 0.8 秒。
    public static let entranceDuration: TimeInterval = 0.8
    /// 待机摇摆从回弹结束开始。
    public static let grooveStart: TimeInterval = dropDuration + reboundDuration
    public static let jumpDuration: TimeInterval = 0.18
    public static let jumpHeight = 40.0
    public static let irisDuration: TimeInterval = 0.55
    public static let exitDuration: TimeInterval = jumpDuration + irisDuration
    public static let squashScaleX = 1.10
    public static let squashScaleY = 0.86

    /// - Parameters:
    ///   - elapsed: 开场开始后多少秒。
    ///   - exitElapsed: 退场开始后多少秒；还没退场为 nil。
    ///   - dropDistance: 掉落起点到落点的距离（点），要大到起点在屏幕上方外面。
    public static func frame(at elapsed: TimeInterval, exitElapsed: TimeInterval?,
                             dropDistance: Double) -> MascotLaunchFrame {
        guard let exitElapsed else {
            return entranceFrame(at: elapsed, dropDistance: dropDistance)
        }
        let exitStart = max(0, elapsed - exitElapsed)
        let base = entranceFrame(at: exitStart, dropDistance: dropDistance)
        return exitFrame(from: base, exitStart: exitStart, exitElapsed: max(0, exitElapsed))
    }

    /// 静止样式（减弱动态效果）：P2 坐在落点，名字直接显示，`fade` 是淡出进度。底色照样从启动图淡过来（只是颜色，不是位移）。
    public static func stillFrame(at elapsed: TimeInterval, fade: Double) -> MascotLaunchFrame {
        let opacity = 1 - min(max(fade, 0), 1)
        return MascotLaunchFrame(pose: .listen, lift: 0, scaleX: 1, scaleY: 1, tilt: 0,
                                 mascotOpacity: opacity, mascotZoom: 1, titleOpacity: opacity,
                                 dustProgress: nil, irisProgress: 0, notes: [],
                                 backdropProgress: backdropProgress(at: elapsed))
    }

    /// 底色交叉淡入的进度。
    public static func backdropProgress(at elapsed: TimeInterval) -> Double {
        min(max(elapsed, 0) / backdropFadeDuration, 1)
    }

    static func entranceFrame(at elapsed: TimeInterval, dropDistance: Double) -> MascotLaunchFrame {
        let t = max(0, elapsed)
        if t < dropDuration {
            // 加速下落：剩余距离按 1 - p² 收到 0。
            let p = t / dropDuration
            return MascotLaunchFrame(pose: .jump, lift: dropDistance * (1 - p * p), scaleX: 1, scaleY: 1, tilt: 0,
                                     mascotOpacity: 1, mascotZoom: 1, titleOpacity: 0,
                                     dustProgress: nil, irisProgress: 0, notes: [],
                                     backdropProgress: backdropProgress(at: t))
        }
        let landed = t - dropDuration
        // 压扁后弹回：带一点过冲的衰减余弦，0.25 秒回到 1。
        let s = min(landed / reboundDuration, 1)
        let decay = (1 - s) * cos(1.5 * Double.pi * s)
        let scaleX = 1 + (squashScaleX - 1) * decay
        let scaleY = 1 + (squashScaleY - 1) * decay
        let titleOpacity = min(landed / titleFadeDuration, 1)
        let dust: Double? = landed < dustDuration ? landed / dustDuration : nil
        let groove = t - grooveStart
        return MascotLaunchFrame(pose: .listen, lift: 0, scaleX: scaleX, scaleY: scaleY,
                                 tilt: MascotGroove.tilt(at: groove), mascotOpacity: 1, mascotZoom: 1,
                                 titleOpacity: titleOpacity, dustProgress: dust, irisProgress: 0,
                                 notes: MascotGroove.notes(at: groove), backdropProgress: 1)
    }

    static func exitFrame(from base: MascotLaunchFrame, exitStart: TimeInterval,
                          exitElapsed: TimeInterval) -> MascotLaunchFrame {
        var frame = base
        frame.pose = .jump
        frame.dustProgress = nil
        frame.backdropProgress = backdropProgress(at: exitStart + exitElapsed)
        let jump = MascotEasing.easeOut(min(exitElapsed / jumpDuration, 1))
        frame.lift = base.lift + jumpHeight * jump
        frame.tilt = base.tilt * (1 - jump)
        frame.scaleX = 1 + (base.scaleX - 1) * (1 - jump)
        frame.scaleY = 1 + (base.scaleY - 1) * (1 - jump)
        frame.titleOpacity = base.titleOpacity * (1 - jump)
        // 已经冒出来的音符照样飘完，退场后不再冒新的。
        let groove = exitStart + exitElapsed - grooveStart
        frame.notes = MascotGroove.notes(at: groove, stopEmittingAt: exitStart - grooveStart)
        let iris = max(0, exitElapsed - jumpDuration) / irisDuration
        frame.irisProgress = MascotEasing.easeInOut(min(iris, 1))
        // 光圈打开的前 0.3 秒里小猴往前凑一点并淡掉，免得被圆洞从中间切开。
        let fade = min(max(exitElapsed - jumpDuration, 0) / 0.3, 1)
        frame.mascotOpacity = 1 - fade
        frame.mascotZoom = 1 + 0.15 * MascotEasing.easeOut(fade)
        return frame
    }
}

public enum MascotEasing {
    public static func easeOut(_ x: Double) -> Double {
        let p = min(max(x, 0), 1)
        return 1 - (1 - p) * (1 - p)
    }

    /// 三次缓入缓出。
    public static func easeInOut(_ x: Double) -> Double {
        let p = min(max(x, 0), 1)
        return p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2
    }
}
