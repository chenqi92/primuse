import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// 剧本分析的逐帧前端：22050 Hz 单声道样本流式进来，只留逐帧特征，不留样本。
///
/// - 起音那一路：1024 点 FFT、步长 256 点（11.6 ms，每秒约 86 帧）。每帧记 40 个梅尔带对数能量的谱通量
///   （全频、3500 Hz 以下的「身体」、200 Hz 以下的低频三份）、低中高三段与总电平（dB）、频谱重心。
/// - 和声与音色那一路：每 4 帧对最近 4096 点做一次 FFT，记 12 维色度和 MFCC 第 1–12 维。
///
/// 重的部分（FFT、梅尔、色度都是稠密矩阵乘）走 vDSP，Debug 构建里也快。只在一个串行队列上用。
final class SongScriptFeatureExtractor {
    static let sampleRate = 22_050.0
    static let fftSize = 1024
    static let hop = 256
    static let chromaFFTSize = 4096
    /// 每几帧算一次色度与 MFCC。
    static let chromaStride = 4
    static let melBands = 40
    static let timbreCoefficients = 12
    /// 帧时间 = 帧号 × 步长；谱通量的峰比真实起音晚的那一点由拍点细化时补（`SongScriptBeatTracker.onsetLatency`）。
    static var frameRate: Double { sampleRate / Double(hop) }

    // 逐帧特征（每帧一个）。
    private(set) var onset: [Float] = []
    private(set) var onsetBody: [Float] = []
    private(set) var onsetLow: [Float] = []
    private(set) var lowDB: [Float] = []
    private(set) var midDB: [Float] = []
    private(set) var highDB: [Float] = []
    private(set) var totalDB: [Float] = []
    private(set) var centroid: [Float] = []
    // 每 `chromaStride` 帧一个；第 i 个对应帧号 `chromaFrameHop(i)`。
    private(set) var chroma: [[Float]] = []
    private(set) var timbre: [[Float]] = []

    private(set) var sampleCount = 0
    private var pendingInHop = 0
    /// 最近 4096 个样本，存两遍（`ring[i]` 与 `ring[i + 4096]`），任意时刻最近 N 个样本都是连续的一段。
    private var ring: [Float]
    private var ringPosition = 0

    private let hann: [Float]
    private let chromaHann: [Float]
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var power: [Float]
    private var chromaWindowed: [Float]
    private var chromaReal: [Float]
    private var chromaImaginary: [Float]
    private var chromaPower: [Float]
    private var mel: [Float]
    private var logMel: [Float]
    private var previousLogMel: [Float]
    private var logMelSum: [Float]
    private var hasPrevious = false
    private let melMatrix: [Float]
    private let chromaMatrix: [Float]
    private let dctMatrix: [Float]
    private let bodyBands: Int
    private let lowBands: Int
    #if canImport(Accelerate)
    private let fft: vDSP.FFT<DSPSplitComplex>?
    private let chromaFFT: vDSP.FFT<DSPSplitComplex>?
    #endif

    init() {
        let half = Self.fftSize / 2
        let chromaHalf = Self.chromaFFTSize / 2
        ring = Array(repeating: 0, count: Self.chromaFFTSize * 2)
        hann = Self.hannWindow(count: Self.fftSize)
        chromaHann = Self.hannWindow(count: Self.chromaFFTSize)
        windowed = Array(repeating: 0, count: Self.fftSize)
        real = Array(repeating: 0, count: half)
        imaginary = Array(repeating: 0, count: half)
        power = Array(repeating: 0, count: half)
        chromaWindowed = Array(repeating: 0, count: Self.chromaFFTSize)
        chromaReal = Array(repeating: 0, count: chromaHalf)
        chromaImaginary = Array(repeating: 0, count: chromaHalf)
        chromaPower = Array(repeating: 0, count: chromaHalf)
        mel = Array(repeating: 0, count: Self.melBands)
        logMel = Array(repeating: 0, count: Self.melBands)
        previousLogMel = Array(repeating: 0, count: Self.melBands)
        logMelSum = Array(repeating: 0, count: Self.melBands)

        let filterbank = MusicHapticsMelFilterbank(
            sampleRate: Self.sampleRate, fftSize: Self.fftSize, melBins: Self.melBands, fMinHz: 30, fMaxHz: 8000
        )
        var matrix = Array(repeating: Float(0), count: Self.melBands * half)
        for (band, weights) in filterbank.bands.enumerated() {
            for (offset, weight) in weights.weights.enumerated() where weights.startBin + offset < half {
                matrix[band * half + weights.startBin + offset] = weight
            }
        }
        melMatrix = matrix
        bodyBands = filterbank.bands.filter { $0.centerHz < 3500 }.count
        lowBands = max(1, filterbank.bands.filter { $0.centerHz < 200 }.count)
        chromaMatrix = Self.makeChromaMatrix(bins: chromaHalf)
        dctMatrix = Self.makeDCTMatrix(coefficients: Self.timbreCoefficients, bands: Self.melBands)
        #if canImport(Accelerate)
        fft = vDSP.FFT(log2n: vDSP_Length(10), radix: .radix2, ofType: DSPSplitComplex.self)
        chromaFFT = vDSP.FFT(log2n: vDSP_Length(12), radix: .radix2, ofType: DSPSplitComplex.self)
        #endif
    }

