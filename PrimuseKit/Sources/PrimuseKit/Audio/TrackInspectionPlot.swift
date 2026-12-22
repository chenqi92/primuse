import Accelerate
import Foundation

/// One FFT per PCM block and channel. Columns coarsen in pairs as the song grows,
/// so the overview never has more than 1,024 columns, even with no duration tag.
final class TrackInspectionPlot {
    static let block = 2048
    private static let half = block / 2
    private static let bands = 128
    private let fft: vDSP.FFT<DSPSplitComplex>
    private let hann = SongScriptFeatureExtractor.hannWindow(count: block)
    private lazy var scale = hann.reduce(0, +)
    private var window = [Float](repeating: 0, count: block)
    private var real = [Float](repeating: 0, count: half)
    private var imaginary = [Float](repeating: 0, count: half)
    private var power = [Float](repeating: 0, count: half)
    private var maxima = [Float](repeating: 0, count: half)
    private var blocksPerColumn = 1
    private var pending = 0
    private var bucket = Bucket()
    private var columns: [Bucket] = []

    private struct Bucket {
        var low = Float.infinity
        var high = -Float.infinity
        var sumSquares = 0.0
        var count = 0
        var clipped = false
        var bands = [UInt8](repeating: 0, count: TrackInspectionPlot.bands)

        mutating func merge(_ other: Bucket) {
            low = min(low, other.low)
            high = max(high, other.high)
            sumSquares += other.sumSquares
            count += other.count
            clipped = clipped || other.clipped
            for i in bands.indices { bands[i] = max(bands[i], other.bands[i]) }
        }
    }

    init?() {
        guard let fft = vDSP.FFT<DSPSplitComplex>(log2n: 11, radix: .radix2, ofType: DSPSplitComplex.self) else {
            return nil
        }
        self.fft = fft
    }

    func addChannel(_ samples: [Float], count: Int) throws -> Float {
        let n = vDSP_Length(count)
        var low: Float = 0, high: Float = 0, squares: Float = 0
        vDSP_minv(samples, 1, &low, n)
        vDSP_maxv(samples, 1, &high, n)
        vDSP_svesq(samples, 1, &squares, n)
        guard squares.isFinite, low >= -64, high <= 64 else { throw TrackInspection.Failure.invalidPCM }
        bucket.low = min(low, bucket.low)
        bucket.high = max(high, bucket.high)
        bucket.sumSquares += Double(squares)
        bucket.count += count

        if count == Self.block {
            vDSP_vmul(samples, 1, hann, 1, &window, 1, n)
        } else {
            window = .init(repeating: 0, count: Self.block)
            let start = (Self.block - count) / 2
            for i in 0..<count { window[start + i] = samples[i] * hann[start + i] }
        }
        SongScriptFeatureExtractor.powerSpectrum(input: window, real: &real, imaginary: &imaginary,
                                                  power: &power, half: Self.half, fft: fft)
        // vDSP packs DC and Nyquist into bin 0. Do not attribute either to low bass.
        power[0] = 0
        maxima.withUnsafeMutableBufferPointer { values in
            if let base = values.baseAddress {
                vDSP_vmax(base, 1, power, 1, base, 1, vDSP_Length(Self.half))
            }
        }
        return max(abs(low), abs(high))
    }

    func endBlock(clipped: Bool) {
        pending += 1
        bucket.clipped = bucket.clipped || clipped
        if pending == blocksPerColumn {
            closeColumn()
            if columns.count == 1024 { compact() }
        }
    }

    private func compact() {
        var pairs: [Bucket] = []
        pairs.reserveCapacity(512)
        for i in stride(from: 0, to: columns.count, by: 2) {
            var merged = columns[i]
            merged.merge(columns[i + 1])
            pairs.append(merged)
        }
        columns = pairs
        blocksPerColumn *= 2
    }

    private func closeColumn() {
        // The real FFT has twice the mathematical amplitude. A full-scale,
        // bin-centred sinusoid has FFT magnitude equal to the window sum.
        let stride = Self.half / Self.bands
        for band in 0..<Self.bands {
            let start = band * stride
            let peak = maxima[start..<(start + stride)].max() ?? 0
            let db = 10 * log10(max(1e-10, peak / (scale * scale)))
            bucket.bands[band] = UInt8(clamping: Int(((db + 100) * 2.55).rounded()))
        }
        columns.append(bucket)
        bucket = Bucket()
        pending = 0
        vDSP_vclr(&maxima, 1, vDSP_Length(Self.half))
    }

    func finish() -> (waveform: [TrackInspection.Column], spectrum: [UInt8]) {
        if pending > 0 { closeColumn() }
        var pixels = [UInt8](repeating: 0, count: Self.bands * columns.count)
        for (x, column) in columns.enumerated() {
            for band in column.bands.indices {
                pixels[(Self.bands - 1 - band) * columns.count + x] = column.bands[band]
            }
        }
        let waveform = columns.map {
            TrackInspection.Column(low: $0.low, high: $0.high, rms: Float(sqrt($0.sumSquares / Double($0.count))),
                                   suspectedClip: $0.clipped)
        }
        return (waveform, pixels)
    }
}
