import Foundation
import Testing
@testable import PrimuseKit

@Suite("Repeat-one loop fade")
struct RepeatOneLoopFadePolicyTests {
    @Test("Only a music loop on the effects graph with crossfade on fades")
    func appliesOnlyWhenAskedFor() {
        #expect(RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: true, crossfadeEnabled: true, repeatsOne: true,
            isMusic: true, usesLocalTransport: true, playsWholeSong: true
        ))
        // Without crossfade the loop joins straight on, as before.
        #expect(!RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: true, crossfadeEnabled: false, repeatsOne: true,
            isMusic: true, usesLocalTransport: true, playsWholeSong: true
        ))
        // High-Fidelity Direct has no mixer to fade with.
        #expect(!RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: false, crossfadeEnabled: true, repeatsOne: true,
            isMusic: true, usesLocalTransport: true, playsWholeSong: true
        ))
        #expect(!RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: true, crossfadeEnabled: true, repeatsOne: false,
            isMusic: true, usesLocalTransport: true, playsWholeSong: true
        ))
        // Ambient sound, spoken word and a medley never dip.
        #expect(!RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: true, crossfadeEnabled: true, repeatsOne: true,
            isMusic: false, usesLocalTransport: true, playsWholeSong: true
        ))
        #expect(!RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: true, crossfadeEnabled: true, repeatsOne: true,
            isMusic: true, usesLocalTransport: false, playsWholeSong: true
        ))
        #expect(!RepeatOneLoopFadePolicy.applies(
            isEffectsOutput: true, crossfadeEnabled: true, repeatsOne: true,
            isMusic: true, usesLocalTransport: true, playsWholeSong: false
        ))
    }

    @Test("Each side takes half of the transition time, capped for short songs")
    func sideDuration() {
        #expect(RepeatOneLoopFadePolicy.sideDuration(crossfadeDuration: 6, songDuration: 240) == 3)
        #expect(RepeatOneLoopFadePolicy.sideDuration(crossfadeDuration: 12, songDuration: 10) == 2)
        #expect(RepeatOneLoopFadePolicy.sideDuration(crossfadeDuration: 0.4, songDuration: 240) == nil)
        #expect(RepeatOneLoopFadePolicy.sideDuration(crossfadeDuration: 5, songDuration: 0) == nil)
        #expect(RepeatOneLoopFadePolicy.sideDuration(crossfadeDuration: 5, songDuration: .nan) == nil)
    }

    @Test("The gain dips to silence at the loop point and is untouched in between")
    func gainCurve() {
        let side = 2.0
        let duration = 200.0
        #expect(RepeatOneLoopFadePolicy.gain(position: 100, songDuration: duration, side: side) == 1)
        #expect(RepeatOneLoopFadePolicy.gain(position: 0, songDuration: duration, side: side) == 0)
        #expect(RepeatOneLoopFadePolicy.gain(position: duration, songDuration: duration, side: side) == 0)
        #expect(RepeatOneLoopFadePolicy.gain(position: duration + 0.2, songDuration: duration, side: side) == 0)
        let rising = RepeatOneLoopFadePolicy.gain(position: 1, songDuration: duration, side: side)
        let falling = RepeatOneLoopFadePolicy.gain(position: duration - 1, songDuration: duration, side: side)
        #expect(rising > 0.6 && rising < 0.8)
        #expect(abs(rising - falling) < 0.000_1)
        #expect(RepeatOneLoopFadePolicy.gain(position: 0.5, songDuration: duration, side: side)
            < RepeatOneLoopFadePolicy.gain(position: 1.5, songDuration: duration, side: side))
    }

    @Test("The ramp runs only around the loop point")
    func rampWindow() {
        let side = 2.0
        let duration = 200.0
        #expect(RepeatOneLoopFadePolicy.needsRamp(position: 0.5, songDuration: duration, side: side))
        #expect(!RepeatOneLoopFadePolicy.needsRamp(position: 100, songDuration: duration, side: side))
        #expect(!RepeatOneLoopFadePolicy.needsRamp(position: duration - 3, songDuration: duration, side: side))
        #expect(RepeatOneLoopFadePolicy.needsRamp(position: duration - 2.5, songDuration: duration, side: side))
        #expect(RepeatOneLoopFadePolicy.needsRamp(position: duration - 0.1, songDuration: duration, side: side))
    }
}
