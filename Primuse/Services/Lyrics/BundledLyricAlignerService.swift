@preconcurrency import AVFoundation
import CoreML
import Foundation
import PrimuseKit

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
    nonisolated static let modelVersion = "neural-20261204.13"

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
            var frameProbsScratch = [Float](repeating: 0, count: NeuralLyricAlignerFrontend.framesPerWindow * 3)
            var accumulator = NeuralLyricAlignerFrontend.OverlapAccumulator(totalFrames: totalFrames)

            for (index, slice) in windows.enumerated() {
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
                do {
                    let activeModel = model
                    try autoreleasepool {
                        let provider = try MLDictionaryFeatureProvider(dictionary: [
                            "mel": MLFeatureValue(multiArray: melInput),
                        ])
                        let output = try activeModel.prediction(from: provider)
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
                    if !completedFirstPrediction {
                        completedFirstPrediction = true
                        WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
                            keys: Self.guardKeys,
                            processToken: Self.processToken
                        )
                    }
                } catch {
                    if !completedFirstPrediction, loadedUnitsChoice != .cpuOnly {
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
                            let output = try cpuModel.prediction(from: provider)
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
                destination[dst] = WordLyricsCoreMLGuardPolicy.decodeFloat16(base[row])
                destination[dst + 1] = WordLyricsCoreMLGuardPolicy.decodeFloat16(base[row + classStride])
                destination[dst + 2] = WordLyricsCoreMLGuardPolicy.decodeFloat16(base[row + 2 * classStride])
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

    private func scheduleRefresh() {
        guard debounceTask == nil else { return }
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            self?.debounceTask = nil
            WordLyricsAlignmentService.shared.handleBufferedAudioProgress()
        }
    }
}

#if !os(tvOS)
enum StreamingLyricsAudioSnapshot {
    static let minimumPrefixBytes: Int64 = 262_144
    static let maximumSnapshotBytes: Int64 = 32 * 1024 * 1024
    private static let copyChunkBytes: Int = 262_144

    /// Snapshots contiguous leading bytes (`0 ..< prefixEnd`) already fetched by `CloudPlaybackSource`
    /// into an isolated temporary file for `WordLyricsAudioLoader`, never triggering network I/O.
    static func makeAudioFile(for song: Song) async -> KaraokeAudioFile? {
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
                return KaraokeAudioFile(url: cappedURL, removeAfterDecoding: true)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                try? FileManager.default.removeItem(at: cappedURL)
                return nil
            }
        }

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
