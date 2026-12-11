import Foundation

/// 冷启动开场的状态机。开场是盖在主界面上面的一层，主界面照常在下面装载。
///
/// 纯数据，时间（秒，同一时钟）由调用方传进来：
/// - 入场（`entering`）播完之前不退场；首屏准备好了就在入场结束时退场，没准备好就进待机循环（`waiting`）。
/// - 待机中首屏准备好了马上退场；从开始算起最多等 `maximumWait` 秒，到点不管准没准备好都退场，
///   剩下的加载交给页面自己的加载状态。
/// - 任何时候点一下立即退场；深链接这类直接进某一页的请求到了就立即结束、不播退场。
/// - 退场（`exiting`）播完就是 `finished`，界面把整层移除。
/// - 静止样式（系统开了「减弱动态效果」）只把静止的形象停 `stillHold` 秒再淡出，不等首屏。
public struct MascotLaunchSequence: Equatable, Sendable {
    public struct Timing: Equatable, Sendable {
        /// 入场：掉落、落地压扁回弹、名字淡入。
        public var entrance: TimeInterval
        /// 从开始算起最迟这时开始退场。
        public var maximumWait: TimeInterval
        /// 退场：往上一跳，再开唱片光圈。
        public var exit: TimeInterval
        /// 静止样式停留多久。
        public var stillHold: TimeInterval
        /// 静止样式淡出多久。
        public var stillFade: TimeInterval

        public init(entrance: TimeInterval, maximumWait: TimeInterval, exit: TimeInterval,
                    stillHold: TimeInterval, stillFade: TimeInterval) {
            self.entrance = entrance
            self.maximumWait = maximumWait
            self.exit = exit
            self.stillHold = stillHold
            self.stillFade = stillFade
        }

        /// Primuse：0.8 秒入场，最多等 2.5 秒，退场 0.18 秒跳起 + 0.55 秒光圈。
        public static let primuse = Timing(
            entrance: MascotLaunchChoreography.entranceDuration,
            maximumWait: 2.5,
            exit: MascotLaunchChoreography.exitDuration,
            stillHold: 0.3,
            stillFade: 0.25
        )
    }

    public enum Style: Equatable, Sendable {
        case animated
        case still
    }

    public enum ExitReason: Equatable, Sendable {
        /// 首屏准备好了。
        case ready
        /// 点了一下。
        case tapped
        /// 等满了最长时间。
        case timedOut
        /// 静止样式停够了。
        case held
    }

    public enum Phase: Equatable, Sendable {
        case entering
        case waiting
        case exiting(ExitReason)
        case finished
    }

    /// 这一次启动播不播、怎么播。
    public enum Plan: Equatable, Sendable {
        case play(Style)
        case skip(SkipReason)
    }

    public enum SkipReason: Equatable, Sendable {
        /// 没选萌宠图标：和改动前一样。
        case mascotIconNotSelected
        /// 选了萌宠图标，但用户关了「萌宠动画」。
        case disabled
        /// 不是冷启动（窗口晚于别的场景连上、第二个窗口等）。
        case notColdLaunch
        /// 由深链接、快捷菜单、Spotlight、通知这类直接进某一页的入口打开。
        case directEntry
        /// 安全模式或测试环境：落地页必须立刻可用。
        case unavailable
    }

    /// 按图标、开关、系统设置和这次启动的来路决定播不播。
    public static func plan(
        isMascotIconSelected: Bool,
        isEnabled: Bool,
        reduceMotion: Bool,
        isColdLaunch: Bool,
        isDirectEntry: Bool,
        isAvailable: Bool = true
    ) -> Plan {
        guard isAvailable else { return .skip(.unavailable) }
        guard isMascotIconSelected else { return .skip(.mascotIconNotSelected) }
        guard isEnabled else { return .skip(.disabled) }
        guard isColdLaunch else { return .skip(.notColdLaunch) }
        guard !isDirectEntry else { return .skip(.directEntry) }
        return .play(reduceMotion ? .still : .animated)
    }

