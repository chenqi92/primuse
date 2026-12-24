import Foundation

/// Mapping behind the Classic Music Haptics style: the original onset and bass feel.
///
/// Outside quiet passages, Classic keeps an always-on texture that follows the weighted band energy
/// and the song's macro dynamics, and adds plain kick, snare, bass-attack and hi-hat taps picked from
/// raw spectral flux. It runs on the original 20 ms analysis hop and has no harmonic/percussive
/// separation, beat-gap gate, decaying bodies, sub-hop timing or genre adaptation. It never
/// reads neural guidance.
///
/// `MusicHapticsAnalyzer` owns one instance and hands it the shared window RMS, FFT magnitudes
/// and the restraint of the passage, so this type only holds the mapping state.
/// Use it from the analyzer's serialized queue.
struct MusicHapticsClassicAnalyzer {
    /// Original analysis cadence. Shorter caller hops are accumulated; the windows in between
    /// repeat the current texture without new taps.
    static let analysisHopSeconds: TimeInterval = 0.02
    /// About -55 dBFS.
    static let silenceRMSThreshold: Float = 0.0018
    private static let onsetHistoryCapacity = 16

    /// Adaptive positive-flux baseline for one band.
    fileprivate struct FluxBaseline {
        var mean: Float
        var deviation: Float
        var previous: Float = 0

        func onsetRatio(_ flux: Float) -> Float {
            flux / max(mean + deviation * 0.85, 0.0025)
        }

        /// Rising edge, so one broad drum body does not fire on several hops.
        func isRising(_ flux: Float) -> Bool {
            flux > previous * 0.92
        }

        mutating func update(_ flux: Float, alpha: Float) {
            let spread = abs(flux - mean)
            mean = max(0.0008, mean + (flux - mean) * alpha)
            deviation = max(0.0005, deviation + (spread - deviation) * alpha)
            previous = flux
        }
    }

    fileprivate struct State {
        var pendingDelta: TimeInterval = 0
        var elapsedTime: TimeInterval = 0
        var hasPreviousSpectrum = false
        var isSilent = true
        var rollingEnergyRef: Float = 0.06
        var macroEnergySlow: Float = 0.06
        var macroEnergyMedium: Float = 0
        var continuousIntensity: Float = 0
        var continuousSharpness: Float = 0.22
        var low: Float = 0
        var mid: Float = 0
        var high: Float = 0
        var lowFlux = FluxBaseline(mean: 0.002, deviation: 0.001)
        var midFlux = FluxBaseline(mean: 0.002, deviation: 0.001)
        var highFlux = FluxBaseline(mean: 0.0015, deviation: 0.0008)
        var lastTransientTime: TimeInterval = -10
        var lastTransientKind: MusicHapticsTransient.Kind?
        var lastKickTime: TimeInterval = -10
        var lastSnareTime: TimeInterval = -10
        var lastBassAttackTime: TimeInterval = -10
        var lastHiHatTime: TimeInterval = -10
        var onsetCount = 0
        var onsetWriteIndex = 0
        var estimatedBeatPeriod: TimeInterval?
        var beatConfidence: Float = 0
        var lastStrongBeatTime: TimeInterval = -10
    }

    /// Band levels of one analysis hop, already normalized against the rolling reference.
    fileprivate struct BandReading {
        let lowFlux: Float
        let midFlux: Float
        let highFlux: Float
        let lowEnergy: Float
        let midEnergy: Float
        let highEnergy: Float
        let normLow: Float
        let normMid: Float
        let normHigh: Float
        let centroid: Float
    }

    private var state = State()
    private var previousMagnitudes: [Float]
    private var onsetTimes: [TimeInterval]

    init(binCount: Int) {
        previousMagnitudes = Array(repeating: 0, count: max(1, binCount))
        onsetTimes = Array(repeating: 0, count: Self.onsetHistoryCapacity)
    }

    /// Clears envelopes, flux baselines, tap cooldowns, tempo tracking and the stored spectrum.
    mutating func reset() {
        state = State()
        for i in previousMagnitudes.indices { previousMagnitudes[i] = 0 }
    }

    /// Window length of the "recent tail" RMS used next to the whole-window RMS.
    static func tailSampleCount(sampleRate: Double, fftSize: Int) -> Int {
        min(fftSize, max(128, Int(sampleRate * 0.015)))
    }

