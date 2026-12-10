import Foundation

/// 帧率浮层的账：屏幕每一次刷新该有一帧新画面，没赶上的按是哪一侧耽误的分开记。
///
/// - 主线程：界面每更新一次报一条（`UIUpdateCadence` 算这一帧之前空了几次刷新），没空的也记，画帧时间图用。
/// - 渲染：系统合成画面那一侧没赶上的刷新（`OnGlassCadence`），只在空了的时候记。
///
/// 帧率 = 屏幕刷新率 − 平均每秒没赶上的刷新。时间都是秒（`CACurrentMediaTime` 的时基），只在一个线程上记，不加锁。
public struct FrameDeliveryLedger: Sendable {
    public enum Cause: Sendable, Equatable {
        case mainThread
        case render
    }

    public struct Event: Equatable, Sendable {
        /// 这一帧交出去或上屏的时刻。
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
        return events.filter { $0.time > cutoff }
    }

    public func summary(over seconds: Double, now: Double) -> FrameDeliverySummary {
        let cutoff = now - seconds
        var main = 0
        var render = 0
        var hitches = 0
        var hitchTime = 0.0
        var worst = 0.0
        var interval: Double?
        for event in events where event.time > cutoff {
            worst = max(worst, event.duration)
            if event.cause == .mainThread || interval == nil { interval = event.interval }
            guard event.missed > 0 else { continue }
            hitches += 1
            hitchTime += Double(event.missed) * event.interval
            switch event.cause {
            case .mainThread: main += event.missed
            case .render: render += event.missed
            }
        }
        guard let interval, let startedAt else { return .empty }
        let elapsed = min(seconds, now - startedAt)
        guard elapsed > 0 else { return .empty }
        let refresh = 1 / interval
        let missedPerSecond = Double(main + render) / elapsed
        return FrameDeliverySummary(
            refreshRate: Int(refresh.rounded()),
            framesPerSecond: max(0, refresh - missedPerSecond),
            mainThreadMissed: main,
            renderMissed: render,
            hitches: hitches,
            worstFrame: worst,
            hitchMillisecondsPerSecond: hitchTime * 1000 / elapsed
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
    /// 主线程按时交了、合成画面那一侧没赶上的刷新。
    public var renderMissed: Int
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
        hitches: Int, worstFrame: Double, hitchMillisecondsPerSecond: Double
    ) {
        self.refreshRate = refreshRate
        self.framesPerSecond = framesPerSecond
        self.mainThreadMissed = mainThreadMissed
        self.renderMissed = renderMissed
        self.hitches = hitches
        self.worstFrame = worstFrame
        self.hitchMillisecondsPerSecond = hitchMillisecondsPerSecond
    }

    public var missedRefreshes: Int { mainThreadMissed + renderMissed }
}

/// 主线程这一侧：界面每更新一次，拿它开始时的「照计划哪一刻上屏」（`UIUpdateInfo.estimatedPresentationTime`）、
/// 「交给渲染服务的截止时间」（`completionDeadlineTime`）和实际交完的时刻，算出这一帧真正上屏的那次刷新，
/// 再和上一帧比中间空了几次。
public struct UIUpdateCadence: Sendable {
    private var lastShown: Double?
    public static let longestGap = 5.0

    public init() {}

    /// 记一次界面更新，返回它之前有几次刷新没有新画面。
    public mutating func record(presentation: Double, deadline: Double, committed: Double, interval: Double) -> Int {
        guard interval.isFinite, interval > 0, presentation.isFinite, presentation > 0,
              deadline.isFinite, deadline > 0, committed.isFinite else { return 0 }
        var shown = presentation
        if committed > deadline {
            shown += ((committed - deadline) / interval).rounded(.up) * interval
        }
        guard let last = lastShown else {
            lastShown = shown
            return 0
        }
        guard shown > last + interval / 2 else { return 0 }
        lastShown = shown
        let gap = shown - last
        guard gap <= Self.longestGap else { return 0 }
        return max(0, Int((gap / interval).rounded()) - 1)
    }

    public mutating func reset() {
        lastShown = nil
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
