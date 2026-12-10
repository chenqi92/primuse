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
            harmonicBassEnergy: harmBassEnergy,
            harmonicFullEnergy: harmFullEnergy,
            percussiveRatio: min(1, max(0, percRatio))
        )
    }

    private func bandPercussiveStats(from lo: Int, through hi: Int) -> (energy: Float, flux: Float) {
        guard lo <= hi, lo >= 1, hi < maxBins else { return (0, 0) }
        var sumSq: Float = 0
        var fluxSum: Float = 0
        let count = hi - lo + 1
        for bin in lo...hi {
            let p = curPercussive[bin]
            sumSq += p * p
            if hasPreviousPercussive {
                let diff = p - prevPercussive[bin]
                if diff > 0 { fluxSum += diff }
            }
        }
        return (sqrtf(sumSq / Float(count)), fluxSum / Float(count))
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
