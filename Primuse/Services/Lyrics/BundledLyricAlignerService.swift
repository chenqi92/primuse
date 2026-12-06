import CoreML
import Foundation
import PrimuseKit

/// Runs the bundled `PrimuseLyricAligner` Core ML model (4.68 MB, iOS 18 / macOS 15 / tvOS 17+)
/// to produce calibrated singing-voice onsets and frame-level vocal activity without requiring
/// any separate asset download.
///
/// Serves as the default Stage 1 acoustic analyzer for `WordLyricsAlignmentService` (upgrading
/// pure DSP while keeping the optional `LyricsAlignmentModel` CTC pack as the top accuracy tier)
/// and powers whole-song LRC auto-offset in `LyricsOffsetAutoAligner`.
actor BundledLyricAlignerService {
    static let shared = BundledLyricAlignerService()

    nonisolated static let modelResourceName = "PrimuseLyricAligner"
    nonisolated static let modelVersion = "neural-20261204.13"

    private static let idleUnloadSeconds: UInt64 = 120
    private static let pendingLoadKey = "bundledLyricAlignerLoadPending"
    private static let cpuOnlySystemKey = "bundledLyricAlignerCPUOnlySystem"
    private static let processToken = UUID().uuidString

    private var loadedModel: MLModel?
    private var idleUnloadTask: Task<Void, Never>?

    private init() {}

    /// True when the bundled Core ML model exists in `Bundle.main`.
    nonisolated static var isAvailable: Bool {
        locateBundledModelURL() != nil
    }

    /// Cache version tag for Stage 1 alignments when the optional CTC pack is not installed.
    nonisolated static var stageOneCacheVersionTag: String {
        isAvailable ? modelVersion : "dsp"
    }

    nonisolated static func locateBundledModelURL(in bundle: Bundle = .main) -> URL? {
        if let compiled = bundle.url(forResource: modelResourceName, withExtension: "mlmodelc") {
            return compiled
        }
        if let package = bundle.url(forResource: modelResourceName, withExtension: "mlpackage") {
            return package
        }
        return nil
    }

    func unload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        loadedModel = nil
    }

    /// Extracts a neural `VocalAcousticProfile`, transparently falling back to pure DSP
    /// if the bundled model is unavailable, unsupported, or fails to run.
    func analyzeVocalProfile(
        samples: [Float],
        sampleRate: Double
    ) async -> (profile: VocalAcousticProfile, usedNeuralModel: Bool) {
        if let predictions = await predictTrack(samples: samples, sampleRate: sampleRate) {
            return (NeuralLyricAlignerFrontend.makeVocalProfile(from: predictions), true)
        }
        let fallback = VocalAcousticProfile.analyze(samples: samples, sampleRate: sampleRate)
        return (fallback, false)
    }

    /// Extracts a neural vocal-activity envelope for whole-song LRC offset estimation,
    /// transparently falling back to pure DSP when unavailable.
    func analyzeOffsetEnvelope(
        samples: [Float],
        sampleRate: Double
    ) async -> LyricsGlobalOffsetEstimator.Envelope {
        if let predictions = await predictTrack(samples: samples, sampleRate: sampleRate) {
            return NeuralLyricAlignerFrontend.makeOffsetEnvelope(from: predictions)
        }
        let fallback = VocalAcousticProfile.analyze(samples: samples, sampleRate: sampleRate)
        return LyricsGlobalOffsetEstimator.Envelope(profile: fallback)
    }

    /// Runs sliding-window inference over 16 kHz mono PCM and stitches per-frame probabilities.
    func predictTrack(
        samples: [Float],
        sampleRate: Double,
        bundle: Bundle = .main
    ) async -> NeuralLyricAlignerFrontend.TrackPredictions? {
        guard !samples.isEmpty,
              abs(sampleRate - NeuralLyricAlignerFrontend.sampleRate) < 1.0,
              !Task.isCancelled else {
            return nil
        }

        let (totalFrames, windows) = NeuralLyricAlignerFrontend.planWindows(sampleCount: samples.count)
        guard totalFrames > 0, !windows.isEmpty else { return nil }

        do {
            let model = try ensureLoaded(bundle: bundle)
            scheduleIdleUnload()

            let extractor = NeuralLyricAlignerFrontend.FeatureExtractor()
            let melInput = try MLMultiArray(
                shape: [
                    1,
                    1,
                    NSNumber(value: NeuralLyricAlignerFrontend.melBins),
                    NSNumber(value: NeuralLyricAlignerFrontend.framesPerWindow),
                ],
                dataType: .float32
            )
            let melPtr = melInput.dataPointer.assumingMemoryBound(to: Float.self)
            let melRowStride = melInput.strides[2].intValue
            let melColStride = melInput.strides[3].intValue
            let melIsContiguous = melRowStride == NeuralLyricAlignerFrontend.framesPerWindow && melColStride == 1
            var melScratch = melIsContiguous
                ? []
                : [Float](repeating: 0, count: NeuralLyricAlignerFrontend.melBins * NeuralLyricAlignerFrontend.framesPerWindow)
            var frameProbsScratch = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * 3)
            var accumulator = NeuralLyricAlignerFrontend.OverlapAccumulator(totalFrames: totalFrames)

            for (index, slice) in windows.enumerated() {
                if index.isMultiple(of: 4) {
                    try Task.checkCancellation()
                }
                try autoreleasepool {
                    if melIsContiguous {
                        extractor.extractWindow(from: samples, startSample: slice.startSample, into: melPtr)
                    } else {
                        melScratch.withUnsafeMutableBufferPointer { buf in
                            extractor.extractWindow(from: samples, startSample: slice.startSample, into: buf.baseAddress!)
                            let cols = NeuralLyricAlignerFrontend.framesPerWindow
                            for m in 0..<NeuralLyricAlignerFrontend.melBins {
                                let srcRow = m * cols
                                let dstRow = m * melRowStride
                                for t in 0..<cols {
                                    melPtr[dstRow + t * melColStride] = buf[srcRow + t]
                                }
                            }
                        }
                    }
                    let provider = try MLDictionaryFeatureProvider(dictionary: [
                        "mel": MLFeatureValue(multiArray: melInput),
                    ])
                    let output = try model.prediction(from: provider)
                    guard let probsArray = output.featureValue(for: "frame_probs")?.multiArrayValue
                        ?? output.featureNames.compactMap({ output.featureValue(for: $0)?.multiArrayValue }).first else {
                        throw BundledModelError.unexpectedOutput
                    }
                    try Self.copyFrameProbs(
                        from: probsArray,
                        validFrames: slice.validFrames,
                        into: &frameProbsScratch
                    )
                }
                accumulator.addWindow(slice: slice, frameProbs3: frameProbsScratch)
            }

            try Task.checkCancellation()
            return accumulator.finalize()
        } catch is CancellationError {
            return nil
        } catch {
            plog("⚠️ WordAlign: bundled neural aligner fell back to DSP: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Private Loading & Output Decode

    private enum BundledModelError: Error {
        case missingResource
        case unexpectedOutput
    }

    private func ensureLoaded(bundle: Bundle) throws -> MLModel {
        if let loadedModel { return loadedModel }
        guard let resourceURL = Self.locateBundledModelURL(in: bundle) else {
            throw BundledModelError.missingResource
        }
        let computeUnits = Self.beginLoadComputeUnits()
        defer { Self.endLoadGuard() }

        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        let compiledURL = resourceURL.pathExtension == "mlmodelc"
            ? resourceURL
            : try MLModel.compileModel(at: resourceURL)
        let started = Date()
        let model = try MLModel(contentsOf: compiledURL, configuration: config)
        plog("🎵 WordAlign: loaded bundled neural aligner v=\(Self.modelVersion) units=\(computeUnits.rawValue) in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        loadedModel = model
        return model
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let delay = Self.idleUnloadSeconds
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }

    private static func beginLoadComputeUnits() -> MLComputeUnits {
        #if os(tvOS)
        // Avoid tvOS MPSGraph GPU cache aborts; FP16 model runs in ~3 ms/window on CPU.
        return .cpuOnly
        #else
        let defaults = UserDefaults.standard
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        if let pending = defaults.dictionary(forKey: pendingLoadKey) as? [String: String],
           pending["system"] == system,
           pending["process"] != processToken,
           defaults.string(forKey: cpuOnlySystemKey) != system {
            defaults.set(system, forKey: cpuOnlySystemKey)
            plog("⚠️ WordAlign: previous bundled model load aborted on \(system); falling back to cpuOnly")
        }
        let useCPUOnly = defaults.string(forKey: cpuOnlySystemKey) == system
        defaults.set(["system": system, "process": processToken], forKey: pendingLoadKey)
        return useCPUOnly ? .cpuOnly : .all
        #endif
    }

    private static func endLoadGuard() {
        #if !os(tvOS)
        let defaults = UserDefaults.standard
        guard (defaults.dictionary(forKey: pendingLoadKey) as? [String: String])?["process"] == processToken else {
            return
        }
        defaults.removeObject(forKey: pendingLoadKey)
        #endif
    }

    private static func copyFrameProbs(
        from array: MLMultiArray,
        validFrames: Int,
        into destination: inout [Float]
    ) throws {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let frameCount: Int
        let classCount: Int
        let frameStride: Int
        let classStride: Int
        if dims.count == 3 {
            frameCount = dims[1]
            classCount = dims[2]
            frameStride = strides[1]
            classStride = strides[2]
        } else if dims.count == 2 {
            frameCount = dims[0]
            classCount = dims[1]
            frameStride = strides[0]
            classStride = strides[1]
        } else {
            throw BundledModelError.unexpectedOutput
        }
        guard classCount >= 3, frameCount >= validFrames else {
            throw BundledModelError.unexpectedOutput
        }

        switch array.dataType {
        case .float32:
            let base = array.dataPointer.assumingMemoryBound(to: Float.self)
            for f in 0..<validFrames {
                let row = f * frameStride
                let dst = f * 3
                destination[dst] = base[row]
                destination[dst + 1] = base[row + classStride]
                destination[dst + 2] = base[row + 2 * classStride]
            }
        case .float16:
            let base = array.dataPointer.assumingMemoryBound(to: UInt16.self)
            for f in 0..<validFrames {
                let row = f * frameStride
                let dst = f * 3
                destination[dst] = decodeFloat16(base[row])
                destination[dst + 1] = decodeFloat16(base[row + classStride])
                destination[dst + 2] = decodeFloat16(base[row + 2 * classStride])
            }
        default:
            for f in 0..<validFrames {
                let dst = f * 3
                for c in 0..<3 {
                    let idx = dims.count == 3 ? [0, f, c] : [f, c]
                    destination[dst + c] = array[idx.map(NSNumber.init)].floatValue
                }
            }
        }
    }

    private static func decodeFloat16(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int((bits >> 10) & 0x1F)
        let mant = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            var m = mant
            var e = -14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | fExp | (m << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (mant << 13))
        } else {
            let fExp = UInt32(exp - 15 + 127) << 23
            return Float(bitPattern: sign | fExp | (mant << 13))
        }
    }
}
