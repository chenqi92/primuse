import Accelerate
import CoreML
import Foundation

/// On-device Core ML STFT/iSTFT runner for `PrimuseKaraokeHarmony` (`HarmonyConformerUNet`),
/// matching `train.py` (`44.1 kHz`, `n_fft = 1024`, `hop = 512`, `spec [1, 4, 512, 128] -> mask [1, 4, 512, 128]`).
/// Strips the lead vocal while preserving natural stereo backing vocals/harmonies in the accompaniment stem.
public final class KaraokeHarmonyMaskSeparator: @unchecked Sendable {
    public enum SeparationError: Error, Equatable, Sendable {
        case invalidInputLength
        case fftSetupFailed
        case unexpectedModelOutput
    }

    public struct StereoStem: Equatable, Sendable {
        public var left: [Float]
        public var right: [Float]

        public init(left: [Float], right: [Float]) {
            self.left = left
            self.right = right
        }
    }

    public struct DualSeparationResult: Equatable, Sendable {
        /// Accompaniment stem retaining natural backing harmonies (`mask * spec`).
        public var harmonyAccompaniment: StereoStem
        /// Isolated dry lead vocal stem (`(1 - mask) * spec`).
        public var leadVocal: StereoStem

        public init(harmonyAccompaniment: StereoStem, leadVocal: StereoStem) {
            self.harmonyAccompaniment = harmonyAccompaniment
            self.leadVocal = leadVocal
        }
    }

    public static let sampleRate: Double = 44_100
    public static let fftSize: Int = 1024
    public static let hopSize: Int = 512
    public static let modelBins: Int = 512
    public static let framesPerPatch: Int = 128
    /// Exact time-domain window consumed per 128-frame STFT patch (`128 * 512 + 1024 = 66,560` samples).
    public static let patchSamples: Int = framesPerPatch * hopSize + fftSize

    private let model: MLModel?
    private let lock = NSLock()
    private let log2n: vDSP_Length = 10
    private let fftSetup: FFTSetup
    private let hannWindow: [Float]

