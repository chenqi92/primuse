import Foundation
import Testing
@testable import PrimuseKit

/// Envelopes are built from the synthetic signals the design names, one level
/// per 20 ms block, with a fixed pseudo-random jitter so a run is repeatable.
private struct Jitter {
    private var state: UInt64 = 0x2545F4914F6CDD1D
    mutating func next(_ amplitude: Float) -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let unit = Float(state >> 40) / Float(1 << 24)
        return (unit * 2 - 1) * amplitude
    }
}

private enum Signal {
    static let body: Float = -12

    /// A song body of `seconds` followed by the ending described by `ending`
    /// (seconds since the body stopped -> level, nil = silence) and `trailing` of silence.
    static func tail(
        body seconds: Double = 12,
        ending length: Double,
        trailing: Double = 1,
        bodyJitter: Float = 1.5,
        _ ending: (Double) -> Float?
    ) -> [Float] {
        var jitter = Jitter()
        let count = Int((seconds + length + trailing) / 0.02)
        return (0..<count).map { index in
            let time = Double(index) * 0.02
            if time < seconds { return body + jitter.next(bodyJitter) }
            return ending(time - seconds) ?? TransitionEnvelopeClassifier.silenceDB
        }
    }

    static func head(silence: Double = 0, frames: Int = 400, _ level: (Double) -> Float) -> [Float] {
        var jitter = Jitter()
        return (0..<frames).map { index in
            let time = Double(index) * 0.02
            return time < silence ? TransitionEnvelopeClassifier.silenceDB : level(time - silence) + jitter.next(0.7)
        }
    }
}

@Suite("Transition envelope classifier")
struct TransitionEnvelopeClassifierTests {
    private func kind(_ envelope: [Float]) -> TransitionEnvelopeClassifier.TailKind? {
        TransitionEnvelopeClassifier.classifyTail(envelope)?.kind
    }

    @Test("A 6 s fade, even with jitter, is a fade; a steady level that stops is not")
    func fadeOut() {
        var jitter = Jitter()
        let fade = Signal.tail(ending: 6) { $0 < 6 ? Signal.body - 48 * Float($0) / 6 + jitter.next(1) : nil }
        guard case .fadeOut(let length)? = kind(fade) else {
            Issue.record("expected a fade, got \(String(describing: kind(fade)))")
            return
        }
        #expect(length >= 3)
        let steady = Signal.tail(ending: 5) { $0 < 5 ? Signal.body : nil }
        #expect(kind(steady) == .coldEnd)
    }

    @Test("A 2 s dip towards silence is not long enough to be a fade")
    func shortFadeIsOrdinary() {
        let short = Signal.tail(ending: 2) { $0 < 2 ? Signal.body - 48 * Float($0) / 2 : nil }
        #expect(kind(short) == .ordinary)
    }

    @Test("Noise that stops abruptly is a cold end, also with a dip just before it")
    func coldEnd() {
        let plain = Signal.tail(ending: 0.5) { $0 < 0.5 ? Signal.body : nil }
        #expect(kind(plain) == .coldEnd)
        let dip = Signal.tail(ending: 0.5) { $0 < 0.5 ? Signal.body - ($0 > 0.3 && $0 < 0.38 ? 3 : 0) : nil }
        #expect(kind(dip) == .coldEnd)
    }

    @Test("Exponential decay and a drum hit with reverb ring out")
    func ringOut() {
        for peak: Float in [-6, -3, 0] {
            let decay = Signal.tail(ending: 9) { time in
                let level = peak - 8.686 * Float(time) / 0.8
                return level > -70 ? level : nil
            }
            guard case .ringOut? = kind(decay) else {
                Issue.record("peak \(peak): expected a ring-out, got \(String(describing: kind(decay)))")
                continue
            }
        }
        var jitter = Jitter()
        let drum = Signal.tail(ending: 9) { time in
            let level = -6 - 8.686 * Float(time) + jitter.next(2)
            return level > -70 ? level : nil
        }
        guard case .ringOut? = kind(drum) else {
            Issue.record("drum with reverb: got \(String(describing: kind(drum)))")
            return
        }
    }