    /// Adds the caller's hop and returns the time to analyze once a full classic hop has
    /// passed. `nil` means this window is skipped and `heldFrame` stands in for it.
    mutating func takeAnalysisStep(deltaTime: TimeInterval) -> TimeInterval? {
        let step = deltaTime.isFinite && deltaTime > 0 ? deltaTime : Self.analysisHopSeconds
        state.pendingDelta += step
        guard state.pendingDelta >= Self.analysisHopSeconds - 0.0005 else { return nil }
        let dt = min(state.pendingDelta, 0.25)
        state.pendingDelta = 0
        state.elapsedTime += dt
        return dt
    }

    /// The current texture without taps, so a tap is never reported twice.
    var heldFrame: MusicHapticsFrame {
        makeFrame(transients: [], isSilent: state.isSilent)
    }

    /// Releases the texture while the window stays below the silence threshold.
    mutating func decayForSilence(deltaTime dt: TimeInterval) -> MusicHapticsFrame {
        let params = MusicHapticsStyle.classic.parameters
        let keep = 1 - smoothingAlpha(dt: dt, tau: max(0.05, params.releaseTimeSeconds * 0.55))
        state.continuousIntensity *= keep
        if state.continuousIntensity < 0.01 { state.continuousIntensity = 0 }
        state.low *= keep
        state.mid *= keep
        state.high *= keep
        decayBeatConfidence(dt: dt)
        state.hasPreviousSpectrum = false
        state.isSilent = state.continuousIntensity < 0.01
        return makeFrame(transients: [], isSilent: state.isSilent)
    }

    /// Maps one non-silent analysis hop to the always-on texture and at most one tap. `restraint` keeps
    /// both still in passages that are quiet for the song.
    mutating func analyze(
        magnitudes: [Float],
        activeRMS: Float,
        sampleRate: Double,
        fftSize: Int,
        deltaTime dt: TimeInterval,
        userIntensity: Float,
        restraint: MusicHapticsRestraint
    ) -> MusicHapticsFrame {
        let params = MusicHapticsStyle.classic.parameters
        let reading = readBands(magnitudes: magnitudes, activeRMS: activeRMS, sampleRate: sampleRate, fftSize: fftSize, dt: dt)
        let hadPrevious = state.hasPreviousSpectrum
        state.hasPreviousSpectrum = true
        state.isSilent = false

        // Macro contour in 0.55...1.38 lets breakdowns soften and choruses or drops swell.
        state.macroEnergyMedium += (activeRMS - state.macroEnergyMedium) * smoothingAlpha(dt: dt, tau: 0.45)
        state.macroEnergySlow = max(
            0.012,
            state.macroEnergySlow + (activeRMS - state.macroEnergySlow) * smoothingAlpha(dt: dt, tau: 4.5)
        )
        let macroRatio = clamp(state.macroEnergyMedium / max(state.macroEnergySlow, 0.012), min: 0.55, max: 1.38)

        let telemetryAlpha = smoothingAlpha(dt: dt, tau: 0.06)
        state.low += (reading.normLow - state.low) * telemetryAlpha
        state.mid += (reading.normMid - state.mid) * telemetryAlpha
        state.high += (reading.normHigh - state.high) * telemetryAlpha

        let weightedEnergy = reading.normLow * params.continuousBassWeight
            + reading.normMid * params.continuousMidWeight
            + reading.normHigh * params.continuousHighWeight
        let ungatedContinuous = clamp(weightedEnergy * params.continuousGain * macroRatio * userIntensity, min: 0, max: 1)
        let rawContinuous = ungatedContinuous * restraint.texturePresence
        let envTau = rawContinuous >= state.continuousIntensity ? params.attackTimeSeconds : params.releaseTimeSeconds
        state.continuousIntensity += (rawContinuous - state.continuousIntensity) * smoothingAlpha(dt: dt, tau: envTau)
        if state.continuousIntensity < 0.01 && rawContinuous < 0.01 { state.continuousIntensity = 0 }

        let targetSharpness = clamp(
            params.continuousSharpnessBase + reading.centroid * params.continuousSharpnessSpectralScale,
            min: 0.05,
            max: 0.95
        )
        state.continuousSharpness += (targetSharpness - state.continuousSharpness) * smoothingAlpha(dt: dt, tau: 0.11)

        decayBeatConfidence(dt: dt)
        var transients: [MusicHapticsTransient] = []
        if hadPrevious {
            if let tap = pickTap(reading, params: params, userIntensity: userIntensity, restraint: restraint) {
                transients.append(tap)
            }
            let fluxAlpha = smoothingAlpha(dt: dt, tau: 0.38)
            state.lowFlux.update(reading.lowFlux, alpha: fluxAlpha)
            state.midFlux.update(reading.midFlux, alpha: fluxAlpha)
            state.highFlux.update(reading.highFlux, alpha: fluxAlpha)
        }
        return makeFrame(transients: transients, isSilent: false)
    }
}

