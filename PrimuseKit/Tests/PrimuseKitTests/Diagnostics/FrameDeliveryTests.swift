import Foundation
import Testing
@testable import PrimuseKit

@Suite("Frame delivery for the frame-rate HUD")
struct FrameDeliveryTests {
    private let frame120 = 1.0 / 120

    @Test("UI updates committed before their deadline miss nothing")
    func onTimeUpdates() {
        var cadence = UIUpdateCadence()
        var missed = 0
        for index in 0..<240 {
            let presentation = 1 + Double(index) * frame120
            missed += cadence.record(
                presentation: presentation,
                deadline: presentation - 2 * frame120,
                committed: presentation - 2.5 * frame120,
                interval: frame120
            )
        }
        #expect(missed == 0)
    }

    @Test("A commit just past its deadline delays that frame by one refresh")
    func lateCommit() {
        var cadence = UIUpdateCadence()
        var missed: [Int] = []
        for index in 0..<10 {
            let presentation = 1 + Double(index) * frame120
            let deadline = presentation - 2 * frame120
            let committed = index == 5 ? deadline + 0.003 : deadline - 0.001
            missed.append(cadence.record(
                presentation: presentation,
                deadline: deadline,
                committed: committed,
                interval: frame120
            ))
        }
        #expect(missed == [0, 0, 0, 0, 0, 1, 0, 0, 0, 0])
    }

    @Test("A constant deadline offset only loses the initial refresh, even on a paced display", arguments: [1, 2])
    func repeatedLateCommits(divisor: Int) {
        let tick = frame120 * Double(divisor)
        var cadence = UIUpdateCadence()
        var ledger = FrameDeliveryLedger()
        var misses = [Int]()
        for index in 0...150 {
            let presentation = 1 + Double(index) * tick
            let deadline = presentation - tick
            let missed = cadence.record(
                presentation: presentation, deadline: deadline,
                committed: deadline + (index < 5 ? -0.001 : 0.002), interval: frame120
            )
            misses.append(missed)
            if let shown = cadence.lastShown {
                ledger.record(.init(time: shown, missed: missed, interval: cadence.effectiveInterval ?? tick, cause: .mainThread))
            }
        }
        #expect(misses[5] == 1)
        #expect(misses.dropFirst(6).reduce(0, +) == 0)
        let summary = ledger.summary(over: 1, now: cadence.lastShown ?? 0)
        #expect(abs(summary.framesPerSecond - 1 / tick) < 0.5)
        #expect(summary.mainThreadMissed == 0)
    }

    @Test("A main thread busy across several refreshes counts the empty refreshes once")
    func longStall() {
        var cadence = UIUpdateCadence()
        var total = 0
        var presentation = 1.0
        for _ in 0..<5 {
            total += cadence.record(
                presentation: presentation,
                deadline: presentation - 2 * frame120,
                committed: presentation - 2.5 * frame120,
                interval: frame120
            )
            presentation += frame120
        }
        let deadline = presentation - 2 * frame120
        total += cadence.record(
            presentation: presentation,
            deadline: deadline,
            committed: deadline + 0.030,
            interval: frame120
        )
        presentation += 4 * frame120
        for _ in 0..<5 {
            total += cadence.record(
                presentation: presentation,
                deadline: presentation - 2 * frame120,
                committed: presentation - 2.5 * frame120,
                interval: frame120
            )
            presentation += frame120
        }
        #expect(total == 4)
    }

    @Test("Skipped updates count the refreshes between them")
    func skippedUpdates() {
        var cadence = UIUpdateCadence()
        _ = cadence.record(presentation: 1, deadline: 0.99, committed: 0.98, interval: frame120)
        let missed = cadence.record(
            presentation: 1 + 6 * frame120,
            deadline: 1 + 5 * frame120,
            committed: 1 + 4 * frame120,
            interval: frame120
        )
        #expect(missed == 5)
    }

    @Test("Passive wake excludes idle gaps, retaining the new commit deadline", arguments: [14, 16, 23, 25])
    func passiveWake(ticks: Int) {
        let wake = 1 + Double(ticks) * frame120
        for lateness in [-0.001, 0.012] {
            var cadence = UIUpdateCadence()
            _ = cadence.record(presentation: 1, deadline: 0.99, committed: 0.98, interval: frame120)
            let missed = cadence.recordUpdate(
                presentation: wake, deadline: wake - 0.01, committed: wake - 0.01 + lateness, interval: frame120,
                runLoopWait: wake - 1 - 0.004, continuouslyDriven: false
            )
            #expect(missed == (lateness > 0 ? 2 : 0))
        }
    }

