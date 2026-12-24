import Foundation
import Testing
@testable import PrimuseKit

/// Quiet passages stay still next to the song's own loud parts, and dense ones don't buzz (#626).
@Suite("Music Haptics in quiet and dense passages")
struct MusicHapticsQuietPassageTests {
    // MARK: - Whole songs through the analyzer

    @Test("Soft plucks in the intro are not felt in any style; every beat is once the band comes in",
          arguments: MusicHapticsStyle.allCases)
    func quietIntroThenBand(style: MusicHapticsStyle) {
        let song = SyntheticSong.quietIntroThenBand
        let frames = song.play(style: style)

        #expect(frames.taps(from: 0, to: 5).isEmpty)
        #expect(frames.strongestTexture(from: 0, to: 5) < 0.001)
        for beat in song.beats {
            #expect(frames.strongestTap(from: beat, to: beat + 0.1) >= 0.2, "Beat at \(beat) s")
        }
    }

    @Test("One loud kick in a quiet intro is felt alone; the plucks after it stay still until the band comes in",
          arguments: MusicHapticsStyle.allCases)
    func oneLoudKickInTheIntro(style: MusicHapticsStyle) {
        let song = SyntheticSong.quietIntroWithOneKick
        let frames = song.play(style: style)

        #expect(frames.taps(from: 0, to: 5).isEmpty)
        #expect(frames.strongestTap(from: 5, to: 5.1) >= 0.2)
        // The kick rings on for a moment.
        #expect(frames.taps(from: 6, to: 12).isEmpty)
        #expect(frames.strongestTexture(from: 6.5, to: 12) < 0.001)
        for beat in song.beats {
            #expect(frames.strongestTap(from: beat, to: beat + 0.1) >= 0.2, "Beat at \(beat) s")
        }
    }

    @Test("A verse of held pads and soft plucks stays still after a loud chorus",
          arguments: [MusicHapticsStyle.balanced, .immersive, .classic])
    func quietVerseAfterChorus(style: MusicHapticsStyle) {
        let song = SyntheticSong.chorusVerseChorus
        let frames = song.play(style: style)

        #expect(frames.taps(from: 0, to: 3).count >= 3)
        // The last hit of the chorus rings on into the verse.
        #expect(frames.taps(from: 3.8, to: 8).isEmpty)
        #expect(frames.strongestTexture(from: 3.8, to: 8) < 0.001)
        for beat in song.beats where beat >= 8 {
            #expect(frames.strongestTap(from: beat, to: beat + 0.1) >= 0.2, "Beat at \(beat) s")
        }
    }

    @Test("Haptics come and go with the music when it fades in and out",
          arguments: [MusicHapticsStyle.balanced, .immersive, .classic])
    func fades(style: MusicHapticsStyle) throws {
        let song = SyntheticSong.fadeInFadeOut
        let frames = song.play(style: style)
        let taps = frames.taps(from: 0, to: 10)

        // Up to 2.4 s and from 7.6 s on the band is more than 8 dB below its full level.
        let first = try #require(taps.first)
        let last = try #require(taps.last)
        #expect(first.time > 2.4)
        #expect(last.time < 7.6)
        #expect(frames.strongestTexture(from: 0, to: 1.5) < 0.001)
        #expect(frames.strongestTexture(from: 8.5, to: 10) < 0.001)
        #expect(frames.strongestTap(from: 4, to: 6) >= 0.4)
    }

    @Test("Twelve kicks a second come through as their strongest ones, a few more in the livelier styles")
    func denseKicksThinOut() throws {
        var counts: [MusicHapticsStyle: Int] = [:]
        for style in MusicHapticsStyle.allCases {
            let frames = SyntheticSong.doubleKick.play(style: style, genreHint: .rockHipHop)
            let count = frames.taps(from: 1, to: 5).count
            counts[style] = count
            // Classic is the original feel, with a texture that never pauses and every tap it finds.
            guard !style.usesClassicMapping else { continue }
            #expect(count >= 10 && count <= 20, "\(style.rawValue): \(count) taps in 4 s")
            #expect(frames.shareInMotion(from: 1, to: 5) < 0.55, "\(style.rawValue)")
        }
        let subtle = try #require(counts[.subtle])
        let immersive = try #require(counts[.immersive])
        let rhythm = try #require(counts[.rhythmFocus])
        let classic = try #require(counts[.classic])
        #expect(immersive >= subtle)
        #expect(rhythm > subtle)
        #expect(classic > rhythm)
    }

    @Test("A wall of distorted guitars is felt as single hits, not as a rumble",
          arguments: [MusicHapticsStyle.balanced, .immersive])
    func wallOfSound(style: MusicHapticsStyle) {
        let frames = SyntheticSong.wallOfGuitars.play(style: style, genreHint: .rockHipHop)

        #expect(!frames.taps(from: 0, to: 6).isEmpty)
        #expect(frames.taps(from: 0, to: 6).count <= 12)
        #expect(frames.shareInMotion(from: 0.5, to: 6) < 0.35)
    }

