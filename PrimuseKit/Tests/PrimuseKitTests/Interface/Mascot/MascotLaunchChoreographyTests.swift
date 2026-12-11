import Foundation
import Testing
@testable import PrimuseKit

@Suite("Mascot launch choreography")
struct MascotLaunchChoreographyTests {
    private let drop = 600.0

    private func frame(_ t: Double, exit: Double? = nil) -> MascotLaunchFrame {
        MascotLaunchChoreography.frame(at: t, exitElapsed: exit, dropDistance: drop)
    }

    @Test("The monkey falls from off screen, faster and faster, and lands at 0.45 seconds")
    func drops() {
        #expect(frame(0).pose == .jump)
        #expect(frame(0).lift == drop)
        let early = drop - frame(0.1).lift
        let late = frame(0.35).lift - frame(0.45 - 0.001).lift
        #expect(late > early * 3)
        #expect(frame(0.449).pose == .jump)
        #expect(frame(0.45).pose == .listen)
        #expect(frame(0.45).lift == 0)
    }

    @Test("Landing squashes 0.86 by 1.10 and springs back in 0.25 seconds")
    func squashes() {
        let landed = frame(0.45)
        #expect(abs(landed.scaleY - 0.86) < 0.0001)
        #expect(abs(landed.scaleX - 1.10) < 0.0001)
        #expect(landed.dustProgress == 0)
        let back = frame(0.70)
        #expect(abs(back.scaleX - 1) < 0.0001)
        #expect(abs(back.scaleY - 1) < 0.0001)
        #expect(frame(0.9).dustProgress == nil)
    }

    @Test("The name fades in over 0.3 seconds after landing")
    func titleFades() {
        #expect(frame(0.3).titleOpacity == 0)
        #expect(abs(frame(0.6).titleOpacity - 0.5) < 0.0001)
        #expect(frame(0.75).titleOpacity == 1)
    }

    @Test("Idle: ±6° each half second, a note per beat from alternate ear cups")
    func grooves() {
        let start = MascotLaunchChoreography.grooveStart
        #expect(abs(frame(start + 0.25).tilt - 6) < 0.0001)
        #expect(abs(frame(start + 0.75).tilt + 6) < 0.0001)
        #expect(abs(frame(start + 1.25).tilt - 6) < 0.0001)
        let notes = frame(start + 0.6).notes
        #expect(notes.map(\.side) == [.left, .right])
        #expect(notes.map(\.beat) == [0, 1])
        #expect(notes.allSatisfy { $0.progress >= 0 && $0.progress < 1 })
        // 每个音符活 1 秒，同时最多两个。
        for step in 0..<40 {
            #expect(frame(start + Double(step) * 0.05).notes.count <= 2)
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

    @Test("Exit: jump 40 points in 0.18 seconds, then the record iris opens over 0.55 seconds")
    func exits() {
        let exitStart = 1.3
        let start = frame(exitStart + 0.0, exit: 0)
        #expect(start.pose == .jump)
        #expect(start.irisProgress == 0)
        let apex = frame(exitStart + 0.18, exit: 0.18)
        #expect(abs(apex.lift - 40) < 0.0001)
        #expect(apex.tilt == 0)
        #expect(apex.titleOpacity == 0)
        #expect(apex.irisProgress == 0)
        let middle = frame(exitStart + 0.18 + 0.275, exit: 0.18 + 0.275)
        #expect(abs(middle.irisProgress - 0.5) < 0.0001)
        let end = frame(exitStart + 0.73, exit: 0.73)
        #expect(abs(end.irisProgress - 1) < 0.0001)
        #expect(end.mascotOpacity == 0)
        // 退场后不再冒新音符。
        #expect(frame(exitStart + 0.6, exit: 0.6).notes.allSatisfy {
            Double($0.beat) * MascotGroove.beat < exitStart - MascotLaunchChoreography.grooveStart
        })
    }

    @Test("The first frame matches the untouched system launch screen, then fades to the mascot backdrop in 0.2 s")
    func backdropCrossfades() {
        #expect(frame(0).backdropProgress == 0)
        #expect(abs(frame(0.1).backdropProgress - 0.5) < 0.0001)
        #expect(frame(0.2).backdropProgress == 1)
        #expect(frame(1.5).backdropProgress == 1)
        #expect(MascotLaunchChoreography.stillFrame(at: 0, fade: 0).backdropProgress == 0)
        // 入场一开始就点掉，底色照样淡完，不停在半截。
        #expect(frame(0.05 + 0.3, exit: 0.3).backdropProgress == 1)
    }

    @Test("A tap mid-fall jumps from where the monkey is")
    func exitDuringDrop() {
        let midFall = frame(0.2)
        let jumped = frame(0.2 + 0.18, exit: 0.18)
        #expect(abs(jumped.lift - (midFall.lift + 40)) < 0.0001)
        #expect(jumped.notes.isEmpty)
    }

    @Test("Reduce Motion: no movement, only breathing opacity or a fade")
    func stillMotion() {
        let still = MascotLaunchChoreography.stillFrame(at: 0.3, fade: 0)
        #expect(still.lift == 0 && still.tilt == 0 && still.notes.isEmpty && still.titleOpacity == 1)
        #expect(MascotLaunchChoreography.stillFrame(at: 0.5, fade: 1).mascotOpacity == 0)
        let breaths = stride(from: 0.0, through: 4.8, by: 0.1).map(MascotGroove.breathingOpacity(at:))
        #expect(breaths.allSatisfy { $0 >= 0.72 - 0.0001 && $0 <= 1 })
        #expect(abs(MascotGroove.breathingOpacity(at: 1.2) - 0.72) < 0.0001)
    }
}
