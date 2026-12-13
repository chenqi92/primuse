import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mascot launch sequence")
struct MascotLaunchSequenceTests {
    private let timing = MascotLaunchSequence.Timing.primuse

    @Test("Only a cold launch with the mascot icon, the switch on and no deep link plays")
    func plansColdLaunchOnly() {
        func plan(icon: Bool = true, enabled: Bool = true, reduce: Bool = false, cold: Bool = true,
                  direct: Bool = false, available: Bool = true) -> MascotLaunchSequence.Plan {
            MascotLaunchSequence.plan(isMascotIconSelected: icon, isEnabled: enabled, reduceMotion: reduce,
                                      isColdLaunch: cold, isDirectEntry: direct, isAvailable: available)
        }
        #expect(plan() == .play(.animated))
        #expect(plan(reduce: true) == .play(.still))
        // 默认不生效：没选萌宠图标时开关开着也不播。
        #expect(plan(icon: false) == .skip(.mascotIconNotSelected))
        #expect(plan(icon: false, reduce: true) == .skip(.mascotIconNotSelected))
        #expect(plan(enabled: false) == .skip(.disabled))
        #expect(plan(cold: false) == .skip(.notColdLaunch))
        #expect(plan(direct: true) == .skip(.directEntry))
        #expect(plan(available: false) == .skip(.unavailable))
    }

    @Test("Ready before the entrance ends: the exit starts right when the entrance ends")
    func readyDuringEntrance() {
        var sequence = MascotLaunchSequence(style: .animated, startedAt: 100)
        sequence.markReady(at: 100.2)
        #expect(sequence.phase == .entering)
        #expect(sequence.nextDeadline == 100 + timing.entrance)
        sequence.advance(to: 100 + timing.entrance)
        #expect(sequence.phase == .exiting(.ready))
        #expect(sequence.exitStartedAt == 100 + timing.entrance)
        sequence.advance(to: 100 + timing.entrance + timing.exit)
        #expect(sequence.isFinished)
        #expect(sequence.nextDeadline == nil)
    }

    @Test("Not ready after the entrance: idle until ready, then exit at once")
    func waitsForReady() {
        var sequence = MascotLaunchSequence(style: .animated, startedAt: 0)
        sequence.advance(to: timing.entrance)
        #expect(sequence.phase == .waiting)
        #expect(sequence.nextDeadline == timing.maximumWait)
        sequence.markReady(at: 1.6)
        #expect(sequence.phase == .exiting(.ready))
        #expect(sequence.exitStartedAt == 1.6)
        #expect(sequence.exitElapsed(at: 1.7)! > 0.099)
    }

    @Test("Never ready: the exit starts at 2.5 seconds anyway")
    func timesOut() {
        var sequence = MascotLaunchSequence(style: .animated, startedAt: 0)
        sequence.advance(to: 2.49)
        #expect(sequence.phase == .waiting)
        sequence.advance(to: 2.6)
        #expect(sequence.phase == .exiting(.timedOut))
        #expect(sequence.exitStartedAt == 2.5)
        // 计时任务醒晚了也只按逻辑时刻算：一次推进到很后面直接结束。
        var late = MascotLaunchSequence(style: .animated, startedAt: 0)
        late.advance(to: 10)
        #expect(late.isFinished)
        // 退场开始后再准备好不改变退场。
        sequence.markReady(at: 2.7)
        #expect(sequence.phase == .exiting(.timedOut))
    }

    @Test("A tap exits immediately during the entrance or the idle loop")
    func tapSkips() {
        var entering = MascotLaunchSequence(style: .animated, startedAt: 0)
        entering.tap(at: 0.2)
        #expect(entering.phase == .exiting(.tapped))
        #expect(entering.exitStartedAt == 0.2)
        entering.advance(to: 0.2 + timing.exit)
        #expect(entering.isFinished)

        var waiting = MascotLaunchSequence(style: .animated, startedAt: 0)
        waiting.advance(to: timing.entrance)
        waiting.tap(at: 1.3)
        #expect(waiting.phase == .exiting(.tapped))
        let exitStart = waiting.exitStartedAt
        waiting.tap(at: 1.4)
        #expect(waiting.exitStartedAt == exitStart)
    }

    @Test("A deep link that arrives while playing ends it without the exit")
    func interruptEndsAtOnce() {
        var sequence = MascotLaunchSequence(style: .animated, startedAt: 0)
        sequence.advance(to: 0.5)
        sequence.interrupt()
        #expect(sequence.isFinished)
        sequence.markReady(at: 0.6)
        sequence.tap(at: 0.7)
        #expect(sequence.isFinished)
    }

    @Test("Reduce Motion: the static mark stays 0.3 seconds, then fades without waiting for ready")
    func stillStyle() {
        var sequence = MascotLaunchSequence(style: .still, startedAt: 0)
        #expect(sequence.nextDeadline == timing.stillHold)
        sequence.advance(to: 0.29)
        #expect(sequence.phase == .entering)
        sequence.advance(to: 0.31)
        #expect(sequence.phase == .exiting(.held))
        #expect(sequence.exitDuration == timing.stillFade)
        sequence.advance(to: timing.stillHold + timing.stillFade)
        #expect(sequence.isFinished)

        var tapped = MascotLaunchSequence(style: .still, startedAt: 0)
        tapped.tap(at: 0.1)
        #expect(tapped.phase == .exiting(.tapped))
    }

    @Test("A frame can be drawn ahead of the timer without changing the stored state")
    func advancedCopy() {
        let sequence = MascotLaunchSequence(style: .animated, startedAt: 0)
        let ahead = sequence.advanced(to: 2.6)
        #expect(ahead.phase == .exiting(.timedOut))
        #expect(sequence.phase == .entering)
    }

    @Test("The note forms and fades within the existing launch budget")
    func timingMatchesTheSpec() {
        #expect(timing.entrance == 1.28)
        #expect(timing.maximumWait == 2.5)
        #expect(timing.entrance + timing.exit <= 1.53)
    }
}
