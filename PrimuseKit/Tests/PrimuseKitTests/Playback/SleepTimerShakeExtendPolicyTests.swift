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

    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private static func listening(
        remaining: TimeInterval?,
        enabled: Bool = true,
        playing: Bool = true
    ) -> SleepTimerShakeListening {
        SleepTimerShakeExtendPolicy.listening(
            isEnabled: enabled,
            endDate: remaining.map { now.addingTimeInterval($0) },
            isPlaying: playing,
            now: now
        )
    }

    /// 60 分钟的定时先不开传感器,等到最后 5 分钟;到点前的渐弱也在这一段里。
    @Test func sensorWaitsForTheClosingWindowAndListensInsideIt() {
        #expect(Self.listening(remaining: 60 * 60) == .waiting(55 * 60))
        #expect(Self.listening(remaining: 5 * 60 + 1) == .waiting(1))
        #expect(Self.listening(remaining: 5 * 60) == .listening)
        #expect(Self.listening(remaining: SleepFadePolicy.fadeDuration) == .listening)
        #expect(Self.listening(remaining: 1) == .listening)
        #expect(SleepFadePolicy.fadeDuration <= SleepTimerShakeExtendPolicy.activeWindowBeforeEnd)
    }

    /// 开关关着、没在倒数、已经到点、暂停着:都不开,也不等。
    @Test func sensorStaysOffWhenDisabledIdleExpiredOrPaused() {
        #expect(Self.listening(remaining: 60, enabled: false) == .off)
        #expect(Self.listening(remaining: 60 * 60, enabled: false) == .off)
        #expect(Self.listening(remaining: nil) == .off)
        #expect(Self.listening(remaining: 0) == .off)
        #expect(Self.listening(remaining: -3) == .off)
        #expect(Self.listening(remaining: 60, playing: false) == .off)
        #expect(Self.listening(remaining: 60 * 60, playing: false) == .off)
    }

    /// 传感器开着的时候正是摇一下能延长的时候(冷却之外),反过来也一样。
    @Test func sensorListensExactlyWhereAShakeCounts() {
        for remaining: TimeInterval in [-1, 0, 1, 30, 299, 300, 301, 600, 3_600] {
            let listens = Self.listening(remaining: remaining) == .listening
            let counts = SleepTimerShakeExtendPolicy.shouldExtend(remaining: remaining, lastExtendedAt: nil, now: Self.now)
            #expect(listens == counts, "remaining \(remaining)")
        }
    }

    /// 最后几分钟里摇了一下、延长到窗口之外:传感器关掉,等下一次进最后 5 分钟。
    @Test func aShakeThatExtendsPastTheWindowTurnsTheSensorBackOff() {
        let end = Self.now.addingTimeInterval(3 * 60)
        #expect(SleepTimerShakeExtendPolicy.listening(isEnabled: true, endDate: end, isPlaying: true, now: Self.now) == .listening)
        let extended = SleepTimerSchedulePolicy.extendedEndDate(
            end, byMinutes: SleepTimerShakeExtendPolicy.defaultExtensionMinutes, now: Self.now
        )
        #expect(SleepTimerShakeExtendPolicy.listening(isEnabled: true, endDate: extended, isPlaying: true, now: Self.now)
            == .waiting(13 * 60))
    }
}