    var frameCount: Int { onset.count }

    func frameTime(_ frame: Double) -> TimeInterval { frame / Self.frameRate }

    /// 第 i 个色度帧大致落在哪一帧上（它的窗口中心与 4 帧梅尔平均的折中）。
    func chromaFrameHop(_ index: Int) -> Int { (index + 1) * Self.chromaStride - 1 - 4 }

    func append(_ samples: UnsafeBufferPointer<Float>) {
        var offset = 0
        while offset < samples.count {
            let take = min(Self.hop - pendingInHop, samples.count - offset)
            write(samples, from: offset, count: take)
            offset += take
            pendingInHop += take
            sampleCount += take
            if pendingInHop == Self.hop {
                pendingInHop = 0
                analyzeFrame()
            }
        }
    }

    // MARK: 帧

    private func write(_ samples: UnsafeBufferPointer<Float>, from offset: Int, count: Int) {
        let size = Self.chromaFFTSize
        ring.withUnsafeMutableBufferPointer { buffer in
            for index in 0..<count {
                let value = samples[offset + index].isFinite ? samples[offset + index] : 0
                buffer[ringPosition] = value
                buffer[ringPosition + size] = value
                ringPosition = (ringPosition + 1) & (size - 1)
            }
        }
    }

    /// 最近 `count` 个样本在 `ring` 里的起点（连续 `count` 个）。
    private func recentStart(_ count: Int) -> Int { ringPosition + Self.chromaFFTSize - count }

    private func analyzeFrame() {
        let frame = onset.count
        computePower()
        let half = Self.fftSize / 2
        #if canImport(Accelerate)
        vDSP_mmul(melMatrix, 1, power, 1, &mel, 1, vDSP_Length(Self.melBands), 1, vDSP_Length(half))
        var gain: Float = 1e4
        vDSP_vsmul(mel, 1, &gain, &logMel, 1, vDSP_Length(Self.melBands))
        logMel.withUnsafeMutableBufferPointer { buffer in
            var count = Int32(buffer.count)
            vvlog1pf(buffer.baseAddress!, buffer.baseAddress!, &count)
        }
        #else
        for band in 0..<Self.melBands {
            var sum: Float = 0
            for bin in 0..<half { sum += melMatrix[band * half + bin] * power[bin] }
            mel[band] = sum
            logMel[band] = log1p(1e4 * sum)
        }
        #endif
        var flux: Float = 0
        var body: Float = 0
        var low: Float = 0
        if hasPrevious {
            for band in 0..<Self.melBands {
                let rise = max(0, logMel[band] - previousLogMel[band])
                flux += rise
                if band < bodyBands { body += rise }
                if band < lowBands { low += rise }
            }
        }
        hasPrevious = true
        swap(&previousLogMel, &logMel)
        onset.append(flux)
        onsetBody.append(body)
        onsetLow.append(low)

        // 电平与重心。bin 宽 21.5 Hz：低 30–200 Hz、中 200–2000 Hz、高 2–8 kHz。
        lowDB.append(Self.decibels(sum(power, 2, 9)))
        midDB.append(Self.decibels(sum(power, 10, 92)))
        highDB.append(Self.decibels(sum(power, 93, 371)))
        let total = sum(power, 1, 371)
        totalDB.append(Self.decibels(total))
        centroid.append(spectralCentroid(total: total))

        for band in 0..<Self.melBands { logMelSum[band] += previousLogMel[band] }
        if (frame + 1) % Self.chromaStride == 0 {
            analyzeChromaFrame()
            for band in 0..<Self.melBands { logMelSum[band] = 0 }
        }
    }

