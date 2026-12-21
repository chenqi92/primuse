import Foundation
import Testing
@testable import PrimuseKit

@Suite("Music Haptics hop scheduler")
struct MusicHapticsHopSchedulerTests {
    private let sampleRate = 48_000.0
    /// What an iPhone tap delivers at 48 kHz whatever the request: 100 ms per batch.
    private let batchFrames: Int64 = 4_800
    private let hop = 0.01
    private let tolerance = 1e-9

    private struct Hop {
        let end: Int64
        let render: TimeInterval
        let haptic: TimeInterval?
        let delta: TimeInterval
        let plannedAt: TimeInterval
    }

    private func makeScheduler() -> MusicHapticsHopScheduler {
        MusicHapticsHopScheduler(sampleRate: sampleRate, ringCapacityFrames: 1 << 16, windowFrames: 2_048)
    }

    /// Plans what has been written so far the way the analysis worker does: the newest frame was
    /// rendered `written / sampleRate` after `start`, and the batch is planned when it arrives.
    private func planBatch(
        _ scheduler: inout MusicHapticsHopScheduler,
        written: Int64,
        start: TimeInterval,
        delivery: TimeInterval = 0.002,
        outputDelay: TimeInterval = 0.02
    ) -> (plan: MusicHapticsHopScheduler.Plan?, now: TimeInterval) {
        let endHost = start + Double(written) / sampleRate
        let now = endHost + delivery
        let planned = scheduler.plan(
            written: written,
            endHostSeconds: endHost,
            arrivalHostSeconds: now,
            nowHostSeconds: now,
            outputDelay: outputDelay
        )
        return (planned, now)
    }

    private func hops(of plan: MusicHapticsHopScheduler.Plan, plannedAt now: TimeInterval) -> [Hop] {
        (0..<plan.hopCount).map { index in
            Hop(
                end: plan.hopEnd(at: index),
                render: plan.renderHostSeconds(at: index),
                haptic: plan.hapticHostSeconds(at: index),
                delta: plan.deltaSeconds(at: index),
                plannedAt: now
            )
        }
    }

    @Test("4800-frame batches every 100 ms at 48 kHz: every hop analyzed, haptics 10 ms apart and never in the past")
    func steadyTapBatchesAnalyzeEveryHop() throws {
        var scheduler = makeScheduler()
        let timing = scheduler.timing
        var written: Int64 = 0
        var analyzed: [Hop] = []
        for _ in 0..<30 {
            written += batchFrames
            let step = planBatch(&scheduler, written: written, start: 1_000)
            let plan = try #require(step.plan)
            #expect(plan.hopCount == 10)
            #expect(plan.droppedHopCount == 0)
            #expect(plan.lateHopCount == 0)
            // The oldest hop of a batch was rendered 90 ms before the batch ended, plus delivery.
            #expect(abs(plan.lag - 0.092) < tolerance)
            #expect(abs(plan.offset - (0.092 + timing.actuationLead + timing.schedulingMargin)) < tolerance)
            analyzed += hops(of: plan, plannedAt: step.now)
        }

        #expect(analyzed.map(\.end) == (1...300).map { Int64($0) * 480 })
        for entry in analyzed {
            let haptic = try #require(entry.haptic)
            #expect(haptic >= entry.plannedAt + timing.schedulingMargin - tolerance)
            #expect(haptic - entry.plannedAt <= timing.maximumOffset)
            #expect(abs(entry.delta - hop) < tolerance)
        }
        let haptics = analyzed.compactMap(\.haptic)
        for (earlier, later) in zip(haptics, haptics.dropFirst()) {
            #expect(abs((later - earlier) - hop) < tolerance)
        }
    }

    @Test("A slow output sets the offset, so haptics land with the sound")
    func outputDelayAlignsHapticsWithTheEar() throws {
        var scheduler = makeScheduler()
        let lead = scheduler.timing.actuationLead
        var written: Int64 = 0
        for _ in 0..<10 {
            written += batchFrames
            let step = planBatch(&scheduler, written: written, start: 2_000, outputDelay: 0.25)
            let plan = try #require(step.plan)
            #expect(plan.lateHopCount == 0)
            for entry in hops(of: plan, plannedAt: step.now) {
                let haptic = try #require(entry.haptic)
                #expect(abs(haptic - (entry.render + 0.25 - lead)) < tolerance)
                #expect(haptic > step.now)
            }
        }
    }

