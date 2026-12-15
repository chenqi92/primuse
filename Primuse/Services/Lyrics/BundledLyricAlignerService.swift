@preconcurrency import AVFoundation
import CoreML
import Foundation
import os
import PrimuseKit
#if canImport(BackgroundAssets)
import BackgroundAssets
import System
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Apple-Hosted Background Assets Model

enum LyricsAlignmentModel {
    static let assetPackID = "LyricsAlignmentModel"
    static let manifestFile = "alignment-model.json"
    static let requiredModelFiles = ["coremldata.bin", "model.mil"]
    /// Approximate download size of INT8-quantized omniASR-CTC-300M (~320 MB).
    static let approximateDownloadBytes: Int64 = 320_000_000

    static var formattedDownloadSize: String {
        ByteCountFormatter.string(fromByteCount: approximateDownloadBytes, countStyle: .file)
    }

    #if DEBUG
    static var debugOverrideDirectory: URL? {
        ProcessInfo.processInfo.environment["PRIMUSE_LYRICS_ALIGNMENT_MODEL"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    #endif

    static var isSystemSupported: Bool {
        #if DEBUG
        if debugOverrideDirectory != nil { return true }
        #endif
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *) {
            return BackgroundAssetsPrerequisites.isSatisfied
        }
        return false
    }

    struct Located: Sendable, Equatable {
        let manifest: WordLyricsAlignmentManifest
        let modelURL: URL
        let vocabularyURL: URL
    }

    /// Returns the locally installed, verified model pack, or nil when missing/incomplete.
    nonisolated static func locate() -> Located? {
        guard let manifestURL = fileURL(manifestFile),
              let data = try? Data(contentsOf: manifestURL),
              let manifest = WordLyricsAlignmentManifest.decode(data),
              let vocabURL = fileURL(manifest.vocabulary),
              FileManager.default.fileExists(atPath: vocabURL.path),
              let modelURL = fileURL(manifest.model) else {
            return nil
        }
        let fm = FileManager.default
        let missing = requiredModelFiles.filter {
            !fm.fileExists(atPath: modelURL.appendingPathComponent($0).path)
        }
        guard missing.isEmpty else {
            plog("⚠️ WordAlign: model incomplete missing=\(missing)")
            return nil
        }
        return Located(manifest: manifest, modelURL: modelURL, vocabularyURL: vocabURL)
    }

    private nonisolated static func fileURL(_ path: String) -> URL? {
        #if DEBUG
        if let dir = debugOverrideDirectory {
            return dir.appendingPathComponent(path)
        }
        #endif
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *),
           let manager = BackgroundAssetsPrerequisites.manager,
           manager.assetPackIsAvailableLocally(withID: assetPackID) {
            return try? manager.url(for: FilePath(path))
        }
        #endif
        return nil
    }

    static func download(progress: @escaping @Sendable (Double) -> Void) async throws -> Located {
        if let located = locate() { return located }
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            try await AppleHostedAssetPackResolver.ensureLocalAvailability(ofAssetPackWithID: assetPackID, manager: manager, progress: progress)
            if let located = locate() { return located }
        }
        #endif
        throw WordLyricsAlignmentError.modelUnavailable
    }

    static func remove() async {
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            try? await manager.remove(assetPackWithID: assetPackID)
        }
        #endif
    }
}

enum WordLyricsAlignmentModelLoadGuard {
    static let keys = WordLyricsCoreMLGuardKeys(
        pendingKey: "wordAlignModelLoadPending",
        cpuOnlySystemKey: "wordAlignModelCPUOnlySystem"
    )
    static let processToken = UUID().uuidString

    static func mapUnits(_ choice: WordLyricsComputeUnitChoice) -> MLComputeUnits {
        switch choice {
        case .cpuOnly: .cpuOnly
        case .cpuAndNeuralEngine: .cpuAndNeuralEngine
        }
    }
}

enum WordLyricsAlignmentError: Error {
    case modelUnavailable
    case invalidVocabulary
    case unexpectedOutput
    case unreadableAudio
    case tooLong
}

// MARK: - Foreground & Thermal Runtime Gate

