import Foundation

/// Output of one frame of zero-lookahead causal Harmonic-Percussive Source Separation (HPSS).
public struct MusicHapticsHPSSFeatures: Equatable, Sendable {
    /// Sub/Kick percussive band (`28–125 Hz`) RMS amplitude & positive spectral flux.
    public let subKickEnergy: Float
    public let subKickFlux: Float

    /// Punch/Body percussive band (`125–460 Hz`) RMS amplitude & positive spectral flux.
    public let punchBodyEnergy: Float
    public let punchBodyFlux: Float

    /// Snare/Crisp percussive band (`460–2800 Hz`) RMS amplitude & positive spectral flux.
    public let snareSnapEnergy: Float
    public let snareSnapFlux: Float

    /// Hi-Hat/Air percussive band (`2800–9000 Hz`) RMS amplitude & positive spectral flux.
    public let crispHighEnergy: Float
    public let crispHighFlux: Float

    /// RMS amplitude of everything sounding in each band above, harmonic part included.
    public let subKickLevel: Float
    public let punchBodyLevel: Float
    public let snareSnapLevel: Float
    public let crispHighLevel: Float

    /// Controlled harmonic layer energies (`40–320 Hz` warm bass swell & `40–2200 Hz` full harmonic).
    public let harmonicBassEnergy: Float
    public let harmonicFullEnergy: Float

    /// Instantaneous percussive dominance in `0...1`.
    public let percussiveRatio: Float
}

/// Zero-allocation causal Time/Frequency Median HPSS processor operating on linear FFT magnitude bins.
///
/// Uses a trailing 9-frame time median (`~90–140 ms` causal history, zero future lookahead lag)
/// to isolate sustained harmonic lines (`H`) against a local frequency-axis median (`P`) to isolate
/// broadband percussive transients, fused via soft Wiener masking (`p = 2`).
public final class MusicHapticsHPSS: @unchecked Sendable {
    public let maxBins: Int
    public let timeWindowFrames: Int

    private var history: [Float]
    private var writeFrame: Int = 0
    private var prevPercussive: [Float]
    private var curPercussive: [Float]
    private var curHarmonic: [Float]
    private var hasPreviousPercussive = false

    // Fixed scratch buffers for allocation-free insertion median sorting.
    private var timeScratch: [Float]
    private var freqScratch: [Float]

    public init(maxBins: Int = 1024, timeWindowFrames: Int = 9) {
        self.maxBins = max(64, maxBins)
        self.timeWindowFrames = max(5, timeWindowFrames | 1)
        self.history = Array(repeating: 0, count: self.timeWindowFrames * self.maxBins)
        self.prevPercussive = Array(repeating: 0, count: self.maxBins)
        self.curPercussive = Array(repeating: 0, count: self.maxBins)
        self.curHarmonic = Array(repeating: 0, count: self.maxBins)
        self.timeScratch = Array(repeating: 0, count: self.timeWindowFrames)
        self.freqScratch = Array(repeating: 0, count: 11)
    }

    public func reset() {
        for i in history.indices { history[i] = 0 }
        for i in prevPercussive.indices {
            prevPercussive[i] = 0
            curPercussive[i] = 0
            curHarmonic[i] = 0
        }
        writeFrame = 0
        hasPreviousPercussive = false
    }