    @Test("A genuine stall drops the oldest backlog and keeps the newest hops")
    func stallKeepsTheNewestHops() throws {
        var scheduler = makeScheduler()
        let margin = scheduler.timing.schedulingMargin
        var written: Int64 = 0
        for _ in 0..<2 {
            written += batchFrames
            _ = planBatch(&scheduler, written: written, start: 500)
        }
        let analyzedEnd = written

        // The worker misses 0.7 s of batches.
        written += batchFrames * 7
        let stalled = planBatch(&scheduler, written: written, start: 500)
        let plan = try #require(stalled.plan)
        #expect(plan.droppedHopCount == 60)
        #expect(plan.hopCount == 10)
        #expect(plan.lateHopCount == 0)
        #expect(plan.firstHopEnd == analyzedEnd + 61 * 480)
        #expect(plan.hopEnd(at: plan.hopCount - 1) == written)
        #expect(abs(plan.firstHopDelta - 0.61) < tolerance)
        let kept = hops(of: plan, plannedAt: stalled.now)
        for entry in kept {
            let haptic = try #require(entry.haptic)
            #expect(haptic >= stalled.now + margin - tolerance)
        }

        // The next batch picks up right after the kept hops.
        written += batchFrames
        let nextStep = planBatch(&scheduler, written: written, start: 500)
        let next = try #require(nextStep.plan)
        #expect(next.droppedHopCount == 0)
        #expect(next.hopCount == 10)
        #expect(next.firstHopEnd == written - batchFrames + 480)
        #expect(abs(next.firstHopDelta - hop) < tolerance)
        let lastKept = try #require(kept.last?.haptic)
        let firstNext = try #require(next.hapticHostSeconds(at: 0))
        #expect(abs((firstNext - lastKept) - hop) < tolerance)
    }

    @Test("A backlog short of a stall is analyzed in full; only hops too late to feel skip their haptics")
    func shortBacklogIsAnalyzedInFull() throws {
        var scheduler = makeScheduler()
        let timing = scheduler.timing
        var written: Int64 = 0
        for _ in 0..<3 {
            written += batchFrames
            _ = planBatch(&scheduler, written: written, start: 200)
        }
        written += batchFrames
        let beforeStep = planBatch(&scheduler, written: written, start: 200)
        let before = try #require(beforeStep.plan)

        // The worker falls 0.3 s behind: four batches (0.4 s) wait, under the 0.5 s stall limit.
        written += batchFrames * 4
        let step = planBatch(&scheduler, written: written, start: 200)
        let behind = try #require(step.plan)
        #expect(behind.droppedHopCount == 0)
        #expect(behind.hopCount == 40)
        #expect(behind.offset <= before.offset + timing.maximumRaise + tolerance)
        #expect(behind.lateHopCount > 0)
        #expect(behind.lateHopCount < behind.hopCount)
        let entries = hops(of: behind, plannedAt: step.now)
        for (index, entry) in entries.enumerated() {
            if index < behind.lateHopCount {
                #expect(entry.haptic == nil)
            } else {
                let haptic = try #require(entry.haptic)
                #expect(haptic >= step.now + timing.schedulingMargin - tolerance)
            }
        }
    }

    @Test("Short tap buffers carry the leftover frames into the next hop")
    func shortBuffersKeepEveryFrame() throws {
        var scheduler = makeScheduler()
        let margin = scheduler.timing.schedulingMargin
        var written: Int64 = 0
        var analyzed: [Hop] = []
        for _ in 0..<200 {
            written += 512
            let step = planBatch(&scheduler, written: written, start: 300, delivery: 0.001)
            guard let plan = step.plan else { continue }
            #expect(plan.droppedHopCount == 0)
            #expect(plan.lateHopCount == 0)
            analyzed += hops(of: plan, plannedAt: step.now)
        }
        #expect(analyzed.count == Int(written / 480))
        #expect(analyzed.map(\.end) == (0..<analyzed.count).map { Int64($0 + 1) * 480 })
        let haptics = analyzed.compactMap(\.haptic)
        #expect(haptics.count == analyzed.count)
        for entry in analyzed {
            let haptic = try #require(entry.haptic)
            #expect(haptic >= entry.plannedAt + margin - tolerance)
        }
        for (earlier, later) in zip(haptics, haptics.dropFirst()) {
            #expect(later > earlier)
        }
    }