    /// Creates a separator backed by `PrimuseKaraokeHarmony.mlpackage` or `.mlmodelc`.
    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuAndGPU) throws {
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            throw SeparationError.fftSetupFailed
        }
        self.fftSetup = setup
        self.hannWindow = Self.makeSymmetricHannWindow(count: Self.fftSize)

        let compiledURL = modelURL.pathExtension == "mlmodelc"
            ? modelURL
            : try MLModel.compileModel(at: modelURL)
        let config = MLModelConfiguration()
        #if os(tvOS)
        config.computeUnits = .cpuOnly
        #else
        config.computeUnits = computeUnits
        #endif
        if let preferred = try? MLModel(contentsOf: compiledURL, configuration: config) {
            self.model = preferred
        } else {
            let fallback = MLModelConfiguration()
            fallback.computeUnits = .cpuOnly
            self.model = try MLModel(contentsOf: compiledURL, configuration: fallback)
        }
    }

    /// Pure-STFT initializer used for deterministic unit testing with custom spectral mask closures.
    init() throws {
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            throw SeparationError.fftSetupFailed
        }
        self.fftSetup = setup
        self.hannWindow = Self.makeSymmetricHannWindow(count: Self.fftSize)
        self.model = nil
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    public static func locateDefaultModelURL() -> URL? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["PRIMUSE_KARAOKE_HARMONY_MODEL"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if fm.fileExists(atPath: url.path) { return url }
        }
        var dirs: [URL] = []
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            dirs.append(appSupport.appendingPathComponent("Primuse/Models/PrimuseKaraokeHarmony", isDirectory: true))
            dirs.append(appSupport.appendingPathComponent("Models/PrimuseKaraokeHarmony", isDirectory: true))
        }
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("PrimuseKaraokeHarmony", isDirectory: true))
            dirs.append(res)
        }
        for dir in dirs {
            for name in ["PrimuseKaraokeHarmony.mlmodelc", "PrimuseKaraokeHarmony.mlpackage"] {
                let candidate = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        return nil
    }

    /// Separates a 44.1 kHz stereo mix into backing-harmony-preserving accompaniment and isolated lead vocal.
    public func separate(
        left: [Float],
        right: [Float],
        progress: @Sendable (Double) -> Void = { _ in }
    ) throws -> DualSeparationResult {
        try separateWithMaskProvider(left: left, right: right, progress: progress) { [weak self] specPatch in
            guard let self else { throw SeparationError.unexpectedModelOutput }
            return try self.predictMask(for: specPatch)
        }
    }

    func separateWithMaskProvider(
        left: [Float],
        right: [Float],
        progress: @Sendable (Double) -> Void = { _ in },
        maskProvider: ([Float]) throws -> [Float]
    ) throws -> DualSeparationResult {
        guard left.count == right.count else { throw SeparationError.invalidInputLength }
        guard !left.isEmpty else {
            return DualSeparationResult(
                harmonyAccompaniment: StereoStem(left: [], right: []),
                leadVocal: StereoStem(left: [], right: [])
            )
        }

        let totalSamples = left.count
        let padLead = Self.fftSize
        let patchAdvance = (Self.framesPerPatch - 8) * Self.hopSize // 8-frame STFT crossfade overlap between patches
        let minPadded = max(Self.patchSamples, totalSamples + padLead * 2)
        let extraTail = (patchAdvance - ((minPadded - Self.patchSamples) % patchAdvance)) % patchAdvance
        let paddedLen = minPadded + extraTail

        var padL = [Float](repeating: 0, count: paddedLen)
        var padR = [Float](repeating: 0, count: paddedLen)
        padL.replaceSubrange(padLead..<(padLead + totalSamples), with: left)
        padR.replaceSubrange(padLead..<(padLead + totalSamples), with: right)

        var accOutL = [Float](repeating: 0, count: paddedLen)
        var accOutR = [Float](repeating: 0, count: paddedLen)
        var leadOutL = [Float](repeating: 0, count: paddedLen)
        var leadOutR = [Float](repeating: 0, count: paddedLen)
        var weightSum = [Float](repeating: 0, count: paddedLen)

        var patchStarts: [Int] = []
        var cursor = 0
        while cursor + Self.patchSamples <= paddedLen {
            patchStarts.append(cursor)
            cursor += patchAdvance
        }
        if patchStarts.isEmpty { patchStarts.append(0) }

        let patchElemCount = 4 * Self.modelBins * Self.framesPerPatch
        var specPatch = [Float](repeating: 0, count: patchElemCount)
        var nyquistL = [Float](repeating: 0, count: Self.framesPerPatch)
        var nyquistR = [Float](repeating: 0, count: Self.framesPerPatch)

        for (pIdx, startOffset) in patchStarts.enumerated() {
            encodeSTFTPatch(
                left: padL,
                right: padR,
                startSample: startOffset,
                into: &specPatch,
                nyquistLeft: &nyquistL,
                nyquistRight: &nyquistR
            )
            let mask = try maskProvider(specPatch)
            // A NaN or infinite mask would reach the stem file as full-scale samples.
            guard mask.count == patchElemCount, !mask.contains(where: { !$0.isFinite }) else {
                throw SeparationError.unexpectedModelOutput
            }
            accumulateISTFTPatch(
                specPatch: specPatch,
                mask: mask,
                nyquistLeft: nyquistL,
                nyquistRight: nyquistR,
                startSample: startOffset,
                accLeft: &accOutL,
                accRight: &accOutR,
                leadLeft: &leadOutL,
                leadRight: &leadOutR,
                weights: &weightSum
            )
            progress(Double(pIdx + 1) / Double(patchStarts.count))
        }

        var finalAccL = [Float](repeating: 0, count: totalSamples)
        var finalAccR = [Float](repeating: 0, count: totalSamples)
        var finalLeadL = [Float](repeating: 0, count: totalSamples)
        var finalLeadR = [Float](repeating: 0, count: totalSamples)

        for i in 0..<totalSamples {
            let p = padLead + i
            let w = weightSum[p]
            if w > 1e-7 {
                let inv = 1.0 / w
                finalAccL[i] = accOutL[p] * inv
                finalAccR[i] = accOutR[p] * inv
                finalLeadL[i] = leadOutL[p] * inv
                finalLeadR[i] = leadOutR[p] * inv
            }
        }

        return DualSeparationResult(
            harmonyAccompaniment: StereoStem(left: finalAccL, right: finalAccR),
            leadVocal: StereoStem(left: finalLeadL, right: finalLeadR)
        )
    }

    // MARK: - CoreML Inference

    private func predictMask(for specPatch: [Float]) throws -> [Float] {
        guard let model else { throw SeparationError.unexpectedModelOutput }
        let shape: [NSNumber] = [1, 4, NSNumber(value: Self.modelBins), NSNumber(value: Self.framesPerPatch)]
        let specArray = try MLMultiArray(shape: shape, dataType: .float32)
        let strides = specArray.strides.map(\.intValue)
        let isContiguous = strides[1] == Self.modelBins * Self.framesPerPatch && strides[2] == Self.framesPerPatch && strides[3] == 1
        let dst = specArray.dataPointer.assumingMemoryBound(to: Float.self)

        if isContiguous {
            specPatch.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: $0.count) }
        } else {
            for c in 0..<4 {
                for b in 0..<Self.modelBins {
                    let srcRow = (c * Self.modelBins + b) * Self.framesPerPatch
                    let dstRow = c * strides[1] + b * strides[2]
                    for t in 0..<Self.framesPerPatch {
                        dst[dstRow + t * strides[3]] = specPatch[srcRow + t]
                    }
                }
            }
        }

        let output: MLFeatureProvider
        do {
            // A failed prediction must not leave the lock held: the next one would wait forever.
            lock.lock()
            defer { lock.unlock() }
            output = try model.prediction(
                from: MLDictionaryFeatureProvider(dictionary: ["spec": MLFeatureValue(multiArray: specArray)])
            )
        }

        guard let maskArray = output.featureValue(for: "mask")?.multiArrayValue else {
            throw SeparationError.unexpectedModelOutput
        }
        return try Self.read4CPatch(maskArray)
    }

    static func read4CPatch(_ array: MLMultiArray) throws -> [Float] {
        let total = 4 * modelBins * framesPerPatch
        // The strided reads below index four dimensions; any other layout would trap.
        guard array.count == total,
              array.shape.map(\.intValue) == [1, 4, modelBins, framesPerPatch],
              array.strides.count == 4 else { throw SeparationError.unexpectedModelOutput }
        let strides = array.strides.map(\.intValue)
        let isContiguous = strides[1] == modelBins * framesPerPatch
            && strides[2] == framesPerPatch
            && strides[3] == 1

        if array.dataType == .float32 && isContiguous {
            return Array(UnsafeBufferPointer(start: array.dataPointer.assumingMemoryBound(to: Float.self), count: total))
        }
        var out = [Float](repeating: 0, count: total)
        if array.dataType == .float32 {
            let ptr = array.dataPointer.assumingMemoryBound(to: Float.self)
            for c in 0..<4 {
                for b in 0..<modelBins {
                    let dstBase = (c * modelBins + b) * framesPerPatch
                    let srcBase = c * strides[1] + b * strides[2]
                    for t in 0..<framesPerPatch {
                        out[dstBase + t] = ptr[srcBase + t * strides[3]]
                    }
                }
            }
        } else {
            for c in 0..<4 {
                for b in 0..<modelBins {
                    let dstBase = (c * modelBins + b) * framesPerPatch
                    let srcBase = c * strides[1] + b * strides[2]
                    for t in 0..<framesPerPatch {
                        out[dstBase + t] = array[srcBase + t * strides[3]].floatValue
                    }
                }
            }
        }
        return out
    }

    // MARK: - Accelerate Real FFT / WOLA iSTFT Matching `np.fft.rfft` (`n_fft=1024, hop=512`)

    private func encodeSTFTPatch(
        left: [Float],
        right: [Float],
        startSample: Int,
        into specPatch: inout [Float],
        nyquistLeft: inout [Float],
        nyquistRight: inout [Float]
    ) {
        let halfN = Self.fftSize / 2
        var windowed = [Float](repeating: 0, count: Self.fftSize)
        var realBuf = [Float](repeating: 0, count: halfN)
        var imagBuf = [Float](repeating: 0, count: halfN)
        let planeStride = Self.modelBins * Self.framesPerPatch

        for ch in 0..<2 {
            let signal = ch == 0 ? left : right
            let chRealOffset = (ch * 2) * planeStride
            let chImagOffset = (ch * 2 + 1) * planeStride

            for frame in 0..<Self.framesPerPatch {
                let offset = startSample + frame * Self.hopSize
                signal.withUnsafeBufferPointer { sigPtr in
                    vDSP_vmul(sigPtr.baseAddress! + offset, 1, hannWindow, 1, &windowed, 1, vDSP_Length(Self.fftSize))
                }
                realBuf.withUnsafeMutableBufferPointer { rPtr in
                    imagBuf.withUnsafeMutableBufferPointer { iPtr in
                        var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                        windowed.withUnsafeBufferPointer { wPtr in
                            wPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                                vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                    }
                }
                // Apple vDSP_fft_zrip forward scales by 2x relative to NumPy rfft; multiply by 0.5.
                // Packed layout: realBuf[0] = 2 * DC, imagBuf[0] = 2 * Nyquist.
                specPatch[chRealOffset + frame] = realBuf[0] * 0.5
                specPatch[chImagOffset + frame] = 0
                if ch == 0 {
                    nyquistLeft[frame] = imagBuf[0] * 0.5
                } else {
                    nyquistRight[frame] = imagBuf[0] * 0.5
                }
                for bin in 1..<Self.modelBins {
                    specPatch[chRealOffset + bin * Self.framesPerPatch + frame] = realBuf[bin] * 0.5
                    specPatch[chImagOffset + bin * Self.framesPerPatch + frame] = imagBuf[bin] * 0.5
                }
            }
        }
    }

    private func accumulateISTFTPatch(
        specPatch: [Float],
        mask: [Float],
        nyquistLeft: [Float],
        nyquistRight: [Float],
        startSample: Int,
        accLeft: inout [Float],
        accRight: inout [Float],
        leadLeft: inout [Float],
        leadRight: inout [Float],
        weights: inout [Float]
    ) {
        let halfN = Self.fftSize / 2
        let planeStride = Self.modelBins * Self.framesPerPatch
        let invScale: Float = 1.0 / Float(Self.fftSize)
        var realBuf = [Float](repeating: 0, count: halfN)
        var imagBuf = [Float](repeating: 0, count: halfN)
        var timeFrame = [Float](repeating: 0, count: Self.fftSize)

        // Taper first and last 4 STFT frames of each patch so adjacent patches crossfade smoothly.
        for frame in 0..<Self.framesPerPatch {
            let edgeFade: Float
            if frame < 4 {
                edgeFade = Float(frame + 1) / 5.0
            } else if frame >= Self.framesPerPatch - 4 {
                edgeFade = Float(Self.framesPerPatch - frame) / 5.0
            } else {
                edgeFade = 1.0
            }
            let offset = startSample + frame * Self.hopSize
            for n in 0..<Self.fftSize {
                let w = hannWindow[n]
                weights[offset + n] += edgeFade * w * w
            }

            for ch in 0..<2 {
                let chRealOffset = (ch * 2) * planeStride
                let chImagOffset = (ch * 2 + 1) * planeStride
                let nyq = ch == 0 ? nyquistLeft[frame] : nyquistRight[frame]
                let topMask = mask[chRealOffset + (Self.modelBins - 1) * Self.framesPerPatch + frame]

                // 1. Accompaniment + Harmony stem (mask * spec)
                realBuf[0] = specPatch[chRealOffset + frame] * mask[chRealOffset + frame]
                imagBuf[0] = nyq * topMask
                for bin in 1..<Self.modelBins {
                    let idxR = chRealOffset + bin * Self.framesPerPatch + frame
                    let idxI = chImagOffset + bin * Self.framesPerPatch + frame
                    realBuf[bin] = specPatch[idxR] * mask[idxR]
                    imagBuf[bin] = specPatch[idxI] * mask[idxI]
                }
                inverseRealFFT(real: &realBuf, imag: &imagBuf, scale: invScale, into: &timeFrame)
                if ch == 0 {
                    for n in 0..<Self.fftSize { accLeft[offset + n] += timeFrame[n] * hannWindow[n] * edgeFade }
                } else {
                    for n in 0..<Self.fftSize { accRight[offset + n] += timeFrame[n] * hannWindow[n] * edgeFade }
                }

                // 2. Lead vocal stem ((1 - mask) * spec)
                realBuf[0] = specPatch[chRealOffset + frame] * (1.0 - mask[chRealOffset + frame])
                imagBuf[0] = nyq * (1.0 - topMask)
                for bin in 1..<Self.modelBins {
                    let idxR = chRealOffset + bin * Self.framesPerPatch + frame
                    let idxI = chImagOffset + bin * Self.framesPerPatch + frame
                    realBuf[bin] = specPatch[idxR] * (1.0 - mask[idxR])
                    imagBuf[bin] = specPatch[idxI] * (1.0 - mask[idxI])
                }
                inverseRealFFT(real: &realBuf, imag: &imagBuf, scale: invScale, into: &timeFrame)
                if ch == 0 {
                    for n in 0..<Self.fftSize { leadLeft[offset + n] += timeFrame[n] * hannWindow[n] * edgeFade }
                } else {
                    for n in 0..<Self.fftSize { leadRight[offset + n] += timeFrame[n] * hannWindow[n] * edgeFade }
                }
            }
        }
    }

    private func inverseRealFFT(real: inout [Float], imag: inout [Float], scale: Float, into out: inout [Float]) {
        let halfN = Self.fftSize / 2
        real.withUnsafeMutableBufferPointer { rPtr in
            imag.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                out.withUnsafeMutableBufferPointer { outPtr in
                    outPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                        vDSP_ztoc(&split, 1, cPtr, 2, vDSP_Length(halfN))
                    }
                }
            }
        }
        var s = scale
        vDSP_vsmul(out, 1, &s, &out, 1, vDSP_Length(Self.fftSize))
    }

    private static func makeSymmetricHannWindow(count: Int) -> [Float] {
        guard count > 1 else { return [1.0] }
        let denom = Double(count - 1)
        return (0..<count).map { i in
            Float(0.5 - 0.5 * cos(2.0 * .pi * Double(i) / denom))
        }
    }
}
