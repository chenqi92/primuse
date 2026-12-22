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
