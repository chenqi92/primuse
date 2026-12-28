import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Real-time HPSS + multi-band audio-to-haptics analyzer (#469).
///
/// Architecture:
/// - **Shared Spectral & Log-Mel Frontend (`vDSP`)**: Computes normalized FFT magnitudes, 48-bin
///   perceptual Log-Mel frames (`28–7600 Hz`, shared with `PrimuseMusicHaptics` Core ML), spectral
///   centroid, and sub-hop time-domain onset localization with zero per-hop heap allocations.
/// - **Causal Time/Frequency HPSS (`MusicHapticsHPSS`)**: Separates percussive transients from
///   sustained harmonic beds across 4 tactile bands (`subKick`, `punchBody`, `snareSnap`, `crispHigh`)
///   and controlled `harmonicSwell`.
/// - **Beat-Gap Gate & Genre Adaptation**: Suppresses continuous rumble between beats so rhythmic
///   grooves stay crisp against clean silence gaps, while adapting spacing, swell affinity, and
///   hi-hat density across Pop/EDM, Rock/Hip-Hop, Classical/Acoustic, and Ballad/Ambient tracks.
/// - **Restraint (`MusicHapticsRestraint`)**: Keeps passages still that are quiet next to the song's own
///   loud parts, in every style, lets held chords settle, ignores the ripple of steady sound, and thins
///   dense passages to their strongest hits.
/// - **Seamless Neural Guidance Fusion**: Optionally fuses causal `PrimuseMusicHaptics` Core ML
///   predictions when available, falling back seamlessly to 100% DSP when absent.
/// - **Classic style**: `MusicHapticsStyle.classic` reuses this window copy, RMS and FFT but maps
///   them with `MusicHapticsClassicAnalyzer` and ignores neural guidance. Switching between the
///   classic and the other styles resets all state but the song's loudness, so neither mapping
///   resumes from stale history.
///
/// Owners must call `analyzeWindow` from a single serialized queue or task.
public final class MusicHapticsAnalyzer: @unchecked Sendable {
    public let fftSize: Int
    private let log2n: Int
    private let halfSize: Int

    // Pre-allocated DSP scratch buffers (zero heap allocation per hop).
    private var inputBuffer: [Float]
    private var hannWindow: [Float]
    private var windowedBuffer: [Float]
    private var realBuffer: [Float]
    private var imagBuffer: [Float]
    private var magnitudesSq: [Float]
    private var magnitudes: [Float]
    private var melMagnitudes: [Float]
    private var melPower: [Float]
    private var melFilterbank: MusicHapticsMelFilterbank?
    private var melFilterbankSampleRate: Double = 0
    private let melRing: MusicHapticsMelWindowRing
    private let hpss: MusicHapticsHPSS
    private var restraint = MusicHapticsRestraint()
    private var classic: MusicHapticsClassicAnalyzer
    private var lastWindowUsedClassicMapping = false
    #if canImport(Accelerate)
    private let fft: vDSP.FFT<DSPSplitComplex>?
    #endif

    // Adaptive dynamics, harmonic swell, and beat-gap state.
    private var elapsedTime: TimeInterval = 0
    private var hasPreviousSpectrum = false
    private var rollingEnergyRef: Float = 0.05
    private var slowHarmonicFloor: Float = 0.015
    private var mediumHarmonicLevel: Float = 0
    private var harmonicFlatTimer: TimeInterval = 0
    private var lastHarmonicAnchor: Float = 0
    private var smoothedContinuousIntensity: Float = 0
    private var smoothedContinuousSharpness: Float = 0.22
    private var smoothedLow: Float = 0
    private var smoothedMid: Float = 0
    private var smoothedHigh: Float = 0
    private var smoothedPercussiveRatio: Float = 0
    private var pulseDensityHz: Float = 0
    private var rhythmicActivity: Float = 0
    private var lastTransientTime: TimeInterval = -10
    private var lastTransientKind: MusicHapticsTransient.Kind?
    private var lastKickTime: TimeInterval = -10
    private var lastPunchTime: TimeInterval = -10
    private var lastSnareTime: TimeInterval = -10
    private var lastBassAttackTime: TimeInterval = -10
    private var lastHiHatTime: TimeInterval = -10
    private var activeGenreProfile: MusicHapticsGenreProfile = .rhythmicPopElectronic

    // Adaptive percussive spectral-flux baselines & rising-edge trackers.
    private var kickFluxMean: Float = 0.0015
    private var kickFluxDev: Float = 0.0008
    private var prevKickFlux: Float = 0

    private var punchFluxMean: Float = 0.0015
    private var punchFluxDev: Float = 0.0008
    private var prevPunchFlux: Float = 0

    private var snareFluxMean: Float = 0.0012
    private var snareFluxDev: Float = 0.0007
    private var prevSnareFlux: Float = 0

    private var crispFluxMean: Float = 0.0010
    private var crispFluxDev: Float = 0.0006
    private var prevCrispFlux: Float = 0

    // Lightweight beat confidence tracker (fixed ring of 16 recent rhythmic onsets).
    private static let onsetHistoryCapacity = 16
    private var onsetTimes: [TimeInterval] = Array(repeating: 0, count: onsetHistoryCapacity)
    private var onsetCount: Int = 0
    private var onsetWriteIndex: Int = 0
    private var estimatedBeatPeriod: TimeInterval?
    private var beatConfidence: Float = 0
    private var lastStrongBeatTime: TimeInterval = -10

    // Silence threshold (~ -55 dBFS).
    private static let silenceRMSThreshold: Float = 0.0018

    public static func preferredFFTSize(forSampleRate sampleRate: Double) -> Int {
        guard sampleRate.isFinite, sampleRate > 0 else { return 2048 }
        if sampleRate >= 88_200 { return 4096 }
        if sampleRate <= 24_000 { return 1024 }
        return 2048
    }

    public init(fftSize: Int = 2048) {
        let clampedExp = min(13, max(9, Int(log2(Double(max(512, fftSize))).rounded())))
        self.log2n = clampedExp
        self.fftSize = 1 << clampedExp
        self.halfSize = self.fftSize / 2
        self.inputBuffer = Array(repeating: 0, count: self.fftSize)
        self.hannWindow = Array(repeating: 0, count: self.fftSize)
        self.windowedBuffer = Array(repeating: 0, count: self.fftSize)
        self.realBuffer = Array(repeating: 0, count: self.halfSize)
        self.imagBuffer = Array(repeating: 0, count: self.halfSize)
        self.magnitudesSq = Array(repeating: 0, count: self.halfSize)
        self.magnitudes = Array(repeating: 0, count: self.halfSize)
        self.melMagnitudes = Array(repeating: 0, count: MusicHapticsMelSpec.melBins)
        self.melPower = Array(repeating: 0, count: MusicHapticsMelSpec.melBins)
        self.melRing = MusicHapticsMelWindowRing()
        self.hpss = MusicHapticsHPSS(maxBins: max(512, self.halfSize), timeWindowFrames: 9)
        self.classic = MusicHapticsClassicAnalyzer(binCount: self.halfSize)

        #if canImport(Accelerate)
        vDSP_hann_window(&self.hannWindow, vDSP_Length(self.fftSize), Int32(vDSP_HANN_NORM))
        self.fft = vDSP.FFT(log2n: vDSP_Length(clampedExp), radix: .radix2, ofType: DSPSplitComplex.self)
        #else
        let denom = Float(max(1, self.fftSize - 1))
        for i in 0..<self.fftSize {
            self.hannWindow[i] = 0.5 * (1.0 - cosf(2.0 * .pi * Float(i) / denom))
        }
        #endif
    }

    /// How loud the song has been so far. Hand it to `reset`, `resumed(at:)` where the same song goes on.
    public var songLoudness: MusicHapticsSongLoudness { restraint.songLoudness }

    /// Resets all adaptive envelopes, HPSS ring history, flux baselines, and tempo tracking.
    /// Call on track change, seek, pause, interruption, or playback rate change; without
    /// `songLoudness` what follows is taken for a song nothing has been heard of.
    public func reset(songLoudness: MusicHapticsSongLoudness = MusicHapticsSongLoudness()) {
        elapsedTime = 0
        hasPreviousSpectrum = false
        rollingEnergyRef = 0.05
        slowHarmonicFloor = 0.015
        mediumHarmonicLevel = 0
        harmonicFlatTimer = 0
        lastHarmonicAnchor = 0
        smoothedContinuousIntensity = 0
        smoothedContinuousSharpness = 0.22
        smoothedLow = 0
        smoothedMid = 0
        smoothedHigh = 0
        smoothedPercussiveRatio = 0
        pulseDensityHz = 0
        rhythmicActivity = 0
        lastTransientTime = -10
        lastTransientKind = nil
        lastKickTime = -10
        lastPunchTime = -10
        lastSnareTime = -10
        lastBassAttackTime = -10
        lastHiHatTime = -10
        activeGenreProfile = .rhythmicPopElectronic
        kickFluxMean = 0.0015
        kickFluxDev = 0.0008
        prevKickFlux = 0
        punchFluxMean = 0.0015
        punchFluxDev = 0.0008
        prevPunchFlux = 0
        snareFluxMean = 0.0012
        snareFluxDev = 0.0007
        prevSnareFlux = 0
        crispFluxMean = 0.0010
        crispFluxDev = 0.0006
        prevCrispFlux = 0
        onsetCount = 0
        onsetWriteIndex = 0
        estimatedBeatPeriod = nil
        beatConfidence = 0
        lastStrongBeatTime = -10
        for i in 0..<halfSize { magnitudes[i] = 0 }
        hpss.reset()
        restraint.reset(songLoudness: songLoudness)
        melRing.reset()
        classic.reset()
    }

    public var filledNeuralFrames: Int { melRing.filledFrameCount }

    /// Copies the latest `[48 x 128]` Log-Mel tensor for `PrimuseMusicHaptics` Core ML inference.
    public func copyNeuralMelWindow(into destination: UnsafeMutablePointer<Float>) -> Bool {
        guard melRing.filledFrameCount >= 8 else { return false }
        melRing.exportChronologicalWindow(into: destination)
        return true
    }

    public func analyzeWindow(
        _ samples: [Float],
        sampleRate: Double,
        deltaTime: TimeInterval,
        configuration: MusicHapticsConfiguration,
        neuralGuidance: MusicHapticsNeuralGuidance? = nil
    ) -> MusicHapticsFrame {
        samples.withUnsafeBufferPointer { ptr in
            analyzeWindow(
                ptr,
                sampleRate: sampleRate,
                deltaTime: deltaTime,
                configuration: configuration,
                neuralGuidance: neuralGuidance
            )
        }
    }

    public func analyzeWindow(
        _ samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        deltaTime: TimeInterval,
        configuration: MusicHapticsConfiguration,
        neuralGuidance: MusicHapticsNeuralGuidance? = nil
    ) -> MusicHapticsFrame {
        let userIntensity = Float(MusicHapticsConfiguration.clampedIntensity(configuration.intensity))
        guard configuration.isEnabled, userIntensity > 0.001,
              sampleRate.isFinite, sampleRate > 0,
              !samples.isEmpty else {
            return .silent
        }

        let usesClassicMapping = configuration.style.usesClassicMapping
        if usesClassicMapping != lastWindowUsedClassicMapping {
            reset(songLoudness: songLoudness)
            lastWindowUsedClassicMapping = usesClassicMapping
        }
        if usesClassicMapping {
            return analyzeClassicWindow(
                samples, sampleRate: sampleRate, deltaTime: deltaTime, track: configuration.track, userIntensity: userIntensity
            )
        }

        let dt = deltaTime.isFinite && deltaTime > 0 ? min(deltaTime, 0.25) : 0.01
        elapsedTime += dt
        let params = configuration.resolvedParameters

        loadInput(samples)

        let rms = computeRMS(buffer: inputBuffer, start: 0, count: fftSize)
        let tailCount = min(fftSize, max(96, Int(sampleRate * 0.012)))
        let tailRMS = computeRMS(buffer: inputBuffer, start: fftSize - tailCount, count: tailCount)
        let activeRMS = max(rms, tailRMS)

        if activeRMS < Self.silenceRMSThreshold {
            let decayAlpha = smoothingAlpha(dt: dt, tau: max(0.035, params.releaseTimeSeconds * 0.45))
            smoothedContinuousIntensity *= (1 - decayAlpha)
            if smoothedContinuousIntensity < 0.01 { smoothedContinuousIntensity = 0 }
            smoothedLow *= (1 - decayAlpha)
            smoothedMid *= (1 - decayAlpha)
            smoothedHigh *= (1 - decayAlpha)
            pulseDensityHz *= (1 - smoothingAlpha(dt: dt, tau: 0.9))
            rhythmicActivity *= (1 - smoothingAlpha(dt: dt, tau: 0.7))
            decayBeatConfidence(dt: dt)
            restraint.decayForSilence(dt: dt)
            hasPreviousSpectrum = false
            return MusicHapticsFrame(
                continuousIntensity: smoothedContinuousIntensity,
                continuousSharpness: smoothedContinuousSharpness,
                transients: [],
                bandEnergies: MusicHapticsBandEnergies(low: smoothedLow, mid: smoothedMid, high: smoothedHigh),
                beatConfidence: beatConfidence,
                estimatedBPM: estimatedBeatPeriod.map { 60.0 / $0 },
                isSilent: smoothedContinuousIntensity < 0.01,
                detectedGenreProfile: activeGenreProfile,
                harmonicSwell: 0,
                percussiveRatio: smoothedPercussiveRatio,
                neuralGuidanceActive: neuralGuidance != nil
            )
        }

        // Compute normalized magnitude spectrum + 48-bin Mel projection + causal HPSS.
        computeMagnitudeSpectrum()
        ensureFilterbank(sampleRate: sampleRate)
        melFilterbank?.project(magnitudes: magnitudes, intoMelMagnitudes: &melMagnitudes, intoMelPower: &melPower)
        melRing.append(melPower: melPower, dt: dt)

        let binWidth = sampleRate / Double(fftSize)
        let hpssFeatures = hpss.process(magnitudes: magnitudes, binWidth: binWidth)

        let lowLo = max(1, Int(floor(20.0 / binWidth)))
        let lowHi = min(halfSize - 1, max(lowLo, Int(ceil(180.0 / binWidth))))
        let midLo = min(halfSize - 1, lowHi + 1)
        let midHi = min(halfSize - 1, max(midLo, Int(ceil(2000.0 / binWidth))))
        let highLo = min(halfSize - 1, midHi + 1)
        let highHi = min(halfSize - 1, max(highLo, Int(ceil(8000.0 / binWidth))))

        let rawLowEnergy = bandRMSEnergy(from: lowLo, through: lowHi)
        let rawMidEnergy = bandRMSEnergy(from: midLo, through: midHi)
        let rawHighEnergy = bandRMSEnergy(from: highLo, through: highHi)
        let centroidNormalized = computeNormalizedSpectralCentroid(from: lowLo, through: highHi, binWidth: binWidth)

        let hadPrevious = hasPreviousSpectrum
        hasPreviousSpectrum = true

        // Rolling adaptive reference for perceptual normalization (tracks mastering loudness).
        let refTau: TimeInterval = activeRMS > rollingEnergyRef ? 1.6 : 4.8
        let refAlpha = smoothingAlpha(dt: dt, tau: refTau)
        rollingEnergyRef = max(0.010, min(0.65, rollingEnergyRef + (activeRMS - rollingEnergyRef) * refAlpha))
        let normScale = max(rollingEnergyRef * 1.12, 0.016)
        restraint.follow(activeRMS: activeRMS, kickRise: hpssFeatures.subKickFlux, track: configuration.track, dt: dt)

        let normLow = perceptualCurve(rawLowEnergy / (normScale * 0.92))
        let normMid = perceptualCurve(rawMidEnergy / (normScale * 0.85))
        let normHigh = perceptualCurve(rawHighEnergy / (normScale * 0.65))

        let telemetryAlpha = smoothingAlpha(dt: dt, tau: 0.05)
        smoothedLow += (normLow - smoothedLow) * telemetryAlpha
        smoothedMid += (normMid - smoothedMid) * telemetryAlpha
        smoothedHigh += (normHigh - smoothedHigh) * telemetryAlpha

        let percAlpha = smoothingAlpha(dt: dt, tau: 0.25)
        smoothedPercussiveRatio += (hpssFeatures.percussiveRatio - smoothedPercussiveRatio) * percAlpha
        pulseDensityHz *= (1 - smoothingAlpha(dt: dt, tau: 2.2))

        rhythmicActivity = clamp(
            max(pulseDensityHz / 1.35, smoothedPercussiveRatio * 1.85),
            min: 0,
            max: 1
        )
        activeGenreProfile = resolveGenreProfile(
            hint: configuration.genreHint,
            neuralGuidance: neuralGuidance,
            centroidNormalized: centroidNormalized,
            instantPercussiveRatio: hpssFeatures.percussiveRatio
        )

        // Controlled Harmonic Swell + Beat-Gap Silence Gate (eliminates constant muddy rumble).
        let harmonicNow = hpssFeatures.harmonicBassEnergy * 0.65 + hpssFeatures.harmonicFullEnergy * 0.35
        let slowFloorTau: TimeInterval = harmonicNow > slowHarmonicFloor ? 1.8 : 4.2
        slowHarmonicFloor = max(
            0.008,
            slowHarmonicFloor + (harmonicNow - slowHarmonicFloor) * smoothingAlpha(dt: dt, tau: slowFloorTau)
        )
        mediumHarmonicLevel += (harmonicNow - mediumHarmonicLevel) * smoothingAlpha(dt: dt, tau: 0.14)

        if abs(mediumHarmonicLevel - lastHarmonicAnchor) <= max(lastHarmonicAnchor * 0.14, 0.012) {
            harmonicFlatTimer += dt
        } else {
            harmonicFlatTimer = 0
            lastHarmonicAnchor = mediumHarmonicLevel
        }

        let normHarmonic = perceptualCurve(mediumHarmonicLevel / (normScale * 0.95))
        let harmonicExcess = max(0, mediumHarmonicLevel - slowHarmonicFloor * 0.88)
        let dynamicSwell = clamp((harmonicExcess / max(normScale * 0.80, 0.016)) * 2.2 - 0.10, min: 0, max: 1)

        // Sustained tonal entrances (e.g., classical swells or pure bass intros) bloom smoothly when
        // drums aren't active, then gently relax if completely static for > 2s so steady pads don't drone.
        let droneRelax = harmonicFlatTimer > 1.8 ? clamp(Float(harmonicFlatTimer - 1.8) / 2.2, min: 0, max: 0.72) : 0
        let nonRhythmicWeight = clamp(1.0 - rhythmicActivity * 1.45, min: 0, max: 1)
        let phraseFollow = normHarmonic * 0.78 * (1.0 - droneRelax) * nonRhythmicWeight

        var swellSignal = max(dynamicSwell * activeGenreProfile.swellAffinity, phraseFollow)
        if let neural = neuralGuidance, neural.confidence >= 0.30 {
            let blend = 0.45 * neural.confidence
            swellSignal = swellSignal * (1 - blend) + neural.harmonicSwell * blend
        }

        let beatGapGate = 1.0 - clamp(
            params.beatGapSuppression * activeGenreProfile.beatGapStrength * rhythmicActivity * (1.0 - dynamicSwell * 0.75),
            min: 0,
            max: 0.98
        )
        let postTransientDuck: Float = (elapsedTime - lastTransientTime) < 0.070 ? 0.25 : 1.0
        let gatedSwell = clamp(swellSignal * beatGapGate * postTransientDuck, min: 0, max: 1)

        let texBoost = 1 + (MusicHapticsConfiguration.strongIntensityBoost(for: userIntensity) - 1) * 0.5
        let rawContinuous = clamp(
            restraint.boundedSwell(gatedSwell, dt: dt) * restraint.texturePresence * params.continuousGain * userIntensity * texBoost,
            min: 0,
            max: 1
        )
        let envTau = rawContinuous >= smoothedContinuousIntensity
            ? params.attackTimeSeconds
            : params.releaseTimeSeconds
        smoothedContinuousIntensity += (rawContinuous - smoothedContinuousIntensity) * smoothingAlpha(dt: dt, tau: envTau)
        if smoothedContinuousIntensity < 0.012 && rawContinuous < 0.012 {
            smoothedContinuousIntensity = 0
        }

        let targetSharpness = clamp(
            params.continuousSharpnessBase + centroidNormalized * params.continuousSharpnessSpectralScale,
            min: 0.05,
            max: 0.90
        )
        smoothedContinuousSharpness += (targetSharpness - smoothedContinuousSharpness) * smoothingAlpha(dt: dt, tau: 0.10)

        // Multi-band HPSS Percussive Transients + Micro-Body Envelopes.
        decayBeatConfidence(dt: dt)
        var emittedTransients: [MusicHapticsTransient] = []

        if hadPrevious {
            let fluxAlpha = smoothingAlpha(dt: dt, tau: 0.34)
            let kickRatio = onsetRatio(flux: hpssFeatures.subKickFlux, mean: kickFluxMean, dev: kickFluxDev)
            let punchRatio = onsetRatio(flux: hpssFeatures.punchBodyFlux, mean: punchFluxMean, dev: punchFluxDev)
            let snareRatio = onsetRatio(flux: hpssFeatures.snareSnapFlux, mean: snareFluxMean, dev: snareFluxDev)
            let crispRatio = onsetRatio(flux: hpssFeatures.crispHighFlux, mean: crispFluxMean, dev: crispFluxDev)

            let normSubKick = perceptualCurve(hpssFeatures.subKickEnergy / (normScale * 0.75))
            let normPunch = perceptualCurve(hpssFeatures.punchBodyEnergy / (normScale * 0.72))
            let normSnare = perceptualCurve(hpssFeatures.snareSnapEnergy / (normScale * 0.65))
            let normCrisp = perceptualCurve(hpssFeatures.crispHighEnergy / (normScale * 0.50))

            let neuralKickGain: Float
            let neuralSnareGain: Float
            let neuralGrooveGate: Float
            if let neural = neuralGuidance, neural.confidence >= 0.35 {
                let c = neural.confidence
                neuralKickGain = (1 - 0.35 * c) + (0.35 * c) * (0.65 + 0.85 * neural.kickAccent)
                neuralSnareGain = (1 - 0.35 * c) + (0.35 * c) * (0.65 + 0.85 * neural.snareCrisp)
                neuralGrooveGate = (1 - 0.30 * c) + (0.30 * c) * (0.55 + 0.75 * neural.groovePulse)
            } else {
                neuralKickGain = 1.0
                neuralSnareGain = 1.0
                neuralGrooveGate = 1.0
            }

            let kickScore = kickRatio * neuralKickGain
            let punchScore = punchRatio * neuralGrooveGate
            let snareScore = snareRatio * neuralSnareGain
            let crispScore = crispRatio * neuralSnareGain

            let prominent = restraint.prominentBands(in: hpssFeatures, dt: dt)
            let kickRising = prominent.subKick
                && hpssFeatures.subKickFlux > prevKickFlux * 0.88 && hpssFeatures.subKickEnergy > 0.004
            let punchRising = prominent.punchBody
                && hpssFeatures.punchBodyFlux > prevPunchFlux * 0.88 && hpssFeatures.punchBodyEnergy > 0.004
            let snareRising = (prominent.snareSnap || prominent.crispHigh)
                && hpssFeatures.snareSnapFlux > prevSnareFlux * 0.88 && hpssFeatures.snareSnapEnergy > 0.003
            let crispRising = prominent.crispHigh
                && hpssFeatures.crispHighFlux > prevCrispFlux * 0.88 && hpssFeatures.crispHighEnergy > 0.002

            let beatMultiplier = currentBeatPhaseMultiplier()
            let subHopOffset = estimateCausalOnsetOffsetSeconds(sampleRate: sampleRate)
            let bodyScale = params.transientBodyScale * activeGenreProfile.transientBodyMultiplier

            var candidate: MusicHapticsTransient?
            var candidatePriority = 0

            // 1. Sub/Kick onset (28–125 Hz percussive).
            let kickDominantOverPunch = hpssFeatures.subKickEnergy >= hpssFeatures.punchBodyEnergy * 0.45
                || hpssFeatures.subKickFlux >= hpssFeatures.punchBodyFlux * 0.60
            if kickRising,
               kickScore >= params.kickThreshold,
               (elapsedTime - lastKickTime) >= 0.125,
               normSubKick >= 0.18,
               kickDominantOverPunch {
                let rawStrength = clamp((kickScore - params.kickThreshold * 0.62) / 2.1, min: 0.36, max: 1.0)
                let intensity = clamp(rawStrength * params.kickGain * beatMultiplier * userIntensity, min: 0, max: 1)
                let hiBonus: Float = crispScore >= params.hiHatThreshold ? 0.04 : 0
                let sharpness = clamp(0.12 + normPunch * 0.08 + hiBonus, min: 0.10, max: 0.25)
                let bodyDur = bodyScale > 0.05 ? clamp(Float(0.040 + Double(rawStrength) * 0.032) * bodyScale, min: 0.025, max: 0.080) : 0
                let bodyInt = clamp(intensity * 0.56 * bodyScale, min: 0, max: 0.82)
                candidate = MusicHapticsTransient(
                    kind: .kick,
                    intensity: intensity,
                    sharpness: sharpness,
                    bodyDuration: TimeInterval(bodyDur),
                    bodyIntensity: bodyInt,
                    bodySharpness: 0.14,
                    offsetSeconds: subHopOffset
                )
                candidatePriority = 5
            }

            // 2. Snare / Crisp clap (460–2800 Hz + high burst).
            if candidate == nil,
               snareRising,
               snareScore >= params.snareThreshold,
               (crispScore >= params.hiHatThreshold * 0.55 || normCrisp >= 0.16 || normHigh >= 0.18),
               (elapsedTime - lastSnareTime) >= 0.105,
               (normSnare >= 0.15 || normMid >= 0.18) {
                let combinedScore = snareScore * 0.64 + crispScore * 0.36
                let rawStrength = clamp((combinedScore - params.snareThreshold * 0.58) / 2.2, min: 0.32, max: 1.0)
                let intensity = clamp(rawStrength * params.snareGain * beatMultiplier * userIntensity, min: 0, max: 1)
                let sharpness = clamp(0.54 + normCrisp * 0.18, min: 0.50, max: 0.75)
                let bodyDur = bodyScale > 0.05 ? clamp(Float(0.026 + Double(rawStrength) * 0.016) * bodyScale, min: 0.020, max: 0.048) : 0
                let bodyInt = clamp(intensity * 0.36 * bodyScale, min: 0, max: 0.60)
                candidate = MusicHapticsTransient(
                    kind: .snare,
                    intensity: intensity,
                    sharpness: sharpness,
                    bodyDuration: TimeInterval(bodyDur),
                    bodyIntensity: bodyInt,
                    bodySharpness: 0.48,
                    offsetSeconds: subHopOffset
                )
                candidatePriority = 4
            }

            // 3. Mid-low Punch / Body (125–460 Hz tom, bass slap, chord stab).
            if candidate == nil,
               punchRising,
               punchScore >= params.punchThreshold,
               (elapsedTime - lastPunchTime) >= 0.115,
               (elapsedTime - lastKickTime) >= 0.095,
               (normPunch >= 0.16 || normMid >= 0.20) {
                let rawStrength = clamp((punchScore - params.punchThreshold * 0.60) / 2.2, min: 0.28, max: 0.92)
                let intensity = clamp(rawStrength * params.punchGain * beatMultiplier * userIntensity, min: 0, max: 1)
                let sharpness = clamp(0.32 + normSnare * 0.12, min: 0.31, max: 0.46)
                let bodyDur = bodyScale > 0.05 ? clamp(Float(0.030 + Double(rawStrength) * 0.018) * bodyScale, min: 0.022, max: 0.052) : 0
                let bodyInt = clamp(intensity * 0.42 * bodyScale, min: 0, max: 0.65)
                candidate = MusicHapticsTransient(
                    kind: .punch,
                    intensity: intensity,
                    sharpness: sharpness,
                    bodyDuration: TimeInterval(bodyDur),
                    bodyIntensity: bodyInt,
                    bodySharpness: 0.28,
                    offsetSeconds: subHopOffset
                )
                candidatePriority = 3
            }

            // 4. Bass attack (sub/low pluck when kick didn't fire).
            if candidate == nil,
               kickRising,
               kickScore >= params.kickThreshold * 0.78,
               (elapsedTime - lastBassAttackTime) >= 0.14,
               (elapsedTime - lastKickTime) >= 0.12,
               normSubKick >= 0.14,
               kickDominantOverPunch {
                let rawStrength = clamp((kickScore - params.kickThreshold * 0.50) / 2.0, min: 0.24, max: 0.80)
                let intensity = clamp(rawStrength * params.bassAttackGain * userIntensity, min: 0, max: 1)
                let sharpness = clamp(0.19 + normPunch * 0.11, min: 0.16, max: 0.34)
                let bodyDur = bodyScale > 0.05 ? clamp(0.030 * bodyScale, min: 0.020, max: 0.042) : 0
                let bodyInt = clamp(intensity * 0.34 * bodyScale, min: 0, max: 0.50)
                candidate = MusicHapticsTransient(
                    kind: .bassAttack,
                    intensity: intensity,
                    sharpness: sharpness,
                    bodyDuration: TimeInterval(bodyDur),
                    bodyIntensity: bodyInt,
                    bodySharpness: 0.18,
                    offsetSeconds: subHopOffset
                )
                candidatePriority = 2
            }

            // 5. Hi-hat / bright crisp tick (suppressed on ballads/ambient to avoid irritation).
            let hatScale = activeGenreProfile.hiHatActivityScale
            if candidate == nil,
               hatScale > 0.05,
               crispRising,
               crispScore >= params.hiHatThreshold,
               (elapsedTime - lastHiHatTime) >= (0.075 * activeGenreProfile.spacingMultiplier),
               (normCrisp >= 0.12 || normHigh >= 0.14) {
                let rawStrength = clamp((crispScore - params.hiHatThreshold * 0.62) / 2.4, min: 0.22, max: 0.82)
                let intensity = clamp(rawStrength * params.hiHatGain * hatScale * userIntensity, min: 0, max: 1)
                let sharpness = clamp(0.79 + centroidNormalized * 0.16, min: 0.75, max: 0.96)
                candidate = MusicHapticsTransient(
                    kind: .hiHat,
                    intensity: intensity,
                    sharpness: sharpness,
                    bodyDuration: 0,
                    bodyIntensity: 0,
                    bodySharpness: sharpness,
                    offsetSeconds: subHopOffset
                )
                candidatePriority = 1
            }

            if let candidate,
               let transient = restraint.passing(candidate, params: params, userIntensity: userIntensity) {
                let sinceLast = elapsedTime - lastTransientTime
                let prevPriority = priority(of: lastTransientKind)
                let minSpacing = params.transientMinSpacingSeconds * activeGenreProfile.spacingMultiplier
                let spacingOK = sinceLast >= minSpacing
                    || (candidatePriority >= 4 && prevPriority <= 1 && sinceLast >= 0.022)

                if spacingOK {
                    emittedTransients.append(transient)
                    restraint.felt(candidate, userIntensity: userIntensity)
                    lastTransientTime = elapsedTime
                    lastTransientKind = transient.kind
                    switch transient.kind {
                    case .kick:
                        lastKickTime = elapsedTime
                        pulseDensityHz = min(8.0, pulseDensityHz + 0.45)
                        recordBeatOnset(at: elapsedTime)
                    case .snare:
                        lastSnareTime = elapsedTime
                        pulseDensityHz = min(8.0, pulseDensityHz + 0.40)
                        recordBeatOnset(at: elapsedTime)
                    case .punch:
                        lastPunchTime = elapsedTime
                        pulseDensityHz = min(8.0, pulseDensityHz + 0.25)
                    case .bassAttack:
                        lastBassAttackTime = elapsedTime
                        pulseDensityHz = min(8.0, pulseDensityHz + 0.15)
                    case .hiHat:
                        lastHiHatTime = elapsedTime
                    }
                }
            }

            updateFluxStats(flux: hpssFeatures.subKickFlux, mean: &kickFluxMean, dev: &kickFluxDev, alpha: fluxAlpha)
            updateFluxStats(flux: hpssFeatures.punchBodyFlux, mean: &punchFluxMean, dev: &punchFluxDev, alpha: fluxAlpha)
            updateFluxStats(flux: hpssFeatures.snareSnapFlux, mean: &snareFluxMean, dev: &snareFluxDev, alpha: fluxAlpha)
            updateFluxStats(flux: hpssFeatures.crispHighFlux, mean: &crispFluxMean, dev: &crispFluxDev, alpha: fluxAlpha)
            prevKickFlux = hpssFeatures.subKickFlux
            prevPunchFlux = hpssFeatures.punchBodyFlux
            prevSnareFlux = hpssFeatures.snareSnapFlux
            prevCrispFlux = hpssFeatures.crispHighFlux
        }

        let energies = MusicHapticsBandEnergies(
            low: smoothedLow,
            mid: smoothedMid,
            high: smoothedHigh,
            percussive: smoothedPercussiveRatio,
            harmonic: clamp(normHarmonic, min: 0, max: 1),
            subKick: clamp(hpssFeatures.subKickEnergy / max(normScale, 0.016), min: 0, max: 1),
            punchBody: clamp(hpssFeatures.punchBodyEnergy / max(normScale, 0.016), min: 0, max: 1),
            snareCrisp: clamp((hpssFeatures.snareSnapEnergy + hpssFeatures.crispHighEnergy) / max(normScale, 0.016), min: 0, max: 1),
            harmonicSwell: clamp(gatedSwell, min: 0, max: 1)
        )

        return MusicHapticsFrame(
            continuousIntensity: smoothedContinuousIntensity,
            continuousSharpness: smoothedContinuousSharpness,
            transients: emittedTransients,
            bandEnergies: energies,
            beatConfidence: beatConfidence,
            estimatedBPM: estimatedBeatPeriod.map { 60.0 / $0 },
            isSilent: false,
            detectedGenreProfile: activeGenreProfile,
            harmonicSwell: clamp(gatedSwell, min: 0, max: 1),
            percussiveRatio: smoothedPercussiveRatio,
            neuralGuidanceActive: neuralGuidance != nil
        )
    }

    // MARK: - Genre & Acoustic Regime Resolution

    private func resolveGenreProfile(
        hint: MusicHapticsGenreHint,
        neuralGuidance: MusicHapticsNeuralGuidance?,
        centroidNormalized: Float,
        instantPercussiveRatio: Float
    ) -> MusicHapticsGenreProfile {
        if let neural = neuralGuidance, neural.confidence >= 0.55 {
            return neural.dominantGenreProfile
        }
        switch hint {
        case .electronicDance, .pop:
            if smoothedPercussiveRatio < 0.14 && pulseDensityHz < 0.45 && elapsedTime > 2.0 {
                return .balladAmbient
            }
            return .rhythmicPopElectronic
        case .rockHipHop:
            return .rockHipHop
        case .classicalOrchestral:
            return .classicalAcoustic
        case .balladAcoustic:
            if smoothedPercussiveRatio >= 0.42 && pulseDensityHz >= 1.8 {
                return .rhythmicPopElectronic
            }
            return .balladAmbient
        case .unknown:
            if smoothedPercussiveRatio >= 0.34 && pulseDensityHz >= 1.1 {
                return centroidNormalized < 0.35 ? .rockHipHop : .rhythmicPopElectronic
            }
            if elapsedTime > 1.8,
               instantPercussiveRatio < 0.35,
               smoothedPercussiveRatio < 0.18,
               pulseDensityHz < 0.6 {
                return centroidNormalized > 0.32 ? .classicalAcoustic : .balladAmbient
            }
            return .rhythmicPopElectronic
        }
    }

    // MARK: - Classic Style

    /// Original onset and bass mapping on its 20 ms hop, sharing this analyzer's window copy,
    /// RMS, FFT and quiet-passage gate. Neural guidance never reaches it.
    private func analyzeClassicWindow(
        _ samples: UnsafeBufferPointer<Float>,
        sampleRate: Double,
        deltaTime: TimeInterval,
        track: MusicHapticsTrackInfo,
        userIntensity: Float
    ) -> MusicHapticsFrame {
        guard let dt = classic.takeAnalysisStep(deltaTime: deltaTime) else {
            return classic.heldFrame
        }
        loadInput(samples)
        let tailCount = MusicHapticsClassicAnalyzer.tailSampleCount(sampleRate: sampleRate, fftSize: fftSize)
        let activeRMS = max(
            computeRMS(buffer: inputBuffer, start: 0, count: fftSize),
            computeRMS(buffer: inputBuffer, start: fftSize - tailCount, count: tailCount)
        )
        if activeRMS < MusicHapticsClassicAnalyzer.silenceRMSThreshold {
            restraint.decayForSilence(dt: dt)
            return classic.decayForSilence(deltaTime: dt)
        }
        computeMagnitudeSpectrum()
        // Only the kick band is separated here. Its rise spans two 10 ms hops, hence the smaller share:
        // a soft intro has to stay as still as in the other styles.
        let lowBands = hpss.process(magnitudes: magnitudes, binWidth: sampleRate / Double(fftSize), maxFrequencyHz: 200)
        restraint.follow(activeRMS: activeRMS, kickRise: lowBands.subKickFlux * 0.65, track: track, dt: dt)
        return classic.analyze(
            magnitudes: magnitudes,
            activeRMS: activeRMS,
            sampleRate: sampleRate,
            fftSize: fftSize,
            deltaTime: dt,
            userIntensity: userIntensity,
            restraint: restraint
        )
    }

    // MARK: - DSP Primitives

    /// Copies the newest samples into `inputBuffer`, right-aligned and zero-padded when short.
    private func loadInput(_ samples: UnsafeBufferPointer<Float>) {
        let copyCount = min(samples.count, fftSize)
        if copyCount < fftSize {
            let pad = fftSize - copyCount
            for i in 0..<pad { inputBuffer[i] = 0 }
            if let base = samples.baseAddress {
                inputBuffer.withUnsafeMutableBufferPointer { dst in
                    (dst.baseAddress! + pad).update(from: base, count: copyCount)
                }
            }
        } else if let base = samples.baseAddress {
            let srcOffset = samples.count - fftSize
            inputBuffer.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.update(from: base + srcOffset, count: fftSize)
            }
        }
    }

    private func ensureFilterbank(sampleRate: Double) {
        if melFilterbank != nil, abs(melFilterbankSampleRate - sampleRate) < 1.0 {
            return
        }
        melFilterbank = MusicHapticsMelFilterbank(sampleRate: sampleRate, fftSize: fftSize)
        melFilterbankSampleRate = sampleRate
    }

    /// Estimates the newest transient's sub-window offset (`-0.016 ... -0.002` s) relative to `windowEnd`
    /// by scanning 4 consecutive ~5 ms tail slices inside the newest 20 ms of `inputBuffer`.
    private func estimateCausalOnsetOffsetSeconds(sampleRate: Double) -> TimeInterval {
        let sliceCount = 4
        let sliceSamples = max(48, min(fftSize / 8, Int((sampleRate * 0.005).rounded())))
        let totalTail = sliceCount * sliceSamples
        guard totalTail <= fftSize else { return -0.005 }

        let baseOffset = fftSize - totalTail
        var prevEnergy = computeRMS(buffer: inputBuffer, start: max(0, baseOffset - sliceSamples), count: sliceSamples)
        var bestJump: Float = 0
        var bestSlice = sliceCount - 1
        for idx in 0..<sliceCount {
            let energy = computeRMS(buffer: inputBuffer, start: baseOffset + idx * sliceSamples, count: sliceSamples)
            let jump = energy - prevEnergy
            if jump > bestJump {
                bestJump = jump
                bestSlice = idx
            }
            prevEnergy = energy
        }
        let slicesFromEnd = Double(sliceCount - 1 - bestSlice) + 0.5
        return -(slicesFromEnd * Double(sliceSamples) / sampleRate)
    }

    private func computeRMS(buffer: [Float], start: Int, count: Int) -> Float {
        guard count > 0, start >= 0, start + count <= buffer.count else { return 0 }
        #if canImport(Accelerate)
        var rms: Float = 0
        buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            vDSP_rmsqv(base + start, 1, &rms, vDSP_Length(count))
        }
        return rms.isFinite ? rms : 0
        #else
        var sumSq: Float = 0
        for i in start..<(start + count) {
            let v = buffer[i]
            sumSq += v * v
        }
        return sqrtf(sumSq / Float(count))
        #endif
    }

    private func computeMagnitudeSpectrum() {
        #if canImport(Accelerate)
        guard let fft else { return }
        vDSP_vmul(inputBuffer, 1, hannWindow, 1, &windowedBuffer, 1, vDSP_Length(fftSize))
        windowedBuffer.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: DSPComplex.self).baseAddress else { return }
            realBuffer.withUnsafeMutableBufferPointer { rBuf in
                imagBuffer.withUnsafeMutableBufferPointer { iBuf in
                    guard let rBase = rBuf.baseAddress, let iBase = iBuf.baseAddress else { return }
                    var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                    vDSP_ctoz(src, 2, &split, 1, vDSP_Length(halfSize))
                    fft.forward(input: split, output: &split)
                    vDSP_zvmags(&split, 1, &magnitudesSq, 1, vDSP_Length(halfSize))
                }
            }
        }
        var count = Int32(halfSize)
        vvsqrtf(&magnitudes, magnitudesSq, &count)
        var scale = Float(4.0) / Float(fftSize)
        magnitudes.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_vsmul(base, 1, &scale, base, 1, vDSP_Length(halfSize))
        }
        magnitudes[0] = 0
        #else
        let n = fftSize
        for i in 0..<n { windowedBuffer[i] = inputBuffer[i] * hannWindow[i] }
        let twoPiOverN = 2.0 * Float.pi / Float(n)
        let scale = 4.0 / Float(n)
        magnitudes[0] = 0
        for k in 1..<halfSize {
            var re: Float = 0
            var im: Float = 0
            let step = twoPiOverN * Float(k)
            for i in 0..<n {
                let angle = step * Float(i)
                re += windowedBuffer[i] * cosf(angle)
                im -= windowedBuffer[i] * sinf(angle)
            }
            magnitudes[k] = sqrtf(re * re + im * im) * scale
        }
        #endif
    }

    private func bandRMSEnergy(from lo: Int, through hi: Int) -> Float {
        guard lo <= hi, lo >= 1, hi < halfSize else { return 0 }
        var sumSq: Float = 0
        let count = hi - lo + 1
        for bin in lo...hi {
            let mag = magnitudes[bin]
            sumSq += mag * mag
        }
        return sqrtf(sumSq / Float(count))
    }

    private func computeNormalizedSpectralCentroid(from lo: Int, through hi: Int, binWidth: Double) -> Float {
        guard lo <= hi, lo >= 1, hi < halfSize else { return 0.3 }
        var weightedFreqSum: Double = 0
        var magSum: Double = 0
        for bin in lo...hi {
            let mag = Double(magnitudes[bin])
            weightedFreqSum += mag * (Double(bin) * binWidth)
            magSum += mag
        }
        guard magSum > 1e-6 else { return 0.25 }
        let centroidHz = max(40.0, min(8000.0, weightedFreqSum / magSum))
        let logPos = (log2(centroidHz) - log2(40.0)) / (log2(8000.0) - log2(40.0))
        return clamp(Float(logPos), min: 0, max: 1)
    }

    private func onsetRatio(flux: Float, mean: Float, dev: Float) -> Float {
        let floorThreshold = max(mean + dev * 0.85, 0.0018)
        return flux / floorThreshold
    }

    private func updateFluxStats(flux: Float, mean: inout Float, dev: inout Float, alpha: Float) {
        let deviation = abs(flux - mean)
        mean = max(0.0006, mean + (flux - mean) * alpha)
        dev = max(0.0004, dev + (deviation - dev) * alpha)
    }

    // MARK: - Lightweight Tempo / Beat Confidence Tracker

    private func recordBeatOnset(at timestamp: TimeInterval) {
        onsetTimes[onsetWriteIndex] = timestamp
        onsetWriteIndex = (onsetWriteIndex + 1) % Self.onsetHistoryCapacity
        onsetCount = min(onsetCount + 1, Self.onsetHistoryCapacity)
        lastStrongBeatTime = timestamp

        guard onsetCount >= 4 else { return }

        var ordered: [TimeInterval] = []
        ordered.reserveCapacity(onsetCount)
        let oldest = onsetCount < Self.onsetHistoryCapacity ? 0 : onsetWriteIndex
        for i in 0..<onsetCount {
            ordered.append(onsetTimes[(oldest + i) % Self.onsetHistoryCapacity])
        }

        var intervals: [TimeInterval] = []
        intervals.reserveCapacity(ordered.count)
        for i in 1..<ordered.count {
            var dt = ordered[i] - ordered[i - 1]
            guard dt >= 0.14, dt <= 2.4 else { continue }
            while dt < 0.33 { dt *= 2 }
            while dt > 0.86 { dt *= 0.5 }
            intervals.append(dt)
        }
        guard intervals.count >= 3 else { return }

        var bestPeriod: TimeInterval = 0
        var bestWeight: Double = 0
        for candidate in intervals {
            var weightedSum = 0.0
            var weightTotal = 0.0
            for (idx, other) in intervals.enumerated() {
                if abs(other - candidate) <= candidate * 0.12 {
                    let recency = 0.5 + 0.5 * (Double(idx + 1) / Double(intervals.count))
                    weightedSum += other * recency
                    weightTotal += recency
                }
            }
            if weightTotal > bestWeight {
                bestWeight = weightTotal
                bestPeriod = weightedSum / weightTotal
            }
        }

        let totalRecency = (0..<intervals.count).reduce(0.0) { acc, idx in
            acc + 0.5 + 0.5 * (Double(idx + 1) / Double(intervals.count))
        }
        let clusterRatio = totalRecency > 0 ? Float(bestWeight / totalRecency) : 0
        let sampleConfidence = Float(min(intervals.count, 8)) / 8.0
        let measuredConfidence = clamp(clusterRatio * sampleConfidence, min: 0, max: 1)

        if let existing = estimatedBeatPeriod, abs(existing - bestPeriod) <= existing * 0.15 {
            estimatedBeatPeriod = existing * 0.72 + bestPeriod * 0.28
        } else if measuredConfidence >= 0.45 {
            estimatedBeatPeriod = bestPeriod
        }
        beatConfidence = beatConfidence * 0.65 + measuredConfidence * 0.35
    }

    private func decayBeatConfidence(dt: TimeInterval) {
        if (elapsedTime - lastStrongBeatTime) > 1.8 {
            let decay = smoothingAlpha(dt: dt, tau: 1.5)
            beatConfidence *= (1 - decay)
            if beatConfidence < 0.05 {
                beatConfidence = 0
                estimatedBeatPeriod = nil
            }
        }
    }

    private func currentBeatPhaseMultiplier() -> Float {
        guard beatConfidence >= 0.45, let period = estimatedBeatPeriod, period > 0.2 else { return 1.0 }
        let sinceBeat = elapsedTime - lastStrongBeatTime
        guard sinceBeat >= 0 else { return 1.0 }
        let cycles = sinceBeat / period
        let phaseDist = abs(cycles - cycles.rounded())
        let authority = clamp((beatConfidence - 0.45) / 0.55, min: 0, max: 1)
        if phaseDist <= 0.16 {
            return 1.0 + 0.18 * authority
        } else if phaseDist >= 0.32 {
            return 1.0 - 0.14 * authority
        }
        return 1.0
    }

    private func priority(of kind: MusicHapticsTransient.Kind?) -> Int {
        switch kind {
        case .kick: 5
        case .snare: 4
        case .punch: 3
        case .bassAttack: 2
        case .hiHat: 1
        case nil: 0
        }
    }

    private func perceptualCurve(_ x: Float) -> Float {
        guard x.isFinite, x > 0 else { return 0 }
        return clamp(powf(min(x, 2.0) / 1.15, 0.68), min: 0, max: 1)
    }

    private func smoothingAlpha(dt: TimeInterval, tau: TimeInterval) -> Float {
        guard tau > 0 else { return 1 }
        return Float(1.0 - exp(-dt / tau))
    }

    private func clamp(_ value: Float, min lo: Float, max hi: Float) -> Float {
        guard value.isFinite else { return lo }
        return Swift.min(hi, Swift.max(lo, value))
    }
}
