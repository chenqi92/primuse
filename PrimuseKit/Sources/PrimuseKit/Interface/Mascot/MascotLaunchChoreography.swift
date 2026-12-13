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

/// 加载时的「听歌摇摆」：以底边中点为轴左右摇 ±6°，每 0.5 秒摇一边（约 120 拍每分钟），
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

/// 声波与字标共用开场的钟，点按时停在当前帧淡出。
public struct MascotLaunchFrame: Equatable, Sendable {
    public let animationProgress: Double
    public let backdropProgress: Double
    public let opacity: Double

    public init(sequence: MascotLaunchSequence, now: TimeInterval) {
        let elapsed = max(0, (sequence.exitStartedAt ?? now) - sequence.startedAt)
        animationProgress = sequence.style == .still ? 1 : min(1, elapsed / max(sequence.timing.entrance, 0.01))
        backdropProgress = MascotEasing.easeInOut(min(elapsed / 0.2, 1))
        let fade = (sequence.exitElapsed(at: now) ?? 0) / max(sequence.exitDuration, 0.01)
        opacity = 1 - MascotEasing.easeInOut(min(fade, 1))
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
