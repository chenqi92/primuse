import Foundation

/// 帧率浮层的账：屏幕每一次刷新该有一帧新画面，没赶上的按是哪一侧耽误的分开记。
///
/// - 主线程：界面每更新一次报一条（`UIUpdateCadence` 算这一帧之前空了几次刷新），没空的也记，画帧时间图用。
/// - 渲染：系统合成画面那一侧没赶上的刷新（`OnGlassCadence`），只在空了的时候记。
///
/// 两侧可能同时错过同一次刷新。按上屏时间合并缺口，时间都是秒（`CACurrentMediaTime` 的时基）。
public struct FrameDeliveryLedger: Sendable {
    public enum Cause: Sendable, Equatable {
        case mainThread
        case render
    }

    public struct Event: Equatable, Sendable {
        /// 这一帧的上屏时刻。主线程用截止时间推算，渲染探针用实际回报。
        public let time: Double
        /// 这一帧之前有几次刷新没有新画面。
        public let missed: Int
        /// 一次刷新多久。
        public let interval: Double
        public let cause: Cause

        public init(time: Double, missed: Int, interval: Double, cause: Cause) {
            self.time = time
            self.missed = max(0, missed)
            self.interval = interval
            self.cause = cause
        }

        /// 上一帧新画面在屏幕上停了多久：一次刷新，加上没赶上的那几次。
        public var duration: Double { Double(missed + 1) * interval }
    }

    /// 留多久的帧（秒）。
    public let span: Double
    public private(set) var events: [Event] = []
    /// 从什么时候开始量的：刚打开、还不够一个统计窗口时按实际量了多久算。
    public private(set) var startedAt: Double?

    public init(span: Double = 10) {
        self.span = max(1, span)
    }

    public mutating func record(_ event: Event) {
        guard event.time.isFinite, event.interval.isFinite, event.interval > 0 else { return }
        if startedAt == nil { startedAt = event.time - event.duration }
        events.append(event)
        let cutoff = event.time - span
        if let first = events.first, first.time < cutoff - 1 {
            events.removeAll { $0.time < cutoff }
        }
    }

    /// 从 `time` 起重新量（打开浮层、回到前台）。
    public mutating func reset(at time: Double? = nil) {
        events.removeAll()
        startedAt = time
    }

    /// 最近 `seconds` 秒的帧（从旧到新），画帧时间图用。
    public func recent(over seconds: Double, now: Double) -> [Event] {
        let cutoff = now - seconds
        return events.filter { $0.time > cutoff && $0.time <= now }
    }

    public func summary(over seconds: Double, now: Double) -> FrameDeliverySummary {
        guard let startedAt else { return .empty }
        let cutoff = max(startedAt, now - seconds)
        let elapsed = now - cutoff
        guard elapsed > 0 else { return .empty }
        var gaps: [Range<Double>] = []
        var main = 0.0
        var render = 0.0
        var worst = 0.0
        var interval: Double?
        for event in events where event.time > cutoff && event.time <= now {
            worst = max(worst, event.duration)
            if event.cause == .mainThread || interval == nil { interval = event.interval }
            guard event.missed > 0 else { continue }
            // 上一帧本来就要占用一次刷新，只算其后错过的部分，且只扣窗口内的时间。
            let start = max(cutoff, event.time - Double(event.missed) * event.interval)
            gaps.append(start..<event.time)
            let missed = (event.time - start) / event.interval
            switch event.cause {
            case .mainThread: main += missed
            case .render: render += missed
            }
        }
        guard let interval else { return .empty }
        // 探针在另一条线程批量交回结果，和主线程的记录可能乱序、相交或互相包含。
        var end = -Double.infinity
        var hitches = 0
        var hitchTime = 0.0
        gaps.sort { $0.lowerBound < $1.lowerBound }
        for gap in gaps where gap.upperBound > end {
            if gap.lowerBound >= end { hitches += 1 }
            hitchTime += gap.upperBound - max(end, gap.lowerBound)
            end = gap.upperBound
        }
        let refresh = 1 / interval
        return FrameDeliverySummary(
            refreshRate: Int(refresh.rounded()),
            framesPerSecond: refresh * max(0, 1 - hitchTime / elapsed),
            mainThreadMissed: Int(main.rounded()),
            renderMissed: Int(render.rounded()),
            hitches: hitches,
            worstFrame: worst,
            hitchMillisecondsPerSecond: hitchTime * 1000 / elapsed,
            missedRefreshes: Int((hitchTime / interval).rounded())
        )
    }
}