/// Thread-safe foreground and thermal gate shared by `WordLyricsAlignmentService`,
/// `WordLyricsAlignmentPredictor`, `BundledLyricAlignerService`, and `StreamingLyricsAudioSnapshot`.
///
/// On iOS, running Core ML / Metal command buffers after `willResignActive` triggers a fatal
/// `SIGABRT` (`IOGPUMetalCommandBuffer` background GPU submission denial), and repeated streaming
/// prefix snapshots in the background cause watchdog CPU/disk-write kills.
final class WordLyricsAlignmentRuntimeGate: Sendable {
    static let shared = WordLyricsAlignmentRuntimeGate()

    private struct State: Sendable {
        var isObserving = false
        var isForegroundActive = true
        var isThermalConstrained = false
        var testingForegroundOverride: Bool?
        var testingThermalOverride: Bool?
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let isRunningUnderXCTest: Bool

    private init() {
        let env = ProcessInfo.processInfo.environment
        let isTest = env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
        self.isRunningUnderXCTest = isTest
        let thermal = ProcessInfo.processInfo.thermalState
        var initial = State()
        initial.isThermalConstrained = (thermal == .serious || thermal == .critical)
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    @MainActor
    func ensureObservingLifecycle() {
        let shouldInstall = lock.withLock { state -> Bool in
            guard !state.isObserving else { return false }
            state.isObserving = true
            let thermal = ProcessInfo.processInfo.thermalState
            state.isThermalConstrained = (thermal == .serious || thermal == .critical)
            #if canImport(UIKit) && !os(tvOS)
            if !isRunningUnderXCTest {
                state.isForegroundActive = (UIApplication.shared.applicationState == .active)
            }
            #endif
            return true
        }
        guard shouldInstall else { return }

        let center = NotificationCenter.default
        center.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let thermal = ProcessInfo.processInfo.thermalState
            let constrained = (thermal == .serious || thermal == .critical)
            self?.lock.withLock { $0.isThermalConstrained = constrained }
        }

        #if canImport(UIKit) && !os(tvOS)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.lock.withLock { $0.isForegroundActive = false }
                MainActor.assumeIsolated {
                    StreamingLyricsProgressRelay.shared.cancelPendingRefresh()
                    WordLyricsAlignmentService.shared.handleAppDidLeaveActiveForeground()
                }
            }
        }
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.lock.withLock { $0.isForegroundActive = true }
            MainActor.assumeIsolated {
                WordLyricsAlignmentService.shared.handleAppDidBecomeActiveForeground()
            }
        }
        #endif
    }

    var isForegroundPermitted: Bool {
        lock.withLock { state in
            if let override = state.testingForegroundOverride {
                return override
            }
            #if canImport(UIKit) && !os(tvOS)
            return state.isForegroundActive
            #else
            return true
            #endif
        }
    }

    var shouldPauseHeavyInference: Bool {
        lock.withLock { state in
            let foreground: Bool
            if let override = state.testingForegroundOverride {
                foreground = override
            } else {
                #if canImport(UIKit) && !os(tvOS)
                foreground = state.isForegroundActive
                #else
                foreground = true
                #endif
            }
            let thermal = state.testingThermalOverride ?? state.isThermalConstrained
            return !foreground || thermal
        }
    }

    func checkCanSubmitCoreMLPrediction() throws {
        guard isForegroundPermitted else {
            throw CancellationError()
        }
    }

    /// Guards a single synchronous `MLModel.prediction` call against iOS background GPU termination:
    /// aborts before submission if the app has resigned active, and wraps the in-flight call in a
    /// short background task assertion on iOS so an already-submitted command buffer can drain safely.
    func performCoreMLPrediction<T>(_ body: () throws -> T) throws -> T {
        try checkCanSubmitCoreMLPrediction()
        #if canImport(UIKit) && !os(tvOS)
        var taskID: UIBackgroundTaskIdentifier = .invalid
        if !isRunningUnderXCTest {
            taskID = UIApplication.shared.beginBackgroundTask(withName: "PrimuseLyricCoreML") {}
        }
        defer {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }
        #endif
        return try body()
    }

    func setTestingForegroundOverride(_ value: Bool?) {
        lock.withLock { $0.testingForegroundOverride = value }
    }

    func setTestingThermalOverride(_ value: Bool?) {
        lock.withLock { $0.testingThermalOverride = value }
    }
}