    /// Separates `magnitudes` (`1...hiBin`) into percussive and harmonic components and aggregates
    /// multi-band energy and positive percussive flux.
    public func process(
        magnitudes: [Float],
        binWidth: Double,
        maxFrequencyHz: Double = 9_000.0
    ) -> MusicHapticsHPSSFeatures {
        guard binWidth.isFinite, binWidth > 0, magnitudes.count > 4 else {
            return MusicHapticsHPSSFeatures(
                subKickEnergy: 0, subKickFlux: 0,
                punchBodyEnergy: 0, punchBodyFlux: 0,
                snareSnapEnergy: 0, snareSnapFlux: 0,
                crispHighEnergy: 0, crispHighFlux: 0,
                subKickLevel: 0, punchBodyLevel: 0, snareSnapLevel: 0, crispHighLevel: 0,
                harmonicBassEnergy: 0, harmonicFullEnergy: 0,
                percussiveRatio: 0
            )
        }

        let loBin = 1
        let hiBin = min(min(magnitudes.count - 1, maxBins - 1), max(loBin, Int(ceil(maxFrequencyHz / binWidth))))
        let frameRow = writeFrame * maxBins

        for bin in loBin...hiBin {
            history[frameRow + bin] = magnitudes[bin]
        }

        // Compute causal time-axis median (H_est) and local frequency-axis median (P_est).
        let midTimeIdx = timeWindowFrames / 2
        let lowMidBoundaryBin = max(loBin + 1, Int((320.0 / binWidth).rounded()))

        var totalPercSq: Float = 0
        var totalHarmSq: Float = 0

        for bin in loBin...hiBin {
            let mag = magnitudes[bin]
            if mag <= 1e-7 {
                curPercussive[bin] = 0
                curHarmonic[bin] = 0
                continue
            }

            for t in 0..<timeWindowFrames {
                timeScratch[t] = history[t * maxBins + bin]
            }
            let hEstRaw = medianInPlace(&timeScratch, count: timeWindowFrames, targetIndex: midTimeIdx)

            // Narrower frequency kernel in sub-bass (`5` bins ≈ 115 Hz) prevents smearing pure bass sines
            // into kick bursts, while `9` bins above 320 Hz isolates snare/cymbal bursts cleanly.
            let freqRadius = bin <= lowMidBoundaryBin ? 2 : 4
            let fLo = max(loBin, bin - freqRadius)
            let fHi = min(hiBin, bin + freqRadius)
            let fCount = fHi - fLo + 1
            for i in 0..<fCount {
                freqScratch[i] = magnitudes[fLo + i]
            }
            let pEst = medianInPlace(&freqScratch, count: fCount, targetIndex: fCount / 2)

            // Tonal prior keeps isolated narrow-band steady tones from masquerading as broadband hits on entry.
            let hEst = max(hEstRaw, mag * 0.14)
            let pSq = pEst * pEst
            let hSq = hEst * hEst
            let denom = pSq + hSq + 1e-10
            let wPerc = pSq / denom
            let wHarm = 1.0 - wPerc

            let percMag = mag * wPerc
            let harmMag = mag * wHarm
            curPercussive[bin] = percMag
            curHarmonic[bin] = harmMag
            totalPercSq += percMag * percMag
            totalHarmSq += harmMag * harmMag
        }

        // Band bin boundaries (Hz -> linear FFT bin index).
        let subKickLo = max(loBin, Int(floor(28.0 / binWidth)))
        let subKickHi = min(hiBin, max(subKickLo, Int(floor(125.0 / binWidth))))
        let punchLo = min(hiBin, subKickHi + 1)
        let punchHi = min(hiBin, max(punchLo, Int(floor(460.0 / binWidth))))
        let snareLo = min(hiBin, punchHi + 1)
        let snareHi = min(hiBin, max(snareLo, Int(floor(2800.0 / binWidth))))
        let crispLo = min(hiBin, snareHi + 1)
        let crispHi = hiBin

        let harmBassLo = max(loBin, Int(floor(35.0 / binWidth)))
        let harmBassHi = min(hiBin, max(harmBassLo, Int(ceil(320.0 / binWidth))))
        let harmFullHi = min(hiBin, max(harmBassHi, Int(ceil(2200.0 / binWidth))))

        let subKick = bandPercussiveStats(from: subKickLo, through: subKickHi)
        let punchBody = bandPercussiveStats(from: punchLo, through: punchHi)
        let snareSnap = bandPercussiveStats(from: snareLo, through: snareHi)
        let crispHigh = bandPercussiveStats(from: crispLo, through: crispHi)

        let harmBassEnergy = bandHarmonicRMS(from: harmBassLo, through: harmBassHi)
        let harmFullEnergy = bandHarmonicRMS(from: harmBassLo, through: harmFullHi)

        for bin in loBin...hiBin {
            prevPercussive[bin] = curPercussive[bin]
        }
        hasPreviousPercussive = true
        writeFrame = (writeFrame + 1) % timeWindowFrames

        let totalPerc = sqrtf(totalPercSq)
        let totalHarm = sqrtf(totalHarmSq)
        let percRatio = (totalPerc + totalHarm) > 1e-6
            ? totalPerc / (totalPerc + totalHarm)
            : 0

        return MusicHapticsHPSSFeatures(
            subKickEnergy: subKick.energy,
            subKickFlux: subKick.flux,
            punchBodyEnergy: punchBody.energy,
            punchBodyFlux: punchBody.flux,
            snareSnapEnergy: snareSnap.energy,
            snareSnapFlux: snareSnap.flux,
            crispHighEnergy: crispHigh.energy,
            crispHighFlux: crispHigh.flux,
            subKickLevel: subKick.level,
            punchBodyLevel: punchBody.level,
            snareSnapLevel: snareSnap.level,
            crispHighLevel: crispHigh.level,
            harmonicBassEnergy: harmBassEnergy,
            harmonicFullEnergy: harmFullEnergy,
            percussiveRatio: min(1, max(0, percRatio))
        )
    }

