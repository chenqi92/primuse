import Foundation
import PrimuseKit
#if os(iOS)
import CoreML
import Dispatch

/// Non-blocking Core ML predictor for the `PrimuseMusicHaptics` causal 1D-TCN rhythm & swell model (#469).
///
/// - Discovers `PrimuseMusicHaptics` (`mlmodelc` / `mlpackage`) in `Bundle.main`, Application Support
///   (`Models/`), or `#if DEBUG` `PRIMUSE_MUSIC_HAPTICS_MODEL` without requiring it at launch.
/// - Guards model compilation and first prediction via `WordLyricsCoreMLGuardPolicy` so OS/ANE issues
///   fall back safely to `.cpuOnly` and never crash playback.
/// - Runs asynchronously at ~22 Hz on a dedicated queue so the real-time 10 ms DSP loop never stalls;
///   when no model is present or inference fails, returns `nil` so Phase 1 HPSS DSP runs seamlessly.
final class MusicHapticsNeuralPredictor: @unchecked Sendable {
    static let modelResourceName = "PrimuseMusicHaptics"
    private static let guardKeys = WordLyricsCoreMLGuardKeys(
        pendingKey: "musicHapticsModelLoadPending",
        cpuOnlySystemKey: "musicHapticsModelCPUOnlySystem"
    )
    private static let processToken = UUID().uuidString
    private static let inferenceCadenceSeconds: TimeInterval = 0.045
    private static let guidanceValiditySeconds: TimeInterval = 0.35

    private let queue = DispatchQueue(label: "com.primuse.music-haptics.neural", qos: .userInitiated)
    private let stateLock = NSLock()
    private var model: MLModel?
    private var loadedUnitsChoice: WordLyricsComputeUnitChoice = .cpuOnly
    private var completedFirstPrediction = false
    private var hasAttemptedLoad = false
    private var isPredicting = false
    private var lastSubmittedHostSeconds: TimeInterval = -10
    private var latestGuidance: MusicHapticsNeuralGuidance?
    private var latestGuidanceHostSeconds: TimeInterval = -10

    private var melInputArray: MLMultiArray?
    private var stagingMel = Array(
        repeating: Float(0),
        count: MusicHapticsMelSpec.melBins * MusicHapticsMelSpec.neuralFramesPerWindow
    )

    static var isAvailable: Bool {
        locateModelURL() != nil
    }

    static func locateModelURL(in bundle: Bundle = .main) -> URL? {
        #if DEBUG
        if let overridePath = ProcessInfo.processInfo.environment["PRIMUSE_MUSIC_HAPTICS_MODEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            let url = URL(fileURLWithPath: overridePath)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        #endif

        if let compiled = bundle.url(forResource: modelResourceName, withExtension: "mlmodelc") {
            return compiled
        }
        if let package = bundle.url(forResource: modelResourceName, withExtension: "mlpackage") {
            return package
        }

        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let modelsDir = appSupport.appendingPathComponent("Primuse/Models", isDirectory: true)
            let compiled = modelsDir.appendingPathComponent("\(modelResourceName).mlmodelc", isDirectory: true)
            if FileManager.default.fileExists(atPath: compiled.path) {
                return compiled
            }
            let package = modelsDir.appendingPathComponent("\(modelResourceName).mlpackage", isDirectory: true)
            if FileManager.default.fileExists(atPath: package.path) {
                return package
            }
        }
        return nil
    }

    func prepareIfAvailable() {
        guard Self.isAvailable else { return }
        queue.async { [weak self] in
            self?.ensureLoadedOnQueue()
        }
    }

    func reset() {
        stateLock.lock()
        latestGuidance = nil
        latestGuidanceHostSeconds = -10
        lastSubmittedHostSeconds = -10
        stateLock.unlock()
    }