public struct FrameDeliverySummary: Equatable, Sendable {
    /// 屏幕现在的刷新率（赫兹）。
    public var refreshRate: Int
    /// 刷新率减去平均每秒没赶上的刷新。
    public var framesPerSecond: Double
    /// 主线程交晚了或被占住、没赶上的刷新。
    public var mainThreadMissed: Int
    /// 渲染探针错过的刷新，可能与主线程重叠。
    public var renderMissed: Int
    /// 合并两侧缺口后，按当前刷新率折算的刷新次数。
    public var missedRefreshes: Int
    /// 卡了几次（一次可能连着空好几次刷新）。
    public var hitches: Int
    /// 在屏幕上停得最久的一帧（秒）。
    public var worstFrame: Double
    /// 苹果的「卡顿时长比」：平均每秒有多少毫秒停在旧画面上（5 以下看不出来，10 以上明显）。
    public var hitchMillisecondsPerSecond: Double

    public static let empty = FrameDeliverySummary(
        refreshRate: 0, framesPerSecond: 0, mainThreadMissed: 0, renderMissed: 0,
        hitches: 0, worstFrame: 0, hitchMillisecondsPerSecond: 0
    )

    public init(
        refreshRate: Int, framesPerSecond: Double, mainThreadMissed: Int, renderMissed: Int,
        hitches: Int, worstFrame: Double, hitchMillisecondsPerSecond: Double, missedRefreshes: Int? = nil
    ) {
        self.refreshRate = refreshRate
        self.framesPerSecond = framesPerSecond
        self.mainThreadMissed = mainThreadMissed
        self.renderMissed = renderMissed
        self.missedRefreshes = missedRefreshes ?? mainThreadMissed + renderMissed
        self.hitches = hitches
        self.worstFrame = worstFrame
        self.hitchMillisecondsPerSecond = hitchMillisecondsPerSecond
    }

}

/// 主线程这一侧：界面每更新一次，拿它开始时的「照计划哪一刻上屏」（`UIUpdateInfo.estimatedPresentationTime`）、
/// 「交给渲染服务的截止时间」（`completionDeadlineTime`）和实际交完的时刻，算出这一帧真正上屏的那次刷新，
/// 再和上一帧比中间空了几次。
public struct UIUpdateCadence: Sendable {
    public private(set) var lastShown: Double?
    /// 当前识别到的有效刷新间隔（秒）；例如 120Hz 屏幕按 60Hz 稳态按时排期时为 `2 * interval`。
    public private(set) var effectiveInterval: Double?
    public static let longestGap = 5.0
    /// 可识别为 ProMotion / 动画主动整分频的最低稳态帧率（覆盖 120/80/60/40/30/24Hz；20Hz 及以下按掉帧计）。
    public static let minimumPacedRefreshRate = 23.5

    private var activeDivisor: Int?
    private var unconfirmedInitialDivisor: Int?
    private var pendingDownshift: (fromDivisor: Int, toDivisor: Int)?
    private var candidateDivisor = 0
    private var candidateStreak = 0

    public init() {}