    @Test("A quick decay and an unclear ending stay ordinary")
    func ordinary() {
        let quick = Signal.tail(ending: 2) { time in
            let level = Signal.body - 8.686 * Float(time) / 0.2
            return level > -70 ? level : nil
        }
        #expect(kind(quick) == .ordinary)
        // Too little audio to say anything at all.
        #expect(TransitionEnvelopeClassifier.classifyTail(Array(repeating: -20, count: 50)) == nil)
        #expect(TransitionEnvelopeClassifier.classifyTail(Array(repeating: -90, count: 1000)) == nil)
    }

    @Test("The audible end and the silence after it are reported")
    func trailingSilence() throws {
        let fade = Signal.tail(ending: 6, trailing: 2) { $0 < 6 ? Signal.body - 48 * Float($0) / 6 : nil }
        let tail = try #require(TransitionEnvelopeClassifier.classifyTail(fade))
        // The fade reaches -50 dB 4.75 s in; the rest of it and the 2 s are below the floor.
        #expect(abs(tail.trailingSilence - 3.25) < 0.1)
    }

    @Test("Opening: a step is immediate, a rise is rising, a long rise or quiet start is quiet")
    func openings() throws {
        let step = try #require(TransitionEnvelopeClassifier.classifyHead(Signal.head { _ in -12 }))
        #expect(step.kind == .immediate)
        let rise3 = try #require(TransitionEnvelopeClassifier.classifyHead(
            Signal.head { -12 - 20 * Float(1 - min($0 / 3, 1)) }
        ))
        #expect(rise3.kind == .rising)
        #expect(rise3.riseTime > 0.3 && rise3.riseTime < 4)
        let late = try #require(TransitionEnvelopeClassifier.classifyHead(
            Signal.head(silence: 6) { _ in -12 }
        ))
        #expect(late.kind == .immediate, "Silence before the first sound is not part of the opening.")
        let quiet = try #require(TransitionEnvelopeClassifier.classifyHead(
            Signal.head { $0 < 5 ? -35 : -12 }
        ))
        #expect(quiet.kind == .quiet)
        let slow = try #require(TransitionEnvelopeClassifier.classifyHead(
            Signal.head { -12 - 30 * Float(1 - min($0 / 6, 1)) }
        ))
        #expect(slow.kind == .quiet)
        #expect(TransitionEnvelopeClassifier.classifyHead(Array(repeating: -90, count: 400)) == nil)
    }
}

@Suite("Transition curves")
struct TransitionCurveTests {
    @Test("The equal-power pair is exactly the crossfade used before")
    func equalPowerMatchesTheClassicCurve() {
        for step in 0...20 {
            let progress = Double(step) / 20
            let classic = ReplayGainPolicy.crossfadeVolumes(progress: progress, outgoingGain: 0.8, incomingGain: 0.6)
            let pair = TransitionCurvePair.equalPower.volumes(progress: progress, outgoingGain: 0.8, incomingGain: 0.6)
            #expect(pair == classic)
        }
        let nonFinite = TransitionCurvePair.equalPower.volumes(progress: .nan, outgoingGain: 1, incomingGain: 1)
        #expect(nonFinite == ReplayGainPolicy.crossfadeVolumes(progress: .nan, outgoingGain: 1, incomingGain: 1))
    }

    @Test("Hold and full stay at the song's own level, the others reach their ends")
    func shapes() {
        #expect(TransitionCurve.hold.gain(at: 0) == 1 && TransitionCurve.hold.gain(at: 1) == 1)
        #expect(TransitionCurve.full.gain(at: 0) == 1)
        #expect(TransitionCurve.linearOut.gain(at: 0.25) == 0.75)
        #expect(TransitionCurve.linearIn.gain(at: 0.25) == 0.25)
        #expect(abs(TransitionCurve.equalPowerOut.gain(at: 1)) < 1e-12)
        #expect(TransitionCurve.equalPowerIn.gain(at: 0) == 0)
        // Finished within the first 30 %.
        #expect(TransitionCurve.equalPowerInWithin(fraction: 0.3).gain(at: 0.3) == 1)
        #expect(TransitionCurve.equalPowerInWithin(fraction: 0.3).gain(at: 0.6) == 1)
        #expect(abs(TransitionCurve.equalPowerOutWithin(fraction: 0.5).gain(at: 0.5)) < 1e-12)
        #expect(TransitionCurve.equalPowerOutWithin(fraction: 0.5).gain(at: 0.9) < 1e-12)
        // Out-of-range input stays in range.
        #expect(TransitionCurve.linearOut.gain(at: -3) == 1 && TransitionCurve.linearOut.gain(at: 4) == 0)
    }

