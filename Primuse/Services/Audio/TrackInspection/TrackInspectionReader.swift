@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

/// Read a complete local item through a private decoder. There is no player
/// tap, cache write, stream request or ReplayGain preparation on this path.
enum TrackInspectionReader {
    private static let lane = DispatchQueue(label: "com.welape.primuse.track-inspection", qos: .background)
    typealias Progress = @Sendable (Double) -> Void

    static func inspect(url: URL, song: Song, budget: SongScriptWorkBudget,
                        progress: @escaping Progress = { _ in }) async throws -> TrackInspection {
        guard url.isFileURL, !song.isStreamDescriptor, !song.isDiscImageTrack,
              !song.isStandaloneMusicVideo else { throw TrackInspection.Failure.unsupported }
        let source = song.withoutAppliedPlaybackRange
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let work = DispatchWorkItem(qos: .background, flags: .enforceQoS) {
                    continuation.resume(with: Result {
                        try budget.check()
                        let range = try FileRange(source)
                        budget.beginWork()
                        try budget.pace()
                        let reader = Reader(range: range, budget: budget, progress: progress)
                        if let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32,
                                                       interleaved: false) {
                            try reader.read(file)
                        } else {
                            try budget.check()
                            try reader.readFFmpeg(url)
                        }
                        try budget.check()
                        guard let result = try reader.analyzer?.finish() else { throw TrackInspection.Failure.incomplete }
                        try budget.check()
                        if let duration = range.duration, result.duration + max(0.05, duration * 0.01) < duration {
                            throw TrackInspection.Failure.incomplete
                        }
                        return result
                    })
                }
                lane.async(execute: work)
            }
        } onCancel: {
            budget.cancel()
        }
    }

    private struct FileRange {
        let start: Double
        let end: Double?
        let duration: Double?

        init(_ song: Song) throws {
            start = song.cueStartTime ?? 0
            guard start.isFinite, (0...604800).contains(start) else { throw TrackInspection.Failure.invalidPCM }
            if let stop = song.cueEndTime {
                guard stop.isFinite, stop > start else { throw TrackInspection.Failure.invalidPCM }
                end = stop
            } else if song.cueStartTime != nil {
                guard song.duration.isFinite, song.duration > 0 else { throw TrackInspection.Failure.incomplete }
                end = start + song.duration
            } else {
                end = nil
            }
            if let end { duration = end - start }
            else { duration = song.duration > 0 ? song.duration : nil }
            if let duration, duration > TrackInspectionAnalyzer.maximumDuration { throw TrackInspection.Failure.tooLong }
        }
    }

    private final class Reader {
        let range: FileRange
        let budget: SongScriptWorkBudget
        let progress: Progress
        var analyzer: TrackInspectionAnalyzer?
        private var rate = 0.0
        private var position = 0
        private var lower = 0
        private var upper = Int.max
        private var lastUpdate = 0.0

        init(range: FileRange, budget: SongScriptWorkBudget, progress: @escaping Progress) {
            self.range = range
            self.budget = budget
            self.progress = progress
        }

        private func configure(_ format: AVAudioFormat) throws {
            rate = format.sampleRate
            analyzer = try TrackInspectionAnalyzer(sampleRate: rate, channels: Int(format.channelCount))
            lower = Int((range.start * rate).rounded(.up))
            if let end = range.end { upper = Int((end * rate).rounded(.up)) }
        }

        func read(_ file: AVAudioFile) throws {
            try configure(file.processingFormat)
            // Some FLAC readers throw eofErr when asked for even one extra frame.
            let length = Int(file.length)
            guard length > lower, PrimuseSeekAudioFile(file, AVAudioFramePosition(lower)) else {
                throw TrackInspection.Failure.incomplete
            }
            upper = min(upper, length)
            position = lower
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
                throw TrackInspection.Failure.unsupported
            }
            while position < upper {
                try budget.check()
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, upper - position)))
                guard buffer.frameLength > 0 else { break }
                try consume(buffer)
            }
        }

        func readFFmpeg(_ url: URL) throws {
            let decoder = try FFmpegDecoderBridge(url: url, ioTimeout: 2)
            budget.install(decoder)
            defer { budget.install(nil) }
            // Do not present a stereo fold-down as the peaks of a surround master.
            guard decoder.fileInfo.channelCount <= 2 else { throw TrackInspection.Failure.unsupported }
            while position < upper {
                try budget.check()
                let eof = try autoreleasepool {
                    guard let buffer = try decoder.readNextBuffer().buffer, buffer.frameLength > 0 else { return true }
                    if analyzer == nil { try configure(buffer.format) }
                    try consume(buffer)
                    return false
                }
                if eof { break }
            }
        }

        private func consume(_ buffer: AVAudioPCMBuffer) throws {
            guard let analyzer, buffer.format.sampleRate == rate, (1...2).contains(buffer.format.channelCount),
                  !buffer.format.isInterleaved, let data = buffer.floatChannelData else {
                throw TrackInspection.Failure.invalidPCM
            }
            let count = Int(buffer.frameLength)
            let start = max(0, lower - position)
            let end = min(count, upper - position)
            var offset = start
            while offset < end {
                try budget.check()
                let n = min(8192, end - offset)
                let left = UnsafeBufferPointer(start: data[0] + offset, count: n)
                let right = buffer.format.channelCount == 2 ? UnsafeBufferPointer(start: data[1] + offset, count: n) : nil
                try analyzer.append(left: left, right: right)
                offset += n
                try budget.pace()
            }
            if end <= start { try budget.pace() }
            position += count
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate >= 0.25, let duration = range.duration, duration > 0 {
                progress(min(0.99, max(0, Double(position - lower) / (rate * duration))))
                lastUpdate = now
            }
        }
    }
}