    /// 被动监听时，主循环可能等到下一次输入才收到更新。只在有休眠证据时重新起算，
    /// 唤醒后这次提交仍须按自己的截止时间计账。
    public mutating func recordUpdate(
        presentation: Double, deadline: Double, committed: Double, interval: Double,
        runLoopWait: Double, continuouslyDriven: Bool
    ) -> Int {
        if !continuouslyDriven, let lastShown, runLoopWait.isFinite, runLoopWait > 0 {
            let gap = presentation - lastShown
            let budget = max(interval, effectiveInterval ?? interval)
            if gap > 1 / Self.minimumPacedRefreshRate, gap - runLoopWait <= 2 * budget {
                reset()
            }
        }
        return record(presentation: presentation, deadline: deadline, committed: committed, interval: interval)
    }

    /// 记一次界面更新，返回它相对当前有效刷新节奏错过了几次刷新。
    public mutating func record(presentation: Double, deadline: Double, committed: Double, interval: Double) -> Int {
        guard interval.isFinite, interval > 0, presentation.isFinite, presentation > 0,
              deadline.isFinite, deadline > 0, committed.isFinite else { return 0 }
        let lateSteps = committed > deadline
            ? max(1, Int(((committed - deadline) / interval).rounded(.up)))
            : 0
        let shown = presentation + Double(lateSteps) * interval
        let wasLate = lateSteps > 0

        guard let last = lastShown else {
            lastShown = shown
            effectiveInterval = interval
            return lateSteps
        }
        guard shown > last + interval / 2 else { return 0 }
        lastShown = shown
        let gap = shown - last
        guard gap <= Self.longestGap else {
            clearPacing()
            effectiveInterval = interval
            return 0
        }

        // 连续晚交同样的时长只会整体推迟上屏。只有相邻上屏之间真的多空了一拍，才记新的缺口。
        func missedRefreshes(at effective: Double) -> Int {
            guard gap > effective + interval * 0.5 else { return 0 }
            return max(1, Int((gap / effective).rounded()) - 1)
        }

        let steps = max(1, Int((gap / interval).rounded()))
        let isValidPacedStep = !wasLate && (1.0 / (Double(steps) * interval)) >= Self.minimumPacedRefreshRate

        if let pending = pendingDownshift {
            pendingDownshift = nil
            let backfilled = max(0, Int((Double(pending.toDivisor) / Double(pending.fromDivisor)).rounded()) - 1)
            if isValidPacedStep {
                if steps == pending.toDivisor {
                    activeDivisor = pending.toDivisor
                    effectiveInterval = Double(pending.toDivisor) * interval
                    return 0
                }
                if steps < pending.toDivisor {
                    activeDivisor = steps
                    let effective = Double(steps) * interval
                    effectiveInterval = effective
                    let backfilledAtNew = max(0, Int((Double(pending.toDivisor) / Double(steps)).rounded()) - 1)
                    return backfilledAtNew
                }
            }
            activeDivisor = pending.fromDivisor
            let effective = Double(pending.fromDivisor) * interval
            effectiveInterval = effective
            return backfilled + missedRefreshes(at: effective)
        }

        if let initial = unconfirmedInitialDivisor {
            unconfirmedInitialDivisor = nil
            if isValidPacedStep {
                if steps == initial {
                    activeDivisor = initial
                    effectiveInterval = Double(initial) * interval
                    return 0
                }
                if steps < initial {
                    activeDivisor = steps
                    let effective = Double(steps) * interval
                    effectiveInterval = effective
                    return max(0, Int((Double(initial) * interval / effective).rounded()) - 1)
                }
            }
            // 首拍分频未获第二拍确认（第二拍提速失败、超时或继续掉帧）：退回基础周期并补记首拍缺口。
            activeDivisor = 1
            effectiveInterval = interval
            return (initial - 1) + missedRefreshes(at: interval)
        }

        if isValidPacedStep {
            guard let current = activeDivisor else {
                activeDivisor = steps
                unconfirmedInitialDivisor = steps > 1 ? steps : nil
                effectiveInterval = Double(steps) * interval
                return 0
            }
            if steps <= current {
                activeDivisor = steps
                candidateDivisor = 0
                candidateStreak = 0
                effectiveInterval = Double(steps) * interval
                return 0
            }
            // 已处于高刷（如 120Hz 换句滚动）后按时切入稳态整分频（如 60Hz 逐字扫光）：
            // 首拍暂缓计丢帧，若下一拍确认维持该分频则平滑切换为 0 丢帧；若下一拍立即恢复高刷或超时，则补记首拍漏帧。
            pendingDownshift = (fromDivisor: current, toDivisor: steps)
            candidateDivisor = 0
            candidateStreak = 0
            effectiveInterval = Double(steps) * interval
            return 0
        } else {
            candidateDivisor = 0
            candidateStreak = 0
            if activeDivisor == nil {
                activeDivisor = 1
            }
        }

        let divisor = activeDivisor ?? 1
        let effective = Double(divisor) * interval
        effectiveInterval = effective
        return missedRefreshes(at: effective)
    }