    private func bandPercussiveStats(from lo: Int, through hi: Int) -> (energy: Float, flux: Float, level: Float) {
        guard lo <= hi, lo >= 1, hi < maxBins else { return (0, 0, 0) }
        var sumSq: Float = 0
        var levelSq: Float = 0
        var fluxSum: Float = 0
        let count = hi - lo + 1
        for bin in lo...hi {
            let p = curPercussive[bin]
            sumSq += p * p
            let whole = p + curHarmonic[bin]
            levelSq += whole * whole
            if hasPreviousPercussive {
                let diff = p - prevPercussive[bin]
                if diff > 0 { fluxSum += diff }
            }
        }
        return (sqrtf(sumSq / Float(count)), fluxSum / Float(count), sqrtf(levelSq / Float(count)))
    }

    private func bandHarmonicRMS(from lo: Int, through hi: Int) -> Float {
        guard lo <= hi, lo >= 1, hi < maxBins else { return 0 }
        var sumSq: Float = 0
        let count = hi - lo + 1
        for bin in lo...hi {
            let h = curHarmonic[bin]
            sumSq += h * h
        }
        return sqrtf(sumSq / Float(count))
    }

    /// Small fixed-length insertion sort returning the median with zero allocations.
    private func medianInPlace(_ values: inout [Float], count: Int, targetIndex: Int) -> Float {
        guard count > 0 else { return 0 }
        if count == 1 { return values[0] }
        for i in 1..<count {
            let key = values[i]
            var j = i - 1
            while j >= 0 && values[j] > key {
                values[j + 1] = values[j]
                j -= 1
            }
            values[j + 1] = key
        }
        return values[min(count - 1, max(0, targetIndex))]
    }
}

/// How loud a song has been so far (#626). It outlives pauses, seeks and changes of haptic style, so a
/// quiet verse is still quiet after a resume; a different song starts over.
///
/// Music Haptics hears a song as it plays and cannot look ahead. The loudest few percent heard so far
/// stand for the song's loud parts. Until one has come by, the song is expected to reach full scale like
/// nearly every master does, which keeps the first quiet minute of an unknown song still. Whatever says
/// that this is as loud as the song gets wears that expectation down: loud kicks that the music keeps up
/// with do within seconds, soft but steady kicks in about half a minute, and time alone in about a minute.
public struct MusicHapticsSongLoudness: Equatable, Sendable {
    /// One bin per decibel from -60 dB to full scale.
    private static let binCount = 61
    /// The loudest 3 % of what was heard, and at least a second of it, set the song's loud level.
    private static let loudShare: Float = 0.03
    private static let minimumLoudSeconds: Float = 1
    /// What was heard is forgotten slowly enough for a loud part to outlast minutes of quiet.
    private static let memorySeconds: TimeInterval = 90
    private static let settledSeconds: Float = 75
    /// The expectation of a louder part fades over the last stretch of evidence.
    private static let fadeSeconds: Float = 30
    /// Music that was skipped counts for half of what hearing it would have, and never for more than this.
    private static let skippedShare: Float = 0.5
    private static let skippedLimit: Float = 40