    @Test("A quietly mastered band is felt from its first beats when ReplayGain says how loud it is")
    func quietMasterWithReplayGain() {
        let song = SyntheticSong.quietBand
        let tagged = song.play(style: .balanced, track: MusicHapticsTrackInfo(genreHint: .pop, trackGainDB: 6))
        let untagged = song.play(style: .balanced, track: MusicHapticsTrackInfo(genreHint: .pop))

        for (index, beat) in song.beats.enumerated() where index.isMultiple(of: 2) {
            #expect(tagged.strongestTap(from: beat, to: beat + 0.1) >= 0.3, "Kick at \(beat) s")
        }
        // Unknown, it could just as well be the quiet intro of a loud song.
        #expect(untagged.taps(from: 0, to: 3.5).isEmpty)
    }

    @Test("Turning a song down with ReplayGain does not take its haptics away")
    func appliedReplayGain() {
        let full = SyntheticSong.band.play(style: .balanced)
        let turnedDown = SyntheticSong.bandTurnedDownBy9dB
        let told = turnedDown.play(style: .balanced, track: MusicHapticsTrackInfo(genreHint: .pop, programGainDB: -9))
        let untold = turnedDown.play(style: .balanced, track: MusicHapticsTrackInfo(genreHint: .pop))

        for (index, beat) in turnedDown.beats.enumerated() where index.isMultiple(of: 2) {
            let expected = full.strongestTap(from: beat, to: beat + 0.1)
            #expect(expected >= 0.5)
            #expect(abs(told.strongestTap(from: beat, to: beat + 0.1) - expected) < 0.1, "Kick at \(beat) s")
        }
        #expect(untold.taps(from: 0, to: 3.5).isEmpty)
    }

    @Test("Turned down, a soft song is felt as often as before, and not too weakly to be felt",
          arguments: [MusicHapticsStyle.subtle, .classic])
    func lowIntensity(style: MusicHapticsStyle) {
        let track = MusicHapticsTrackInfo(genreHint: .pop, trackGainDB: 6)
        let usual = SyntheticSong.quietBand.play(style: style, track: track, intensity: 0.75).taps(from: 0, to: 3.5)
        let low = SyntheticSong.quietBand.play(style: style, track: track, intensity: 0.2).taps(from: 0, to: 3.5)

        #expect(usual.count >= 5)
        #expect(low.map(\.time) == usual.map(\.time))
        for (weak, strong) in zip(low, usual) {
            #expect(weak.intensity < strong.intensity)
            #expect(weak.intensity > strong.intensity * 0.2 / 0.75 - 0.001)
        }
        #expect(low.filter { $0.intensity > 0.079 }.count >= 3)
    }

    @Test("A soft song is felt gently, but no tap that could be felt is softened away")
    func softening() throws {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 120, level: 0.10)
        restraint.follow(activeRMS: 0.10, kickRise: 0, track: MusicHapticsTrackInfo(), dt: 0.01)
        #expect(restraint.presence > 0.4 && restraint.presence < 0.6)

