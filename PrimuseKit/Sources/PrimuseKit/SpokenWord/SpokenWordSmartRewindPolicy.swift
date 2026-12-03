import Foundation

/// 智能回退(#363):有声内容停下来越久,继续时往回退得越多 —— 短暂停一下只退几秒,隔夜退得多,
/// 最多退到用户选的上限。
public enum SpokenWordSmartRewindPolicy {
    public static let limitChoices: [Int] = [15, 30, 60, 120, 300]
    public static let defaultLimit = 30
    public static let enabledByDefault = true
    public static let sleepWakeMinimumRewind: TimeInterval = 30

    static let anchors: [(away: TimeInterval, rewind: TimeInterval)] = [
        (5, 0),
        (15, 2),
        (60, 5),
        (10 * 60, 15),
        (60 * 60, 30),
        (8 * 60 * 60, 120),
        (3 * 24 * 60 * 60, 300),
    ]

    public static func clampedLimit(_ seconds: Int) -> Int {
        limitChoices.min { abs($0 - seconds) < abs($1 - seconds) } ?? defaultLimit
    }

    public static func rewind(
        afterAway away: TimeInterval,
        limit: TimeInterval,
        triggeredBySleepTimer: Bool = false
    ) -> TimeInterval {
        guard limit.isFinite, limit > 0 else { return 0 }
        let sleepFloor = triggeredBySleepTimer ? min(limit, sleepWakeMinimumRewind) : 0
        guard away.isFinite,
              let first = anchors.first, let last = anchors.last,
              away > first.away else { return sleepFloor }
        var amount = last.rewind
        for (lower, upper) in zip(anchors, anchors.dropFirst()) where away < upper.away {
            let fraction = log(away / lower.away) / log(upper.away / lower.away)
            amount = lower.rewind + (upper.rewind - lower.rewind) * fraction
            break
        }
        return max(sleepFloor, min(limit, amount.rounded()))
    }

    public static func resumePosition(
        from position: TimeInterval,
        away: TimeInterval,
        limit: TimeInterval,
        floor: TimeInterval = 0,
        triggeredBySleepTimer: Bool = false
    ) -> TimeInterval {
        guard position.isFinite else { return position }
        let rewind = rewind(afterAway: away, limit: limit, triggeredBySleepTimer: triggeredBySleepTimer)
        guard rewind > 0, position > floor else { return position }
        return max(floor, position - rewind)
    }
}