    private var secondsAtLevel = [Float](repeating: 0, count: MusicHapticsSongLoudness.binCount)
    private(set) var heardSeconds: Float = 0
    private var evidenceSeconds: Float = 0
    /// Where in the song analysis is, and how far into the song it has been.
    private var position: TimeInterval = 0
    private var reached: TimeInterval = 0

    public init() {}

    /// The song is known well enough to be judged by its own loud parts alone.
    public var isSettled: Bool { evidenceSeconds >= Self.settledSeconds }

    /// The loud parts' level next to full scale, for the log.
    public var loudDecibels: Int { Int((20 * log10f(max(loudLevel, 0.001))).rounded()) }

    /// Goes on at `position` of the same song: after a pause, a seek, or a while in the background that
    /// nobody felt. Playing a quiet intro again does not make it a quiet song, so evidence only grows with
    /// music not heard before. The longer the part that was skipped, the less likely is an intro here.
    public func resumed(at position: TimeInterval) -> MusicHapticsSongLoudness {
        guard position.isFinite, position >= 0 else { return self }
        var copy = self
        copy.position = position
        if position > reached {
            let worth = Float(position - reached) * Self.skippedShare
            copy.evidenceSeconds = max(evidenceSeconds, min(Self.skippedLimit, evidenceSeconds + worth))
            copy.reached = position
        }
        return copy
    }

    /// How much a part louder than everything so far is still expected: 1 at the start, 0 once settled.
    /// `lent` is evidence that counts for now only.
    func expectation(lent: Float) -> Float {
        min(1, max(0, (Self.settledSeconds - evidenceSeconds - lent) / Self.fadeSeconds))
    }

    /// This part of the song was heard before and says nothing new.
    var isRepeating: Bool { position < reached }

    /// Level of the song's loud parts so far; 0 during its first second.
    var loudLevel: Float { level(ofLoudest: Self.loudShare) }

    /// Level that the loudest `share` of the song so far stayed above.
    func level(ofLoudest share: Float) -> Float {
        let needed = max(Self.minimumLoudSeconds, heardSeconds * share)
        var seconds: Float = 0
        for bin in secondsAtLevel.indices.reversed() {
            seconds += secondsAtLevel[bin]
            if seconds >= needed {
                return powf(10, (Float(bin - Self.binCount + 1) + 0.5) / 20)
            }
        }
        return 0
    }

    /// Takes in one hop. A hop of music counts as `worth` seconds of evidence per second.
    mutating func hear(_ level: Float, dt: TimeInterval, worth: Float) {
        guard level.isFinite else { return }
        let kept = Float(exp(-dt / Self.memorySeconds))
        for bin in secondsAtLevel.indices { secondsAtLevel[bin] *= kept }
        heardSeconds = heardSeconds * kept + Float(dt)
        let top = Float(Self.binCount - 1)
        let bin = Int(min(top, max(0, 20 * log10f(max(level, 1e-6)) + top)))
        secondsAtLevel[bin] += Float(dt)
        addEvidence(Float(moveOn(by: dt)) * worth)
    }

    /// Goes on through something that says nothing about how loud the song gets.
    mutating func pass(dt: TimeInterval) {
        _ = moveOn(by: dt)
    }

    mutating func addEvidence(_ seconds: Float) {
        evidenceSeconds = min(Self.settledSeconds, evidenceSeconds + max(0, seconds))
    }

