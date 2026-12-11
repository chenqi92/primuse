import Foundation
import Testing
@testable import PrimuseKit

/// 不给频谱（features 为 nil）按 60 fps 推判定层；`attachAt` 时交剧本，`seekTo` 时把进度跳过去。
private struct ConductorRun {
    var conductor = ImmersiveTheaterConductor()
    var states: [(time: Double, state: ImmersiveTheaterState)] = []

    mutating func play(from start: Double, to end: Double, offset: Double = 0, fps: Double = 60) {
        var frame = 0
        while true {
            let time = start + Double(frame) / fps
            guard time <= end else { break }
            let state = conductor.update(ImmersiveTheaterInput(
                time: time, playbackTime: time + offset, isPlaying: true, features: nil, hasLyrics: false, duration: 96
            ))
            states.append((time + offset, state))
            frame += 1
        }
    }

    func states(in range: Range<Double>) -> [ImmersiveTheaterState] {
        states.filter { range.contains($0.time) }.map(\.state)
    }
}

@Suite("Watercolor theater script layer")
struct ImmersiveTheaterScriptLayerTests {
    @Test("A script attached at the start drives tempo, beats and the energy arc by position")
    func scriptDrivesArcAndBeats() throws {
        var run = ConductorRun()
        run.conductor.attachScript(SongScriptFixtures.timeline(SongScriptFixtures.popSong()))
        run.play(from: 0, to: 95.99)
        #expect(run.states.allSatisfy { $0.state.script != nil })
        #expect(run.states.allSatisfy { $0.state.beatsPerMinute == 120 })
        #expect(run.states.filter { $0.state.events.beat }.count == 191)
        #expect(run.states(in: 0.1..<15.9).allSatisfy { $0.arc == .intro })
        #expect(run.states(in: 28.05..<31.99).allSatisfy { $0.arc == .build })
        let enter = try #require(run.states.first { $0.state.arc == .climax })
        #expect(enter.time == 32)
        #expect(enter.state.arcEnter)
        #expect(enter.state.beatIndex % 4 == 0)
        #expect(run.states(in: 32..<47.99).allSatisfy { $0.arc == .climax })
        #expect(run.states(in: 48.05..<51.45).allSatisfy { $0.arc == .cooldown })
        #expect(run.states(in: 51.55..<55.9).allSatisfy { $0.arc == .normal })
        #expect(run.states(in: 90.5..<95.9).allSatisfy { $0.arc == .intro })
        let building = run.states(in: 30.9..<31.0)
        #expect(building.allSatisfy { $0.buildProgress > 0.6 })
    }

    @Test("A script that arrives mid-song waits for the next segment boundary")
    func lateScriptWaitsForBoundary() throws {
        var run = ConductorRun()
        run.play(from: 0, to: 9.99)
        run.conductor.attachScript(SongScriptFixtures.timeline(SongScriptFixtures.popSong()))
        run.play(from: 10, to: 20)
        #expect(run.states(in: 10..<15.99).allSatisfy { $0.script == nil && $0.beatsPerMinute != 120 })
        let takeover = try #require(run.states.first { $0.state.script != nil })
        #expect(takeover.time == 16)
        #expect(takeover.state.script?.tookOver == true)
        #expect(takeover.state.script?.segmentIndex == 1)
        #expect(run.states(in: 16..<20).allSatisfy { $0.beatsPerMinute == 120 })
    }

    @Test("When the next boundary is far away the script takes over on the next downbeat")
    func farBoundaryTakesTheNextDownbeat() throws {
        let script = SongScriptFixtures.script(sections: [
            .init(beats: 128, group: 0, kind: .verse), .init(beats: 32, group: 1, kind: .chorus),
        ])
        var run = ConductorRun()
        run.play(from: 0, to: 9.99)
        run.conductor.attachScript(SongScriptFixtures.timeline(script))
        run.play(from: 10, to: 14)
        let takeover = try #require(run.states.first { $0.state.script != nil })
        #expect(takeover.time == 12)
        #expect(takeover.state.script?.beatInBar == 0)
    }

    @Test("Seeking while the script waits makes it take over at once")
    func seekTakesOver() throws {
        var run = ConductorRun()
        run.play(from: 0, to: 9.99)
        run.conductor.attachScript(SongScriptFixtures.timeline(SongScriptFixtures.popSong()))
        run.play(from: 10, to: 10.5)
        #expect(run.states.allSatisfy { $0.state.script == nil })
        run.play(from: 10.6, to: 11, offset: 30)
        let takeover = try #require(run.states.first { $0.state.script != nil })
        #expect(abs(takeover.time - 40.6) < 1e-6)
        #expect(takeover.state.arc == .climax)
    }

