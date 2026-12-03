import Foundation
import Testing
@testable import PrimuseKit

@Suite("SleepTimerShakeExtendPolicy")
struct SleepTimerShakeExtendPolicyTests {
    @Test func accelerationThresholdRejectsGentleMovementAndAcceptsShake() {
        #expect(SleepTimerShakeExtendPolicy.exceedsThreshold(userAccelerationX: 0.3, y: 0.2, z: 0.1) == false)
        #expect(SleepTimerShakeExtendPolicy.exceedsThreshold(userAccelerationX: 1.0, y: 1.0, z: 0.5) == false)
        #expect(SleepTimerShakeExtendPolicy.exceedsThreshold(userAccelerationX: 1.4, y: 1.0, z: 0.2) == true)
        #expect(SleepTimerShakeExtendPolicy.exceedsThreshold(userAccelerationX: .nan, y: 2.0, z: 0) == false)
    }

    @Test func shouldExtendAppliesOnlyInsideClosingWindowAndRespectsCooldown() {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: 600, lastExtendedAt: nil, now: t0) == false)
        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: 0, lastExtendedAt: nil, now: t0) == false)
        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: -5, lastExtendedAt: nil, now: t0) == false)

        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: 300, lastExtendedAt: nil, now: t0) == true)
        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: 20, lastExtendedAt: nil, now: t0) == true)

        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: 25, lastExtendedAt: t0, now: t0.addingTimeInterval(2)) == false)
        #expect(SleepTimerShakeExtendPolicy.shouldExtend(remaining: 25, lastExtendedAt: t0, now: t0.addingTimeInterval(5)) == true)
    }
}