    @Test("Busy main thread and actively driven scroll still report the whole gap", arguments: [false, true])
    func activeStall(scrolling: Bool) {
        var cadence = UIUpdateCadence()
        _ = cadence.record(presentation: 1, deadline: 0.99, committed: 0.98, interval: frame120)
        let missed = cadence.recordUpdate(
            presentation: 1 + 23 * frame120, deadline: 1.18, committed: 1.17, interval: frame120,
            runLoopWait: scrolling ? 0.19 : 0.01, continuouslyDriven: scrolling
        )
        #expect(missed == 22)
    }

    @Test("Gaps longer than a few seconds and invalid times are not hitches")
    func ignoredUpdates() {
        var cadence = UIUpdateCadence()
        _ = cadence.record(presentation: 1, deadline: 0.99, committed: 0.98, interval: frame120)
        #expect(cadence.record(presentation: 20, deadline: 19.99, committed: 19.98, interval: frame120) == 0)
        #expect(cadence.record(presentation: 0, deadline: 0, committed: 21, interval: frame120) == 0)
        #expect(cadence.record(presentation: 21, deadline: 20.99, committed: 20.98, interval: 0) == 0)
        cadence.reset()
        #expect(cadence.record(presentation: 30, deadline: 29.99, committed: 29.98, interval: frame120) == 0)
    }

    @Test("Probe frames shown one refresh apart miss nothing")
    func steadyGlass() {
        var cadence = OnGlassCadence()
        var missed = 0
        for index in 0..<120 {
            missed += cadence.record(presented: 1 + Double(index + 3) * frame120, interval: frame120, ownSkips: 0)
        }
        #expect(missed == 0)
        #expect(cadence.reportedFrames == 120)
    }

    @Test("A compositor stall counts every refresh without a new frame")
    func compositorStall() {
        var cadence = OnGlassCadence()
        var missed: [Int] = []
        missed.append(cadence.record(presented: 1, interval: 1, ownSkips: 0))
        missed.append(cadence.record(presented: 0, interval: 1, ownSkips: 0))
        missed.append(cadence.record(presented: 0, interval: 1, ownSkips: 0))
        missed.append(cadence.record(presented: 5, interval: 1, ownSkips: 0))
        missed.append(cadence.record(presented: 6, interval: 1, ownSkips: 0))
        #expect(missed == [0, 0, 0, 3, 0])
        #expect(cadence.unreportedFrames == 2)
    }

    @Test("Refreshes the probe's own thread skipped are not blamed on the compositor")
    func probeOwnGaps() {
        var cadence = OnGlassCadence()
        #expect(cadence.record(presented: 1, interval: 1, ownSkips: 0) == 0)
        #expect(cadence.record(presented: 4, interval: 1, ownSkips: 2) == 0)
        #expect(cadence.record(presented: 0, interval: 1, ownSkips: 1) == 0)
        #expect(cadence.record(presented: 7, interval: 1, ownSkips: 1) == 0)
        #expect(cadence.record(presented: 10, interval: 1, ownSkips: 0) == 2)
        cadence.reset()
        #expect(cadence.record(presented: 30, interval: 1, ownSkips: 0) == 0)
    }

    @Test("Missed refreshes lower the frame rate and are split by cause")
    func splitByCause() {
        var ledger = FrameDeliveryLedger(span: 10)
        var time = 0.0
        for index in 0..<120 {
            time += frame120
            ledger.record(.init(time: time, missed: index == 30 ? 3 : 0, interval: frame120, cause: .mainThread))
            if index == 90 { ledger.record(.init(time: time, missed: 2, interval: frame120, cause: .render)) }
        }
        let summary = ledger.summary(over: 1, now: time)
        #expect(summary.mainThreadMissed == 3)
        #expect(summary.renderMissed == 2)
        #expect(summary.hitches == 2)
        #expect(abs(summary.framesPerSecond - 115) < 0.5)
        #expect(abs(summary.worstFrame - 4 * frame120) < 1e-9)
        #expect(abs(summary.hitchMillisecondsPerSecond - 5 * frame120 * 1000) < 0.01)
    }