        func softened(_ intensity: Float, userIntensity: Float) -> Float? {
            restraint.softened(MusicHapticsTransient(kind: .kick, intensity: intensity, sharpness: 0.2), userIntensity: userIntensity)?
                .intensity
        }
        // At the default intensity: about half of its strength, or nothing.
        #expect(abs(try #require(softened(0.6, userIntensity: 0.75)) - 0.6 * restraint.presence) < 0.001)
        #expect(softened(0.12, userIntensity: 0.75) == nil)
        // At 20 % the same hits are kept, and stop getting weaker where they could no longer be felt.
        #expect(abs(try #require(softened(0.12, userIntensity: 0.2)) - 0.08) < 0.001)
        #expect(softened(0.03, userIntensity: 0.2) == nil)
    }

    // MARK: - Judging a moment by the song

    /// Feeds beats or notes that peak at `level` and fade over a quarter second, and returns the presence
    /// after every 10 ms hop. `kick` is how far each of them rises in the kick band.
    private func presenceOverTime(
        in restraint: inout MusicHapticsRestraint,
        seconds: Double,
        level: Float,
        kick: Float = 0,
        track: MusicHapticsTrackInfo = MusicHapticsTrackInfo()
    ) -> [Float] {
        (0..<Int(seconds * 100)).map { hop in
            let sinceBeat = (Double(hop) / 100).truncatingRemainder(dividingBy: 0.5)
            restraint.follow(
                activeRMS: level * Float(exp(-sinceBeat / 0.25)),
                kickRise: sinceBeat < 0.015 ? kick : 0,
                track: track,
                dt: 0.01
            )
            return restraint.presence
        }
    }

    private func strongest(_ presence: [Float], from start: Double, to end: Double) -> Float {
        presence[Int(start * 100)..<min(presence.count, Int(end * 100))].max() ?? 0
    }

    @Test("The first quiet minute of an unknown song stays still; a ballad that never gets loud is then felt gently")
    func quietThroughout() {
        var restraint = MusicHapticsRestraint()
        // Low notes swell a little in the kick band, which does not make them drums.
        let presence = presenceOverTime(in: &restraint, seconds: 150, level: 0.10, kick: 0.035)

        #expect(strongest(presence, from: 0, to: 50) == 0)
        #expect(strongest(presence, from: 80, to: 150) > 0.3)
        #expect(strongest(presence, from: 80, to: 150) < 0.6)
        // Single taps only, the continuous layer stays off.
        #expect(restraint.texturePresence == 0)
    }

    @Test("Soft but steady drums bring a quietly mastered song in within about half a minute")
    func quietMasterWithDrums() {
        var restraint = MusicHapticsRestraint()
        let presence = presenceOverTime(in: &restraint, seconds: 60, level: 0.10, kick: 0.06)

        #expect(strongest(presence, from: 0, to: 15) == 0)
        #expect(strongest(presence, from: 40, to: 60) > 0.75)
    }

    @Test("Full-strength kicks settle within seconds that this is a loud part")
    func moderateMasterWithDrums() {
        var restraint = MusicHapticsRestraint()
        let presence = presenceOverTime(in: &restraint, seconds: 5, level: 0.30, kick: 0.18)

        #expect(strongest(presence, from: 3, to: 5) > 0.95)
    }

    @Test("Loud kicks here and there do not turn a quiet intro into the loud part", arguments: [1, 3, 5])
    func accentsInAQuietIntro(kicksInARow: Int) {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 8, level: 0.13)
        for _ in 0..<2 {
            let kicks = presenceOverTime(in: &restraint, seconds: Double(kicksInARow) * 0.5, level: 0.45, kick: 0.25)
            let after = presenceOverTime(in: &restraint, seconds: 14, level: 0.13)
            #expect(strongest(kicks, from: 0, to: 0.1) > 0.95)
            #expect(strongest(after, from: 1, to: 14) == 0)
        }
    }

    @Test("Loud kicks count for nothing either when the song opens with them or held chords go on under them")
    func accentsOverHeldChords() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 1.5, level: 0.45, kick: 0.25)
        let intro = presenceOverTime(in: &restraint, seconds: 40, level: 0.13)
        #expect(strongest(intro, from: 1, to: 40) == 0)

        func hold(seconds: Int) -> [Float] {
            (0..<seconds * 100).map { _ in
                restraint.follow(activeRMS: 0.15, kickRise: 0, track: MusicHapticsTrackInfo(), dt: 0.01)
                return restraint.presence
            }
        }
        restraint.reset(songLoudness: MusicHapticsSongLoudness())
        #expect(strongest(hold(seconds: 8), from: 0, to: 8) == 0)
        _ = presenceOverTime(in: &restraint, seconds: 0.5, level: 0.27, kick: 0.17)
        #expect(strongest(hold(seconds: 30), from: 3, to: 30) == 0)
    }

    @Test("A band that comes in after a quiet intro counts from its first kick, and a break in it stays still")
    func bandAfterQuietIntro() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 20, level: 0.08)
        let entrance = presenceOverTime(in: &restraint, seconds: 8, level: 0.30, kick: 0.18)
        let quietBreak = presenceOverTime(in: &restraint, seconds: 10, level: 0.10)
        let back = presenceOverTime(in: &restraint, seconds: 1, level: 0.30, kick: 0.18)

        #expect(strongest(entrance, from: 0, to: 0.1) > 0.9)
        #expect(strongest(quietBreak, from: 1, to: 10) == 0)
        #expect(strongest(back, from: 0, to: 0.1) > 0.95)
    }

    @Test("What comes in with a loud hit and stays up is the loud part, even without drums")
    func entranceWithoutDrums() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 8, level: 0.08)
        _ = presenceOverTime(in: &restraint, seconds: 0.5, level: 0.32, kick: 0.20)
        for _ in 0..<3_000 { restraint.follow(activeRMS: 0.26, kickRise: 0, track: MusicHapticsTrackInfo(), dt: 0.01) }

        #expect(restraint.songLoudness.isSettled)
        #expect(restraint.presence > 0.95)
    }

    @Test("The song fading out underneath says nothing about the one coming in")
    func crossfade() {
        var restraint = MusicHapticsRestraint()
        let blending = MusicHapticsTrackInfo(isBlending: true)
        _ = presenceOverTime(in: &restraint, seconds: 6, level: 0.50, kick: 0.25, track: blending)
        #expect(restraint.songLoudness.loudLevel == 0)
        let intro = presenceOverTime(in: &restraint, seconds: 30, level: 0.13)
        #expect(strongest(intro, from: 1, to: 30) == 0)

        // Told by ReplayGain, a soft song is felt as soon as the loud one is gone.
        restraint.reset(songLoudness: MusicHapticsSongLoudness())
        _ = presenceOverTime(in: &restraint, seconds: 6, level: 0.50, kick: 0.25, track: blending)
        let soft = MusicHapticsTrackInfo(trackGainDB: 5)
        let song = presenceOverTime(in: &restraint, seconds: 10, level: 0.13, kick: 0.05, track: soft)
        #expect(strongest(song, from: 5, to: 10) > 0.5)
    }

    @Test("Two quiet minutes after a loud part stay still, and the next loud part counts at once")
    func quietAfterLoud() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 20, level: 0.50, kick: 0.20)
        let quiet = presenceOverTime(in: &restraint, seconds: 120, level: 0.17)
        let loud = presenceOverTime(in: &restraint, seconds: 1, level: 0.50, kick: 0.20)

        #expect(strongest(quiet, from: 1, to: 120) < 0.05)
        #expect(strongest(loud, from: 0, to: 0.1) == 1)
    }

    @Test("One loud accent does not set the bar for the rest of the song")
    func loudAccent() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 1.5, level: 0.60, kick: 0.30)
        let rest = presenceOverTime(in: &restraint, seconds: 50, level: 0.30, kick: 0.12)

        #expect(strongest(rest, from: 35, to: 50) > 0.95)
    }

    @Test("With ReplayGain a quiet intro stays still for as long as it lasts", arguments: [-10.0, -8, -6, -4])
    func taggedQuietIntro(gain: Double) {
        let track = MusicHapticsTrackInfo(trackGainDB: gain)
        var restraint = MusicHapticsRestraint()
        let intro = presenceOverTime(in: &restraint, seconds: 130, level: 0.13, track: track)
        #expect(strongest(intro, from: 0, to: 130) == 0)

        let band = presenceOverTime(in: &restraint, seconds: 10, level: 0.45, kick: 0.20, track: track)
        #expect(strongest(band, from: 0, to: 0.1) > 0.9)
        #expect(restraint.songLoudness.isSettled)
    }

    @Test("Even after five quiet minutes a loud tag still counts, and a wrong one does not switch the song off")
    func tagAfterMinutesOfQuiet() {
        let track = MusicHapticsTrackInfo(trackGainDB: -8)
        var restraint = MusicHapticsRestraint()
        let quiet = presenceOverTime(in: &restraint, seconds: 300, level: 0.11, track: track)
        #expect(strongest(quiet, from: 0, to: 300) == 0)

        // Nothing in this song comes near what its tag tells: 9 dB lie between the two.
        restraint.reset(songLoudness: MusicHapticsSongLoudness())
        let mistagged = presenceOverTime(in: &restraint, seconds: 240, level: 0.20, kick: 0.10, track: track)
        #expect(strongest(mistagged, from: 230, to: 240) > 0.5)
    }

    @Test("A song that plays at the average its ReplayGain tag tells is known within seconds, drums or not")
    func taggedSongIsKnownByItsAverage() {
        // Its loud parts reach only half the level the tag lets one expect.
        let track = MusicHapticsTrackInfo(trackGainDB: -4)
        var restraint = MusicHapticsRestraint()
        let presence = presenceOverTime(in: &restraint, seconds: 15, level: 0.24, track: track)
        #expect(strongest(presence, from: 0, to: 2) < 0.6)
        #expect(strongest(presence, from: 12, to: 15) > 0.95)

        var untagged = MusicHapticsRestraint()
        let unknown = presenceOverTime(in: &untagged, seconds: 15, level: 0.24)
        #expect(strongest(unknown, from: 12, to: 15) < 0.1)
    }

    @Test("Acoustic genres are expected to be softer")
    func acousticGenres() {
        func firstSecond(_ hint: MusicHapticsGenreHint) -> Float {
            var restraint = MusicHapticsRestraint()
            let track = MusicHapticsTrackInfo(genreHint: hint)
            let presence = presenceOverTime(in: &restraint, seconds: 1, level: 0.16, track: track)
            return strongest(presence, from: 0, to: 1)
        }
        #expect(firstSecond(.classicalOrchestral) > 0.5)
        #expect(firstSecond(.balladAcoustic) > 0.5)
        #expect(firstSecond(.pop) == 0)
        #expect(firstSecond(.unknown) == 0)
    }

    @Test("A tap holds back the ones right after it, each weighed against its own kind")
    func afterFeel() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 5, level: 0.50, kick: 0.20)
        restraint.follow(activeRMS: 0.50, kickRise: 0, track: MusicHapticsTrackInfo(), dt: 0.01)
        #expect(restraint.presence == 1)

        func passes(_ kind: MusicHapticsTransient.Kind, _ intensity: Float) -> Bool {
            restraint.passing(
                MusicHapticsTransient(kind: kind, intensity: intensity, sharpness: 0.5),
                params: MusicHapticsStyle.rhythmFocus.parameters,
                userIntensity: 1
            ) != nil
        }
        #expect(passes(.kick, 0.25))
        restraint.felt(MusicHapticsTransient(kind: .kick, intensity: 0.6, sharpness: 0.2), userIntensity: 1)
        #expect(!passes(.kick, 0.25))
        #expect(passes(.kick, 0.5))
        // A hi-hat is never as strong as a kick. At 0.25 it is a clear one and still comes through.
        #expect(passes(.hiHat, 0.25))
        #expect(!passes(.hiHat, 0.1))

        // Half a second later the kick has worn off.
        for _ in 0..<50 { restraint.follow(activeRMS: 0.50, kickRise: 0, track: MusicHapticsTrackInfo(), dt: 0.01) }
        #expect(passes(.kick, 0.25))
    }

    // MARK: - What is kept of a song

    /// A song whose loud parts are moderate, heard long enough to be known.
    private func knownSong() -> MusicHapticsSongLoudness {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 20, level: 0.30, kick: 0.18)
        return restraint.songLoudness
    }

    @Test("After a pause or a seek the song is still known, a new song is not")
    func resumeKeepsWhatWasHeard() {
        let song = knownSong()
        #expect(song.isSettled)

        var resumed = MusicHapticsRestraint()
        resumed.reset(songLoudness: song.resumed(at: 90))
        let loudPart = presenceOverTime(in: &resumed, seconds: 1, level: 0.30, kick: 0.18)
        #expect(strongest(loudPart, from: 0, to: 0.1) == 1)

        resumed.reset(songLoudness: song.resumed(at: 5))
        let quietVerse = presenceOverTime(in: &resumed, seconds: 5, level: 0.12)
        #expect(strongest(quietVerse, from: 0, to: 5) == 0)

        var next = MusicHapticsRestraint()
        let newSong = presenceOverTime(in: &next, seconds: 1, level: 0.30, kick: 0.18)
        #expect(strongest(newSong, from: 0, to: 0.1) < 0.3)
    }

    @Test("Playing a quiet intro over and over does not make it a quiet song")
    func rewindingTheIntro() {
        var restraint = MusicHapticsRestraint()
        for _ in 0..<4 {
            // Low notes that pass for soft kicks don't either.
            let intro = presenceOverTime(in: &restraint, seconds: 20, level: 0.10, kick: 0.06)
            #expect(strongest(intro, from: 0, to: 20) == 0)
            restraint.reset(songLoudness: restraint.songLoudness.resumed(at: 0))
        }
    }

    /// Plays a soft song in stretches of `on` seconds, `skipped` seconds apart, the way it is heard while
    /// the app comes and goes, and returns the second of the song in which it is first felt.
    private func firstFelt(on: Double, skipped: Double) -> Double? {
        var loudness = MusicHapticsSongLoudness()
        var start = 0.0
        while start < 300 {
            var restraint = MusicHapticsRestraint()
            restraint.reset(songLoudness: loudness.resumed(at: start))
            let presence = presenceOverTime(in: &restraint, seconds: on, level: 0.10, kick: 0.035)
            if let hop = presence.firstIndex(where: { $0 > 0.3 }) { return start + Double(hop) / 100 }
            loudness = restraint.songLoudness
            start += on + skipped
        }
        return nil
    }

    @Test("Pausing a soft song does not start the wait for its loud parts over")
    func pausingASoftSong() throws {
        let inOneGo = try #require(firstFelt(on: 300, skipped: 0))
        #expect(inOneGo > 50 && inOneGo < 75)
        for on in [10.0, 20, 40] {
            let inStretches = try #require(firstFelt(on: on, skipped: 0), "\(on) s at a time")
            #expect(abs(inStretches - inOneGo) < 2, "\(on) s at a time")
        }
        // Three glances of 20 s with a minute in between are enough.
        #expect(try #require(firstFelt(on: 20, skipped: 60)) < 180)
    }

    @Test("Well into a song the wait is short, but a quiet bridge still stays still at first")
    func joinedInTheMiddle() {
        var restraint = MusicHapticsRestraint()
        restraint.reset(songLoudness: MusicHapticsSongLoudness().resumed(at: 120))
        let presence = presenceOverTime(in: &restraint, seconds: 30, level: 0.10, kick: 0.035)
        #expect(strongest(presence, from: 0, to: 12) == 0)
        #expect(strongest(presence, from: 24, to: 30) > 0.3)

        // Ten seconds in, it could still be the intro.
        restraint.reset(songLoudness: MusicHapticsSongLoudness().resumed(at: 10))
        let early = presenceOverTime(in: &restraint, seconds: 30, level: 0.10, kick: 0.035)
        #expect(strongest(early, from: 0, to: 30) == 0)
    }

    @Test("A pause right after a loud kick in a quiet intro does not make the kick count")
    func pausingAfterAnAccent() {
        var restraint = MusicHapticsRestraint()
        _ = presenceOverTime(in: &restraint, seconds: 8, level: 0.13)
        _ = presenceOverTime(in: &restraint, seconds: 0.5, level: 0.45, kick: 0.25)
        restraint.reset(songLoudness: restraint.songLoudness.resumed(at: 8.5))
        let after = presenceOverTime(in: &restraint, seconds: 30, level: 0.13)
        #expect(strongest(after, from: 0, to: 30) == 0)
    }

    @Test("Switching styles keeps what is known about the song, resetting the analyzer drops it")
    func analyzerHandsSongLoudnessOver() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        #expect(analyzer.songLoudness == MusicHapticsSongLoudness())
        _ = SyntheticSong.band.play(style: .balanced, through: analyzer)
        let heard = analyzer.songLoudness
        #expect(heard != MusicHapticsSongLoudness())

        let silence = [Float](repeating: 0, count: 2048)
        let classic = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .classic)
        _ = analyzer.analyzeWindow(silence, sampleRate: 48_000, deltaTime: 0.02, configuration: classic)
        #expect(analyzer.songLoudness.heardSeconds == heard.heardSeconds)
        #expect(analyzer.songLoudness.loudLevel == heard.loudLevel)

        analyzer.reset(songLoudness: heard)
        #expect(analyzer.songLoudness == heard)
        analyzer.reset()
        #expect(analyzer.songLoudness == MusicHapticsSongLoudness())
    }

    @Test("A song that comes back is known from its first note")
    func songMemory() {
        let known = knownSong()
        var memory = MusicHapticsSongMemory()
        memory.startSong(id: "harbour")
        memory.update(known, generation: memory.generation)

        // A song heard too briefly to be known is not kept.
        memory.startSong(id: "lantern")
        #expect(memory.current == MusicHapticsSongLoudness())
        var brief = MusicHapticsRestraint()
        _ = presenceOverTime(in: &brief, seconds: 3, level: 0.10)
        memory.update(brief.songLoudness, generation: memory.generation)

        // The worker may still deliver a measurement of the song before.
        let lantern = memory.generation
        memory.startSong(id: "harbour")
        memory.update(brief.songLoudness, generation: lantern)
        #expect(memory.current == known.resumed(at: 0))
        memory.resumeSong(at: 40)
        #expect(memory.current == known.resumed(at: 0).resumed(at: 40))

        memory.startSong(id: "lantern")
        #expect(memory.current == MusicHapticsSongLoudness())
        memory.startSong(id: nil)
        #expect(memory.current == MusicHapticsSongLoudness())
    }

    @Test("Only the songs heard last are remembered")
    func songMemoryIsBounded() {
        let known = knownSong()
        var memory = MusicHapticsSongMemory()
        for index in 0..<60 {
            memory.startSong(id: "song \(index)")
            memory.update(known, generation: memory.generation)
        }
        memory.startSong(id: "song 58")
        #expect(memory.current == known.resumed(at: 0))
        memory.startSong(id: "song 3")
        #expect(memory.current == MusicHapticsSongLoudness())
    }

    @Test("ReplayGain only ever lowers what is expected of a song, and odd values are ignored")
    func trackInfo() throws {
        func loudLevel(_ gain: Double?) -> Float? { MusicHapticsTrackInfo(trackGainDB: gain).loudLevel }
        #expect(loudLevel(nil) == nil)
        #expect(loudLevel(0) == nil)
        #expect(loudLevel(.nan) == nil)
        #expect(loudLevel(-90) == nil)
        #expect(loudLevel(-9) == MusicHapticsRestraint.fullScaleLoudLevel)
        let quieter = try #require(loudLevel(6))
        let louder = try #require(loudLevel(3))
        #expect(quieter > 0.12 && quieter < 0.15)
        #expect(louder > quieter)
        #expect(MusicHapticsTrackInfo(trackGainDB: nil).averageLevel == nil)
        #expect(abs(try #require(MusicHapticsTrackInfo(trackGainDB: 2).averageLevel) - 0.1) < 0.0001)

        func volume(_ gain: Double?) -> Float { MusicHapticsTrackInfo(programGainDB: gain).programVolume }
        #expect(volume(nil) == 1)
        #expect(volume(.infinity) == 1)
        #expect(abs(volume(-6) - 0.501) < 0.001)
        #expect(volume(-300) > 0)
    }
}

