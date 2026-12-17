#if os(iOS)
import QuartzCore
import SwiftUI

/// 播放页展开、收起的一程：一条弹簧从当前位置带着初速度走到终点，按时间取样（见 `PlayerOverlayMotion`）。
struct PlayerOverlayMotionRun<Value: VectorArithmetic> {
    let spring: Spring
    let from: Value
    let delta: Value
    let initialVelocity: Value
    let valueEpsilon: Double
    let velocityEpsilon: Double
    let maximumDuration: TimeInterval
    let isCompleteAt: ((Value) -> Bool)?
    let completion: (@MainActor () -> Void)?
    var startTime: CFTimeInterval?

    init(
        from: Value,
        to target: Value,
        initialVelocity: Value,
        spring: Spring,
        valueEpsilon: Double,
        velocityEpsilon: Double,
        isCompleteAt: ((Value) -> Bool)? = nil,
        completion: (@MainActor () -> Void)?
    ) {
        self.spring = spring
        self.from = from
        self.delta = target - from
        self.initialVelocity = initialVelocity
        self.valueEpsilon = valueEpsilon
        self.velocityEpsilon = velocityEpsilon
        self.maximumDuration = spring.settlingDuration(target: delta, initialVelocity: initialVelocity, epsilon: valueEpsilon)
        self.isCompleteAt = isCompleteAt
        self.completion = completion
    }

    var target: Value { from + delta }

    func sample(at time: CFTimeInterval) -> (value: Value, isSettled: Bool) {
        let elapsed = elapsed(at: time)
        let travelled = spring.value(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let current = from + travelled
        if elapsed > 0, let isCompleteAt, isCompleteAt(current) {
            return (target, true)
        }
        let remaining = delta - travelled
        let velocity = spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let isSettled = elapsed >= maximumDuration
            || (remaining.magnitudeSquared < valueEpsilon * valueEpsilon
                && velocity.magnitudeSquared < velocityEpsilon * velocityEpsilon)
        return (current, isSettled)
    }

    func velocity(at time: CFTimeInterval) -> Value {
        spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed(at: time))
    }

    private func elapsed(at time: CFTimeInterval) -> TimeInterval {
        startTime.map { max(0, time - $0) } ?? 0
    }
}

@MainActor
final class PlayerOverlayDisplayLinkTarget: NSObject {
    weak var motion: PlayerOverlayMotion?

    init(motion: PlayerOverlayMotion) {
        self.motion = motion
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let motion else {
            link.invalidate()
            return
        }
        motion.advance(from: link.timestamp, to: link.targetTimestamp)
    }
}
#endif