extension Notification.Name {
    static let cloudPlaybackBufferedAudioDidAdvance = Notification.Name("primuse.audio.cloudPlaybackBufferedAudioDidAdvance")
}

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
    nonisolated static let modelVersion = "neural-20261213.18"

    private static let idleUnloadSeconds: UInt64 = 120
    private static let guardKeys = WordLyricsCoreMLGuardKeys(
        pendingKey: "bundledLyricAlignerLoadPending",
        cpuOnlySystemKey: "bundledLyricAlignerCPUOnlySystem"
    )
    private static let processToken = UUID().uuidString

    private var loadedModel: MLModel?
    private var loadedUnitsChoice: WordLyricsComputeUnitChoice = .cpuOnly
    private var completedFirstPrediction = false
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
        if loadedModel != nil, !completedFirstPrediction {
            WordLyricsCoreMLGuardPolicy.clearPending(keys: Self.guardKeys, processToken: Self.processToken)
        }
        loadedModel = nil
        completedFirstPrediction = false
    }

    /// Extracts a neural `VocalAcousticProfile` plus optional multi-task `TrackPredictions`,
    /// transparently falling back to pure DSP if the bundled model is unavailable or fails.
    func analyzeTrack(
        samples: [Float],
        sampleRate: Double
    ) async -> (profile: VocalAcousticProfile, predictions: NeuralLyricAlignerFrontend.TrackPredictions?, usedNeuralModel: Bool) {
        if let predictions = await predictTrack(samples: samples, sampleRate: sampleRate) {
            return (NeuralLyricAlignerFrontend.makeVocalProfile(from: predictions), predictions, true)
        }
        let fallback = VocalAcousticProfile.analyze(samples: samples, sampleRate: sampleRate)
        return (fallback, nil, false)
    }

    /// Extracts a neural `VocalAcousticProfile`, transparently falling back to pure DSP
    /// if the bundled model is unavailable, unsupported, or fails to run.
    func analyzeVocalProfile(
        samples: [Float],
        sampleRate: Double
    ) async -> (profile: VocalAcousticProfile, usedNeuralModel: Bool) {
        let out = await analyzeTrack(samples: samples, sampleRate: sampleRate)
        return (out.profile, out.usedNeuralModel)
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
              WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted,
              !Task.isCancelled else {
            return nil
        }

        let (totalFrames, windows) = NeuralLyricAlignerFrontend.planWindows(sampleCount: samples.count)
        guard totalFrames > 0, !windows.isEmpty else { return nil }

        do {
            var model = try ensureLoaded(bundle: bundle)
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
            var frameProbsScratch = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * 4)
            var phonemeScratch = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * LyricAcousticStructureInference.phonemeClassCount)
            var voiceScratch = [Float](repeating: 0, count: (NeuralLyricAlignerFrontend.framesPerWindow / 4) * LyricAcousticStructureInference.voiceFeatureDim)
            var accumulator = NeuralLyricAlignerFrontend.OverlapAccumulator(totalFrames: totalFrames)

            for (index, slice) in windows.enumerated() {
                try WordLyricsAlignmentRuntimeGate.shared.checkCanSubmitCoreMLPrediction()
                if index.isMultiple(of: 4) {
                    try Task.checkCancellation()
                }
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
                var decodedClassCount = 3
                var hasPhonemeOut = false
                var hasVoiceOut = false
                do {
                    let activeModel = model
                    try autoreleasepool {
                        let provider = try MLDictionaryFeatureProvider(dictionary: [
                            "mel": MLFeatureValue(multiArray: melInput),
                        ])
                        let output = try WordLyricsAlignmentRuntimeGate.shared.performCoreMLPrediction {
                            try activeModel.prediction(from: provider)
                        }
                        decodedClassCount = try Self.decodeWindowOutputs(
                            output: output,
                            validFrames: slice.validFrames,
                            frameProbs: &frameProbsScratch,
                            phonemeProbs: &phonemeScratch,
                            hasPhonemes: &hasPhonemeOut,
                            voiceFeatures: &voiceScratch,
                            hasVoice: &hasVoiceOut
                        )
                    }
                    if !completedFirstPrediction {
                        completedFirstPrediction = true
                        WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
                            keys: Self.guardKeys,
                            processToken: Self.processToken
                        )
                    }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if !completedFirstPrediction, loadedUnitsChoice != .cpuOnly,
                           WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted {
                            let sys = ProcessInfo.processInfo.operatingSystemVersionString
                            WordLyricsCoreMLGuardPolicy.clearPending(
                                keys: Self.guardKeys,
                                processToken: Self.processToken,
                                stickToCPUOnlyForSystem: sys
                            )
                            loadedModel = nil
                            let cpuModel = try ensureLoaded(bundle: bundle, forceCPUOnly: true)
                            model = cpuModel
                            try autoreleasepool {
                                let provider = try MLDictionaryFeatureProvider(dictionary: [
                                    "mel": MLFeatureValue(multiArray: melInput),
                                ])
                                let output = try WordLyricsAlignmentRuntimeGate.shared.performCoreMLPrediction {
                                    try cpuModel.prediction(from: provider)
                                }
                                decodedClassCount = try Self.decodeWindowOutputs(
                                    output: output,
                                    validFrames: slice.validFrames,
                                    frameProbs: &frameProbsScratch,
                                    phonemeProbs: &phonemeScratch,
                                    hasPhonemes: &hasPhonemeOut,
                                    voiceFeatures: &voiceScratch,
                                    hasVoice: &hasVoiceOut
                                )
                            }
                            completedFirstPrediction = true
                            WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
                                keys: Self.guardKeys,
                                processToken: Self.processToken
                            )
                        } else {
                            WordLyricsCoreMLGuardPolicy.clearPending(keys: Self.guardKeys, processToken: Self.processToken)
                            throw error
                        }
                    }
                Self.applyDigitalSilence(
                    samples: samples, start: slice.startSample, frames: slice.validFrames,
                    probabilities: &frameProbsScratch, classes: decodedClassCount
                )
                accumulator.addWindow(
                    slice: slice,
                    frameProbs: frameProbsScratch,
                    classCount: decodedClassCount,
                    phonemeProbs8: hasPhonemeOut ? phonemeScratch : nil,
                    voiceFeatures18: hasVoiceOut ? voiceScratch : nil
                )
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

    // A normalized silent spectrogram can still elicit confident vocal predictions.
    // Inspect the centered FFT span and keep even the quietest nonzero signal intact.
    static func applyDigitalSilence(
        samples: [Float], start: Int, frames: Int, probabilities: inout [Float], classes: Int
    ) {
        let half = NeuralLyricAlignerFrontend.nFFT / 2
        var cursor = 0
        for frame in 0..<frames {
            let center = start + frame * NeuralLyricAlignerFrontend.hopLength
            let end = min(samples.count, center + half)
            cursor = max(cursor, center - half)
            while cursor < end && samples[cursor] == 0 { cursor += 1 }
            guard cursor >= end else { continue }
            let offset = frame * classes
            probabilities[offset] = 1
            for column in 1..<classes { probabilities[offset + column] = 0 }
        }
    }

    // MARK: - Private Loading & Output Decode

    private enum BundledModelError: Error {
        case missingResource
        case unexpectedOutput
    }

    private func ensureLoaded(bundle: Bundle, forceCPUOnly: Bool = false) throws -> MLModel {
        if let loadedModel, (!forceCPUOnly || loadedUnitsChoice == .cpuOnly) {
            return loadedModel
        }
        guard let resourceURL = Self.locateBundledModelURL(in: bundle) else {
            throw BundledModelError.missingResource
        }
        let guardOutcome = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: Self.guardKeys,
            preferred: forceCPUOnly ? "cpuOnly" : nil,
            processToken: Self.processToken
        )
        if guardOutcome.downgradedFromPreviousAbort {
            plog("⚠️ WordAlign: previous bundled model load/prediction aborted; falling back to cpuOnly")
        }
        let choice = guardOutcome.choice
        let computeUnits: MLComputeUnits = (choice == .cpuOnly) ? .cpuOnly : .cpuAndNeuralEngine

        do {
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            let compiledURL = resourceURL.pathExtension == "mlmodelc"
                ? resourceURL
                : try MLModel.compileModel(at: resourceURL)
            let started = Date()
            let model = try MLModel(contentsOf: compiledURL, configuration: config)
            plog("🎵 WordAlign: loaded bundled neural aligner v=\(Self.modelVersion) units=\(computeUnits.rawValue) in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            loadedModel = model
            loadedUnitsChoice = choice
            completedFirstPrediction = false
            return model
        } catch {
            if choice != .cpuOnly, !forceCPUOnly {
                let sys = ProcessInfo.processInfo.operatingSystemVersionString
                WordLyricsCoreMLGuardPolicy.clearPending(
                    keys: Self.guardKeys,
                    processToken: Self.processToken,
                    stickToCPUOnlyForSystem: sys
                )
                return try ensureLoaded(bundle: bundle, forceCPUOnly: true)
            }
            WordLyricsCoreMLGuardPolicy.clearPending(keys: Self.guardKeys, processToken: Self.processToken)
            throw error
        }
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

    private static func decodeWindowOutputs(
        output: MLFeatureProvider,
        validFrames: Int,
        frameProbs: inout [Float],
        phonemeProbs: inout [Float],
        hasPhonemes: inout Bool,
        voiceFeatures: inout [Float],
        hasVoice: inout Bool
    ) throws -> Int {
        guard let probsArray = output.featureValue(for: "frame_probs")?.multiArrayValue
            ?? output.featureNames.compactMap({ output.featureValue(for: $0)?.multiArrayValue }).first else {
            throw BundledModelError.unexpectedOutput
        }
        let clsCount = try copy2D(from: probsArray, validRows: validFrames, maxCols: 4, minCols: 3, into: &frameProbs)
        if let phArray = output.featureValue(for: "phoneme_probs")?.multiArrayValue,
           (try? copy2D(
               from: phArray,
               validRows: validFrames,
               maxCols: LyricAcousticStructureInference.phonemeClassCount,
               minCols: LyricAcousticStructureInference.phonemeClassCount,
               into: &phonemeProbs
           )) != nil {
            hasPhonemes = true
        } else {
            hasPhonemes = false
        }
        let validVf = (validFrames + 3) / 4
        if let vfArray = output.featureValue(for: "voice_features")?.multiArrayValue,
           validVf > 0,
           (try? copy2D(
               from: vfArray,
               validRows: validVf,
               maxCols: LyricAcousticStructureInference.voiceFeatureDim,
               minCols: LyricAcousticStructureInference.voiceFeatureDim,
               into: &voiceFeatures
           )) != nil {
            hasVoice = true
        } else {
            hasVoice = false
        }
        return clsCount
    }

    private static func copy2D(
        from array: MLMultiArray,
        validRows: Int,
        maxCols: Int,
        minCols: Int,
        into destination: inout [Float]
    ) throws -> Int {
        let dims = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let rowCount: Int
        let colCount: Int
        let rowStride: Int
        let colStride: Int
        if dims.count == 3 {
            rowCount = dims[1]; colCount = dims[2]; rowStride = strides[1]; colStride = strides[2]
        } else if dims.count == 2 {
            rowCount = dims[0]; colCount = dims[1]; rowStride = strides[0]; colStride = strides[1]
        } else {
            throw BundledModelError.unexpectedOutput
        }
        guard colCount >= minCols, rowCount >= validRows else { throw BundledModelError.unexpectedOutput }
        let cols = min(colCount, maxCols)

        switch array.dataType {
        case .float32:
            let base = array.dataPointer.assumingMemoryBound(to: Float.self)
            for r in 0..<validRows {
                let row = r * rowStride
                let dst = r * cols
                for c in 0..<cols { destination[dst + c] = base[row + c * colStride] }
            }
        case .float16:
            let base = array.dataPointer.assumingMemoryBound(to: UInt16.self)
            for r in 0..<validRows {
                let row = r * rowStride
                let dst = r * cols
                for c in 0..<cols { destination[dst + c] = WordLyricsCoreMLGuardPolicy.decodeFloat16(base[row + c * colStride]) }
            }
        default:
            for r in 0..<validRows {
                let dst = r * cols
                for c in 0..<cols {
                    let idx = dims.count == 3 ? [0, r, c] : [r, c]
                    destination[dst + c] = array[idx.map(NSNumber.init)].floatValue
                }
            }
        }
        return cols
    }
}