/// The Settings preview has to be felt when nothing else is (#626).
@Suite("Music Haptics preview over running music")
struct MusicHapticsRecentFeelTests {
    private func frame(taps: Int = 0, texture: Float = 0) -> MusicHapticsFrame {
        MusicHapticsFrame(
            continuousIntensity: texture,
            continuousSharpness: 0.2,
            transients: (0..<taps).map { _ in MusicHapticsTransient(kind: .kick, intensity: 0.4, sharpness: 0.2) },
            bandEnergies: .zero,
            beatConfidence: 0,
            estimatedBPM: nil,
            isSilent: false
        )
    }

    @Test("Music counts as felt for two seconds after its last tap or texture, a still passage does not")
    func recentFeel() {
        var feel = MusicHapticsRecentFeel()
        #expect(!feel.isFelt(at: 100))
        for hop in 0..<500 { feel.note(frame(), at: 100 + Double(hop) / 100) }
        #expect(!feel.isFelt(at: 105))

        // Haptics are handed over a little ahead of time.
        feel.note(frame(taps: 1), at: 105.3)
        #expect(feel.isFelt(at: 105))
        #expect(feel.isFelt(at: 107.2))
        #expect(!feel.isFelt(at: 107.4))

        feel.note(frame(texture: 0.01), at: 108)
        #expect(!feel.isFelt(at: 108))
        feel.note(frame(texture: 0.05), at: 108)
        #expect(feel.isFelt(at: 109.9))
        feel.note(frame(taps: 1), at: 107)
        #expect(feel.isFelt(at: 109.9))
    }
}