    @Test("Sound cues gate the drummer and the air guitar, the climax still lights the potion")
    func cuesGateRoles() throws {
        let silentBand = [[SongScriptSoundCue: Double]](repeating: [.singing: 0.1], count: 6)
        var withoutBand = ConductorRun()
        withoutBand.conductor.attachScript(SongScriptFixtures.timeline(SongScriptFixtures.popSong(cues: silentBand)))
        withoutBand.play(from: 0, to: 40)
        let quiet = try #require(withoutBand.states(in: 39.9..<40.01).last)
        #expect(quiet.arc == .climax)
        #expect(quiet.timbre == .instrumental)
        #expect(!quiet.roles.drum)
        #expect(!quiet.roles.airGuitar)
        #expect(quiet.roles.cast)

        let band = [[SongScriptSoundCue: Double]](repeating: [.drums: 0.9, .guitar: 0.9], count: 6)
        var withBand = ConductorRun()
        withBand.conductor.attachScript(SongScriptFixtures.timeline(SongScriptFixtures.popSong(cues: band)))
        withBand.play(from: 0, to: 40)
        let loud = try #require(withBand.states(in: 39.9..<40.01).last)
        #expect(loud.roles.drum)
        #expect(loud.roles.airGuitar)
    }

    @Test("Without a script the conductor behaves exactly as before")
    func noScriptNoChange() {
        var plain = ImmersiveTheaterConductor()
        var attached = ImmersiveTheaterConductor()
        attached.attachScript(nil)
        var trackerA = ImmersiveBeatTracker()
        var trackerB = ImmersiveBeatTracker()
        let period = 60.0 / 128
        for frame in 0..<(60 * 12) {
            let time = Double(frame) / 60
            let hit = time.truncatingRemainder(dividingBy: period) < 0.03
            let levels: [Double] = (0..<32).map { band in band < 5 ? (hit ? 0.9 : 0.5) : (hit ? 0.7 : 0.45) }
            let input = { (features: ImmersiveAudioFeatures) in
                ImmersiveTheaterInput(time: time, playbackTime: time, isPlaying: true, features: features, duration: 200)
            }
            let a = plain.update(input(trackerA.update(levels: levels, at: time)))
            let b = attached.update(input(trackerB.update(levels: levels, at: time)))
            #expect(a == b)
            #expect(a.script == nil)
        }
    }
}

@Suite("Watercolor theater role rules")
struct ImmersiveTheaterRoleRulesTests {
    /// 改之前写在判定层 `resolve()` 里的规则，原样照抄，用来对照。
    static func reference(_ state: ImmersiveTheaterState, highBand: Double, electronic: Bool) -> ImmersiveTheaterRoles {
        var roles = ImmersiveTheaterRoles()
        let paused = state.playback != .playing
        let rock = state.beatsPerMinute >= 120 && state.intensity > 0.5 && state.stability > 0.5 && highBand > 0.4
        roles.drum = !paused
            && (state.timbre == .instrumental || state.groove == .fast || rock || state.arc == .climax)
        roles.cast = !paused && (electronic || state.arc == .climax)
        let calm = state.groove == .slow || state.groove == .float
            || ((state.mood == .sad || state.mood == .tender) && state.intensity < 0.4)
        if calm, state.arc != .climax {
            roles.donkey = .lie
        } else if state.groove == .fast || (state.arc == .climax && state.beatsPerMinute >= 110) {
            roles.donkey = .mill
        } else {
            roles.donkey = .metronome
        }
        roles.airGuitar = state.timbre == .instrumental
        return roles
    }

    @Test("Without gates the extracted rules match the old ones on every combination")
    func matchesOldRules() {
        let timbres: [ImmersiveTheaterTimbre] = [.vocal, .instrumental, .none]
        let playbacks: [ImmersiveTheaterPlayback] = [.playing, .look]
        for timbre in timbres {
            for groove in ImmersiveTheaterGroove.allCases {
                for arc in ImmersiveTheaterArc.allCases {
                    for mood in ImmersiveTheaterMood.allCases {
                        for playback in playbacks {
                            for (bpm, intensity, stability) in [(100.0, 0.3, 0.3), (128.0, 0.7, 0.8)] {
                                for (high, electronic) in [(0.2, false), (0.6, true)] {
                                    var state = ImmersiveTheaterState()
                                    state.timbre = timbre
                                    state.groove = groove
                                    state.arc = arc
                                    state.mood = mood
                                    state.playback = playback
                                    state.beatsPerMinute = bpm
                                    state.intensity = intensity
                                    state.stability = stability
                                    let roles = ImmersiveTheaterRoles.resolve(for: state, highBand: high, electronic: electronic)
                                    #expect(roles == Self.reference(state, highBand: high, electronic: electronic))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