private extension MusicHapticsClassicAnalyzer {
    func makeFrame(transients: [MusicHapticsTransient], isSilent: Bool) -> MusicHapticsFrame {
        MusicHapticsFrame(
            continuousIntensity: state.continuousIntensity,
            continuousSharpness: state.continuousSharpness,
            transients: transients,
            bandEnergies: MusicHapticsBandEnergies(low: state.low, mid: state.mid, high: state.high),
            beatConfidence: state.beatConfidence,
            estimatedBPM: state.estimatedBeatPeriod.map { 60.0 / $0 },
            isSilent: isSilent
        )
    }

    /// Low 20–180 Hz, mid 180–2000 Hz, high 2000–8000 Hz energy and positive flux against the
    /// previous hop, plus the log-mapped centroid. Stores this hop's spectrum for the next one.
    mutating func readBands(
        magnitudes: [Float],
        activeRMS: Float,
        sampleRate: Double,
        fftSize: Int,
        dt: TimeInterval
    ) -> BandReading {
        let halfSize = min(magnitudes.count, previousMagnitudes.count)
        let binWidth = sampleRate / Double(max(1, fftSize))
        let lowLo = max(1, Int(floor(20.0 / binWidth)))
        let lowHi = min(halfSize - 1, max(lowLo, Int(ceil(180.0 / binWidth))))
        let midLo = min(halfSize - 1, lowHi + 1)
        let midHi = min(halfSize - 1, max(midLo, Int(ceil(2000.0 / binWidth))))
        let highLo = min(halfSize - 1, midHi + 1)
        let highHi = min(halfSize - 1, max(highLo, Int(ceil(8000.0 / binWidth))))

        let low = bandEnergyAndFlux(magnitudes, from: lowLo, through: lowHi)
        let mid = bandEnergyAndFlux(magnitudes, from: midLo, through: midHi)
        let high = bandEnergyAndFlux(magnitudes, from: highLo, through: highHi)
        let centroid = normalizedCentroid(magnitudes, from: lowLo, through: highHi, binWidth: binWidth, halfSize: halfSize)
        for i in 0..<halfSize { previousMagnitudes[i] = magnitudes[i] }

        // Rolling reference keeps macro build-ups and drops while adapting to mastering loudness.
        let refTau: TimeInterval = activeRMS > state.rollingEnergyRef ? 1.8 : 5.5
        state.rollingEnergyRef = max(
            0.012,
            min(0.65, state.rollingEnergyRef + (activeRMS - state.rollingEnergyRef) * smoothingAlpha(dt: dt, tau: refTau))
        )
        let normScale = max(state.rollingEnergyRef * 1.15, 0.018)
        return BandReading(
            lowFlux: low.flux,
            midFlux: mid.flux,
            highFlux: high.flux,
            lowEnergy: low.energy,
            midEnergy: mid.energy,
            highEnergy: high.energy,
            normLow: perceptualCurve(low.energy / (normScale * 0.95)),
            normMid: perceptualCurve(mid.energy / (normScale * 0.85)),
            normHigh: perceptualCurve(high.energy / (normScale * 0.65)),
            centroid: centroid
        )
    }

