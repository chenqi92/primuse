import Foundation

/// 滚动文字的一轮：先停 `pause` 秒，再用 `duration` 秒滚完一整段（第二份正好接到开头）。
/// 给出从起点算起过了 `elapsed` 秒时滚到哪儿，好让同一行字后建出来的那一份
/// （长按菜单托起的预览）从同一个位置接着滚，不从头来。
public struct MarqueePhase: Equatable, Sendable {
    /// 这一段滚了多少，0…1；停着时是 0。
    public var progress: Double
    /// 正在滚（停顿已过）。
    public var isScrolling: Bool
    /// 这一段（停顿或滚动）还剩多少秒。
    public var remaining: Double

    public init(progress: Double, isScrolling: Bool, remaining: Double) {
        self.progress = progress
        self.isScrolling = isScrolling
        self.remaining = remaining
    }

    public static func at(elapsed: Double, pause: Double, duration: Double) -> MarqueePhase {
        let pause = max(0, pause.isFinite ? pause : 0)
        let duration = max(0.001, duration.isFinite ? duration : 0.001)
        let cycle = pause + duration
        let into = elapsed.isFinite && elapsed > 0 ? elapsed.truncatingRemainder(dividingBy: cycle) : 0
        if into < pause {
            return MarqueePhase(progress: 0, isScrolling: false, remaining: pause - into)
        }
        let scrolled = into - pause
        return MarqueePhase(progress: min(1, scrolled / duration), isScrolling: true, remaining: max(0, duration - scrolled))
    }
}
