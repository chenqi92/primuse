import Foundation
import Testing
@testable import PrimuseKit

@Suite("Music Haptics Analyzer")
struct MusicHapticsAnalyzerTests {
    private let sampleRate = 48_000.0
    private let hopDuration = 0.01

    private func makeSine(frequency: Double, amplitude: Float, count: Int, phaseOffset: Double = 0) -> [Float] {
        (0..<count).map { idx in
            Float(Double(amplitude) * sin(2.0 * .pi * frequency * Double(idx) / sampleRate + phaseOffset))
        }
    }

    private func makeMixed(_ components: [(frequency: Double, amplitude: Float)], count: Int) -> [Float] {
        var samples = Array(repeating: Float(0), count: count)
        for comp in components {
            let phaseStep = 2.0 * .pi * comp.frequency / sampleRate
            for i in 0..<count {
                samples[i] += Float(Double(comp.amplitude) * sin(phaseStep * Double(i)))
            }
        }
        return samples
    }

    private func makeBroadbandBurst(lowFreqs: [Double], amplitude: Float, count: Int, seed: UInt64 = 42) -> [Float] {
        var samples = makeMixed(lowFreqs.map { ($0, amplitude) }, count: count)
        var state = seed
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let rand = Float(Int64(bitPattern: state) >> 40) / Float(1 << 23)
            samples[i] += rand * (amplitude * 0.28)
        }
        return samples
    }

    /// Generates a broadband high-frequency metallic cymbal/hi-hat burst (`> 3.5 kHz`) via 2nd-order
    /// high-pass differentiation plus dense metallic partials so HPSS isolates crisp high percussion.
    private func makeHiHatBurst(amplitude: Float, count: Int, seed: UInt64 = 99) -> [Float] {
        var state = seed
        var white = Array(repeating: Float(0), count: count)
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            white[i] = (Float(Int64(bitPattern: state) >> 40) / Float(1 << 23)) * amplitude * 0.45
        }
        var out = Array(repeating: Float(0), count: count)
        for i in 2..<count {
            out[i] = (white[i] - 1.65 * white[i - 1] + 0.72 * white[i - 2]) * 0.65
        }
        return out
    }

    @Test("Silence and disabled state produce zero haptic output without phantom buzz")
    func silenceAndDisabled() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let silence = Array(repeating: Float(0), count: 2048)
        let enabledConfig = MusicHapticsConfiguration(isEnabled: true, intensity: 0.8, style: .balanced)

        let frame = analyzer.analyzeWindow(silence, sampleRate: sampleRate, deltaTime: hopDuration, configuration: enabledConfig)
        #expect(frame.isSilent)
        #expect(frame.continuousIntensity == 0)
        #expect(frame.transients.isEmpty)

        let loudBass = makeSine(frequency: 65, amplitude: 0.6, count: 2048)
        let disabledConfig = MusicHapticsConfiguration(isEnabled: false, intensity: 1.0, style: .immersive)
        let disabledFrame = analyzer.analyzeWindow(loudBass, sampleRate: sampleRate, deltaTime: hopDuration, configuration: disabledConfig)
        #expect(disabledFrame == .silent)

        let zeroConfig = MusicHapticsConfiguration(isEnabled: true, intensity: 0.0, style: .balanced)
        let zeroFrame = analyzer.analyzeWindow(loudBass, sampleRate: sampleRate, deltaTime: hopDuration, configuration: zeroConfig)
        #expect(zeroFrame == .silent)
    }

    @Test("Harmonic bass entrance swells smoothly with low sharpness while high frequencies raise sharpness")
    func continuousTextureAndSpectralSharpness() {
        let bassAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let brightAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let config = MusicHapticsConfiguration(
            isEnabled: true,
            intensity: 0.90,
            style: .immersive,
            genreHint: .classicalOrchestral
        )

        let bassWindow = makeSine(frequency: 65, amplitude: 0.45, count: 2048)
        let brightWindow = makeMixed([(3200, 0.25), (5200, 0.20)], count: 2048)

        var bassFrame: MusicHapticsFrame = .silent
        var brightFrame: MusicHapticsFrame = .silent
        for _ in 0..<35 {
            bassFrame = bassAnalyzer.analyzeWindow(bassWindow, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
            brightFrame = brightAnalyzer.analyzeWindow(brightWindow, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }

        #expect(!bassFrame.isSilent)
        #expect(bassFrame.continuousIntensity > 0.15)
        #expect(bassFrame.bandEnergies.low > bassFrame.bandEnergies.high)
        #expect(brightFrame.bandEnergies.high > brightFrame.bandEnergies.low)
        #expect(brightFrame.continuousSharpness > bassFrame.continuousSharpness + 0.12)
    }

    @Test("Beat-gap gate prevents continuous buzz between beats on rhythmic pop tracks with steady bass")
    func beatGapGateSuppressesContinuousBuzz() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let config = MusicHapticsConfiguration(
            isEnabled: true,
            intensity: 0.85,
            style: .balanced,
            genreHint: .pop
        )

        // Constant pop harmonic bed (sustained bass + synth pad) that previously caused non-stop buzzing.
        let steadyPopBed = makeMixed([(65, 0.26), (220, 0.16), (440, 0.10)], count: 2048)
        let kickBurst = makeBroadbandBurst(lowFreqs: [52, 78, 108], amplitude: 0.55, count: 2048, seed: 7)
        let snareBurst = makeMixed([(340, 0.30), (920, 0.28), (2400, 0.28), (4800, 0.24)], count: 2048)

        // Simulate 4 seconds of 120 BPM pop (100 hops/sec, beat every 50 hops = 500 ms).
        var offBeatContinuousSamples: [Float] = []
        var emittedKicks = 0
        var emittedSnares = 0
        for hop in 0..<400 {
            let phase = hop % 100
            let window: [Float]
            if phase == 10 {
                window = zip(steadyPopBed, kickBurst).map(+)
            } else if phase == 60 {
                window = zip(steadyPopBed, snareBurst).map(+)
            } else {
                window = steadyPopBed
            }
            let frame = analyzer.analyzeWindow(window, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
            for t in frame.transients {
                if t.kind == .kick { emittedKicks += 1 }
                if t.kind == .snare { emittedSnares += 1 }
            }
            // Measure off-beat gap in the second half once adaptive floor & rhythmic gate engage.
            if hop >= 220 && (phase >= 32 && phase <= 52) {
                offBeatContinuousSamples.append(frame.continuousIntensity)
            }
        }

        let meanOffBeatBuzz = offBeatContinuousSamples.reduce(0, +) / Float(max(1, offBeatContinuousSamples.count))
        #expect(emittedKicks >= 3)
        #expect(emittedSnares >= 3)
        #expect(meanOffBeatBuzz < 0.08)
    }

    @Test("Kick, punch, snare, and hi-hat classify into distinct sharpness tiers and attach short decaying body")
    func transientClassification() {
        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.9, style: .rhythmFocus)
        let quietBed = makeSine(frequency: 440, amplitude: 0.015, count: 2048)

        // 1. Kick onset (28-125 Hz broadband burst)
        let kickAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        for _ in 0..<12 {
            _ = kickAnalyzer.analyzeWindow(quietBed, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }
        let kickBurst = makeBroadbandBurst(lowFreqs: [52, 76, 105], amplitude: 0.50, count: 2048, seed: 11)
        let kickFrame = kickAnalyzer.analyzeWindow(kickBurst, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let kick = kickFrame.transients.first
        #expect(kick?.kind == .kick)
        #expect((kick?.bodyDuration ?? 0) >= 0.025 && (kick?.bodyDuration ?? 0) <= 0.080)
        let kickSharpness = kick?.sharpness ?? 1

        // 2. Punch onset (125-460 Hz tom/slap burst)
        let punchAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        for _ in 0..<12 {
            _ = punchAnalyzer.analyzeWindow(quietBed, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }
        let punchBurst = makeMixed([(165, 0.34), (240, 0.34), (330, 0.28), (420, 0.20)], count: 2048)
        let punchFrame = punchAnalyzer.analyzeWindow(punchBurst, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let punch = punchFrame.transients.first
        #expect(punch?.kind == .punch)
        let punchSharpness = punch?.sharpness ?? 0

        // 3. Snare onset (mid + high burst)
        let snareAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        for _ in 0..<12 {
            _ = snareAnalyzer.analyzeWindow(quietBed, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }
        let snareBurst = makeMixed([(580, 0.30), (1150, 0.32), (2400, 0.28), (4800, 0.22)], count: 2048)
        let snareFrame = snareAnalyzer.analyzeWindow(snareBurst, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let snare = snareFrame.transients.first
        #expect(snare?.kind == .snare)
        let snareSharpness = snare?.sharpness ?? 0

        // 4. Hi-hat onset (broadband high-pass percussive burst)
        let hatAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        for _ in 0..<12 {
            _ = hatAnalyzer.analyzeWindow(quietBed, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }
        // As loud as in a full-scale master: a soft one could belong to a quiet intro, which stays still.
        let hatBurst = makeHiHatBurst(amplitude: 1.0, count: 2048, seed: 55)
        let hatFrame = hatAnalyzer.analyzeWindow(hatBurst, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let hat = hatFrame.transients.first
        #expect(hat?.kind == .hiHat)
        #expect((hat?.bodyDuration ?? 1) == 0)
        let hatSharpness = hat?.sharpness ?? 0

        #expect(kickSharpness < punchSharpness)
        #expect(punchSharpness < snareSharpness)
        #expect(snareSharpness < hatSharpness)
    }

    @Test("Ballad/ambient adaptation suppresses noisy hi-hat ticks while classical preserves dynamic swell")
    func genreAdaptiveProfiles() {
        let quietBed = makeSine(frequency: 330, amplitude: 0.015, count: 2048)
        let hatBurst = makeHiHatBurst(amplitude: 1.0, count: 2048, seed: 77)

        let balladAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let balladCfg = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .balanced, genreHint: .balladAcoustic)
        for _ in 0..<12 {
            _ = balladAnalyzer.analyzeWindow(quietBed, sampleRate: sampleRate, deltaTime: hopDuration, configuration: balladCfg)
        }
        let balladHat = balladAnalyzer.analyzeWindow(hatBurst, sampleRate: sampleRate, deltaTime: hopDuration, configuration: balladCfg)
        #expect(balladHat.detectedGenreProfile == .balladAmbient)
        #expect(balladHat.transients.isEmpty)

        let popAnalyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let popCfg = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .rhythmFocus, genreHint: .electronicDance)
        for _ in 0..<12 {
            _ = popAnalyzer.analyzeWindow(quietBed, sampleRate: sampleRate, deltaTime: hopDuration, configuration: popCfg)
        }
        let popHat = popAnalyzer.analyzeWindow(hatBurst, sampleRate: sampleRate, deltaTime: hopDuration, configuration: popCfg)
        #expect(popHat.transients.first?.kind == .hiHat)
    }

    @Test("Neural guidance integrates cleanly when provided and resets safely")
    func neuralGuidanceSynergy() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .balanced)
        let quietBed = makeSine(frequency: 280, amplitude: 0.02, count: 2048)
        let guidance = MusicHapticsNeuralGuidance(
            kickAccent: 0.92,
            snareCrisp: 0.15,
            groovePulse: 0.85,
            harmonicSwell: 0.78,
            rhythmicPopWeight: 0.10,
            rockHipHopWeight: 0.08,
            classicalAcousticWeight: 0.72,
            balladAmbientWeight: 0.10,
            confidence: 0.92
        )

        var last: MusicHapticsFrame = .silent
        for _ in 0..<25 {
            last = analyzer.analyzeWindow(
                quietBed,
                sampleRate: sampleRate,
                deltaTime: hopDuration,
                configuration: config,
                neuralGuidance: guidance
            )
        }
        #expect(last.neuralGuidanceActive)
        #expect(last.detectedGenreProfile == .classicalAcoustic)
        #expect(last.harmonicSwell > 0.15)
        #expect(analyzer.filledNeuralFrames >= 8)
    }

    @Test("Minimum event spacing deduplicates rapid back-to-back transients")
    func transientDeduplication() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .balanced)
        let quiet = makeSine(frequency: 300, amplitude: 0.015, count: 2048)
        let kick = makeBroadbandBurst(lowFreqs: [55, 85, 110], amplitude: 0.55, count: 2048, seed: 3)

        for _ in 0..<12 {
            _ = analyzer.analyzeWindow(quiet, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }

        let f1 = analyzer.analyzeWindow(kick, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let f2 = analyzer.analyzeWindow(kick, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let f3 = analyzer.analyzeWindow(kick, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        let totalKicks = [f1, f2, f3].flatMap(\.transients).filter { $0.kind == .kick }.count
        #expect(totalKicks == 1)
    }

    @Test("Style presets and user intensity meaningfully shape haptic dynamics")
    func stylePresetsAndIntensityScaling() {
        let bassWindow = makeMixed([(65, 0.45), (450, 0.12)], count: 2048)

        func steadyIntensity(style: MusicHapticsStyle, intensity: Double) -> Float {
            let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
            let cfg = MusicHapticsConfiguration(
                isEnabled: true,
                intensity: intensity,
                style: style,
                genreHint: .classicalOrchestral
            )
            var last: MusicHapticsFrame = .silent
            for _ in 0..<35 {
                last = analyzer.analyzeWindow(bassWindow, sampleRate: sampleRate, deltaTime: hopDuration, configuration: cfg)
            }
            return last.continuousIntensity
        }

        let bassFocusHigh = steadyIntensity(style: .bassFocus, intensity: 0.9)
        let subtleHigh = steadyIntensity(style: .subtle, intensity: 0.9)
        let balancedLow = steadyIntensity(style: .balanced, intensity: 0.25)
        let balancedHigh = steadyIntensity(style: .balanced, intensity: 0.95)

        #expect(bassFocusHigh > subtleHigh + 0.08)
        #expect(balancedHigh > balancedLow * 2.0)
    }

    @Test("Steady 120 BPM pulse builds beat confidence while reset clears state cleanly")
    func beatTrackingAndReset() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .rhythmFocus)
        let quiet = makeSine(frequency: 240, amplitude: 0.015, count: 2048)
        let kick = makeBroadbandBurst(lowFreqs: [55, 82, 108], amplitude: 0.60, count: 2048, seed: 23)

        // 120 BPM = 0.50 s per beat = every 50 hops at 10 ms/hop. Run for 6 seconds (12 beats).
        var lastFrame: MusicHapticsFrame = .silent
        for hop in 0..<600 {
            let isBeat = hop >= 20 && ((hop - 20) % 50 == 0)
            let window = isBeat ? kick : quiet
            lastFrame = analyzer.analyzeWindow(window, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        }

        #expect(lastFrame.beatConfidence >= 0.45)
        if let bpm = lastFrame.estimatedBPM {
            #expect(abs(bpm - 120.0) < 12.0)
        } else {
            Issue.record("Expected estimatedBPM for steady 120 BPM pulse")
        }

        analyzer.reset()
        let silence = Array(repeating: Float(0), count: 2048)
        let afterReset = analyzer.analyzeWindow(silence, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config)
        #expect(afterReset.isSilent)
        #expect(afterReset.beatConfidence == 0)
        #expect(afterReset.estimatedBPM == nil)
    }

    @Test("Fade-out smoothly reduces continuous intensity to silence")
    func fadeOutEnvelope() {
        let analyzer = MusicHapticsAnalyzer(fftSize: 2048)
        let config = MusicHapticsConfiguration(
            isEnabled: true,
            intensity: 0.85,
            style: .immersive,
            genreHint: .classicalOrchestral
        )
        let loud = makeSine(frequency: 70, amplitude: 0.5, count: 2048)
        let silence = Array(repeating: Float(0), count: 2048)

        var peak: Float = 0
        for _ in 0..<30 {
            peak = max(peak, analyzer.analyzeWindow(loud, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config).continuousIntensity)
        }
        #expect(peak > 0.25)

        var faded = peak
        for _ in 0..<45 {
            faded = analyzer.analyzeWindow(silence, sampleRate: sampleRate, deltaTime: hopDuration, configuration: config).continuousIntensity
        }
        #expect(faded < peak * 0.15)
    }

    // MARK: - Restraint in quiet and steady passages (#626)

    private func maxContinuous(_ frames: [StreamedFrame], from start: Double, to end: Double = .infinity) -> Float {
        frames.filter { $0.time >= start && $0.time < end }.map(\.frame.continuousIntensity).max() ?? 0
    }

    @Test("A quiet intro stays still and haptics start with the drop", arguments: [
        MusicHapticsStyle.balanced, .bassFocus, .rhythmFocus, .subtle, .immersive
    ])
    func quietIntroStaysStillUntilTheDrop(style: MusicHapticsStyle) {
        // Around -32 dBFS: soft pad and soft kicks for 3 s, then the full arrangement.
        let intro = synthesizeTrack(
            seconds: 5.0,
            bed: [],
            underlay: [(binCenter(5), 0.02), (binCenter(9), 0.015), (binCenter(19), 0.01)],
            kicksAt: Array(stride(from: 0.25, to: 3.0, by: 0.5)),
            kickAmplitude: 0.05
        )
        let dropBeats = Array(stride(from: 3.0, to: 5.0, by: 0.5))
        let drop = synthesizeTrack(
            seconds: 5.0,
            bed: [(binCenter(3), 0.22), (binCenter(9), 0.12), (binCenter(19), 0.08)],
            bedStartsAt: 3.0,
            kicksAt: dropBeats
        )
        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: style, genreHint: .pop)
        let frames = stream(zip(intro, drop).map(+), through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in config }

        let introFrames = frames.filter { $0.time < 3.0 }
        #expect(introFrames.flatMap(\.frame.transients).isEmpty)
        #expect(maxContinuous(introFrames, from: 0) < 0.001)

        for beat in dropBeats {
            let felt = frames
                .filter { $0.time >= beat && $0.time < beat + 0.08 }
                .flatMap(\.frame.transients)
                .contains { $0.intensity >= 0.2 }
            #expect(felt, "No haptic for the beat at \(beat) s")
        }
    }

    @Test("A held chord is felt when it enters, then settles to nothing", arguments: [
        MusicHapticsStyle.balanced, .bassFocus, .rhythmFocus, .subtle, .immersive
    ])
    func steadyPadSettlesToSilence(style: MusicHapticsStyle) {
        // Off the FFT bin centers, so the magnitudes ripple the way real sustained notes do.
        func play(gain: Float, hint: MusicHapticsGenreHint) -> [StreamedFrame] {
            let pad = synthesizeTrack(
                seconds: 5.0,
                bed: [(110, 0.12 * gain), (164.8, 0.10 * gain), (220, 0.09 * gain), (440, 0.05 * gain)],
                bedStartsAt: 0.2
            )
            let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: style, genreHint: hint)
            return stream(pad, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in config }
        }
        // As loud as the loud parts of each: orchestral recordings leave far more headroom.
        for frames in [play(gain: 2.7, hint: .unknown), play(gain: 1, hint: .classicalOrchestral)] {
            #expect(maxContinuous(frames, from: 0, to: 1.0) > 0.03)
            #expect(maxContinuous(frames, from: 2.5) < 0.001)
            #expect(frames.filter { $0.time >= 2.5 }.flatMap(\.frame.transients).isEmpty)
        }
        // At -18 dBFS it is as good as a quiet intro for a song nothing is known about.
        let soft = play(gain: 1, hint: .unknown)
        #expect(maxContinuous(soft, from: 0) == 0)
        #expect(soft.flatMap(\.frame.transients).isEmpty)
    }

    @Test("Over a sustained chord every kick is felt and nothing buzzes in between")
    func kicksOverSustainedChordAreFeltOnce() {
        let kicks = Array(stride(from: 0.5, to: 5.0, by: 0.5))
        let track = synthesizeTrack(
            seconds: 5.0,
            bed: [(55, 0.20), (110, 0.12), (164.8, 0.09), (329.6, 0.05)],
            kicksAt: kicks
        )
        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .balanced, genreHint: .pop)
        let frames = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in config }

        let settled = kicks.filter { $0 >= 2.0 }
        for kick in settled {
            let felt = frames
                .filter { $0.time >= kick && $0.time < kick + 0.08 }
                .flatMap(\.frame.transients)
                .contains { $0.intensity >= 0.2 }
            #expect(felt, "No haptic for the kick at \(kick) s")
        }
        let taps = frames.filter { $0.time >= 2.0 }.flatMap(\.frame.transients)
        #expect(taps.count <= settled.count + 2)
        #expect(maxContinuous(frames, from: 3.0) < 0.001)
    }

    // MARK: - Classic style

    private struct StreamedFrame {
        let time: Double
        let frame: MusicHapticsFrame
    }

    /// Center frequency of a 2048-point FFT bin. Steady tones placed there keep a constant
    /// magnitude while the window slides, so only real changes in the track produce flux.
    private func binCenter(_ bin: Int) -> Double {
        Double(bin) * sampleRate / 2048
    }

    /// Phase-continuous synthesized track: an optional quiet underlay, a bass-and-pad bed that
    /// starts and stops with a 5 ms ramp, and kicks falling from 110 Hz to 50 Hz over ~70 ms.
    private func synthesizeTrack(
        seconds: Double,
        bed: [(frequency: Double, amplitude: Float)],
        bedStartsAt bedStart: Double = 0,
        bedEndsAt bedEnd: Double = .infinity,
        underlay: [(frequency: Double, amplitude: Float)] = [],
        kicksAt kickTimes: [Double] = [],
        kickAmplitude: Float = 0.55
    ) -> [Float] {
        let count = Int(seconds * sampleRate)
        let ramp = 0.005
        var samples = Array(repeating: Float(0), count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            var value = 0.0
            for tone in underlay {
                value += Double(tone.amplitude) * sin(2 * .pi * tone.frequency * t)
            }
            let bedGain = min(1, max(0, (t - bedStart) / ramp), max(0, (bedEnd - t) / ramp))
            if bedGain > 0 {
                for tone in bed {
                    value += bedGain * Double(tone.amplitude) * sin(2 * .pi * tone.frequency * t)
                }
            }
            samples[i] = Float(value)
        }
        for start in kickTimes {
            let first = Int(start * sampleRate)
            var phase = 0.0
            for n in 0..<Int(0.22 * sampleRate) where first + n < count {
                let t = Double(n) / sampleRate
                phase += 2 * .pi * (50 + 60 * exp(-t / 0.03)) / sampleRate
                let envelope = min(1, t / 0.002) * exp(-t / 0.07)
                samples[first + n] += Float(Double(kickAmplitude) * envelope * sin(phase))
            }
        }
        return samples
    }

    /// Slides the analyzer's window across `track` the way the playback worker does: newest sample
    /// at the window end, 10 ms hops by default, configuration chosen by the window end time.
    private func stream(
        _ track: [Float],
        through analyzer: MusicHapticsAnalyzer,
        hopSeconds: Double = 0.01,
        firstWindowEnd: Int? = nil,
        guidance: MusicHapticsNeuralGuidance? = nil,
        configuration: (Double) -> MusicHapticsConfiguration
    ) -> [StreamedFrame] {
        let window = analyzer.fftSize
        let hop = Int((hopSeconds * sampleRate).rounded())
        var frames: [StreamedFrame] = []
        track.withUnsafeBufferPointer { all in
            var end = firstWindowEnd ?? window
            while end <= all.count {
                let time = Double(end) / sampleRate
                let frame = analyzer.analyzeWindow(
                    UnsafeBufferPointer(rebasing: all[(end - window)..<end]),
                    sampleRate: sampleRate,
                    deltaTime: hopSeconds,
                    configuration: configuration(time),
                    neuralGuidance: guidance
                )
                frames.append(StreamedFrame(time: time, frame: frame))
                end += hop
            }
        }
        return frames
    }

    private func classicConfiguration(intensity: Double = 0.85) -> MusicHapticsConfiguration {
        MusicHapticsConfiguration(isEnabled: true, intensity: intensity, style: .classic, genreHint: .pop)
    }

    @Test("Classic is an extra opt-in style; the existing styles and the default stay as they were")
    func classicIsOptIn() {
        #expect(MusicHapticsStyle.allCases == [.balanced, .bassFocus, .rhythmFocus, .subtle, .immersive, .classic, .custom])
        #expect(MusicHapticsStyle.allCases.filter(\.usesClassicMapping) == [.classic])
        #expect(MusicHapticsStyle(rawValue: "classic") == .classic)
        #expect(MusicHapticsConfiguration().style == .balanced)
    }

    @Test("Classic keeps the original always-on texture and plain taps where the default gates the bed")
    func classicKeepsOriginalTextureAndPlainTaps() {
        let beats = Array(stride(from: 0.25, to: 4.0, by: 0.5))
        let track = synthesizeTrack(
            seconds: 4.0,
            bed: [(binCenter(3), 0.30), (binCenter(9), 0.12), (binCenter(19), 0.08)],
            kicksAt: beats
        )
        let classicConfig = classicConfiguration()
        let defaultConfig = MusicHapticsConfiguration(isEnabled: true, intensity: 0.85, style: .balanced, genreHint: .pop)
        let classicFrames = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in classicConfig }
        let defaultFrames = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in defaultConfig }

        // Texture between kicks once both mappings have settled.
        func meanBetweenBeats(_ frames: [StreamedFrame]) -> Float {
            let gaps = frames.filter { entry in
                guard entry.time >= 2.0 else { return false }
                let phase = (entry.time - 0.25).truncatingRemainder(dividingBy: 0.5)
                return phase >= 0.22 && phase <= 0.42
            }
            return gaps.map(\.frame.continuousIntensity).reduce(0, +) / Float(max(1, gaps.count))
        }
        let classicGap = meanBetweenBeats(classicFrames)
        let defaultGap = meanBetweenBeats(defaultFrames)
        #expect(classicGap > 0.2)
        #expect(classicGap > defaultGap + 0.1)

        let classicTaps = classicFrames.flatMap(\.frame.transients)
        #expect(classicTaps.filter { $0.kind == .kick }.count >= 6)
        #expect(classicTaps.allSatisfy { $0.kind != .punch && $0.bodyDuration == 0 && $0.offsetSeconds == 0 })
        #expect(classicFrames.allSatisfy { !$0.frame.neuralGuidanceActive && $0.frame.harmonicSwell == 0 })
    }

    @Test("Classic ignores neural guidance entirely")
    func classicIgnoresNeuralGuidance() {
        let track = synthesizeTrack(
            seconds: 2.0,
            bed: [(binCenter(3), 0.30), (binCenter(9), 0.12)],
            kicksAt: [0.25, 0.75, 1.25, 1.75]
        )
        let config = classicConfiguration()
        let guidance = MusicHapticsNeuralGuidance(
            kickAccent: 1,
            snareCrisp: 1,
            groovePulse: 1,
            harmonicSwell: 1,
            classicalAcousticWeight: 1,
            confidence: 1
        )
        let plain = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in config }
        let guided = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048), guidance: guidance) { _ in config }

        #expect(plain.map(\.frame) == guided.map(\.frame))
        #expect(guided.allSatisfy { !$0.frame.neuralGuidanceActive })
        #expect(!plain.flatMap(\.frame.transients).isEmpty)
    }

    @Test("Classic analyzes on its original 20 ms hop and never repeats a tap on the hops in between")
    func classicRunsOnOriginalHop() {
        let track = synthesizeTrack(
            seconds: 2.0,
            bed: [(binCenter(3), 0.30), (binCenter(9), 0.12)],
            kicksAt: [0.25, 0.75, 1.25, 1.75]
        )
        let config = classicConfiguration()
        let fine = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in config }
        // The same windows that the 10 ms stream analyzes, fed directly at the original cadence.
        let original = stream(
            track,
            through: MusicHapticsAnalyzer(fftSize: 2048),
            hopSeconds: 0.02,
            firstWindowEnd: 2048 + 480
        ) { _ in config }

        let analyzed = stride(from: 1, to: fine.count, by: 2).map { fine[$0].frame }
        #expect(analyzed.count == original.count)
        #expect(analyzed == original.map(\.frame))
        #expect(!analyzed.flatMap(\.transients).isEmpty)

        let held = stride(from: 0, to: fine.count, by: 2).map { fine[$0].frame }
        #expect(held.allSatisfy { $0.transients.isEmpty })
        for index in stride(from: 2, to: fine.count, by: 2) {
            #expect(fine[index].frame.continuousIntensity == fine[index - 1].frame.continuousIntensity)
        }
    }

    @Test("Switching between Classic and the default never resumes stale state into a pulse")
    func styleSwitchesDoNotReplayStaleState() {
        // A quiet tone, then a loud bass-and-pad bed from 1.0 s that stays steady to the end.
        let track = synthesizeTrack(
            seconds: 3.0,
            bed: [(binCenter(3), 0.40), (binCenter(9), 0.12)],
            bedStartsAt: 1.0,
            underlay: [(binCenter(13), 0.02)]
        )
        let classicConfig = classicConfiguration(intensity: 0.9)
        let defaultConfig = MusicHapticsConfiguration(isEnabled: true, intensity: 0.9, style: .balanced)

        // Each mapping last hears the quiet tone, sits out the entrance, then returns on the steady bed.
        let backToClassic = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { time in
            time < 0.9 || time >= 2.0 ? classicConfig : defaultConfig
        }
        let backToDefault = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { time in
            time < 0.9 || time >= 2.0 ? defaultConfig : classicConfig
        }
        func taps(_ frames: [StreamedFrame], from start: Double, to end: Double) -> [MusicHapticsTransient] {
            frames.filter { $0.time >= start && $0.time < end }.flatMap(\.frame.transients)
        }

        // The entrance itself is a real onset, and Classic taps on it.
        #expect(!taps(backToDefault, from: 1.0, to: 1.3).isEmpty)
        #expect(taps(backToClassic, from: 2.0, to: 3.0).isEmpty)
        #expect(taps(backToDefault, from: 2.0, to: 3.0).isEmpty)
    }

    @Test("Classic follows user intensity and releases to silence without taps")
    func classicIntensityAndSilence() {
        let track = synthesizeTrack(
            seconds: 1.8,
            bed: [(binCenter(3), 0.60), (binCenter(9), 0.25)],
            bedEndsAt: 1.0
        )
        let strong = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in
            classicConfiguration(intensity: 0.9)
        }
        let gentle = stream(track, through: MusicHapticsAnalyzer(fftSize: 2048)) { _ in
            classicConfiguration(intensity: 0.3)
        }
        func peak(_ frames: [StreamedFrame]) -> Float {
            frames.filter { $0.time < 1.0 }.map(\.frame.continuousIntensity).max() ?? 0
        }
        #expect(peak(strong) > 0.2)
        #expect(peak(gentle) < peak(strong) * 0.5)

        // Windows ending after 1.05 s no longer contain any of the bed.
        let quiet = strong.filter { $0.time >= 1.05 }
        #expect(!quiet.isEmpty)
        #expect(quiet.allSatisfy { $0.frame.transients.isEmpty })
        #expect(quiet.last?.frame.isSilent == true)
        #expect(quiet.last?.frame.continuousIntensity == 0)
    }
}