// MARK: - Fixtures

private struct HapticFrame {
    let time: Double
    let frame: MusicHapticsFrame
}

private struct TimedTap {
    let time: Double
    let intensity: Float
}

private extension [HapticFrame] {
    func taps(from start: Double, to end: Double) -> [TimedTap] {
        filter { $0.time >= start && $0.time < end }.flatMap { entry in
            entry.frame.transients.map { TimedTap(time: entry.time, intensity: $0.intensity) }
        }
    }

    func strongestTap(from start: Double, to end: Double) -> Float {
        taps(from: start, to: end).map(\.intensity).max() ?? 0
    }

    func strongestTexture(from start: Double, to end: Double) -> Float {
        filter { $0.time >= start && $0.time < end }.map(\.frame.continuousIntensity).max() ?? 0
    }

    /// Share of the time the motor runs: a tap rings for 20 ms or as long as its body, and the
    /// continuous layer counts from the level the driver plays.
    func shareInMotion(from start: Double, to end: Double) -> Double {
        var ringsUntil = -1.0
        var moving = 0
        let span = filter { $0.time >= start && $0.time < end }
        for entry in span {
            for tap in entry.frame.transients {
                ringsUntil = Swift.max(ringsUntil, entry.time + Swift.max(0.02, tap.bodyDuration))
            }
            if entry.frame.continuousIntensity >= 0.015 || entry.time < ringsUntil { moving += 1 }
        }
        return Double(moving) / Double(Swift.max(1, span.count))
    }
}