    /// The song's loud parts have been heard.
    mutating func settle() {
        evidenceSeconds = Self.settledSeconds
    }

    /// Returns how much of `dt` is new, not heard before.
    private mutating func moveOn(by dt: TimeInterval) -> TimeInterval {
        position += dt
        let new = min(dt, max(0, position - reached))
        reached = max(reached, position)
        return new
    }
}

/// Loudness of the current song and of the ones heard last, so a song that comes back is judged by its
/// own loud parts from the first note.
public struct MusicHapticsSongMemory: Sendable {
    private static let capacity = 40

    public private(set) var current = MusicHapticsSongLoudness()
    /// Counts songs, so loudness measured for the previous one is never taken for this one's.
    public private(set) var generation: UInt64 = 0
    private var currentID: String?
    private var heard: [(id: String, loudness: MusicHapticsSongLoudness)] = []

    public init() {}

    /// Puts the current song's loudness aside and starts the next one, nil when nothing follows.
    public mutating func startSong(id: String?) {
        if let currentID, current.isSettled {
            heard.removeAll { $0.id == currentID }
            heard.append((id: currentID, loudness: current))
            if heard.count > Self.capacity { heard.removeFirst(heard.count - Self.capacity) }
        }
        generation &+= 1
        currentID = id
        current = heard.last { $0.id == id }?.loudness.resumed(at: 0) ?? MusicHapticsSongLoudness()
    }

    /// The current song goes on at `position`.
    public mutating func resumeSong(at position: TimeInterval) {
        current = current.resumed(at: position)
    }

    /// Takes the newest measurement. One made for an earlier `generation` belongs to another song.
    public mutating func update(_ loudness: MusicHapticsSongLoudness, generation: UInt64) {
        guard generation == self.generation else { return }
        current = loudness
    }
}

/// Decides when the analyzer should hold back (#626): passages that are quiet next to the song's own loud
/// parts stay still, a held chord settles instead of droning, only rises that stand out from their band
/// count as hits, and a dense run of hits thins out to its strongest ones.
///
/// `MusicHapticsAnalyzer` normalizes every level against the last few seconds, which on its own turns a
/// soft intro and the ripple of a steady chord into full-strength haptics. Classic keeps its texture and
/// plain taps and only takes `texturePresence` and `softened` from here.
struct MusicHapticsRestraint {
    /// Bands whose percussive rise is large enough in this hop to be a hit.
    struct ProminentBands: Equatable {
        let subKick: Bool
        let punchBody: Bool
        let snareSnap: Bool
        let crispHigh: Bool
    }

    /// Level the strongest hits of a full-scale master reach, expected until the song has been heard.
    static let fullScaleLoudLevel: Float = 0.58
    /// Acoustic and orchestral recordings are mastered with far more headroom.
    private static let acousticShare: Float = 0.4
    /// A ReplayGain tag tells how loud the song gets. Waiting for that wears the expectation down at a third
    /// of the usual pace, and half of it stays however long the quiet lasts. Not all of it: some tags are wrong.
    private static let taggedWaitWorth: Float = 0.33
    private static let taggedShare: Float = 0.5
    /// Next to the loud parts, haptics are off below the first share (-7.5 dB) and full above the second.
    private static let quietShare: Float = 0.42
    private static let fullShare: Float = 0.75
    /// Smallest percussive rise, as a share of everything recently sounding in the band. Steady
    /// tones and distorted walls ripple below it, drums and plucked notes land well above.
    private static let prominentRiseShare: Float = 0.28
    /// Weakest tap that can still be felt.
    private static let faintestTap: Float = 0.08

    /// Loud kicks that may be the band coming in, or just an accent in an intro that goes on quietly. Only
    /// what follows tells the two apart. Until then the kicks count for now, and everything is measured
    /// against them.
    private struct Entrance {
        /// The music has to stay up this long for the kicks to be believed, which also gives the song's own
        /// loud level something to rest on.
        static let believedAfter: TimeInterval = 4
        /// Back down for this much longer than it was up, and the kicks count for nothing.
        static let droppedAfter: TimeInterval = 2

