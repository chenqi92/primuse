import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mascot launch sequence")
struct MascotLaunchSequenceTests {
    private let timing = MascotLaunchSequence.Timing.primuse

    @Test("A cold launch with the switch on and no deep link plays, whichever icon is chosen")
    func plansColdLaunchOnly() {
        func plan(enabled: Bool = true, reduce: Bool = false, cold: Bool = true,
                  direct: Bool = false, available: Bool = true) -> MascotLaunchSequence.Plan {
            MascotLaunchSequence.plan(isEnabled: enabled, reduceMotion: reduce,
                                      isColdLaunch: cold, isDirectEntry: direct, isAvailable: available)
        }
        // 不看图标：主图标和其他备用图标只要开关开着（默认）也播。
        #expect(plan() == .play(.animated))
        #expect(plan(reduce: true) == .play(.still))
        #expect(plan(enabled: false) == .skip(.disabled))
        #expect(plan(enabled: false, reduce: true) == .skip(.disabled))
        #expect(plan(cold: false) == .skip(.notColdLaunch))
        #expect(plan(direct: true) == .skip(.directEntry))
        #expect(plan(available: false) == .skip(.unavailable))
    }

    @Test("Without the mascot icon the opening still plays while the loading mascot stays off")
    func openingIgnoresTheIconButLoadingDoesNot() throws {
        let suite = "MascotLaunchSequenceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let isEnabled = MascotMotionPreferences.isEnabled(in: defaults)
        for icon in [nil, "AppIcon20", "AppIconGroove"] as [String?] {
            let selected = MascotIconPolicy.isMascotIcon(icon)
            let opening = MascotLaunchSequence.plan(isEnabled: isEnabled, reduceMotion: false,
                                                    isColdLaunch: true, isDirectEntry: false)
            let loading = MascotMotionMode.resolve(isMascotIconSelected: selected, isEnabled: isEnabled,
                                                   reduceMotion: false)
            #expect(opening == .play(.animated), "\(icon ?? "primary")")
            #expect(loading == .off, "\(icon ?? "primary")")
        }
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

    private var extendedTiming: MascotLaunchSequence.Timing {
        var timing = self.timing
        timing.maximumWait = 2.5
        return timing
    }

    @Test("A slow library cannot hold the logo over the home screen")
    func finishesWithoutReadiness() {
        var opening = MascotLaunchSequence(style: .animated, startedAt: 0)
        opening.advance(to: timing.entrance)
        #expect(opening.phase == .exiting(.timedOut))
        opening.advance(to: timing.entrance + timing.exit)
        #expect(opening.isFinished)
    }

    @Test("With a custom hold, exit as soon as the library is ready")
    func waitsForReady() {
        var sequence = MascotLaunchSequence(style: .animated, timing: extendedTiming, startedAt: 0)
        sequence.advance(to: timing.entrance)
        #expect(sequence.phase == .waiting)
        #expect(sequence.nextDeadline == extendedTiming.maximumWait)
        sequence.markReady(at: 1.6)
        #expect(sequence.phase == .exiting(.ready))
        #expect(sequence.exitStartedAt == 1.6)
        #expect(sequence.exitElapsed(at: 1.7)! > 0.099)
    }

    @Test("Never ready: the exit starts at 2.5 seconds anyway")
    func timesOut() {
        var sequence = MascotLaunchSequence(style: .animated, timing: extendedTiming, startedAt: 0)
        sequence.advance(to: 2.49)
        #expect(sequence.phase == .waiting)
        sequence.advance(to: 2.6)
        #expect(sequence.phase == .exiting(.timedOut))
        #expect(sequence.exitStartedAt == 2.5)
        // 计时任务醒晚了也只按逻辑时刻算：一次推进到很后面直接结束。
        var late = MascotLaunchSequence(style: .animated, timing: extendedTiming, startedAt: 0)
        late.advance(to: 10)
        #expect(late.isFinished)
        // 退场开始后再准备好不改变退场。
        sequence.markReady(at: 2.7)
        #expect(sequence.phase == .exiting(.timedOut))
    }

    @Test("A tap exits immediately during the entrance or the idle loop")
    func tapSkips() {
        var entering = MascotLaunchSequence(style: .animated, timing: extendedTiming, startedAt: 0)
        entering.tap(at: 0.2)
        #expect(entering.phase == .exiting(.tapped))
        #expect(entering.exitStartedAt == 0.2)
        entering.advance(to: 0.2 + timing.exit)
        #expect(entering.isFinished)

        var waiting = MascotLaunchSequence(style: .animated, timing: extendedTiming, startedAt: 0)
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
        let ahead = sequence.advanced(to: timing.entrance + 0.1)
        #expect(ahead.phase == .exiting(.timedOut))
        #expect(sequence.phase == .entering)
    }

    @Test("The note forms and fades within the existing launch budget")
    func timingMatchesTheSpec() {
        #expect(timing.entrance == 1.28)
        #expect(timing.maximumWait == timing.entrance)
        #expect(timing.entrance + timing.exit <= 1.53)
    }
}