    @Test("A shared stall loses fifty refreshes only once even if probe reports arrive first",
          arguments: [true, false])
    func sharedStall(probeFirst: Bool) {
        var ledger = FrameDeliveryLedger()
        ledger.reset(at: 0)
        for cause in (probeFirst ? [FrameDeliveryLedger.Cause.render, .mainThread] : [.mainThread, .render]) {
            ledger.record(.init(time: 0.75, missed: 50, interval: frame120, cause: cause))
        }
        let summary = ledger.summary(over: 1, now: 1)
        #expect(summary.mainThreadMissed == 50)
        #expect(summary.renderMissed == 50)
        #expect(summary.missedRefreshes == 50)
        #expect(summary.hitches == 1)
        #expect(abs(summary.framesPerSecond - 70) < 0.001)
        #expect(abs(summary.hitchMillisecondsPerSecond - 50 * frame120 * 1000) < 0.001)
        #expect(abs(summary.worstFrame - 51 * frame120) < 1e-9)
    }

    @Test("Late probe batches can partly overlap, sit inside or be separate from main stalls")
    func partialOverlap() {
        var ledger = FrameDeliveryLedger()
        ledger.reset(at: 0)
        ledger.record(.init(time: 0.6, missed: 24, interval: frame120, cause: .mainThread))
        ledger.record(.init(time: 0.9, missed: 12, interval: frame120, cause: .render))
        ledger.record(.init(time: 0.55, missed: 3, interval: frame120, cause: .render))
        ledger.record(.init(time: 0.5, missed: 12, interval: frame120 * 2, cause: .render))
        let summary = ledger.summary(over: 1, now: 1)
        #expect(summary.hitches == 2)
        #expect(summary.missedRefreshes == 48)
        #expect(abs(summary.framesPerSecond - 72) < 0.001)
        #expect(abs(summary.hitchMillisecondsPerSecond - 400) < 0.001)
    }

    @Test("Sliding windows charge only the time still inside them without truncating the worst frame")
    func windowEdges() {
        var ledger = FrameDeliveryLedger()
        ledger.reset(at: 0)
        ledger.record(.init(time: 1.1, missed: 48, interval: frame120, cause: .mainThread))
        ledger.record(.init(time: 1.1, missed: 12, interval: frame120, cause: .render))
        ledger.record(.init(time: 2.01, missed: 3, interval: frame120, cause: .mainThread))
        let summary = ledger.summary(over: 1, now: 2)
        #expect(summary.missedRefreshes == 12)
        #expect(abs(summary.framesPerSecond - 108) < 0.001)
        #expect(abs(summary.worstFrame - 49 * frame120) < 1e-9)
        #expect(ledger.recent(over: 1, now: 2).count == 2)
        ledger.reset(at: 3)
        ledger.record(.init(time: 3.1, missed: 48, interval: frame120, cause: .render))
        #expect(abs(ledger.summary(over: 1, now: 3.2).framesPerSecond - 60) < 0.001)
    }

    @Test("Estimated presentation aligns a late commit with a probe stall, including sub-frame jitter")
    func lateCommitMatchesProbe() throws {
        var cadence = UIUpdateCadence()
        _ = cadence.record(presentation: 1, deadline: 0.98, committed: 0.97, interval: frame120)
        let missed = cadence.record(presentation: 1 + frame120, deadline: 0.99, committed: 1.02, interval: frame120)
        let shown = try #require(cadence.lastShown)
        var ledger = FrameDeliveryLedger()
        ledger.reset(at: 0.5)
        ledger.record(.init(time: shown, missed: missed, interval: frame120, cause: .mainThread))
        ledger.record(.init(time: 1 + 5 * frame120 + 0.0002, missed: 4, interval: frame120, cause: .render))
        #expect(ledger.summary(over: 1, now: 1.5).missedRefreshes == 4)
        cadence.reset()
        #expect(cadence.lastShown == nil)
    }

    @Test("Out-of-order probe callbacks do not rewind the previous presentation")
    func lateProbeCallback() {
        var cadence = OnGlassCadence()
        _ = cadence.record(presented: 1, interval: frame120, ownSkips: 0)
        _ = cadence.record(presented: 1 - 3 * frame120, interval: frame120, ownSkips: 0)
        #expect(cadence.record(presented: 1 + frame120, interval: frame120, ownSkips: 0) == 0)
    }