// MARK: - Streaming Prefix Snapshot & Progress Relay

enum StreamingLyricsPrefixNaming {
    static let prefixMarker = "primuse-align-prefix-"
    static let cappedPrefixMarker = "primuse-align-prefix-cap"

    static func parse(url: URL) -> (isTruncatedPrefix: Bool, maxDurationCap: TimeInterval?) {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix(prefixMarker) || name.hasPrefix(cappedPrefixMarker) else {
            return (false, nil)
        }
        if name.hasPrefix(cappedPrefixMarker) {
            let suffix = name.dropFirst(cappedPrefixMarker.count)
            if let dash = suffix.firstIndex(of: "-"),
               let millis = Int(suffix[..<dash]), millis > 0 {
                return (true, Double(millis) / 1_000.0)
            }
        }
        return (true, nil)
    }
}

@MainActor
final class StreamingLyricsProgressRelay {
    static let shared = StreamingLyricsProgressRelay()

    private var isObserving = false
    private var debounceTask: Task<Void, Never>?

    private init() {}

    func ensureObserving() {
        guard !isObserving else { return }
        isObserving = true
        NotificationCenter.default.addObserver(
            forName: .cloudPlaybackBufferedAudioDidAdvance,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh()
            }
        }
    }

    func cancelPendingRefresh() {
        debounceTask?.cancel()
        debounceTask = nil
    }

    private func scheduleRefresh() {
        guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { return }
        guard debounceTask == nil else { return }
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2_500))
            guard !Task.isCancelled else { return }
            self?.debounceTask = nil
            guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { return }
            WordLyricsAlignmentService.shared.handleBufferedAudioProgress()
        }
    }
}