    @Test("Uneven delivery raises the offset at once and eases it back without reordering haptics")
    func jitterKeepsHapticsInOrder() throws {
        var scheduler = makeScheduler()
        let margin = scheduler.timing.schedulingMargin
        var seed: UInt64 = 42
        var written: Int64 = 0
        var haptics: [TimeInterval] = []
        for _ in 0..<100 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let delivery = 0.001 + 0.008 * Double(seed >> 11) / Double(UInt64(1) << 53)
            written += batchFrames
            let step = planBatch(&scheduler, written: written, start: 700, delivery: delivery)
            let plan = try #require(step.plan)
            #expect(plan.hopCount == 10)
            #expect(plan.lateHopCount == 0)
            for entry in hops(of: plan, plannedAt: step.now) {
                let haptic = try #require(entry.haptic)
                #expect(haptic >= step.now + margin - tolerance)
                haptics.append(haptic)
            }
        }
        for (earlier, later) in zip(haptics, haptics.dropFirst()) {
            #expect(later - earlier >= hop / 2 - tolerance)
        }
    }

    @Test("A restarted ring and reset() start over from its first frame with a fresh offset")
    func restartAndResetStartOver() throws {
        var scheduler = makeScheduler()
        var written: Int64 = 0
        for _ in 0..<5 {
            written += batchFrames
            _ = planBatch(&scheduler, written: written, start: 100, outputDelay: 0.25)
        }

        // The ring restarted under the worker (a seek) without a reset reaching it first.
        let restartedStep = planBatch(&scheduler, written: batchFrames, start: 100.6, outputDelay: 0.25)
        let restarted = try #require(restartedStep.plan)
        #expect(restarted.firstHopEnd == 480)
        #expect(restarted.hopCount == 10)
        #expect(abs(restarted.firstHopDelta - hop) < tolerance)

        // A route change from Bluetooth to the speaker resets: the offset drops at once.
        scheduler.reset()
        let speakerStep = planBatch(&scheduler, written: batchFrames, start: 101)
        let speaker = try #require(speakerStep.plan)
        #expect(abs(speaker.offset - (0.092 + 0.009 + 0.012)) < tolerance)
    }

    @Test("Render timestamps off the host clock fall back to the batch's arrival")
    func renderClockSkewFallsBackToArrival() throws {
        var scheduler = makeScheduler()
        let now: TimeInterval = 1_000.002
        let planned = scheduler.plan(
            written: batchFrames,
            endHostSeconds: 5,
            arrivalHostSeconds: now,
            nowHostSeconds: now,
            outputDelay: 0.02
        )
        let plan = try #require(planned)
        #expect(plan.lateHopCount == 0)
        #expect(abs(plan.lag - 0.09) < tolerance)
        let first = try #require(plan.hapticHostSeconds(at: 0))
        #expect(first > now)
    }

    @Test("The sample ring holds a second of audio at any rate")
    func ringCapacityFollowsTheSampleRate() {
        #expect(MusicHapticsHopScheduler.ringCapacityExponent(forSampleRate: 44_100) == 16)
        #expect(MusicHapticsHopScheduler.ringCapacityExponent(forSampleRate: 48_000) == 16)
        #expect(MusicHapticsHopScheduler.ringCapacityExponent(forSampleRate: 96_000) == 17)
        #expect(MusicHapticsHopScheduler.ringCapacityExponent(forSampleRate: 192_000) == 18)
        for rate in [44_100.0, 48_000, 96_000, 192_000] {
            let exponent = MusicHapticsHopScheduler.ringCapacityExponent(forSampleRate: rate)
            let window = MusicHapticsAnalyzer.preferredFFTSize(forSampleRate: rate)
            let scheduler = MusicHapticsHopScheduler(sampleRate: rate, ringCapacityFrames: 1 << exponent, windowFrames: window)
            #expect(abs(Double(scheduler.maximumBacklogFrames) / rate - 0.5) < 0.001)
            #expect(scheduler.resumeHopCount == 10)
        }
    }

    @Test("The cadence log line reports batch sizes and arrival intervals once complete")
    func cadenceSummary() throws {
        var cadence = MusicHapticsTapCadence()
        var completed = false
        for batch in 1...UInt64(MusicHapticsTapCadence.batchesToReport) {
            #expect(!completed)
            completed = cadence.observe(batchNumber: batch, frames: 4_800, arrivalHostSeconds: 10 + Double(batch) * 0.1)
            // Wake-ups that find no new batch are ignored.
            let repeated = cadence.observe(batchNumber: batch, frames: 4_800, arrivalHostSeconds: 11)
            #expect(!repeated)
        }
        #expect(completed)
        #expect(cadence.isComplete)
        #expect(cadence.batchFrames == Array(repeating: 4_800, count: MusicHapticsTapCadence.batchesToReport))
        #expect(cadence.arrivalIntervals.count == MusicHapticsTapCadence.batchesToReport - 1)
        for interval in cadence.arrivalIntervals {
            #expect(abs(interval - 0.1) < 1e-6)
        }

        var scheduler = makeScheduler()
        let step = planBatch(&scheduler, written: batchFrames, start: 10)
        let plan = try #require(step.plan)
        let line = cadence.summary(sampleRate: sampleRate, requestedFrames: 512, plan: plan, outputDelay: 0.02)
        #expect(line.contains("requested 512 frames"))
        #expect(line.contains("got 4800/4800/4800/4800/4800/4800 at 48000 Hz (100.0 ms)"))
        #expect(line.contains("arrivals 100.0/100.0/100.0/100.0/100.0 ms apart"))
        #expect(line.contains("haptics 113.0 ms after render"))
    }
}