    @Test("Short blends step every 10 ms, others every 50 ms as before")
    func tickLength() {
        #expect(TransitionRampTiming.tick(forAdaptiveDuration: 0.25) == 0.01)
        #expect(TransitionRampTiming.tick(forAdaptiveDuration: 0.999) == 0.01)
        #expect(TransitionRampTiming.tick(forAdaptiveDuration: 1) == 0.05)
        #expect(TransitionRampTiming.tick(forAdaptiveDuration: 5) == 0.05)
    }
}

@Suite("Transition boundary policy")
struct TransitionBoundaryPolicyTests {
    typealias Policy = TransitionBoundaryPolicy

    private func song(
        _ id: String,
        album: String? = "Night Harbour",
        albumID: String? = nil,
        source: String = "nas",
        disc: Int? = nil,
        track: Int? = nil,
        file: String = "",
        sheet: String? = nil,
        cue: ClosedRange<TimeInterval>? = nil
    ) -> Policy.SongFacts {
        Policy.SongFacts(
            id: id,
            album: .init(albumID: albumID, albumTitle: album, albumArtist: "Quiet Band"),
            sourceID: source,
            discNumber: disc,
            trackNumber: track,
            filePath: file,
            cueSheetPath: sheet,
            cueStartTime: cue?.lowerBound,
            cueEndTime: cue?.upperBound
        )
    }

    private func input(
        current: Policy.SongFacts,
        next: Policy.SongFacts,
        crossfade: Bool = true,
        smart: Bool = true,
        keepAlbums: Bool = true,
        shuffle: Bool = false,
        longest: TimeInterval = 8,
        tail: TransitionEnvelopeClassifier.TailKind? = nil,
        trailing: TimeInterval = 0.4,
        head: TransitionEnvelopeClassifier.OpeningKind? = nil,
        rise: TimeInterval = 0
    ) -> Policy.Input {
        Policy.Input(
            crossfadeIsOn: crossfade,
            isSmartMode: smart,
            keepAlbumsAsMastered: keepAlbums,
            shuffleIsOn: shuffle,
            current: current,
            next: next,
            longestTransition: longest,
            currentDuration: 200,
            outgoing: tail.map {
                .init(character: .init(kind: $0, trailingSilence: trailing), decodedEnd: 200)
            },
            incoming: head.map { .init(kind: $0, riseTime: rise) }
        )
    }

    // MARK: Album continuity

    @Test("The next track of the same album, disc and source plays as mastered")
    func albumSuccessor() {
        let decision = Policy.decide(input(
            current: song("1", track: 3), next: song("2", track: 4)
        ))
        #expect(decision.rule == .masteredGapless)
    }

    @Test("A missing disc number counts as disc 1, a disc change breaks the chain")
    func discRules() {
        #expect(Policy.albumContinuity(from: song("1", disc: nil, track: 3), to: song("2", disc: 1, track: 4)) != nil)
        #expect(Policy.albumContinuity(from: song("1", disc: 1, track: 3), to: song("2", disc: nil, track: 4)) != nil)
        #expect(Policy.albumContinuity(from: song("1", disc: 1, track: 12), to: song("2", disc: 2, track: 13)) == nil)
        #expect(Policy.albumContinuity(from: song("1", disc: 1, track: 12), to: song("2", disc: 2, track: 1)) == nil)
    }