    private func computePower() {
        let size = Self.fftSize
        let half = size / 2
        let start = recentStart(size)
        ring.withUnsafeBufferPointer { buffer in
            #if canImport(Accelerate)
            vDSP_vmul(buffer.baseAddress! + start, 1, hann, 1, &windowed, 1, vDSP_Length(size))
            #else
            for index in 0..<size { windowed[index] = buffer[start + index] * hann[index] }
            #endif
        }
        Self.powerSpectrum(
            input: windowed, real: &real, imaginary: &imaginary, power: &power, half: half, fft: fftHandle
        )
        // 归一：满幅正弦（加 Hann 窗）落在约 1。
        var scale = Float(4) / Float(size * size)
        #if canImport(Accelerate)
        power.withUnsafeMutableBufferPointer { buffer in
            vDSP_vsmul(buffer.baseAddress!, 1, &scale, buffer.baseAddress!, 1, vDSP_Length(half))
        }
        #else
        for index in 0..<half { power[index] *= scale }
        #endif
        power[0] = 0
    }

    private func analyzeChromaFrame() {
        let size = Self.chromaFFTSize
        let half = size / 2
        let start = recentStart(size)
        ring.withUnsafeBufferPointer { buffer in
            #if canImport(Accelerate)
            vDSP_vmul(buffer.baseAddress! + start, 1, chromaHann, 1, &chromaWindowed, 1, vDSP_Length(size))
            #else
            for index in 0..<size { chromaWindowed[index] = buffer[start + index] * chromaHann[index] }
            #endif
        }
        Self.powerSpectrum(
            input: chromaWindowed, real: &chromaReal, imaginary: &chromaImaginary, power: &chromaPower,
            half: half, fft: chromaFFTHandle
        )
        // 幅度归一后取 log(1 + 100·m)，压掉响度差别，只看各音高的相对强弱。
        var scale = 100 * Float(2) / Float(size)
        #if canImport(Accelerate)
        chromaPower.withUnsafeMutableBufferPointer { buffer in
            var count = Int32(buffer.count)
            vvsqrtf(buffer.baseAddress!, buffer.baseAddress!, &count)
            vDSP_vsmul(buffer.baseAddress!, 1, &scale, buffer.baseAddress!, 1, vDSP_Length(buffer.count))
            vvlog1pf(buffer.baseAddress!, buffer.baseAddress!, &count)
        }
        #else
        for index in 0..<half { chromaPower[index] = log1p(chromaPower[index].squareRoot() * scale) }
        #endif
        var values = Array(repeating: Float(0), count: 12)
        var coefficients = Array(repeating: Float(0), count: Self.timbreCoefficients)
        var meanLogMel = logMelSum
        let divisor = Float(Self.chromaStride)
        for band in 0..<Self.melBands { meanLogMel[band] /= divisor }
        #if canImport(Accelerate)
        vDSP_mmul(chromaMatrix, 1, chromaPower, 1, &values, 1, 12, 1, vDSP_Length(half))
        vDSP_mmul(dctMatrix, 1, meanLogMel, 1, &coefficients, 1,
                  vDSP_Length(Self.timbreCoefficients), 1, vDSP_Length(Self.melBands))
        #else
        for pitch in 0..<12 {
            var sum: Float = 0
            for bin in 0..<half { sum += chromaMatrix[pitch * half + bin] * chromaPower[bin] }
            values[pitch] = sum
        }
        for coefficient in 0..<Self.timbreCoefficients {
            var sum: Float = 0
            for band in 0..<Self.melBands { sum += dctMatrix[coefficient * Self.melBands + band] * meanLogMel[band] }
            coefficients[coefficient] = sum
        }
        #endif
        chroma.append(values)
        timbre.append(coefficients)
    }

    private func sum(_ values: [Float], _ low: Int, _ high: Int) -> Float {
        let upper = min(high, values.count - 1)
        guard low <= upper else { return 0 }
        var result: Float = 0
        #if canImport(Accelerate)
        values.withUnsafeBufferPointer { buffer in
            vDSP_sve(buffer.baseAddress! + low, 1, &result, vDSP_Length(upper - low + 1))
        }
        #else
        for index in low...upper { result += values[index] }
        #endif
        return result
    }

