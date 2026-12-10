import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Shared 40-band Log-Mel acoustic frontend used by both Phase 1 real-time HPSS DSP and
/// Phase 2 `PrimuseMusicHaptics` Core ML causal TCN inference (#469).
///
/// Frequency range (`28 Hz ... 7600 Hz`) is anchored identically across `16 kHz` training audio
/// and `44.1 / 48 / 96 kHz` live iOS playback so Mel bin `0...39` center frequencies remain invariant
/// without requiring live audio resampling.
public enum MusicHapticsMelSpec {
    public static let melBins: Int = 48
    public static let fMinHz: Double = 28.0
    public static let fMaxHz: Double = 7_600.0
    public static let hopSeconds: TimeInterval = 0.010
    public static let neuralFramesPerWindow: Int = 128
    public static let neuralTrainingSampleRate: Double = 16_000.0
    public static let neuralTrainingNFFT: Int = 1_024
    public static let neuralTrainingHopLength: Int = 160
}

/// Precomputed sparse triangular Mel filterbank mapping linear FFT magnitude/power bins
/// to 40 perceptually spaced Mel bands (`28...7600 Hz`) with zero per-hop heap allocations.
public struct MusicHapticsMelFilterbank: Sendable {
    public struct BandWeights: Sendable {
        public let startBin: Int
        public let weights: [Float]
        public let centerHz: Double
    }

    public let sampleRate: Double
    public let fftSize: Int
    public let bands: [BandWeights]

    public init(
        sampleRate: Double,
        fftSize: Int,
        melBins: Int = MusicHapticsMelSpec.melBins,
        fMinHz: Double = MusicHapticsMelSpec.fMinHz,
        fMaxHz: Double = MusicHapticsMelSpec.fMaxHz
    ) {
        self.sampleRate = sampleRate
        self.fftSize = fftSize

        let halfSize = max(2, fftSize / 2)
        let nyquist = sampleRate * 0.5
        let effectiveMax = min(fMaxHz, nyquist * 0.96)
        let effectiveMin = min(fMinHz, effectiveMax * 0.5)
        let binWidth = sampleRate / Double(fftSize)

        func hzToMel(_ hz: Double) -> Double {
            2595.0 * log10(1.0 + hz / 700.0)
        }
        func melToHz(_ mel: Double) -> Double {
            700.0 * (pow(10.0, mel / 2595.0) - 1.0)
        }

        let melLo = hzToMel(effectiveMin)
        let melHi = hzToMel(effectiveMax)
        var melPoints = [Double](repeating: 0, count: melBins + 2)
        for i in 0..<(melBins + 2) {
            melPoints[i] = melToHz(melLo + (melHi - melLo) * Double(i) / Double(melBins + 1))
        }

        var built: [BandWeights] = []
        built.reserveCapacity(melBins)
        for band in 0..<melBins {
            let left = melPoints[band]
            let center = melPoints[band + 1]
            let right = melPoints[band + 2]

            let loBin = max(1, Int(floor(left / binWidth)))
            let hiBin = min(halfSize - 1, max(loBin, Int(ceil(right / binWidth))))

            var weights: [Float] = []
            weights.reserveCapacity(max(1, hiBin - loBin + 1))
            var weightSum: Double = 0
            for bin in loBin...hiBin {
                let freq = Double(bin) * binWidth
                let up = (freq - left) / max(1e-6, center - left)
                let down = (right - freq) / max(1e-6, right - center)
                let w = max(0.0, min(up, down))
                weights.append(Float(w))
                weightSum += w
            }
            // Ensure ultra-low bands with wide FFT bin spacing still capture their nearest bin.
            if weightSum <= 1e-6 {
                let nearestBin = min(halfSize - 1, max(1, Int((center / binWidth).rounded())))
                built.append(BandWeights(startBin: nearestBin, weights: [1.0], centerHz: center))
            } else {
                // Area-normalize filters so broadband white noise stays balanced across low/high bands.
                let invNorm = Float(1.0 / max(1e-6, weightSum))
                for i in weights.indices {
                    weights[i] *= invNorm
                }
                built.append(BandWeights(startBin: loBin, weights: weights, centerHz: center))
            }
        }
        self.bands = built
    }

