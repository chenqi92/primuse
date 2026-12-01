@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

/// Measures how a song ends and how it opens, off the main actor and at low
/// cost, for the adaptive transitions.
///
/// A probe decodes a window of a complete local file through the same
/// decoders playback uses, reduces it to one level per 20 ms (channels
/// averaged, block RMS), and hands the envelope to
/// `TransitionEnvelopeClassifier`. It never reads a stream that is still
/// arriving and never starts a download: the caller offers only complete files
/// on this device. A probe that does not finish within `timeLimit` is
/// abandoned and the boundary uses the transition it always used.
enum TransitionEnvelopeProbe {
    /// How much of the end of a song is read.
    static let tailWindow: TimeInterval = 20
    /// How much of the opening is read once the sound has begun.
    static let headWindow: TimeInterval = 8
    /// The head is read at most this far into the file looking for the first sound.
    static let headSearchLimit: TimeInterval = 20
    static let timeLimit: TimeInterval = 1.5
    /// Asked of the decoders; the reduction below works from whatever
    /// format the buffers actually have.
    static let requestedFormat = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)

    /// A decoder opened on a file, optionally starting at an offset.
    typealias StreamFactory = @Sendable (_ startingAt: TimeInterval?) -> AudioBufferStream

    /// The last `tailWindow` of a song of `duration` seconds. The decoded end
    /// is reported in song time (where the offset reached plus what was
    /// decoded), so a seek that landed off target shows up as a disagreement
    /// with the song's length rather than as a wrong plan.
    static func measureTail(
        duration: TimeInterval,
        timeLimit: TimeInterval = TransitionEnvelopeProbe.timeLimit,
        makeStream: @escaping StreamFactory
    ) async -> TransitionBoundaryPolicy.OutgoingMeasurement? {
        guard duration.isFinite, duration > 2 else { return nil }
        let start = max(0, duration - tailWindow - 0.5)
        return await withTimeLimit(timeLimit) { () async -> TransitionBoundaryPolicy.OutgoingMeasurement? in
            var builder = EnvelopeBuilder()
            do {
                for try await buffer in makeStream(start > 0 ? start : nil) {
                    try Task.checkCancellation()
                    builder.append(buffer)
                }
                // A cancelled stream ends quietly; that is not the end of the song.
                try Task.checkCancellation()
            } catch {
                return nil
            }
            let window = Int(tailWindow / TransitionEnvelopeClassifier.frameDuration)
            guard let character = TransitionEnvelopeClassifier.classifyTail(Array(builder.levels.suffix(window))) else {
                return nil
            }
            return .init(character: character, decodedEnd: start + builder.decodedSeconds)
        }
    }

    /// The opening of a song: reading stops `headWindow` after the first sound.
    static func measureHead(
        timeLimit: TimeInterval = TransitionEnvelopeProbe.timeLimit,
        makeStream: @escaping StreamFactory
    ) async -> TransitionEnvelopeClassifier.HeadCharacter? {
        await withTimeLimit(timeLimit) { () async -> TransitionEnvelopeClassifier.HeadCharacter? in
            var builder = EnvelopeBuilder()
            let frameSeconds = TransitionEnvelopeClassifier.frameDuration
            let enough = Int(headWindow / frameSeconds)
            let searchLimit = Int(headSearchLimit / frameSeconds)
            do {
                for try await buffer in makeStream(nil) {
                    try Task.checkCancellation()
                    builder.append(buffer)
                    if let first = builder.levels.firstIndex(where: { $0 > TransitionEnvelopeClassifier.audibleFloorDB }) {
                        if builder.levels.count - first >= enough { break }
                    } else if builder.levels.count >= searchLimit {
                        break
                    }
                }
                try Task.checkCancellation()
            } catch {
                return nil
            }
            return TransitionEnvelopeClassifier.classifyHead(builder.levels)
        }
    }

    /// Runs `work` against the time limit; the loser is cancelled.
    private static func withTimeLimit<Value: Sendable>(
        _ limit: TimeInterval,
        _ work: @escaping @Sendable () async -> Value?
    ) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask(priority: .utility) { await work() }
            group.addTask(priority: .utility) {
                try? await Task.sleep(for: .seconds(limit))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// One level per 20 ms of audio, in dBFS, whatever the buffers' rate and
    /// channel count are.
    struct EnvelopeBuilder {
        private(set) var levels: [Float] = []
        private(set) var decodedSeconds: TimeInterval = 0
        private var blockSum = 0.0
        private var blockFrames = 0

        mutating func append(_ buffer: AVAudioPCMBuffer) {
            let sampleRate = buffer.format.sampleRate
            let frames = Int(buffer.frameLength)
            let channels = Int(buffer.format.channelCount)
            guard sampleRate > 0, frames > 0, channels > 0,
                  let data = buffer.floatChannelData else { return }
            decodedSeconds += Double(frames) / sampleRate
            let blockLength = max(1, Int((sampleRate * TransitionEnvelopeClassifier.frameDuration).rounded()))
            let channelWeight = 1 / Double(channels)
            for frame in 0..<frames {
                var mixed = 0.0
                for channel in 0..<channels { mixed += Double(data[channel][frame]) }
                mixed *= channelWeight
                blockSum += mixed * mixed
                blockFrames += 1
                if blockFrames == blockLength {
                    levels.append(Self.decibels(meanSquare: blockSum / Double(blockLength)))
                    blockSum = 0
                    blockFrames = 0
                }
            }
        }

        private static func decibels(meanSquare: Double) -> Float {
            guard meanSquare > 1e-12 else { return TransitionEnvelopeClassifier.silenceDB }
            return max(TransitionEnvelopeClassifier.silenceDB, Float(10 * log10(meanSquare)))
        }
    }
}