    @Test("Activity gate sleeps after quiet periods, ignores HUD self-commits and 1Hz ticks, and wakes on real bursts or scroll")
    func activityGateSleepsWhenIdleAndIgnoresOwnPublish() {
        var gate = FrameRateActivityGate(
            idleTimeout: 0.45,
            ownCommitWindow: 0.10,
            burstWindow: 0.25,
            burstCommitsRequired: 3
        )
        #expect(gate.isIdlePaused)

        // Explicit interaction (scroll tracking / tab switch) wakes immediately.
        gate.wake(at: 10.0)
        #expect(!gate.isIdlePaused)
        let earlyCheck = gate.shouldEnterIdle(at: 10.3)
        #expect(!earlyCheck)

        // External UI activity extends the active window.
        let activeCommit = gate.recordCommit(at: 10.35)
        #expect(!activeCommit.isOwnCommit)
        #expect(!activeCommit.shouldWakeSampling)
        let extendedCheck = gate.shouldEnterIdle(at: 10.70)
        #expect(!extendedCheck)

        // Active HUD publish does not extend activeUntil on its own 1-2 commits.
        gate.markOwnPublish(at: 10.75)
        let activeOwn1 = gate.recordCommit(at: 10.76)
        #expect(activeOwn1.isOwnCommit)
        #expect(abs(gate.activeUntil - 10.80) < 1e-9)

        // Quiet period past idleTimeout enters idle pause once.
        let idleNow = gate.shouldEnterIdle(at: 10.81)
        #expect(idleNow)
        #expect(gate.isIdlePaused)
        let repeatedIdle = gate.shouldEnterIdle(at: 10.90)
        #expect(!repeatedIdle)

        // HUD's own snapshot update (layout + canvas commits) must not self-wake 120Hz sampling.
        gate.markOwnPublish(at: 11.00)
        let selfCommit1 = gate.recordCommit(at: 11.02)
        #expect(selfCommit1.isOwnCommit)
        #expect(!selfCommit1.shouldWakeSampling)
        let selfCommit2 = gate.recordCommit(at: 11.05)
        #expect(selfCommit2.isOwnCommit)
        #expect(!selfCommit2.shouldWakeSampling)
        let selfCommit3 = gate.recordCommit(at: 11.08)
        #expect(selfCommit3.isOwnCommit)
        #expect(!selfCommit3.shouldWakeSampling)
        #expect(gate.isIdlePaused)

        // Isolated 1Hz playback progress ticks must not wake 120Hz Metal sampling.
        let tick1 = gate.recordCommit(at: 12.00)
        #expect(!tick1.isOwnCommit)
        #expect(!tick1.shouldWakeSampling)
        #expect(gate.isIdlePaused)
        let tick2 = gate.recordCommit(at: 13.00)
        #expect(!tick2.shouldWakeSampling)
        #expect(gate.isIdlePaused)

        // A real animation burst (3 frames within 0.25s) immediately wakes sampling.
        _ = gate.recordCommit(at: 14.00)
        _ = gate.recordCommit(at: 14.01)
        let burstWake = gate.recordCommit(at: 14.02)
        #expect(!burstWake.isOwnCommit)
        #expect(burstWake.shouldWakeSampling)
        #expect(!gate.isIdlePaused)

        // Forced active (scroll tracking) wakes immediately on frame 1 from idle.
        gate.resetToIdle()
        #expect(gate.isIdlePaused)
        let scrollWake = gate.recordCommit(at: 15.00, forcedActive: true)
        #expect(scrollWake.shouldWakeSampling)
        #expect(!gate.isIdlePaused)
    }

    @Test("Steady 60Hz and 30Hz on-time updates on a 120Hz display report zero missed refreshes")
    func steadyProMotionDivisorsMissNothing() {
        for divisor in [2, 4] {
            var cadence = UIUpdateCadence()
            var ledger = FrameDeliveryLedger(span: 10)
            let step = Double(divisor) * frame120
            let totalFrames = 10 * (120 / divisor)
            for index in 0..<totalFrames {
                let presentation = 1.0 + Double(index) * step
                let deadline = presentation - frame120
                let committed = deadline - 0.002
                let missed = cadence.record(
                    presentation: presentation,
                    deadline: deadline,
                    committed: committed,
                    interval: frame120
                )
                #expect(missed == 0)
                if let shown = cadence.lastShown {
                    ledger.record(.init(
                        time: shown,
                        missed: missed,
                        interval: cadence.effectiveInterval ?? frame120,
                        cause: .mainThread
                    ))
                }
            }
            let summary = ledger.summary(over: 10, now: 1.0 + Double(totalFrames - 1) * step)
            #expect(summary.mainThreadMissed == 0)
            #expect(summary.refreshRate == 120 / divisor)
            #expect(abs(summary.framesPerSecond - Double(120 / divisor)) < 0.5)
        }
    }