    /// Kick, then snare, bass attack and hi-hat, with per-kind cooldowns and a global spacing
    /// guard that lets a kick or snare cut in shortly after a hi-hat.
    mutating func pickTap(
        _ r: BandReading,
        params: MusicHapticsStyleParameters,
        userIntensity: Float,
        restraint: MusicHapticsRestraint
    ) -> MusicHapticsTransient? {
        let now = state.elapsedTime
        let lowRatio = state.lowFlux.onsetRatio(r.lowFlux)
        let midRatio = state.midFlux.onsetRatio(r.midFlux)
        let highRatio = state.highFlux.onsetRatio(r.highFlux)
        let lowRising = state.lowFlux.isRising(r.lowFlux) && r.lowEnergy > 0.008
        let midRising = state.midFlux.isRising(r.midFlux) && r.midEnergy > 0.007
        let highRising = state.highFlux.isRising(r.highFlux) && r.highEnergy > 0.004
        let beatMultiplier = currentBeatPhaseMultiplier()

        var candidate: MusicHapticsTransient?
        var candidatePriority = 0
        if lowRising, lowRatio >= params.kickThreshold, now - state.lastKickTime >= 0.13, r.normLow >= 0.22 {
            let strength = clamp((lowRatio - params.kickThreshold * 0.65) / 2.2, min: 0.35, max: 1.0)
            let intensity = clamp(strength * params.kickGain * beatMultiplier * userIntensity, min: 0, max: 1)
            // A crisp top on the kick sharpens it slightly instead of firing a second tap.
            let hiBonus: Float = highRatio >= params.hiHatThreshold ? 0.07 : 0
            let sharpness = clamp(0.14 + r.normMid * 0.10 + hiBonus, min: 0.10, max: 0.36)
            candidate = MusicHapticsTransient(kind: .kick, intensity: intensity, sharpness: sharpness)
            candidatePriority = 4
        }
        if candidate == nil, midRising, midRatio >= params.snareThreshold,
           highRatio >= params.hiHatThreshold * 0.68 || r.normHigh >= 0.20,
           now - state.lastSnareTime >= 0.11, r.normMid >= 0.20 {
            let combined = midRatio * 0.62 + highRatio * 0.38
            let strength = clamp((combined - params.snareThreshold * 0.6) / 2.3, min: 0.30, max: 1.0)
            let intensity = clamp(strength * params.snareGain * beatMultiplier * userIntensity, min: 0, max: 1)
            let sharpness = clamp(0.54 + r.normHigh * 0.22, min: 0.48, max: 0.78)
            candidate = MusicHapticsTransient(kind: .snare, intensity: intensity, sharpness: sharpness)
            candidatePriority = 3
        }
        if candidate == nil, lowRising, lowRatio >= params.kickThreshold * 0.78,
           now - state.lastBassAttackTime >= 0.14, now - state.lastKickTime >= 0.12, r.normLow >= 0.18 {
            let strength = clamp((lowRatio - params.kickThreshold * 0.50) / 2.0, min: 0.25, max: 0.85)
            let intensity = clamp(strength * params.bassAttackGain * userIntensity, min: 0, max: 1)
            let sharpness = clamp(0.20 + r.normMid * 0.12, min: 0.16, max: 0.38)
            candidate = MusicHapticsTransient(kind: .bassAttack, intensity: intensity, sharpness: sharpness)
            candidatePriority = 2
        }
        if candidate == nil, highRising, highRatio >= params.hiHatThreshold,
           now - state.lastHiHatTime >= 0.075, r.normHigh >= 0.14 {
            let strength = clamp((highRatio - params.hiHatThreshold * 0.65) / 2.5, min: 0.22, max: 0.85)
            let intensity = clamp(strength * params.hiHatGain * userIntensity, min: 0, max: 1)
            let sharpness = clamp(0.78 + r.centroid * 0.17, min: 0.74, max: 0.96)
            candidate = MusicHapticsTransient(kind: .hiHat, intensity: intensity, sharpness: sharpness)
            candidatePriority = 1
        }

        guard let candidate, let tap = restraint.softened(candidate, userIntensity: userIntensity) else { return nil }
        let sinceLast = now - state.lastTransientTime
        let spacingOK = sinceLast >= params.transientMinSpacingSeconds
            || (candidatePriority >= 3 && priority(of: state.lastTransientKind) <= 1 && sinceLast >= 0.025)
        guard spacingOK else { return nil }

        state.lastTransientTime = now
        state.lastTransientKind = tap.kind
        switch tap.kind {
        case .kick:
            state.lastKickTime = now
            recordBeatOnset(at: now)
        case .snare:
            state.lastSnareTime = now
            recordBeatOnset(at: now)
        case .bassAttack:
            state.lastBassAttackTime = now
        case .hiHat:
            state.lastHiHatTime = now
        case .punch:
            break
        }
        return tap
    }

    func bandEnergyAndFlux(_ magnitudes: [Float], from lo: Int, through hi: Int) -> (energy: Float, flux: Float) {
        guard lo <= hi, lo >= 1, hi < magnitudes.count, hi < previousMagnitudes.count else { return (0, 0) }
        var sumSq: Float = 0
        var flux: Float = 0
        for bin in lo...hi {
            let mag = magnitudes[bin]
            sumSq += mag * mag
            let diff = mag - previousMagnitudes[bin]
            if diff > 0 { flux += diff }
        }
        let count = Float(hi - lo + 1)
        return (sqrtf(sumSq / count), flux / count)
    }