        var evidence: Float = 0
        /// Level the kicks reached, and that of the loudest parts before them.
        var level: Float = 0
        var before: Float = 0
        var timeUp: TimeInterval = 0
        var timeBack: TimeInterval = 0

        /// Louder than anything before the kicks, and not far below them.
        var staysUpAbove: Float { max(before * 1.3, level * 0.5) }
    }

    private(set) var songLoudness = MusicHapticsSongLoudness()
    /// Share of their strength taps keep right now: how close this passage comes to the song's loud parts,
    /// times how firmly this song is felt at all.
    var presence: Float { section * touch }
    private var section: Float = 0
    private var touch: Float = 1
    /// The same for the continuous layer, which songs that never get loud go without.
    private(set) var texturePresence: Float = 0
    private var level: Float = 0
    /// Mean power of `level` over the last several seconds.
    private var passagePower: Float = 0
    private var soundingTime: TimeInterval = 0
    private var timeSinceKick: TimeInterval = 1
    /// Seconds of evidence the latest kick has counted for so far.
    private var kickEvidence: Float = 0
    private var entrance = Entrance()
    /// Recent kicks, each fading over a couple of seconds.
    private var kickSteadiness: Float = 0
    /// Strength of recent taps, each fading over a third of a second or so.
    private var afterFeel: Float = 0
    private var adaptedSwell: Float = 0
    private var subKickLevel: Float = 0
    private var punchBodyLevel: Float = 0
    private var snareSnapLevel: Float = 0
    private var crispHighLevel: Float = 0

    mutating func reset(songLoudness: MusicHapticsSongLoudness) {
        self = MusicHapticsRestraint()
        self.songLoudness = songLoudness
    }

    mutating func decayForSilence(dt: TimeInterval) {
        fadeRecentHits(dt: dt)
        songLoudness.pass(dt: dt)
        level *= 1 - Self.smoothing(dt, tau: 0.6)
        passagePower *= 1 - Self.smoothing(dt, tau: 8)
        followEntrance(dt: dt)
        section = 0
        texturePresence = 0
        adaptedSwell *= 1 - Self.smoothing(dt, tau: 3.0)
        let bandDecay = 1 - Self.smoothing(dt, tau: 0.25)
        subKickLevel *= bandDecay
        punchBodyLevel *= bandDecay
        snareSnapLevel *= bandDecay
        crispHighLevel *= bandDecay
    }

    /// Takes in one analysis hop and settles how much of the haptics this moment earns, judged against
    /// the loud parts of the same song. `kickRise` is the percussive rise of the 28–125 Hz band.
    mutating func follow(activeRMS: Float, kickRise: Float, track: MusicHapticsTrackInfo, dt: TimeInterval) {
        fadeRecentHits(dt: dt)
        soundingTime += dt
        let heard = activeRMS / track.programVolume
        level = heard >= level ? heard : level + (heard - level) * Self.smoothing(dt, tau: 0.6)

        let usual = Self.usualLoudLevel(for: track.genreHint)
        let expected = track.loudLevel ?? usual
        if track.isBlending {
            // Two songs at once tell nothing about either of them.
            songLoudness.pass(dt: dt)
        } else {
            learn(kickRise: kickRise / track.programVolume, expected: expected, track: track, dt: dt)
        }

        let awaited = expected * songLoudness.expectation(lent: entrance.evidence)
        let promised = (track.loudLevel ?? 0) * Self.taggedShare
        let loud = max(songLoudness.loudLevel, awaited, promised, entrance.level * 0.85, 0.003)
        section = Self.eased((level / loud - Self.quietShare) / (Self.fullShare - Self.quietShare))
        // A song that never gets loud is felt gently, unless it has a beat.
        let quietness = Self.clamped(1 - loud / (usual * Self.quietShare))
        let beat = Self.clamped((kickSteadiness - 1) / 1.5)
        touch = 1 - quietness * (0.8 - 0.55 * beat)
        texturePresence = section * Self.clamped((touch - 0.6) / 0.4)
    }