    /// 外部高刷探针（如 `FrameRateGlassProbe` 短租期 120Hz 时钟）停下时调用：
    /// 保留 `lastShown` 连续性，同时允许下一拍重新识别页面自身的自然分频节奏。
    public mutating func releaseExternalRateDriver() {
        clearPacing()
    }

    public mutating func reset() {
        lastShown = nil
        effectiveInterval = nil
        clearPacing()
    }

    private mutating func clearPacing() {
        activeDivisor = nil
        unconfirmedInitialDivisor = nil
        pendingDownshift = nil
        candidateDivisor = 0
        candidateStreak = 0
    }
}

/// 上屏这一侧：一个探针每次刷新交一张图，系统报回它真正上屏的时刻，没上屏（被后一张顶掉）报 0。
public struct OnGlassCadence: Sendable {
    private var lastPresented: Double?
    private var pendingOwnSkips = 0
    public private(set) var reportedFrames = 0
    public private(set) var unreportedFrames = 0

    public init() {}

    public mutating func record(presented: Double, interval: Double, ownSkips: Int) -> Int {
        guard interval.isFinite, interval > 0 else { return 0 }
        pendingOwnSkips += max(0, ownSkips)
        guard presented.isFinite, presented > 0 else {
            unreportedFrames += 1
            return 0
        }
        reportedFrames += 1
        if let lastPresented, presented <= lastPresented { return 0 }
        defer {
            lastPresented = presented
            pendingOwnSkips = 0
        }
        guard let lastPresented else { return 0 }
        let gap = presented - lastPresented
        guard gap > 0, gap <= UIUpdateCadence.longestGap else { return 0 }
        return max(0, Int((gap / interval).rounded()) - 1 - pendingOwnSkips)
    }

    public mutating func reset() {
        lastPresented = nil
        pendingOwnSkips = 0
    }
}

/// 帧率浮层的按需采样闸门：界面静止或仅有低频状态跳字（如 1Hz 播放进度）时停掉 120Hz `CADisplayLink` 与 Metal 上屏探针，
/// 让 ProMotion 屏幕自然降回低频休眠，消除浮层自身每帧提交 Metal 命令与唤醒 `UIUpdateLink` 造成的 CPU/GPU 发热；
/// 同时过滤浮层自身刷新 `snapshot` 触发的事务提交，防止自激唤醒。
public struct FrameRateActivityGate: Sendable, Equatable {
    public let idleTimeout: Double
    public let ownCommitWindow: Double
    public let burstWindow: Double
    public let burstCommitsRequired: Int
    public private(set) var activeUntil: Double = 0
    public private(set) var isIdlePaused = true
    private var ownPublishDeadline: Double = -Double.infinity
    private var ownCommitsRemaining = 0
    private var recentIdleExternalCommits: [Double] = []

