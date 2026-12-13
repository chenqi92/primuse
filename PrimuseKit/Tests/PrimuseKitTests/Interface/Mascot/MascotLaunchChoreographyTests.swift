import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mascot launch choreography")
struct MascotLaunchChoreographyTests {
    @Test func waveToMarkThenFade() {
        var launch = MascotLaunchSequence(style: .animated, startedAt: 7)
        launch.markReady(at: 7.2)
        let start = MascotLaunchFrame(sequence: launch, now: 7)
        #expect(start.animationProgress == 0 && start.backdropProgress == 0)
        let wave = MascotLaunchFrame(sequence: launch, now: 7.1)
        #expect(abs(wave.backdropProgress - 0.5) < 0.0001)
        launch.advance(to: 7 + launch.timing.entrance)
        let mark = MascotLaunchFrame(sequence: launch, now: 7 + launch.timing.entrance)
        #expect(abs(mark.animationProgress - 1) < 0.0001)
        #expect(mark.opacity == 1 && mark.backdropProgress == 1)
        let end = MascotLaunchFrame(sequence: launch, now: 9)
        #expect(end.opacity == 0 && end.animationProgress == mark.animationProgress)
    }

    @Test func skipFreezesTheWaveAndReduceMotionUsesThePoster() {
        var sequence = MascotLaunchSequence(style: .animated, startedAt: 0)
        sequence.tap(at: 0.1)
        let tapped = MascotLaunchFrame(sequence: sequence, now: 0.1)
        let fading = MascotLaunchFrame(sequence: sequence, now: 0.18)
        #expect(tapped.animationProgress == fading.animationProgress)
        #expect(tapped.backdropProgress == fading.backdropProgress)
        #expect(abs(fading.opacity - 0.5) < 0.0001)
        let still = MascotLaunchSequence(style: .still, startedAt: 0)
        #expect(MascotLaunchFrame(sequence: still, now: 0).animationProgress == 1)
    }

    @Test("Loading: ±6° each half second, a note per beat from alternate ear cups")
    func grooves() {
        #expect(abs(MascotGroove.tilt(at: 0.25) - 6) < 0.0001)
        #expect(abs(MascotGroove.tilt(at: 0.75) + 6) < 0.0001)
        #expect(abs(MascotGroove.tilt(at: 1.25) - 6) < 0.0001)
        let notes = MascotGroove.notes(at: 0.6)
        #expect(notes.map(\.side) == [.left, .right])
        #expect(notes.map(\.beat) == [0, 1])
        #expect(notes.allSatisfy { $0.progress >= 0 && $0.progress < 1 })
        // 每个音符活 1 秒，同时最多两个。
        for step in 0..<40 {
            #expect(MascotGroove.notes(at: Double(step) * 0.05).count <= 2)
        }
    }

    @Test("A note grows, rises and fades over one second")
    func noteMotion() {
        let fresh = MascotNote(beat: 0, side: .left, progress: 0)
        let old = MascotNote(beat: 0, side: .left, progress: 0.99)
        #expect(fresh.opacity == 0)
        #expect(old.scale > fresh.scale)
        #expect(old.rise > 0.9)
        #expect(old.opacity < 0.05)
        #expect(MascotNote(beat: 0, side: .left, progress: 0.15).opacity == 1)
    }
}