    /// The tap at the strength this moment leaves it, nil when that is too faint.
    func softened(_ tap: MusicHapticsTransient, userIntensity: Float) -> MusicHapticsTransient? {
        let strength = tap.intensity * presence
        // Turning the intensity down asks for weaker taps, not for fewer.
        let turnedDown = min(1, userIntensity / Float(MusicHapticsConfiguration.defaultIntensity))
        guard strength > 0, strength >= Self.faintestTap * turnedDown else { return nil }
        // Being gentle with a soft song stops where a tap could no longer be felt.
        let felt = min(1, max(strength, min(Self.faintestTap, tap.intensity * section)) * MusicHapticsConfiguration.strongIntensityBoost(for: userIntensity))
        return tap.scaled(by: felt / tap.intensity)
    }

    /// The same, and nil as well when the after-feel of the taps before it drowns this one.
    func passing(
        _ tap: MusicHapticsTransient,
        params: MusicHapticsStyleParameters,
        userIntensity: Float
    ) -> MusicHapticsTransient? {
        // Weighed next to how strong its kind gets in this style, or kicks would leave no other hits.
        let kindShare = params.gain(of: tap.kind) / params.kickGain
        let bar = afterFeel * params.tapHoldBack * kindShare * userIntensity
        guard tap.intensity * presence >= bar else { return nil }
        return softened(tap, userIntensity: userIntensity)
    }

    /// A tap that went out leaves an after-feel. The next one has to stand out against it, so a dense
    /// passage is felt as its strongest hits, not as one buzz.
    mutating func felt(_ tap: MusicHapticsTransient, userIntensity: Float) {
        afterFeel += tap.intensity * presence / max(userIntensity, 0.001)
    }

    /// Passes entrances and crescendos, and lets a swell that stops growing fade to nothing.
    mutating func boundedSwell(_ swell: Float, dt: TimeInterval) -> Float {
        let bounded = max(0, swell - adaptedSwell * 1.15)
        adaptedSwell += (swell - adaptedSwell) * Self.smoothing(dt, tau: swell > adaptedSwell ? 1.5 : 3.0)
        return bounded
    }

    mutating func prominentBands(in features: MusicHapticsHPSSFeatures, dt: TimeInterval) -> ProminentBands {
        let share = Self.prominentRiseShare
        let bands = ProminentBands(
            subKick: features.subKickFlux >= subKickLevel * share,
            punchBody: features.punchBodyFlux >= punchBodyLevel * share,
            snareSnap: features.snareSnapFlux >= snareSnapLevel * share,
            crispHigh: features.crispHighFlux >= crispHighLevel * share
        )
        let alpha = Self.smoothing(dt, tau: 0.25)
        subKickLevel += (features.subKickLevel - subKickLevel) * alpha
        punchBodyLevel += (features.punchBodyLevel - punchBodyLevel) * alpha
        snareSnapLevel += (features.snareSnapLevel - snareSnapLevel) * alpha
        crispHighLevel += (features.crispHighLevel - crispHighLevel) * alpha
        return bands
    }

    /// What this hop says about how loud the song gets.
    private mutating func learn(kickRise: Float, expected: Float, track: MusicHapticsTrackInfo, dt: TimeInterval) {
        let waitWorth = track.averageLevel == nil ? 1 : Self.taggedWaitWorth
        songLoudness.hear(level, dt: dt, worth: waitWorth)
        passagePower += (level * level - passagePower) * Self.smoothing(dt, tau: 8)
        // Within 3 dB of the average its tag tells, a song has come to its louder parts.
        if let average = track.averageLevel, passagePower >= average * average * 0.5 { songLoudness.settle() }

        followEntrance(dt: dt)
        // Right after a reset every band rises at once, which says nothing about drums.
        if soundingTime >= 0.25 { weighKick(rise: kickRise, expected: expected, waitWorth: waitWorth) }
    }