    @Test("Missing or non-consecutive track numbers, other album, other source: not continuous")
    func notContinuous() {
        #expect(Policy.albumContinuity(from: song("1"), to: song("2")) == nil)
        #expect(Policy.albumContinuity(from: song("1", track: 3), to: song("2")) == nil)
        #expect(Policy.albumContinuity(from: song("1", track: 3), to: song("2", track: 5)) == nil)
        #expect(Policy.albumContinuity(from: song("1", track: 3), to: song("2", track: 3)) == nil)
        #expect(Policy.albumContinuity(from: song("1", track: 3), to: song("2", album: "Other", track: 4)) == nil)
        #expect(Policy.albumContinuity(from: song("1", track: 3), to: song("2", source: "dav", track: 4)) == nil)
        #expect(Policy.albumContinuity(from: song("1", album: nil, track: 3), to: song("2", album: nil, track: 4)) == nil)
        #expect(Policy.albumContinuity(from: song("1", track: 3), to: song("1", track: 4)) == nil)
    }

    @Test("Album ids decide when both songs have one")
    func albumIDs() {
        #expect(Policy.albumContinuity(
            from: song("1", album: "A", albumID: "x", track: 1), to: song("2", album: "B", albumID: "x", track: 2)
        ) != nil)
        #expect(Policy.albumContinuity(
            from: song("1", albumID: "x", track: 1), to: song("2", albumID: "y", track: 2)
        ) == nil)
    }

    @Test("Adjacent CUE tracks of one file join; a 1 s gap or another sheet does not")
    func cueRules() {
        let first = song("1", album: nil, file: "/m/live.flac", sheet: "/m/live.cue", cue: 0...180)
        #expect(Policy.albumContinuity(
            from: first, to: song("2", album: nil, file: "/m/live.flac", sheet: "/m/live.cue", cue: 180.03...400)
        ) != nil)
        #expect(Policy.albumContinuity(
            from: first, to: song("2", album: nil, file: "/m/live.flac", sheet: "/m/live.cue", cue: 181...400)
        ) == nil)
        #expect(Policy.albumContinuity(
            from: first, to: song("2", album: nil, file: "/m/live.flac", sheet: "/m/other.cue", cue: 180...400)
        ) == nil)
        #expect(Policy.albumContinuity(
            from: first, to: song("2", album: nil, file: "/m/other.flac", sheet: "/m/live.cue", cue: 180...400)
        ) == nil)
    }

    @Test("Shuffle, the switch, a medley, Fixed mode and crossfade off never produce a mastered join")
    func masteredIsOnlyForSmartCrossfadeWithoutShuffle() {
        let one = song("1", track: 3), two = song("2", track: 4)
        #expect(Policy.decide(input(current: one, next: two, shuffle: true)).rule != .masteredGapless)
        #expect(Policy.decide(input(current: one, next: two, keepAlbums: false)).rule == .smart)
        #expect(Policy.decide(input(current: one, next: two, smart: false)).rule == .fixed)
        #expect(Policy.decide(input(current: one, next: two, crossfade: false)).rule == .off)
        var medley = input(current: one, next: two)
        medley.isMedley = true
        #expect(Policy.decide(medley).rule != .masteredGapless)
    }

    @Test("A saved transition wins over every rule while crossfade is on, and carries where the next song starts")
    func savedTransitionPrecedence() {
        let plan = Policy.AdaptivePlan(
            triggerTime: 10, overlap: 2, playableEndpoint: 12, curves: .equalPower, minimumRamp: 0.5
        )
        var request = input(current: song("1", track: 3), next: song("2", track: 4))
        request.savedTransition = .init(plan: plan, reason: "saved", incomingStart: 7)
        #expect(Policy.decide(request).rule == .savedTransition)
        #expect(Policy.decide(request).plan == plan)
        #expect(Policy.decide(request).incomingStart == 7)
        #expect(Policy.decide(input(current: song("1"), next: song("2"))).rule != .savedTransition)
        #expect(Policy.decide(input(current: song("1"), next: song("2"))).incomingStart == 0)
        // Fixed mode too.
        var fixed = input(current: song("1"), next: song("2"), smart: false)
        fixed.savedTransition = request.savedTransition
        #expect(Policy.decide(fixed).rule == .savedTransition)
    }

    @Test("Crossfade off, or a medley, leaves a saved transition unused")
    func savedTransitionNeedsCrossfade() {
        let plan = Policy.AdaptivePlan(
            triggerTime: 10, overlap: 2, playableEndpoint: 12, curves: .equalPower, minimumRamp: 0.5
        )
        var off = input(current: song("1"), next: song("2"), crossfade: false)
        off.savedTransition = .init(plan: plan, reason: "saved", incomingStart: 7)
        #expect(Policy.decide(off).rule == .off)
        #expect(Policy.decide(off).incomingStart == 0)
        var medley = input(current: song("1"), next: song("2"))
        medley.savedTransition = off.savedTransition
        medley.isMedley = true
        #expect(Policy.decide(medley).rule != .savedTransition)
    }

    // MARK: Adaptive

    private func adaptive(
        _ tail: TransitionEnvelopeClassifier.TailKind,
        _ head: TransitionEnvelopeClassifier.OpeningKind,
        rise: TimeInterval = 0,
        longest: TimeInterval = 8,
        trailing: TimeInterval = 0.4
    ) -> Policy.Decision {
        Policy.decide(input(
            current: song("1"), next: song("2"), longest: longest,
            tail: tail, trailing: trailing, head: head, rise: rise
        ))
    }

    @Test("A cold end into an immediate onset is a short blend that keeps A's last hit")
    func coldIntoImmediate() throws {
        let decision = adaptive(.coldEnd, .immediate)
        #expect(decision.rule == .adaptive)
        let plan = try #require(decision.plan)
        #expect(plan.curves == TransitionCurvePair(outgoing: .hold, incoming: .full))
        #expect(plan.overlap <= 0.3)
        // The blend ends at A's audible end and never earlier: 200 s - 0.4 s of trailing silence.
        #expect(abs(plan.playableEndpoint - 199.6) < 1e-9)
        #expect(abs(plan.triggerTime + plan.overlap - 199.6) < 1e-9)
    }

    @Test("A song that fades out by itself is not faded again")
    func fadeOutHolds() throws {
        let plan = try #require(adaptive(.fadeOut(length: 8), .rising, rise: 2.5).plan)
        #expect(plan.curves.outgoing == .hold)
        #expect(plan.curves.incoming == .equalPowerIn)
        // min(8, 0.6 * 8, 2.5 + 0.3) plus the start allowance.
        #expect(abs(plan.overlap - (2.8 + Policy.startAllowance)) < 1e-9)
    }

    @Test("Ring-out: soft opening takes the ring length, an immediate one 1.5 s with fast curves")
    func ringOut() throws {
        let soft = try #require(adaptive(.ringOut(length: 3), .rising, rise: 1.5).plan)
        #expect(soft.curves == TransitionCurvePair(outgoing: .equalPowerOut, incoming: .equalPowerIn))
        #expect(abs(soft.overlap - (3 + Policy.startAllowance)) < 1e-9)
        let hit = try #require(adaptive(.ringOut(length: 3), .immediate).plan)
        #expect(abs(hit.overlap - (1.5 + Policy.startAllowance)) < 1e-9)
        #expect(hit.curves.outgoing != .hold)
        #expect(hit.curves.incoming != .full && hit.curves.incoming != .equalPowerIn)
    }

    @Test("Ordinary end: an immediate onset gets a short equal-power blend, a soft opening keeps today's plan")
    func ordinaryEnd() throws {
        let hit = try #require(adaptive(.ordinary, .immediate).plan)
        #expect(abs(hit.overlap - (1 + Policy.startAllowance)) < 1e-9)
        // A is still loud: the two levels must never add up to more than an equal-power pair does.
        #expect(hit.curves == .equalPower)
        for step in 0...20 {
            let progress = Double(step) / 20
            let power = pow(hit.curves.outgoing.gain(at: progress), 2) + pow(hit.curves.incoming.gain(at: progress), 2)
            #expect(power <= 1 + 1e-9)
        }
        #expect(adaptive(.ordinary, .rising, rise: 1).rule == .smart)
        #expect(adaptive(.ordinary, .quiet, rise: 4).rule == .smart)
    }

    @Test("No overlap is ever longer than the user's longest transition")
    func overlapIsCapped() throws {
        let kinds: [TransitionEnvelopeClassifier.TailKind] = [
            .fadeOut(length: 20), .ringOut(length: 5), .coldEnd, .ordinary,
        ]
        let heads: [TransitionEnvelopeClassifier.OpeningKind] = [.immediate, .rising, .quiet]
        for longest in [1.0, 2, 5, 12] {
            for tail in kinds {
                for head in heads {
                    let decision = adaptive(tail, head, rise: head == .immediate ? 0.1 : 3.5, longest: longest)
                    guard let plan = decision.plan else { continue }
                    #expect(plan.overlap <= longest + 1e-9, "\(tail) \(head) \(longest)")
                    #expect(plan.overlap > 0)
                    #expect(plan.triggerTime > 0)
                    #expect(abs(plan.triggerTime + plan.overlap - plan.playableEndpoint) < 1e-9)
                }
            }
        }
    }

    @Test("The audible end moves the trigger: trailing silence the stream trims is not waited for")
    func triggerFollowsTheAudibleEnd() throws {
        let short = try #require(adaptive(.coldEnd, .immediate, trailing: 0).plan)
        let long = try #require(adaptive(.coldEnd, .immediate, trailing: 3).plan)
        #expect(abs((short.triggerTime - long.triggerTime) - 3) < 1e-9)
    }

    @Test("Times are song time: opening silence an earlier transition skipped does not shift the plan")
    func planIsInSongTime() throws {
        // A was brought in by a transition that skipped 2 s of opening silence.
        // The probe's decoded end and the song length are both file time, so the
        // trigger is the audible end minus the overlap whatever was skipped.
        let plan = try #require(adaptive(.coldEnd, .immediate, trailing: 0.4).plan)
        #expect(abs(plan.triggerTime - (200 - 0.4 - plan.overlap)) < 1e-9)
    }

    @Test("Missing, late or doubtful information falls to today's plan")
    func unknownIsToday() {
        let one = song("1"), two = song("2")
        #expect(Policy.decide(input(current: one, next: two, tail: .coldEnd)).rule == .smart)
        #expect(Policy.decide(input(current: one, next: two, head: .immediate)).rule == .smart)
        #expect(Policy.decide(input(current: one, next: two)).rule == .smart)
        // The measured end disagrees with the song length by more than 0.5 s.
        var request = input(current: one, next: two, tail: .coldEnd, head: .immediate)
        request.currentDuration = 200.8
        #expect(Policy.decide(request).rule == .smart)
        request.currentDuration = 200.4
        #expect(Policy.decide(request).rule == .adaptive)
        var windowed = input(current: one, next: two, tail: .coldEnd, head: .immediate)
        windowed.currentIsWindowed = true
        #expect(Policy.decide(windowed).rule == .smart)
        windowed.currentIsWindowed = false
        windowed.nextIsWindowed = true
        #expect(Policy.decide(windowed).rule == .smart)
        var medley = input(current: one, next: two, tail: .coldEnd, head: .immediate)
        medley.isMedley = true
        #expect(Policy.decide(medley).rule == .smart)
    }

    @Test("Fixed mode and crossfade off ignore every measurement")
    func fixedAndOffIgnoreMeasurements() {
        let one = song("1", track: 1), two = song("2", track: 2)
        #expect(Policy.decide(input(current: one, next: two, smart: false, tail: .coldEnd, head: .immediate)).rule == .fixed)
        #expect(Policy.decide(input(current: one, next: two, crossfade: false, tail: .coldEnd, head: .immediate)).rule == .off)
        #expect(Policy.decide(input(current: one, next: two, smart: false, tail: .coldEnd, head: .immediate)).plan == nil)
    }

    @Test("A decision always carries a reason for the log")
    func reasons() {
        #expect(!adaptive(.coldEnd, .immediate).reason.isEmpty)
        #expect(!Policy.decide(input(current: song("1", track: 1), next: song("2", track: 2))).reason.isEmpty)
        #expect(!Policy.decide(input(current: song("1"), next: song("2"))).reason.isEmpty)
    }
}