enum StreamingLyricsPrefixThrottlePolicy {
    static let minimumRealignIntervalSeconds: TimeInterval = 12.0
    static let minimumAdditionalBytes: Int64 = 4 * 1024 * 1024

    struct SnapshotRecord: Sendable, Equatable {
        let copiedBytes: Int64
        let uptime: TimeInterval
        let isWholeFile: Bool
    }

    static func shouldMaterializeSnapshot(
        isWholeFile: Bool,
        copyBytes: Int64,
        maxBytes: Int64,
        nowUptime: TimeInterval,
        previous: SnapshotRecord?
    ) -> Bool {
        if isWholeFile {
            if let previous, previous.isWholeFile, previous.copiedBytes >= copyBytes {
                return false
            }
            return true
        }
        guard let previous else { return true }
        if previous.isWholeFile { return false }
        guard (nowUptime - previous.uptime) >= minimumRealignIntervalSeconds else {
            return false
        }
        if copyBytes >= previous.copiedBytes + minimumAdditionalBytes {
            return true
        }
        if copyBytes >= maxBytes && previous.copiedBytes < maxBytes {
            return true
        }
        return false
    }
}

#if !os(tvOS)
enum StreamingLyricsAudioSnapshot {
    static let minimumPrefixBytes: Int64 = 262_144
    static let maximumSnapshotBytes: Int64 = 32 * 1024 * 1024
    private static let copyChunkBytes: Int = 262_144
    private static let maxTrackedSongs = 32