    public let style: Style
    public let timing: Timing
    public let startedAt: TimeInterval
    public private(set) var phase: Phase
    public private(set) var isReady: Bool
    /// 退场开始的时刻（逻辑时间：入场结束时已经准备好的，就从入场结束那一刻算）。
    public private(set) var exitStartedAt: TimeInterval?

    public init(style: Style, timing: Timing = .primuse, startedAt: TimeInterval) {
        self.style = style
        self.timing = timing
        self.startedAt = startedAt
        self.phase = .entering
        self.isReady = false
        self.exitStartedAt = nil
    }

    public var isFinished: Bool { phase == .finished }

    public var exitReason: ExitReason? {
        if case .exiting(let reason) = phase { return reason }
        return nil
    }

    /// 这一段退场多长。
    public var exitDuration: TimeInterval {
        style == .still ? timing.stillFade : timing.exit
    }

    /// 首屏准备好了。入场还没播完时先记着，入场结束再退场。
    public mutating func markReady(at now: TimeInterval) {
        advance(to: now)
        isReady = true
        if style == .animated, phase == .waiting {
            beginExit(.ready, at: now)
        }
    }

    /// 点一下：立即退场。
    public mutating func tap(at now: TimeInterval) {
        advance(to: now)
        switch phase {
        case .entering, .waiting: beginExit(.tapped, at: now)
        case .exiting, .finished: break
        }
    }

    /// 直接进某一页的请求到了：立即结束，不播退场。
    public mutating func interrupt() {
        phase = .finished
    }

    /// 推进到 `now`，按时间到点的规则换阶段。
    public mutating func advance(to now: TimeInterval) {
        // 每一步只换一次阶段，循环到不再变化（至多三步：入场 → 待机/退场 → 结束）。
        for _ in 0..<4 {
            guard let next = transition(at: now) else { return }
            phase = next.phase
            if let start = next.exitStartedAt { exitStartedAt = start }
        }
    }

    /// 不改自己，返回推进到 `now` 之后的样子：界面每一帧按它画，不必等计时任务醒来。
    public func advanced(to now: TimeInterval) -> MascotLaunchSequence {
        var copy = self
        copy.advance(to: now)
        return copy
    }

    /// 下一个要重新看一眼的时刻；结束后为 nil。
    public var nextDeadline: TimeInterval? {
        switch phase {
        case .entering:
            startedAt + (style == .still ? timing.stillHold : timing.entrance)
        case .waiting:
            startedAt + timing.maximumWait
        case .exiting:
            (exitStartedAt ?? startedAt) + exitDuration
        case .finished:
            nil
        }
    }

    /// 退场开始后过了多久；还没退场为 nil。
    public func exitElapsed(at now: TimeInterval) -> TimeInterval? {
        exitStartedAt.map { max(0, now - $0) }
    }

    private mutating func beginExit(_ reason: ExitReason, at time: TimeInterval) {
        phase = .exiting(reason)
        exitStartedAt = time
    }

    private struct Transition {
        let phase: Phase
        let exitStartedAt: TimeInterval?
    }

    private func transition(at now: TimeInterval) -> Transition? {
        switch phase {
        case .entering:
            if style == .still {
                let end = startedAt + timing.stillHold
                guard now >= end else { return nil }
                return Transition(phase: .exiting(.held), exitStartedAt: end)
            }
            let end = startedAt + timing.entrance
            guard now >= end else { return nil }
            if isReady { return Transition(phase: .exiting(.ready), exitStartedAt: end) }
            let deadline = startedAt + timing.maximumWait
            guard now >= deadline else { return Transition(phase: .waiting, exitStartedAt: nil) }
            return Transition(phase: .exiting(.timedOut), exitStartedAt: deadline)
        case .waiting:
            let deadline = startedAt + timing.maximumWait
            guard now >= deadline else { return nil }
            return Transition(phase: .exiting(.timedOut), exitStartedAt: deadline)
        case .exiting:
            let end = (exitStartedAt ?? now) + exitDuration
            guard now >= end else { return nil }
            return Transition(phase: .finished, exitStartedAt: nil)
        case .finished:
            return nil
        }
    }
}
