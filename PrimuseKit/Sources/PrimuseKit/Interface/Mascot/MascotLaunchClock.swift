import Foundation

/// 冷启动开场自己的钟（秒，从 0 起），开场的状态机和每一帧都按它走。
///
/// 只在场景活跃、真的画得出帧时一帧一帧往前走，一帧最多算 `maximumStep` 秒：
/// 系统从启动图换到 App 之前、启动时主线程忙得画不出帧的那几百毫秒都不算，
/// 避免启动时卡顿直接跳过声波。
public struct MascotLaunchClock: Equatable, Sendable {
    /// 一帧最多往前走这么多秒（约 20 帧每秒的一帧）。
    public static let defaultMaximumStep: TimeInterval = 1.0 / 20

    public let maximumStep: TimeInterval
    public private(set) var elapsed: TimeInterval = 0
    private var lastTick: TimeInterval?
    private var remaining: TimeInterval = 0

    public init(maximumStep: TimeInterval = defaultMaximumStep) {
        self.maximumStep = maximumStep
    }

    /// 走一帧：`now` 是这一帧的时刻（任意单调的秒数），`isActive` 是场景这会儿是否活跃。
    /// 场景活跃时按和上一帧的间隔往前走（封顶 `maximumStep`）；不活跃时钟停住，回到活跃后从下一帧接着走。
    @discardableResult
    public mutating func tick(at now: TimeInterval, isActive: Bool) -> TimeInterval {
        if isActive, let lastTick {
            // 长帧先保留声波过渡，再用后续帧逐步追上显示时间，避免多次掉帧把开场越拖越长。
            let interval = max(now - lastTick, 0)
            let step = min(maximumStep, interval + min(remaining, interval * 0.5))
            remaining = min(0.3, max(0, remaining + interval - step))
            elapsed += step
        } else {
            remaining = 0
        }
        lastTick = isActive ? now : nil
        return elapsed
    }
}