    private struct TrackerState: Sendable {
        var records: [String: StreamingLyricsPrefixThrottlePolicy.SnapshotRecord] = [:]
        var order: [String] = []
    }

    private static let tracker = OSAllocatedUnfairLock(initialState: TrackerState())

    static func resetThrottleStateForTesting() {
        tracker.withLock {
            $0.records.removeAll()
            $0.order.removeAll()
        }
    }

    private static func recordSnapshot(
        songKey: String,
        record: StreamingLyricsPrefixThrottlePolicy.SnapshotRecord
    ) {
        tracker.withLock { state in
            state.records[songKey] = record
            state.order.removeAll { $0 == songKey }
            state.order.append(songKey)
            if state.order.count > maxTrackedSongs {
                let evicted = state.order.removeFirst()
                state.records[evicted] = nil
            }
        }
    }

    /// Snapshots contiguous leading bytes (`0 ..< prefixEnd`) already fetched by `CloudPlaybackSource`
    /// into an isolated temporary file for `WordLyricsAudioLoader`, never triggering network I/O.
    static func makeAudioFile(for song: Song) async -> KaraokeAudioFile? {
        guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { return nil }
        if song.isCueTrack, (song.cueStartTime ?? 0) > 0.05 { return nil }
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let targetURL = SourceManager.audioCacheTargetURL(for: song)
        let partialPaths = [
            targetURL.path + ".partial",
            tempDir.appendingPathComponent("primuse-stream-\(song.id)").path + ".partial",
            tempDir.appendingPathComponent("primuse-http-\(song.id)").path + ".partial",
        ]
        guard let snapshot = await CloudPlaybackSource.cachedAudioRanges(
            partialPaths: partialPaths,
            sourceID: song.sourceID,
            fileSize: song.fileSize
        ) else {
            return nil
        }
        defer { try? snapshot.handle.close() }

        guard let first = snapshot.ranges.first,
              first.lowerBound == 0,
              first.upperBound >= minimumPrefixBytes else {
            return nil
        }

        let rawExt = targetURL.pathExtension
        let ext = rawExt.isEmpty ? "mp3" : rawExt
        let totalLen = max(song.fileSize, snapshot.totalLength)
        let isWholeFile = totalLen > 0 && first.upperBound >= totalLen
        let copyBytes = isWholeFile ? first.upperBound : min(first.upperBound, maximumSnapshotBytes)
        let songKey = await MainActor.run { WordLyricsAlignmentService.songCacheKey(for: song) }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let previousRecord = tracker.withLock { $0.records[songKey] }
        guard StreamingLyricsPrefixThrottlePolicy.shouldMaterializeSnapshot(
            isWholeFile: isWholeFile,
            copyBytes: copyBytes,
            maxBytes: maximumSnapshotBytes,
            nowUptime: nowUptime,
            previous: previousRecord
        ) else {
            return nil
        }

        let baseName = isWholeFile
            ? "primuse-align-full-\(UUID().uuidString).\(ext)"
            : "\(StreamingLyricsPrefixNaming.prefixMarker)\(UUID().uuidString).\(ext)"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(baseName)
        guard copyRange(from: snapshot.handle, offset: 0, length: copyBytes, to: tempURL, create: true) else {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }

        // ISO BMFF (`.m4a`/`.mp4`) files with a trailing `moov` atom need the already-cached tail range
        // placed at its original file offset plus a conservative duration cap before the sparse hole.
        if !isWholeFile,
           ["m4a", "mp4", "m4b"].contains(ext.lowercased()),
           (try? AVAudioFile(forReading: tempURL)) == nil {
            guard snapshot.ranges.count >= 2,
                  let tail = snapshot.ranges.last,
                  totalLen > copyBytes,
                  tail.upperBound == totalLen,
                  tail.lowerBound >= copyBytes,
                  (tail.upperBound - tail.lowerBound) <= 4 * 1024 * 1024,
                  song.duration > 2.0 else {
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }
            let ratio = Double(copyBytes) / Double(totalLen)
            let capMillis = max(1_500, Int((song.duration * ratio * 0.90 * 1_000.0).rounded()))
            let cappedName = "\(StreamingLyricsPrefixNaming.cappedPrefixMarker)\(capMillis)-\(UUID().uuidString).\(ext)"
            let cappedURL = FileManager.default.temporaryDirectory.appendingPathComponent(cappedName)
            do {
                try FileManager.default.moveItem(at: tempURL, to: cappedURL)
                let writer = try FileHandle(forWritingTo: cappedURL)
                defer { try? writer.close() }
                try writer.truncate(atOffset: UInt64(totalLen))
                guard appendRange(
                    from: snapshot.handle,
                    sourceOffset: tail.lowerBound,
                    length: tail.upperBound - tail.lowerBound,
                    into: writer,
                    destOffset: tail.lowerBound
                ) else {
                    try? FileManager.default.removeItem(at: cappedURL)
                    return nil
                }
                recordSnapshot(
                    songKey: songKey,
                    record: .init(copiedBytes: copyBytes, uptime: nowUptime, isWholeFile: isWholeFile)
                )
                return KaraokeAudioFile(url: cappedURL, removeAfterDecoding: true)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                try? FileManager.default.removeItem(at: cappedURL)
                return nil
            }
        }

        recordSnapshot(
            songKey: songKey,
            record: .init(copiedBytes: copyBytes, uptime: nowUptime, isWholeFile: isWholeFile)
        )
        return KaraokeAudioFile(url: tempURL, removeAfterDecoding: true)
    }

    private static func copyRange(
        from source: FileHandle,
        offset: Int64,
        length: Int64,
        to destinationURL: URL,
        create: Bool
    ) -> Bool {
        if create {
            FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        }
        guard let writer = try? FileHandle(forWritingTo: destinationURL) else { return false }
        defer { try? writer.close() }
        return appendRange(from: source, sourceOffset: offset, length: length, into: writer, destOffset: 0)
    }

    private static func appendRange(
        from source: FileHandle,
        sourceOffset: Int64,
        length: Int64,
        into writer: FileHandle,
        destOffset: Int64
    ) -> Bool {
        do {
            try source.seek(toOffset: UInt64(sourceOffset))
            try writer.seek(toOffset: UInt64(destOffset))
            var remaining = length
            while remaining > 0 {
                let ask = Int(min(Int64(copyChunkBytes), remaining))
                guard let chunk = try source.read(upToCount: ask), !chunk.isEmpty else { return false }
                try writer.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
            }
            return true
        } catch {
            return false
        }
    }
}
#endif
