import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mascot launch clock")
struct MascotLaunchClockTests {
    @Test("Starts at zero on the first visible frame, however late that frame comes")
    func startsAtFirstActiveFrame() {
        var clock = MascotLaunchClock()
        // 系统还在显示启动图、场景没活跃：钟不走。
        #expect(clock.tick(at: 1000.0, isActive: false) == 0)
        #expect(clock.tick(at: 1000.6, isActive: false) == 0)
        // 第一帧真的出现：从 0 起，不把前面等的 0.6 秒算进去。
        #expect(clock.tick(at: 1000.7, isActive: true) == 0)
        let after = clock.tick(at: 1000.716, isActive: true)
        #expect(abs(after - 0.016) < 1e-9)
    }

    @Test("Ordinary frames add up to wall time")
    func followsSteadyFrames() {
        var clock = MascotLaunchClock()
        clock.tick(at: 0, isActive: true)
        for frame in 1...60 {
            clock.tick(at: Double(frame) / 60, isActive: true)
        }
        #expect(abs(clock.elapsed - 1) < 1e-9)
    }

    @Test("A main-thread stall counts as one capped step, so the sound wave is never skipped")
    func capsStalls() {
        var clock = MascotLaunchClock()
        clock.tick(at: 5, isActive: true)
        // 主线程卡了半秒才画下一帧：只算一帧的封顶时长，声波还在淡入。
        let afterStall = clock.tick(at: 5.5, isActive: true)
        #expect(afterStall == MascotLaunchClock.defaultMaximumStep)
        #expect(afterStall < 0.2)
        // 时间倒退（换了时钟源之类）不往回走。
        #expect(clock.tick(at: 5.4, isActive: true) == afterStall)
    }

    @Test("A long frame preserves the wave and the next frames catch up before the exit")
    func recoversFromLaunchHitch() {
        var clock = MascotLaunchClock()
        clock.tick(at: 0, isActive: true)
        clock.tick(at: 0.345, isActive: true)
        #expect(clock.elapsed == 0.05)
        for frame in 1...40 {
            let before = clock.elapsed
            clock.tick(at: 0.345 + Double(frame) / 60, isActive: true)
            #expect(clock.elapsed - before <= 0.025001)
        }
        #expect(abs(clock.elapsed - (0.345 + 40.0 / 60)) < 1e-9)
    }

    @Test("Pauses while the scene is inactive and resumes without counting the gap")
    func pausesWhileInactive() {
        var clock = MascotLaunchClock()
        clock.tick(at: 0, isActive: true)
        clock.tick(at: 0.03, isActive: true)
        clock.tick(at: 0.2, isActive: false)
        clock.tick(at: 3, isActive: false)
        // 回到活跃的那一帧只是重新对表，下一帧才接着走。
        #expect(abs(clock.tick(at: 3.1, isActive: true) - 0.03) < 1e-9)
        #expect(abs(clock.tick(at: 3.12, isActive: true) - 0.05) < 1e-9)
    }
}