    /// Kicks say how loud this song's drums get. A few at full strength settle that this is a loud part,
    /// soft ones take about half a minute. A passage that towers over most of the song so far and comes near
    /// a loud part's level looks like a band coming in after a quiet intro, where the first kick already
    /// counts until `followEntrance` knows better.
    private mutating func weighKick(rise: Float, expected: Float, waitWorth: Float) {
        // A soft kick stands well out of what sounds around it; the low notes of a piano mostly don't.
        let softRise = min(level * 0.5, expected * 0.1)
        if timeSinceKick >= 0.2, rise >= max(softRise, level * 0.2, 0.002) {
            timeSinceKick = 0
            kickSteadiness += 1
            kickEvidence = 0
            if !songLoudness.isRepeating { songLoudness.addEvidence(0.75 * waitWorth) }
        }
        // A kick is worth its strongest rise, which follows a few hops after it is first noticed.
        guard timeSinceKick <= 0.08 else { return }
        let share = rise / expected
        var evidence = 25 * Self.eased((share - 0.20) / 0.15)
        if songLoudness.heardSeconds >= 4,
           level >= max(2 * songLoudness.level(ofLoudest: 0.5), 0.4 * expected) {
            evidence = max(evidence, 50 * Self.eased((share - 0.10) / 0.10))
        }
        guard evidence > kickEvidence else { return }
        if entrance.evidence == 0 { entrance.before = songLoudness.loudLevel }
        entrance.evidence += evidence - kickEvidence
        entrance.level = max(entrance.level, level)
        kickEvidence = evidence
    }

    /// Keeps what the first loud kicks said once the music has stayed up with them, and takes it back when
    /// it has fallen back to what it was.
    private mutating func followEntrance(dt: TimeInterval) {
        guard entrance.evidence > 0 else { return }
        if level >= entrance.staysUpAbove { entrance.timeUp += dt } else { entrance.timeBack += dt }
        if entrance.timeUp >= Entrance.believedAfter {
            songLoudness.addEvidence(entrance.evidence)
            entrance = Entrance()
        } else if entrance.timeBack > entrance.timeUp + Entrance.droppedAfter {
            entrance = Entrance()
        }
    }

    private mutating func fadeRecentHits(dt: TimeInterval) {
        timeSinceKick += dt
        kickSteadiness *= 1 - Self.smoothing(dt, tau: 2.5)
        afterFeel *= 1 - Self.smoothing(dt, tau: 0.35)
    }

    private static func usualLoudLevel(for hint: MusicHapticsGenreHint) -> Float {
        switch hint {
        case .classicalOrchestral, .balladAcoustic:
            return fullScaleLoudLevel * acousticShare
        case .unknown, .electronicDance, .pop, .rockHipHop:
            return fullScaleLoudLevel
        }
    }

    private static func smoothing(_ dt: TimeInterval, tau: TimeInterval) -> Float {
        Float(1 - exp(-dt / tau))
    }

    private static func clamped(_ value: Float) -> Float {
        min(1, max(0, value))
    }

    private static func eased(_ value: Float) -> Float {
        let position = clamped(value)
        return position * position * (3 - 2 * position)
    }
}

private extension MusicHapticsStyleParameters {
    func gain(of kind: MusicHapticsTransient.Kind) -> Float {
        switch kind {
        case .kick: kickGain
        case .punch: punchGain
        case .snare: snareGain
        case .bassAttack: bassAttackGain
        case .hiHat: hiHatGain
        }
    }
}

extension MusicHapticsTransient {
    /// The same hit at a fraction of its strength.
    func scaled(by factor: Float) -> MusicHapticsTransient {
        MusicHapticsTransient(
            kind: kind,
            intensity: intensity * factor,
            sharpness: sharpness,
            bodyDuration: bodyDuration,
            bodyIntensity: bodyIntensity * factor,
            bodySharpness: bodySharpness,
            offsetSeconds: offsetSeconds
        )
    }
}