    func unload() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let wasPending = self.model != nil && !self.completedFirstPrediction
            self.model = nil
            self.melInputArray = nil
            self.latestGuidance = nil
            self.latestGuidanceHostSeconds = -10
            self.hasAttemptedLoad = false
            self.completedFirstPrediction = false
            self.stateLock.unlock()
            if wasPending {
                WordLyricsCoreMLGuardPolicy.clearPending(keys: Self.guardKeys, processToken: Self.processToken)
            }
        }
    }

    /// Non-blocking read for the 10 ms DSP loop; returns `nil` when absent or stale.
    func currentGuidance(atHostSeconds hostSeconds: TimeInterval) -> MusicHapticsNeuralGuidance? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let guidance = latestGuidance,
              (hostSeconds - latestGuidanceHostSeconds) <= Self.guidanceValiditySeconds else {
            return nil
        }
        return guidance
    }

    /// Submits the latest causal `[48 x 128]` Log-Mel tensor for async Core ML evaluation if idle.
    func submitWindowIfIdle(
        hostSeconds: TimeInterval,
        copyWindow: (UnsafeMutablePointer<Float>) -> Bool
    ) {
        stateLock.lock()
        let readyModel = model
        let busy = isPredicting
        let sinceLast = hostSeconds - lastSubmittedHostSeconds
        let attempted = hasAttemptedLoad
        guard readyModel != nil, !busy, sinceLast >= Self.inferenceCadenceSeconds else {
            stateLock.unlock()
            if !attempted, Self.isAvailable {
                prepareIfAvailable()
            }
            return
        }
        let copied = stagingMel.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return copyWindow(base)
        }
        guard copied else {
            stateLock.unlock()
            return
        }
        isPredicting = true
        lastSubmittedHostSeconds = hostSeconds
        let localSnapshot = stagingMel
        stateLock.unlock()

        queue.async { [weak self] in
            self?.predictOnQueue(melData: localSnapshot, hostSeconds: hostSeconds)
        }
    }

    // MARK: - Queue-Isolated Model Load & Inference

    private func ensureLoadedOnQueue(forceCPUOnly: Bool = false) {
        stateLock.lock()
        if let existing = model, (!forceCPUOnly || loadedUnitsChoice == .cpuOnly) {
            stateLock.unlock()
            _ = existing
            return
        }
        hasAttemptedLoad = true
        stateLock.unlock()

        guard let resourceURL = Self.locateModelURL() else { return }

        let guardOutcome = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: Self.guardKeys,
            preferred: forceCPUOnly ? "cpuOnly" : nil,
            processToken: Self.processToken
        )
        let choice = guardOutcome.choice
        let computeUnits: MLComputeUnits = (choice == .cpuOnly) ? .cpuOnly : .cpuAndNeuralEngine

        do {
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            let compiledURL = resourceURL.pathExtension == "mlmodelc"
                ? resourceURL
                : try MLModel.compileModel(at: resourceURL)
            let loaded = try MLModel(contentsOf: compiledURL, configuration: config)
            let inputArray = try MLMultiArray(
                shape: [
                    1,
                    1,
                    NSNumber(value: MusicHapticsMelSpec.melBins),
                    NSNumber(value: MusicHapticsMelSpec.neuralFramesPerWindow),
                ],
                dataType: .float32
            )

            stateLock.lock()
            self.model = loaded
            self.melInputArray = inputArray
            self.loadedUnitsChoice = choice
            self.completedFirstPrediction = false
            stateLock.unlock()
            plog("🎵 MusicHaptics: loaded neural rhythm model units=\(computeUnits.rawValue)")
        } catch {
            if choice != .cpuOnly, !forceCPUOnly {
                let sys = ProcessInfo.processInfo.operatingSystemVersionString
                WordLyricsCoreMLGuardPolicy.clearPending(
                    keys: Self.guardKeys,
                    processToken: Self.processToken,
                    stickToCPUOnlyForSystem: sys
                )
                ensureLoadedOnQueue(forceCPUOnly: true)
                return
            }
            WordLyricsCoreMLGuardPolicy.clearPending(keys: Self.guardKeys, processToken: Self.processToken)
            plog("⚠️ MusicHaptics: neural model unavailable, using DSP only: \(error.localizedDescription)")
        }
    }

    private func predictOnQueue(melData: [Float], hostSeconds: TimeInterval) {
        defer {
            stateLock.lock()
            isPredicting = false
            stateLock.unlock()
        }

        stateLock.lock()
        guard let activeModel = model, let melInput = melInputArray else {
            stateLock.unlock()
            return
        }
        let firstDone = completedFirstPrediction
        let unitsChoice = loadedUnitsChoice
        stateLock.unlock()

        let bins = MusicHapticsMelSpec.melBins
        let frames = MusicHapticsMelSpec.neuralFramesPerWindow
        let ptr = melInput.dataPointer.assumingMemoryBound(to: Float.self)
        let rowStride = melInput.strides[2].intValue
        let colStride = melInput.strides[3].intValue
        if rowStride == frames, colStride == 1 {
            melData.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                ptr.update(from: base, count: bins * frames)
            }
        } else {
            for m in 0..<bins {
                let srcRow = m * frames
                let dstRow = m * rowStride
                for t in 0..<frames {
                    ptr[dstRow + t * colStride] = melData[srcRow + t]
                }
            }
        }

        do {
            let output: MLFeatureProvider = try autoreleasepool {
                let provider = try MLDictionaryFeatureProvider(dictionary: [
                    "mel": MLFeatureValue(multiArray: melInput),
                ])
                return try activeModel.prediction(from: provider)
            }

            guard let curvesArray = output.featureValue(for: "frame_curves")?.multiArrayValue else {
                return
            }
            let curves = extractLastCausalFrame(from: curvesArray, expectedFrames: frames)
            let genres = output.featureValue(for: "genre_weights")?.multiArrayValue.map(extractGenreWeights)
                ?? (0.25, 0.25, 0.25, 0.25)

            let guidance = MusicHapticsNeuralGuidance(
                kickAccent: curves.0,
                snareCrisp: curves.1,
                groovePulse: curves.2,
                harmonicSwell: curves.3,
                rhythmicPopWeight: genres.0,
                rockHipHopWeight: genres.1,
                classicalAcousticWeight: genres.2,
                balladAmbientWeight: genres.3,
                confidence: 0.90
            )

            stateLock.lock()
            latestGuidance = guidance
            latestGuidanceHostSeconds = hostSeconds
            if !completedFirstPrediction {
                completedFirstPrediction = true
                stateLock.unlock()
                WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
                    keys: Self.guardKeys,
                    processToken: Self.processToken
                )
            } else {
                stateLock.unlock()
            }
        } catch {
            if !firstDone, unitsChoice != .cpuOnly {
                let sys = ProcessInfo.processInfo.operatingSystemVersionString
                WordLyricsCoreMLGuardPolicy.clearPending(
                    keys: Self.guardKeys,
                    processToken: Self.processToken,
                    stickToCPUOnlyForSystem: sys
                )
                stateLock.lock()
                model = nil
                stateLock.unlock()
                ensureLoadedOnQueue(forceCPUOnly: true)
            } else {
                WordLyricsCoreMLGuardPolicy.clearPending(keys: Self.guardKeys, processToken: Self.processToken)
            }
        }
    }

    private func extractLastCausalFrame(from array: MLMultiArray, expectedFrames: Int) -> (Float, Float, Float, Float) {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard dims.count == 3, dims[1] >= 1, dims[2] >= 4 else { return (0, 0, 0, 0) }
        let frameIdx = min(dims[1] - 1, expectedFrames - 1)
        let baseOffset = frameIdx * strides[1]
        let chStride = strides[2]
        return (
            readValue(array, offset: baseOffset),
            readValue(array, offset: baseOffset + chStride),
            readValue(array, offset: baseOffset + 2 * chStride),
            readValue(array, offset: baseOffset + 3 * chStride)
        )
    }

    private func extractGenreWeights(from array: MLMultiArray) -> (Float, Float, Float, Float) {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let chStride = dims.count >= 2 ? strides[1] : strides[0]
        let count = dims.last ?? 0
        guard count >= 4 else { return (0.25, 0.25, 0.25, 0.25) }
        return (
            readValue(array, offset: 0),
            readValue(array, offset: chStride),
            readValue(array, offset: 2 * chStride),
            readValue(array, offset: 3 * chStride)
        )
    }

    private func readValue(_ array: MLMultiArray, offset: Int) -> Float {
        switch array.dataType {
        case .float32:
            return array.dataPointer.assumingMemoryBound(to: Float.self)[offset]
        case .float16:
            return WordLyricsCoreMLGuardPolicy.decodeFloat16(
                array.dataPointer.assumingMemoryBound(to: UInt16.self)[offset]
            )
        default:
            return array[offset].floatValue
        }
    }
}
#else
/// Non-iOS stub so shared Apple targets compile without Core ML haptics overhead.
final class MusicHapticsNeuralPredictor: @unchecked Sendable {
    static let isAvailable: Bool = false
    func prepareIfAvailable() {}
    func reset() {}
    func unload() {}
    func currentGuidance(atHostSeconds _: TimeInterval) -> MusicHapticsNeuralGuidance? { nil }
}
#endif