    public init(
        idleTimeout: Double = 0.45,
        ownCommitWindow: Double = 0.12,
        burstWindow: Double = 0.25,
        burstCommitsRequired: Int = 3
    ) {
        self.idleTimeout = max(0.1, idleTimeout)
        self.ownCommitWindow = max(0.02, ownCommitWindow)
        self.burstWindow = max(0.05, burstWindow)
        self.burstCommitsRequired = max(1, burstCommitsRequired)
    }

    /// 显式交互（如进入列表滚动 tracking 模式、切换标签页）立即打开活跃测量窗口。
    public mutating func wake(at now: Double) {
        isIdlePaused = false
        activeUntil = max(activeUntil, now + idleTimeout)
        ownPublishDeadline = -Double.infinity
        ownCommitsRemaining = 0
        recentIdleExternalCommits.removeAll(keepingCapacity: true)
    }

    /// 重置回静止监听态（探针默认休眠，等待真实连续帧或交互唤醒）。
    public mutating func resetToIdle() {
        isIdlePaused = true
        activeUntil = 0
        ownPublishDeadline = -Double.infinity
        ownCommitsRemaining = 0
        recentIdleExternalCommits.removeAll(keepingCapacity: true)
    }

    /// 浮层刚改写 `snapshot` 时记下短暂保护窗：
    /// - 静止态下忽略保护窗内的全部自绘提交；
    /// - 活跃态下最多吸收紧随其后的两次提交不顺延 `activeUntil`，但仍允许帧账本正常记帧以避免假丢帧。
    public mutating func markOwnPublish(at now: Double) {
        ownPublishDeadline = now + (isIdlePaused ? ownCommitWindow : min(ownCommitWindow, 0.06))
        ownCommitsRemaining = 2
    }

    /// `UIUpdateLink` 观察到一次界面提交。
    /// - `forcedActive`: 当前正处于滚动 tracking 模式或标签页切换测量中，单帧即可唤醒/续期。
    public mutating func recordCommit(
        at now: Double,
        forcedActive: Bool = false
    ) -> (isOwnCommit: Bool, shouldWakeSampling: Bool) {
        if !forcedActive {
            if isIdlePaused {
                if now <= ownPublishDeadline {
                    return (isOwnCommit: true, shouldWakeSampling: false)
                }
            } else if ownCommitsRemaining > 0, now <= ownPublishDeadline {
                ownCommitsRemaining -= 1
                if ownCommitsRemaining == 0 {
                    ownPublishDeadline = -Double.infinity
                }
                return (isOwnCommit: true, shouldWakeSampling: false)
            }
        }
        ownCommitsRemaining = 0
        ownPublishDeadline = -Double.infinity

        if isIdlePaused {
            if forcedActive {
                isIdlePaused = false
                activeUntil = now + idleTimeout
                recentIdleExternalCommits.removeAll(keepingCapacity: true)
                return (isOwnCommit: false, shouldWakeSampling: true)
            }
            let cutoff = now - burstWindow
            recentIdleExternalCommits.removeAll { $0 < cutoff }
            recentIdleExternalCommits.append(now)
            guard recentIdleExternalCommits.count >= burstCommitsRequired else {
                return (isOwnCommit: false, shouldWakeSampling: false)
            }
            isIdlePaused = false
            activeUntil = now + idleTimeout
            recentIdleExternalCommits.removeAll(keepingCapacity: true)
            return (isOwnCommit: false, shouldWakeSampling: true)
        }

        activeUntil = now + idleTimeout
        return (isOwnCommit: false, shouldWakeSampling: false)
    }

    /// 连续 `idleTimeout` 没有外部界面更新时进入静止休眠。
    public mutating func shouldEnterIdle(at now: Double) -> Bool {
        guard !isIdlePaused, now >= activeUntil else { return false }
        isIdlePaused = true
        recentIdleExternalCommits.removeAll(keepingCapacity: true)
        return true
    }
}