/// A mono 48 kHz song put together from a few instruments, and where its beats fall.
private struct SyntheticSong {
    private static let sampleRate = 48_000.0

    private var samples: [Float]
    private(set) var beats: [Double] = []

    init(seconds: Double) {
        samples = Array(repeating: 0, count: Int(seconds * Self.sampleRate))
    }

    // MARK: Songs

    static let quietIntroThenBand: SyntheticSong = {
        var song = SyntheticSong(seconds: 8)
        song.addPicking(at: 0.1, seconds: 4.8, amplitude: 0.16, step: 0.375)
        song.addTones([(110, 0.02), (164.8, 0.015), (220, 0.015)], at: 0, seconds: 5)
        song.addBand(at: 5, seconds: 3)
        return song
    }()

    static let quietIntroWithOneKick: SyntheticSong = {
        var song = SyntheticSong(seconds: 13.5)
        song.addPicking(at: 0.1, seconds: 11.8, amplitude: 0.16, step: 0.375)
        song.addTones([(110, 0.02), (164.8, 0.015), (220, 0.015)], at: 0, seconds: 12)
        song.addKick(at: 5, amplitude: 0.6)
        song.addBand(at: 12, seconds: 1.5)
        return song
    }()

    static let chorusVerseChorus: SyntheticSong = {
        var song = SyntheticSong(seconds: 10)
        song.addBand(at: 0, seconds: 3)
        song.addTones([(110, 0.07), (164.8, 0.06), (220, 0.05), (329.6, 0.03)], at: 3, seconds: 5)
        song.addPicking(at: 3.3, seconds: 4.6, amplitude: 0.10, step: 0.5)
        song.addBand(at: 8, seconds: 2)
        return song
    }()