    /// Spectral centroid over 40–8000 Hz on a log scale: 40 Hz is 0, 8000 Hz is 1.
    func normalizedCentroid(
        _ magnitudes: [Float],
        from lo: Int,
        through hi: Int,
        binWidth: Double,
        halfSize: Int
    ) -> Float {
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

    // MARK: - Tempo and beat confidence

    mutating func recordBeatOnset(at timestamp: TimeInterval) {
        let capacity = Self.onsetHistoryCapacity
        onsetTimes[state.onsetWriteIndex] = timestamp
        state.onsetWriteIndex = (state.onsetWriteIndex + 1) % capacity
        state.onsetCount = min(state.onsetCount + 1, capacity)
        state.lastStrongBeatTime = timestamp
        guard state.onsetCount >= 4 else { return }

        // Inter-onset intervals folded into 0.33...0.86 s (about 70...180 BPM).
        let oldest = state.onsetCount < capacity ? 0 : state.onsetWriteIndex
        var intervals: [TimeInterval] = []
        intervals.reserveCapacity(state.onsetCount)
        var previous = onsetTimes[oldest % capacity]
        for i in 1..<state.onsetCount {
            let current = onsetTimes[(oldest + i) % capacity]
            var dt = current - previous
            previous = current
            guard dt >= 0.14, dt <= 2.4 else { continue }
            while dt < 0.33 { dt *= 2 }
            while dt > 0.86 { dt *= 0.5 }
            intervals.append(dt)
        }
        guard intervals.count >= 3 else { return }

        // Dominant interval cluster within 12%, weighting recent intervals more.
        let intervalCount = Double(intervals.count)
        func recency(_ index: Int) -> Double {
            0.5 + 0.5 * (Double(index + 1) / intervalCount)
        }
        var bestPeriod: TimeInterval = 0
        var bestWeight: Double = 0
        for candidate in intervals {
            var weightedSum = 0.0
            var weightTotal = 0.0
            for (idx, other) in intervals.enumerated() where abs(other - candidate) <= candidate * 0.12 {
                weightedSum += other * recency(idx)
                weightTotal += recency(idx)
            }
            if weightTotal > bestWeight {
                bestWeight = weightTotal
                bestPeriod = weightedSum / weightTotal
            }
        }
        let totalRecency = intervals.indices.reduce(0.0) { $0 + recency($1) }
        let clusterRatio = totalRecency > 0 ? Float(bestWeight / totalRecency) : 0
        let sampleConfidence = Float(min(intervals.count, 8)) / 8.0
        let measuredConfidence = clamp(clusterRatio * sampleConfidence, min: 0, max: 1)

        if let existing = state.estimatedBeatPeriod, abs(existing - bestPeriod) <= existing * 0.15 {
            state.estimatedBeatPeriod = existing * 0.72 + bestPeriod * 0.28
        } else if measuredConfidence >= 0.45 {
            state.estimatedBeatPeriod = bestPeriod
        }
        state.beatConfidence = state.beatConfidence * 0.65 + measuredConfidence * 0.35
    }

    mutating func decayBeatConfidence(dt: TimeInterval) {
        guard state.elapsedTime - state.lastStrongBeatTime > 1.8 else { return }
        state.beatConfidence *= 1 - smoothingAlpha(dt: dt, tau: 1.5)
        if state.beatConfidence < 0.05 {
            state.beatConfidence = 0
            state.estimatedBeatPeriod = nil
        }
    }

    /// Slightly lifts on-grid taps once the tempo is confident; 1.0 for ambient or irregular audio.
    func currentBeatPhaseMultiplier() -> Float {
        guard state.beatConfidence >= 0.45, let period = state.estimatedBeatPeriod, period > 0.2 else { return 1.0 }
        let sinceBeat = state.elapsedTime - state.lastStrongBeatTime
        guard sinceBeat >= 0 else { return 1.0 }
        let cycles = sinceBeat / period
        let phaseDistance = abs(cycles - cycles.rounded())
        let authority = clamp((state.beatConfidence - 0.45) / 0.55, min: 0, max: 1)
        if phaseDistance <= 0.16 {
            return 1.0 + 0.15 * authority
        } else if phaseDistance >= 0.32 {
            return 1.0 - 0.10 * authority
        }
        return 1.0
    }

    func priority(of kind: MusicHapticsTransient.Kind?) -> Int {
        switch kind {
        case .kick: 4
        case .snare: 3
        case .bassAttack: 2
        case .hiHat: 1
        case .punch, nil: 0
        }
    }

    func perceptualCurve(_ x: Float) -> Float {
        guard x.isFinite, x > 0 else { return 0 }
        return clamp(powf(min(x, 2.0) / 1.15, 0.68), min: 0, max: 1)
    }

    func smoothingAlpha(dt: TimeInterval, tau: TimeInterval) -> Float {
        guard tau > 0 else { return 1 }
        return Float(1.0 - exp(-dt / tau))
    }

    func clamp(_ value: Float, min lo: Float, max hi: Float) -> Float {
        guard value.isFinite else { return lo }
        return Swift.min(hi, Swift.max(lo, value))
    }
}