    /// 频谱重心在对数频率轴上的位置：30 Hz 是 0，8 kHz 是 1。
    private func spectralCentroid(total: Float) -> Float {
        guard total > 1e-9 else { return 0 }
        var weighted: Float = 0
        for bin in 1...371 { weighted += Float(bin) * power[bin] }
        let hertz = Double(weighted / total) * Self.sampleRate / Double(Self.fftSize)
        let position = log2(max(hertz, 30) / 30) / log2(8000.0 / 30)
        return Float(min(max(position, 0), 1))
    }

    // MARK: 工具

    #if canImport(Accelerate)
    private var fftHandle: vDSP.FFT<DSPSplitComplex>? { fft }
    private var chromaFFTHandle: vDSP.FFT<DSPSplitComplex>? { chromaFFT }
    #else
    private var fftHandle: Void? { nil }
    private var chromaFFTHandle: Void? { nil }
    #endif

    static func decibels(_ power: Float) -> Float {
        10 * log10(max(power, 1e-12))
    }

    static func hannWindow(count: Int) -> [Float] {
        var window = Array(repeating: Float(0), count: count)
        #if canImport(Accelerate)
        vDSP_hann_window(&window, vDSP_Length(count), Int32(vDSP_HANN_NORM))
        #else
        let denominator = Float(max(1, count - 1))
        for index in 0..<count { window[index] = 0.5 * (1 - cosf(2 * .pi * Float(index) / denominator)) }
        #endif
        return window
    }

    #if canImport(Accelerate)
    static func powerSpectrum(
        input: [Float],
        real: inout [Float],
        imaginary: inout [Float],
        power: inout [Float],
        half: Int,
        fft: vDSP.FFT<DSPSplitComplex>?
    ) {
        guard let fft else { return }
        input.withUnsafeBytes { raw in
            guard let source = raw.bindMemory(to: DSPComplex.self).baseAddress else { return }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    power.withUnsafeMutableBufferPointer { powerBuffer in
                        guard let realBase = realBuffer.baseAddress, let imaginaryBase = imaginaryBuffer.baseAddress,
                              let powerBase = powerBuffer.baseAddress else { return }
                        var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                        vDSP_ctoz(source, 2, &split, 1, vDSP_Length(half))
                        fft.forward(input: split, output: &split)
                        vDSP_zvmags(&split, 1, powerBase, 1, vDSP_Length(half))
                    }
                }
            }
        }
    }
    #else
    static func powerSpectrum(
        input: [Float],
        real: inout [Float],
        imaginary: inout [Float],
        power: inout [Float],
        half: Int,
        fft: Void?
    ) {
        let size = half * 2
        for bin in 0..<half {
            var re: Float = 0
            var im: Float = 0
            let step = 2 * Float.pi * Float(bin) / Float(size)
            for index in 0..<size {
                re += input[index] * cosf(step * Float(index))
                im -= input[index] * sinf(step * Float(index))
            }
            // 与 vDSP 的实数 FFT 同一个比例（是数学定义的两倍）。
            power[bin] = 4 * (re * re + im * im)
        }
    }
    #endif

    /// 12 × bins 的色度矩阵：65–4200 Hz 的每个 bin 归到最近的音级，离音高中心越远权重越小，
    /// 并按每个半音占几个 bin 摊平，高八度不会因为 bin 多而压过低八度。
    static func makeChromaMatrix(bins: Int) -> [Float] {
        var matrix = Array(repeating: Float(0), count: 12 * bins)
        let binWidth = sampleRate / Double(chromaFFTSize)
        for bin in 1..<bins {
            let hertz = Double(bin) * binWidth
            guard hertz >= 65, hertz <= 4200 else { continue }
            let pitch = 69 + 12 * log2(hertz / 440)
            let nearest = pitch.rounded()
            let weight = max(0, 1 - 2 * abs(pitch - nearest))
            let binsPerSemitone = max(1, hertz * (pow(2, 1.0 / 12) - 1) / binWidth)
            let pitchClass = ((Int(nearest) % 12) + 12) % 12
            matrix[pitchClass * bins + bin] = Float(weight / binsPerSemitone)
        }
        return matrix
    }

    /// DCT-II 的第 1…coefficients 行（不要第 0 行，那就是响度）。
    static func makeDCTMatrix(coefficients: Int, bands: Int) -> [Float] {
        var matrix = Array(repeating: Float(0), count: coefficients * bands)
        for row in 0..<coefficients {
            let order = Double(row + 1)
            for band in 0..<bands {
                matrix[row * bands + band] = Float(cos(Double.pi * order * (Double(band) + 0.5) / Double(bands)))
            }
        }
        return matrix
    }
}
