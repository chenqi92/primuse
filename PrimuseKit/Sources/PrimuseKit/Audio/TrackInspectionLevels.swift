import Accelerate
import Foundation

/// The delay lines belong to a single channel. Opposite polarities must never cancel
/// before measuring peaks, clipping, or K-weighted energy.
final class TrackInspectionLevels {
    private let filter: vDSP_biquad_SetupD
    private var delay = [Double](repeating: 0, count: 6)
    private var input: [Double]
    private var weighted: [Double]
    private var history: [Float]
    private var interpolated: [Float]
    private var run = 0
    private(set) var suspectedClips = 0
    private(set) var truePeak: Float = 0

    // ITU-R BS.1770-5, Annex 2. The 48-tap interpolator has two mirrored pairs
    // of phases. Float PCM has headroom for inter-sample overshoots.
    private static let phases: [[Float]] = {
        let a: [Float] = [
            0.001708984375, 0.010986328125, -0.0196533203125, 0.033203125,
            -0.0594482421875, 0.1373291015625, 0.97216796875, -0.102294921875,
            0.047607421875, -0.026611328125, 0.014892578125, -0.00830078125
        ]
        let b: [Float] = [
            -0.0291748046875, 0.029296875, -0.0517578125, 0.089111328125,
            -0.16650390625, 0.465087890625, 0.77978515625, -0.2003173828125,
            0.1015625, -0.0582275390625, 0.0330810546875, -0.0189208984375
        ]
        return [a, b, Array(b.reversed()), Array(a.reversed())]
    }()

    init?(rate: Double, capacity: Int) {
        let coefficients = ReplayGainLoudnessAnalyzer.kWeightingCoefficients(sampleRate: rate)
        guard let filter = vDSP_biquad_CreateSetupD(coefficients, 2) else { return nil }
        self.filter = filter
        input = .init(repeating: 0, count: capacity)
        weighted = .init(repeating: 0, count: capacity)
        history = .init(repeating: 0, count: capacity + 11)
        interpolated = .init(repeating: 0, count: capacity)
    }

    deinit { vDSP_biquad_DestroySetupD(filter) }

    func measure(_ samples: [Float], count: Int, peak: Float, energy: inout [Double]) {
        let n = vDSP_Length(count)
        vDSP_vspdp(samples, 1, &input, 1, n)
        vDSP_biquadD(filter, &delay, input, 1, &weighted, 1, n)
        energy.withUnsafeMutableBufferPointer { sum in
            guard let base = sum.baseAddress else { return }
            vDSP_vmaD(weighted, 1, weighted, 1, base, 1, base, 1, n)
        }
        truePeak = max(peak, truePeak)
        interpolate(samples, count: count)
        // Three consecutive samples at the same rail count once per channel.
        // A positive true peak alone doesn't imply a clipped source.
        let rail: Float = 0.99995
        guard peak >= rail else { run = 0; return }
        for sample in samples.prefix(count) {
            if sample >= rail { run = max(0, run) + 1 }
            else if sample <= -rail { run = min(0, run) - 1 }
            else { run = 0 }
            if abs(run) == 3 { suspectedClips += 1 }
        }
    }

    func flush() { interpolate([Float](repeating: 0, count: 11), count: 11) }

    private func interpolate(_ samples: [Float], count: Int) {
        history.replaceSubrange(11..<(11 + count), with: samples.prefix(count))
        let n = vDSP_Length(count)
        for phase in Self.phases {
            vDSP_desamp(history, 1, phase, &interpolated, n, 12)
            var peak: Float = 0
            vDSP_maxmgv(interpolated, 1, &peak, n)
            truePeak = max(peak, truePeak)
        }
        for i in 0..<11 { history[i] = history[count + i] }
    }
}

struct TrackInspectionLoudness {
    let hopFrames: Int
    private var pending = 0
    private var energy = 0.0
    private var hops: [Double] = []

    init(rate: Double) {
        hopFrames = Int((rate / 10).rounded())
    }

    mutating func append(_ powers: [Double], count: Int) throws {
        try powers.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            var start = 0
            while start < count {
                let length = min(hopFrames - pending, count - start)
                var sum = 0.0
                vDSP_sveD(base + start, 1, &sum, vDSP_Length(length))
                guard sum.isFinite else { throw TrackInspection.Failure.invalidPCM }
                energy += sum
                pending += length
                start += length
                if pending == hopFrames {
                    hops.append(energy / Double(hopFrames))
                    pending = 0
                    energy = 0
                }
            }
        }
    }

    func integratedLUFS(peak: Float, duration: Double) -> Double? {
        guard hops.count >= 4 else { return nil }
        let blocks = (3..<hops.count).map { hops[($0 - 3)...$0].reduce(0, +) / 4 }
        return ReplayGainLoudnessMeasurement(blockEnergies: blocks, peak: Double(peak),
                                             duration: duration).integratedLUFS
    }

    /// EBU Tech 3342. Keep quiet hops on this path. Removing them before building
    /// 3 s windows would join unrelated phrases across pauses.
    func rangeLU() -> Double? {
        guard hops.count >= 30 else { return nil }
        var padded = hops
        if pending > 0 { padded.append(energy / Double(hopFrames)) }
        padded.append(contentsOf: repeatElement(0, count: 15))
        let absolute = pow(10.0, (-70.0 + 0.691) / 10.0)
        var shortTerm: [Double] = []
        for end in 29..<padded.count {
            let mean = padded[(end - 29)...end].reduce(0, +) / 30
            if mean >= absolute { shortTerm.append(mean) }
        }
        guard !shortTerm.isEmpty else { return nil }
        let relative = shortTerm.reduce(0, +) / Double(shortTerm.count) / 100
        let gated = shortTerm.filter { $0 >= relative }.sorted()
        guard gated.count > 1 else { return nil }
        let last = Double(gated.count - 1)
        let low = gated[Int((0.10 * last).rounded())]
        let high = gated[Int((0.95 * last).rounded())]
        return 10 * log10(high / low)
    }
}