    /// Computes both linear Mel magnitude (for HPSS) and squared Mel power (for Log-Mel neural input).
    public func project(
        magnitudes: [Float],
        intoMelMagnitudes melMagnitudes: inout [Float],
        intoMelPower melPower: inout [Float]
    ) {
        let count = min(bands.count, min(melMagnitudes.count, melPower.count))
        let specCount = magnitudes.count
        for b in 0..<count {
            let band = bands[b]
            let start = band.startBin
            let w = band.weights
            var magSum: Float = 0
            var powSum: Float = 0
            for i in 0..<w.count {
                let idx = start + i
                guard idx < specCount else { break }
                let mag = magnitudes[idx]
                let weight = w[i]
                magSum += mag * weight
                powSum += (mag * mag) * weight
            }
            melMagnitudes[b] = magSum
            melPower[b] = powSum
        }
    }
}

/// Fixed-capacity causal `[melBins x frames]` ring storing Log-Mel frames matching
/// Palveni's `compute_haptics_log_mel` training frontend (`log(mel + 1e-5)` scaled causally).
public final class MusicHapticsMelWindowRing: @unchecked Sendable {
    private static let silentRawLog: Float = -11.512925 // log(1e-5)
    public let melBins: Int
    public let windowFrames: Int
    private var ring: [Float]
    private var scratchColumn: [Float]
    private var scratchWindow: [Float]
    private var writeColumn: Int = 0
    private var validFrames: Int = 0

    public init(
        melBins: Int = MusicHapticsMelSpec.melBins,
        windowFrames: Int = MusicHapticsMelSpec.neuralFramesPerWindow
    ) {
        self.melBins = max(1, melBins)
        self.windowFrames = max(8, windowFrames)
        self.ring = Array(repeating: Self.silentRawLog, count: self.melBins * self.windowFrames)
        self.scratchColumn = Array(repeating: 0, count: self.melBins)
        self.scratchWindow = Array(repeating: 0, count: self.melBins * self.windowFrames)
    }

    public func reset() {
        for i in ring.indices { ring[i] = Self.silentRawLog }
        writeColumn = 0
        validFrames = 0
    }

    public var filledFrameCount: Int { validFrames }

    /// Appends one new Mel power vector (`count >= melBins`) as raw log power.
    public func append(melPower: [Float], dt: TimeInterval) {
        _ = dt
        let count = min(melBins, melPower.count)
        guard count == melBins else { return }

        for m in 0..<melBins {
            scratchColumn[m] = logf(max(0, melPower[m]) + 1e-5)
        }

        let col = writeColumn
        for m in 0..<melBins {
            ring[m * windowFrames + col] = scratchColumn[m]
        }
        writeColumn = (col + 1) % windowFrames
        validFrames = min(windowFrames, validFrames + 1)
    }

    /// Exports chronological `[1, 1, melBins, windowFrames]` normalized float32 tensor into `destination`
    /// (`destination` must hold at least `melBins * windowFrames` floats).
    public func exportChronologicalWindow(into destination: UnsafeMutablePointer<Float>) {
        let total = melBins * windowFrames
        guard validFrames > 0 else {
            destination.update(repeating: -2.5, count: total)
            return
        }

        let split = writeColumn
        let firstCount = windowFrames - split
        for m in 0..<melBins {
            let rowOffset = m * windowFrames
            if firstCount > 0 {
                ring.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    (destination + rowOffset).update(from: base + rowOffset + split, count: firstCount)
                }
            }
            if split > 0 {
                ring.withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    (destination + rowOffset + firstCount).update(from: base + rowOffset, count: split)
                }
            }
        }

        // Normalize against causal 98th percentile across all valid frames in the trailing window.
        let padCols = windowFrames - validFrames
        var validCount = 0
        for m in 0..<melBins {
            let rowOffset = m * windowFrames
            for col in padCols..<windowFrames {
                scratchWindow[validCount] = destination[rowOffset + col]
                validCount += 1
            }
        }
        scratchWindow[0..<validCount].sort()
        let p98Idx = min(validCount - 1, Int(Float(validCount - 1) * 0.98))
        let ref = max(-4.0, scratchWindow[p98Idx])

        for m in 0..<melBins {
            let rowOffset = m * windowFrames
            for col in 0..<padCols {
                destination[rowOffset + col] = -2.5
            }
            for col in padCols..<windowFrames {
                let scaled = (destination[rowOffset + col] - ref) * 0.25 + 1.0
                destination[rowOffset + col] = min(2.0, max(-2.5, scaled))
            }
        }
    }
}