    static let fadeInFadeOut: SyntheticSong = {
        var song = SyntheticSong(seconds: 10)
        song.addBand(at: 0, seconds: 10)
        for index in song.samples.indices {
            let time = Double(index) / SyntheticSong.sampleRate
            let fadeIn = min(1, time / 4)
            let fadeOut = min(1, (10 - time) / 4)
            song.samples[index] *= Float(fadeIn * fadeIn * fadeOut * fadeOut)
        }
        return song
    }()

    /// Every third kick is accented.
    static let doubleKick: SyntheticSong = {
        var song = SyntheticSong(seconds: 5)
        song.addTones([(70.3, 0.16), (210.9, 0.13), (445.3, 0.09), (890.6, 0.06)], at: 0, seconds: 5)
        for index in 0..<59 {
            song.addKick(at: Double(index) / 12, amplitude: index.isMultiple(of: 3) ? 0.55 : 0.40)
        }
        return song
    }()

    /// Power chords clipped into a wall, changing every second and a half.
    static let wallOfGuitars: SyntheticSong = {
        var song = SyntheticSong(seconds: 6)
        for (index, root) in [82.4, 98.0, 73.4, 110.0].enumerated() {
            let step = 2 * Double.pi * root
            song.add(at: Double(index) * 1.5, seconds: 1.5) { time in
                let phase = step * time
                var chord = sin(phase) + 0.8 * sin(1.498 * phase)
                chord += 0.7 * sin(2.004 * phase) + 0.5 * sin(2.99 * phase)
                chord += 0.4 * sin(4.01 * phase)
                return SyntheticSong.ramp(time, of: 1.5, seconds: 0.004) * 0.42 * tanh(1.6 * chord)
            }
        }
        return song
    }()

