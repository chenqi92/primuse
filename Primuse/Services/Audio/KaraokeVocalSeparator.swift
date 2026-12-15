import CoreML
import AVFoundation
import Foundation
import PrimuseKit

/// Runs the Hybrid Transformer Demucs vocal model over a whole song.
///
/// The Core ML model covers only the network; the spectrogram, its inverse
/// and the segment stitching are `KaraokeDemucsFrontEnd`, which mirrors the
/// reference implementation. The model must not run on the Neural Engine:
/// it computes in half precision internally and the frequency branch
/// overflows there, producing garbage. The GPU is the fast path; the CPU
/// gives a usable stem too, only more slowly.
actor KaraokeVocalSeparator {
    enum SeparationError: Error {
        case unexpectedOutput
    }

    struct Stem: Sendable {
        var left: [Float]
        var right: [Float]
    }

    private struct Prediction {
        var stem: Stem
        var timing: PredictionTiming
    }

    private struct PredictionTiming {
        var forwardSeconds: TimeInterval
        var modelSeconds: TimeInterval
        var inverseSeconds: TimeInterval

        var summary: String {
            "stft=\(String(format: "%.3f", forwardSeconds))s model=\(String(format: "%.3f", modelSeconds))s istft=\(String(format: "%.3f", inverseSeconds))s"
        }
    }

    private enum Backend {
        case demucs(MLModel)
        case harmonyMask(KaraokeHarmonyMaskSeparator)
    }

    private let backend: Backend
    private let layout = KaraokeDemucsLayout.standard
    private let spectrogram = KaraokeDemucsSpectrogram()

    /// `modelURL` may point at a compiled `.mlmodelc` or a source
    /// `.mlpackage`, which is compiled first. Automatically dispatches
    /// `PrimuseKaraokeHarmony` (`HarmonyConformerUNet`) vs `HTDemucsVocals`.
    init(modelURL: URL, computeUnits: MLComputeUnits = .cpuAndGPU) throws {
        let compiledURL = modelURL.pathExtension == "mlmodelc"
            ? modelURL
            : try MLModel.compileModel(at: modelURL)
        let baseName = modelURL.deletingPathExtension().lastPathComponent
        if baseName == "PrimuseKaraokeHarmony" {
            backend = .harmonyMask(try KaraokeHarmonyMaskSeparator(modelURL: compiledURL, computeUnits: computeUnits))
        } else {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = computeUnits
            let loaded = try MLModel(contentsOf: compiledURL, configuration: configuration)
            if loaded.modelDescription.outputDescriptionsByName["mask"] != nil {
                backend = .harmonyMask(try KaraokeHarmonyMaskSeparator(modelURL: compiledURL, computeUnits: computeUnits))
            } else {
                backend = .demucs(loaded)
            }
        }
    }

    /// The vocal stem of a 44.1 kHz stereo song. `progress` receives the
    /// finished share, 0...1, after each segment; `hold` is awaited before
    /// each one, and returns only when the model may run (the device has
    /// cooled down, the app is in the foreground).
    func separateVocals(
        left: [Float],
        right: [Float],
        songID: String? = nil,
        progress: @Sendable (Double) -> Void = { _ in },
        hold: @Sendable () async throws -> Void = {}
    ) async throws -> Stem {
        precondition(left.count == right.count)
        let plan = KaraokeSeparationPlan(totalLength: left.count, layout: layout)
        var accumulator = KaraokeSeparationAccumulator(plan: plan)
        let startedAt = Date()
        let logID = songID.map { String($0.prefix(8)) } ?? "unknown"
        var workSeconds: TimeInterval = 0
        var waitSeconds: TimeInterval = 0
        for (index, segment) in plan.segments.enumerated() {
            try Task.checkCancellation()
            let waitStartedAt = Date()
            try await hold()
            waitSeconds += Date().timeIntervalSince(waitStartedAt)
            let segmentStartedAt = Date()
            let windowLeft = plan.window(segment, of: left)
            let windowRight = plan.window(segment, of: right)
            let output = try predict(left: windowLeft, right: windowRight)
            accumulator.add(segment, left: output.stem.left, right: output.stem.right)
            let segmentSeconds = Date().timeIntervalSince(segmentStartedAt)
            workSeconds += segmentSeconds
            if index == 0 || (index + 1).isMultiple(of: 10) || index + 1 == plan.segments.count {
                plog("🎤 Karaoke: \(logID) segment=\(index + 1)/\(plan.segments.count) seconds=\(String(format: "%.2f", segmentSeconds)) \(output.timing.summary) work=\(String(format: "%.2f", workSeconds))s wait=\(String(format: "%.2f", waitSeconds))s elapsed=\(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s")
            }
            progress(Double(index + 1) / Double(plan.segments.count))
            await Task.yield()
        }
        let stem = accumulator.finish()
        return Stem(left: stem.left, right: stem.right)
    }

    func separateVocals(
        file: KaraokeModelAudioFile,
        outputURL: URL,
        songID: String,
        progress: @Sendable (Double) -> Void,
        hold: @Sendable () async throws -> Void,
        playback: @MainActor @Sendable (Range<Int>?) -> Int? = { _ in nil }
    ) async throws {
        let input = try AVAudioFile(forReading: file.url)
        let plan = KaraokeSeparationPlan(totalLength: file.frames, layout: layout)
        var accumulator = KaraokeStreamingSeparationAccumulator(plan: plan)
        let writer = try KaraokeStemFile.Writer(url: outputURL, sampleRate: layout.sampleRate, frames: file.frames)
        let startedAt = Date()
        let logID = String(songID.prefix(8))
        var workSeconds: TimeInterval = 0
        var waitSeconds: TimeInterval = 0
        var cursor = KaraokeSeparationCursor(plan: plan)
        var preferredFrame = await playback(nil)
        var nextIndex = 0
        var finished = 0
        while let step = cursor.next(preferredFrame: preferredFrame) {
            if nextIndex != step.context.lowerBound {
                accumulator = KaraokeStreamingSeparationAccumulator(plan: plan, startingAt: step.context.lowerBound)
            }
            for index in step.context.lowerBound...step.index {
                try Task.checkCancellation()
                let waitStartedAt = Date()
                try await hold()
                waitSeconds += Date().timeIntervalSince(waitStartedAt)
                try Task.checkCancellation()
                let segment = plan.segments[index]
                let segmentStartedAt = Date()
                let completed = try autoreleasepool {
                    let window = try Self.readWindow(from: input, segment: segment, totalLength: file.frames, layout: layout)
                    let output = try predict(left: window.left, right: window.right)
                    try Task.checkCancellation()
                    return (
                        samples: accumulator.add(segment, left: output.stem.left, right: output.stem.right),
                        timing: output.timing
                    )
                }
                nextIndex = index + 1
                workSeconds += Date().timeIntervalSince(segmentStartedAt)
                guard index == step.index else { continue }
                try writer.write(left: completed.samples.left, right: completed.samples.right, at: segment.offset)
                finished += 1
                if finished == 1 || finished.isMultiple(of: 10) || finished == plan.segments.count {
                    plog("🎤 Karaoke: \(logID) segment=\(finished)/\(plan.segments.count) offset=\(segment.offset) \(completed.timing.summary) work=\(String(format: "%.2f", workSeconds))s wait=\(String(format: "%.2f", waitSeconds))s elapsed=\(String(format: "%.2f", Date().timeIntervalSince(startedAt)))s")
                }
                progress(Double(finished) / Double(plan.segments.count))
                preferredFrame = await playback(segment.offset..<(segment.offset + completed.samples.left.count))
                await Task.yield()
            }
        }
        try Task.checkCancellation()
        try writer.finish()
    }

    nonisolated static func readWindow(
        from file: AVAudioFile,
        segment: KaraokeSeparationPlan.Segment,
        totalLength: Int,
        layout: KaraokeDemucsLayout = .standard
    ) throws -> Stem {
        var left = [Float](repeating: 0, count: layout.segmentLength)
        var right = left
        let lower = max(0, segment.windowStart)
        let upper = min(totalLength, segment.windowStart + layout.segmentLength)
        guard lower < upper else { return Stem(left: left, right: right) }
        let count = upper - lower
        guard file.processingFormat.channelCount == 2,
              abs(file.processingFormat.sampleRate - layout.sampleRate) < 0.5,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        guard PrimuseSeekAudioFile(file, AVAudioFramePosition(lower)) else { throw KaraokeSeparationError.unreadableAudio }
        try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
        guard Int(buffer.frameLength) == count, let channels = buffer.floatChannelData else {
            throw KaraokeSeparationError.unreadableAudio
        }
        let offset = lower - segment.windowStart
        left.withUnsafeMutableBufferPointer { $0.baseAddress!.advanced(by: offset).update(from: channels[0], count: count) }
        right.withUnsafeMutableBufferPointer { $0.baseAddress!.advanced(by: offset).update(from: channels[1], count: count) }
        return Stem(left: left, right: right)
    }

    /// One model call: lead vocals for a full-length segment window.
    private func predict(left: [Float], right: [Float]) throws -> Prediction {
        let startedAt = Date()
        switch backend {
        case .harmonyMask(let separator):
            let result = try separator.separate(left: left, right: right)
            let elapsed = Date().timeIntervalSince(startedAt)
            return Prediction(
                stem: Stem(left: result.leadVocal.left, right: result.leadVocal.right),
                timing: PredictionTiming(forwardSeconds: 0, modelSeconds: elapsed, inverseSeconds: 0)
            )
        case .demucs(let model):
            let length = layout.segmentLength
            let bins = layout.bins
            let frames = layout.frames(forLength: length)

            let spectrum = spectrogram.forward(left: left, right: right)
            let spec = try MLMultiArray(shape: [1, 4, NSNumber(value: bins), NSNumber(value: frames)], dataType: .float32)
            spectrum.withUnsafeBufferPointer { source in
                spec.dataPointer.assumingMemoryBound(to: Float.self)
                    .update(from: source.baseAddress!, count: source.count)
            }
            let mix = try MLMultiArray(shape: [1, 2, NSNumber(value: length)], dataType: .float32)
            let mixPointer = mix.dataPointer.assumingMemoryBound(to: Float.self)
            left.withUnsafeBufferPointer { mixPointer.update(from: $0.baseAddress!, count: length) }
            right.withUnsafeBufferPointer { (mixPointer + length).update(from: $0.baseAddress!, count: length) }

            let input = try MLDictionaryFeatureProvider(dictionary: [
                "spec": MLFeatureValue(multiArray: spec),
                "mix": MLFeatureValue(multiArray: mix),
            ])
            let modelStartedAt = Date()
            let output = try model.prediction(from: input)
            let inverseStartedAt = Date()
            guard let vocalSpec = output.featureValue(for: "vocals_spec")?.multiArrayValue,
                  let vocalWave = output.featureValue(for: "vocals_wave")?.multiArrayValue,
                  vocalSpec.count == 4 * bins * frames,
                  vocalWave.count == 2 * length else {
                throw SeparationError.unexpectedOutput
            }
            let frequencyBranch = spectrogram.inverse(spectrum: Self.floats(vocalSpec), length: length)
            let timeBranch = Self.floats(vocalWave)
            var outLeft = frequencyBranch.left
            var outRight = frequencyBranch.right
            for i in 0..<length {
                outLeft[i] += timeBranch[i]
                outRight[i] += timeBranch[length + i]
            }
            return Prediction(
                stem: Stem(left: outLeft, right: outRight),
                timing: PredictionTiming(
                    forwardSeconds: modelStartedAt.timeIntervalSince(startedAt),
                    modelSeconds: inverseStartedAt.timeIntervalSince(modelStartedAt),
                    inverseSeconds: Date().timeIntervalSince(inverseStartedAt)
                )
            )
        }
    }

    /// Contiguous values of an output array as Float. The converted model
    /// declares float32 outputs; other storage takes the slow generic path
    /// (Float16 is unavailable on Intel Macs).
    private static func floats(_ array: MLMultiArray) -> [Float] {
        let count = array.count
        switch array.dataType {
        case .float32:
            return Array(UnsafeBufferPointer(start: array.dataPointer.assumingMemoryBound(to: Float.self), count: count))
        default:
            return (0..<count).map { array[$0].floatValue }
        }
    }
}