    @Test("Late 120Hz commits dropping to 60fps still count every missed refresh")
    func lateCommitsAtHalfRateAreCountedAsHitches() {
        var cadence = UIUpdateCadence()
        var totalMissed = 0
        for index in 0..<120 {
            let presentation = 1.0 + Double(index * 2) * frame120
            let deadline = presentation - frame120
            // Every update misses its completion deadline by 3ms.
            let committed = deadline + 0.003
            totalMissed += cadence.record(
                presentation: presentation,
                deadline: deadline,
                committed: committed,
                interval: frame120
            )
        }
        #expect(totalMissed >= 120)
    }

    @Test("A single dropped refresh right after wake is recovered when 120Hz resumes, and probe release adapts cleanly")
    func wakeDropRecoveryAndProbeRelease() {
        var cadence = UIUpdateCadence()
        // Frame 0 -> Frame 1 drops one 120Hz refresh (2 * frame120), then Frame 2 resumes 120Hz (1 * frame120).
        #expect(cadence.record(presentation: 1.0, deadline: 0.99, committed: 0.985, interval: frame120) == 0)
        let firstGap = cadence.record(
            presentation: 1.0 + 2 * frame120,
            deadline: 0.99 + 2 * frame120,
            committed: 0.985 + 2 * frame120,
            interval: frame120
        )
        let secondGap = cadence.record(
            presentation: 1.0 + 3 * frame120,
            deadline: 0.99 + 3 * frame120,
            committed: 0.985 + 3 * frame120,
            interval: frame120
        )
        #expect(firstGap + secondGap == 1)
        #expect(abs((cadence.effectiveInterval ?? 0) - frame120) < 1e-9)

        // When the 120Hz Metal probe lease ends, transitioning immediately to on-time 60Hz reports 0 missed frames.
        cadence.releaseExternalRateDriver()
        let base = 1.0 + 3 * frame120
        for step in 1...10 {
            let presentation = base + Double(step * 2) * frame120
            let missed = cadence.record(
                presentation: presentation,
                deadline: presentation - frame120,
                committed: presentation - 1.5 * frame120,
                interval: frame120
            )
            #expect(missed == 0)
        }
        #expect(abs((cadence.effectiveInterval ?? 0) - 2 * frame120) < 1e-9)
    }

    @Test("Repeated 120Hz scroll to on-time 60Hz sweep transitions report zero missed refreshes while single mid-stream 120Hz drops still count")
    func repeatedProMotionScrollToSweepCyclesAndMidStreamSingleDrop() {
        var cadence = UIUpdateCadence()
        var ledger = FrameDeliveryLedger(span: 10)
        var t = 1.0

        // Simulate 4 lyric line cycles: 0.54s at 120Hz scroll followed by 1.2s at on-time 60Hz word sweep.
        for _ in 0..<4 {
            for _ in 0..<65 {
                t += frame120
                let missed = cadence.record(
                    presentation: t,
                    deadline: t - frame120,
                    committed: t - 1.4 * frame120,
                    interval: frame120
                )
                #expect(missed == 0)
                ledger.record(.init(time: t, missed: missed, interval: cadence.effectiveInterval ?? frame120, cause: .mainThread))
            }
            for _ in 0..<72 {
                t += 2 * frame120
                let missed = cadence.record(
                    presentation: t,
                    deadline: t - frame120,
                    committed: t - 1.4 * frame120,
                    interval: frame120
                )
                #expect(missed == 0)
                ledger.record(.init(time: t, missed: missed, interval: cadence.effectiveInterval ?? frame120, cause: .mainThread))
            }
        }
        let summary = ledger.summary(over: 10, now: t)
        #expect(summary.mainThreadMissed == 0)
        #expect(summary.hitches == 0)

        // Now run steady 120Hz, drop a single 120Hz refresh (2 * frame120), and resume 120Hz immediately.
        for _ in 0..<10 {
            t += frame120
            #expect(cadence.record(presentation: t, deadline: t - frame120, committed: t - 1.4 * frame120, interval: frame120) == 0)
        }
        t += 2 * frame120
        let tentative = cadence.record(presentation: t, deadline: t - frame120, committed: t - 1.4 * frame120, interval: frame120)
        t += frame120
        let recovered = cadence.record(presentation: t, deadline: t - frame120, committed: t - 1.4 * frame120, interval: frame120)
        #expect(tentative + recovered == 1)
        #expect(abs((cadence.effectiveInterval ?? 0) - frame120) < 1e-9)
    }
}
