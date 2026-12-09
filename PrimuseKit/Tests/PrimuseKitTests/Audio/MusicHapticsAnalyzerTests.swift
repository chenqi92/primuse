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
        let hatBurst = makeHiHatBurst(amplitude: 0.38, count: 2048, seed: 55)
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
        let hatBurst = makeHiHatBurst(amplitude: 0.38, count: 2048, seed: 77)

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
}