    static let band = playingBand(level: 1)
    static let bandTurnedDownBy9dB = playingBand(level: pow(10.0, -9.0 / 20.0))
    /// The same band around -26 dBFS.
    static let quietBand = playingBand(level: 0.26)

    private static func playingBand(level: Double) -> SyntheticSong {
        var song = SyntheticSong(seconds: 3.5)
        song.addBand(at: 0.3, seconds: 3.2, level: level)
        return song
    }

    // MARK: Playing

    /// Slides the analysis window over the song in 10 ms hops, the way the playback worker does.
    func play(
        style: MusicHapticsStyle,
        genreHint: MusicHapticsGenreHint = .pop,
        track: MusicHapticsTrackInfo? = nil,
        intensity: Double = 0.85,
        through analyzer: MusicHapticsAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
    ) -> [HapticFrame] {
        var configuration = MusicHapticsConfiguration(isEnabled: true, intensity: intensity, style: style, genreHint: genreHint)
        if let track { configuration.track = track }
        let window = analyzer.fftSize
        return samples.withUnsafeBufferPointer { all in
            stride(from: window, through: all.count, by: 480).map { end in
                let frame = analyzer.analyzeWindow(
                    UnsafeBufferPointer(rebasing: all[(end - window)..<end]),
                    sampleRate: Self.sampleRate,
                    deltaTime: 0.01,
                    configuration: configuration
                )
                return HapticFrame(time: Double(end) / Self.sampleRate, frame: frame)
            }
        }
    }

    // MARK: Instruments

    /// Bass and guitars under a kick on one and three and a snare on two and four, 120 beats a minute.
    private mutating func addBand(at start: Double, seconds: Double, level: Double = 1) {
        let chord = [(70.3, 0.16), (210.9, 0.13), (445.3, 0.09), (890.6, 0.06)]
        addTones(chord.map { ($0.0, $0.1 * level) }, at: start, seconds: seconds)
        var offset = 0.0
        var isKick = true
        while offset < seconds - 0.05 {
            if isKick {
                addKick(at: start + offset, amplitude: 0.6 * level)
            } else {
                addSnare(at: start + offset, amplitude: 0.45 * level)
            }
            beats.append(start + offset)
            isKick.toggle()
            offset += 0.5
        }
    }

    private mutating func addKick(at start: Double, amplitude: Double) {
        var phase = 0.0
        add(at: start, seconds: 0.22) { time in
            phase += 2 * .pi * (50 + 60 * exp(-time / 0.03)) / Self.sampleRate
            return amplitude * min(1, time / 0.002) * exp(-time / 0.07) * sin(phase)
        }
    }

    private mutating func addSnare(at start: Double, amplitude: Double) {
        var noise = Noise(seed: 7)
        add(at: start, seconds: 0.2) { time in
            let wires = noise.next() * exp(-time / 0.05)
            let skin = 0.6 * sin(2 * .pi * 190 * time) * exp(-time / 0.045)
            return amplitude * (wires + skin) * min(1, time / 0.001)
        }
    }

    /// A clean guitar picking through a chord: a short scrape, then a few fading partials.
    private mutating func addPicking(at start: Double, seconds: Double, amplitude: Double, step: Double) {
        let notes = [220.0, 261.6, 329.6, 392.0, 440.0, 329.6, 246.9, 293.7]
        var index = 0
        while Double(index) * step < seconds - 0.05 {
            let note = 2 * Double.pi * notes[index % notes.count]
            var noise = Noise(seed: UInt64(3 + index))
            add(at: start + Double(index) * step, seconds: 1.2) { time in
                var value = 0.5 * noise.next() * exp(-time / 0.004)
                for partial in 1...5 {
                    let order = Double(partial)
                    value += sin(note * order * time) * exp(-time * (1.5 + 1.5 * order)) / order
                }
                return amplitude * value
            }
            index += 1
        }
    }

    private mutating func addTones(_ tones: [(Double, Double)], at start: Double, seconds: Double) {
        for (frequency, amplitude) in tones {
            let step = 2 * Double.pi * frequency
            add(at: start, seconds: seconds) { time in
                Self.ramp(time, of: seconds, seconds: 0.005) * amplitude * sin(step * time)
            }
        }
    }

    private static func ramp(_ time: Double, of length: Double, seconds: Double) -> Double {
        min(1, time / seconds, max(0, (length - time) / seconds))
    }

    private mutating func add(at start: Double, seconds: Double, wave: (Double) -> Double) {
        let first = Int(start * Self.sampleRate)
        let count = min(Int(seconds * Self.sampleRate), samples.count - first)
        guard count > 0 else { return }
        for index in 0..<count {
            samples[first + index] += Float(wave(Double(index) / Self.sampleRate))
        }
    }

    /// The same white noise on every run.
    private struct Noise {
        private var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(Int64(bitPattern: state) >> 40) / Double(1 << 23)
        }
    }
}
