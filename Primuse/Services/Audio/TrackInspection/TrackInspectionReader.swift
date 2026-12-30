@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

/// Read a complete local item through a private decoder. There is no player
/// tap, cache write, stream request or ReplayGain preparation on this path.
enum TrackInspectionReader {
    // The listener is waiting for this panel. Background timer coalescing can turn
    // each brief CPU-budget rest into a long stall. Keep the serial lane and pacing.
    private static let lane = DispatchQueue(label: "com.welape.primuse.track-inspection", qos: .userInitiated)
    private static let fastOverviewBlockFrames = 2048
    private static let fastOverviewTargetBlocks = 384
    typealias Progress = @Sendable (Double) -> Void

    static func inspect(url: URL, song: Song, mode: TrackInspection.Mode = .fullPrecision,
                        budget: SongScriptWorkBudget,
                        progress: @escaping Progress = { _ in }) async throws -> TrackInspection {
        guard url.isFileURL, !song.isStreamDescriptor, !song.isDiscImageTrack,
              !song.isStandaloneMusicVideo else { throw TrackInspection.Failure.unsupported }
        let source = song.withoutAppliedPlaybackRange
        return try await withTaskCancellationHandler {
            // A previous inspection may be thermally suspended on the serial lane.
            // Cancelling this waiter must not require its work item to start first.
            let (responses, completion) = AsyncStream<Result<TrackInspection, Error>>.makeStream()
            let work = DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS) {
                completion.yield(Result {
                    try budget.check()
                    let range = try FileRange(source)
                    budget.beginWork()
                    try budget.pace()
                    let reader = Reader(range: range, mode: mode, budget: budget, progress: progress)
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
                    if mode == .fullPrecision,
                       let duration = range.duration,
                       result.duration + max(0.05, duration * 0.01) < duration {
                        throw TrackInspection.Failure.incomplete
                    }
                    return result
                })
                completion.finish()
            }
            lane.async(execute: work)
            var iterator = responses.makeAsyncIterator()
            guard let result = await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return try result.get()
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
        let mode: TrackInspection.Mode
        let budget: SongScriptWorkBudget
        let progress: Progress
        var analyzer: TrackInspectionAnalyzer?
        private var rate = 0.0
        private var position = 0
        private var lower = 0
        private var upper = Int.max
        private var lastUpdate = 0.0

        init(range: FileRange, mode: TrackInspection.Mode, budget: SongScriptWorkBudget, progress: @escaping Progress) {
            self.range = range
            self.mode = mode
            self.budget = budget
            self.progress = progress
        }

        private func configure(_ format: AVAudioFormat, totalDurationHint: TimeInterval? = nil) throws {
            rate = format.sampleRate
            analyzer = try TrackInspectionAnalyzer(
                sampleRate: rate,
                channels: Int(format.channelCount),
                mode: mode,
                totalDurationHint: totalDurationHint ?? range.duration
            )
            lower = Int((range.start * rate).rounded(.up))
            if let end = range.end { upper = Int((end * rate).rounded(.up)) }
        }

        func read(_ file: AVAudioFile) throws {
            let format = file.processingFormat
            let fileRate = format.sampleRate
            let fileLength = Int(file.length)
            let rangeLower = Int((range.start * fileRate).rounded(.up))
            let rangeUpper = min(range.end.map { Int(($0 * fileRate).rounded(.up)) } ?? fileLength, fileLength)
            guard rangeUpper > rangeLower else { throw TrackInspection.Failure.incomplete }

            let totalFrames = rangeUpper - rangeLower
            if mode == .fastOverview, totalFrames > TrackInspectionReader.fastOverviewBlockFrames * 420 {
                try readFastSampled(file, lower: rangeLower, upper: rangeUpper)
                return
            }

            try configure(format, totalDurationHint: Double(totalFrames) / fileRate)
            guard PrimuseSeekAudioFile(file, AVAudioFramePosition(lower)) else {
                throw TrackInspection.Failure.incomplete
            }
            upper = min(upper, fileLength)
            position = lower
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
                throw TrackInspection.Failure.unsupported
            }
            while position < upper {
                try budget.check()
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(8192, upper - position)))
                guard buffer.frameLength > 0 else { break }
                try consume(buffer)
            }
        }

        private func readFastSampled(_ file: AVAudioFile, lower: Int, upper: Int) throws {
            let format = file.processingFormat
            let totalDuration = Double(upper - lower) / format.sampleRate
            try configure(format, totalDurationHint: totalDuration)
            self.lower = lower
            self.upper = upper

            let blockFrames = TrackInspectionReader.fastOverviewBlockFrames
            let targetBlocks = TrackInspectionReader.fastOverviewTargetBlocks
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(blockFrames)) else {
                throw TrackInspection.Failure.unsupported
            }
            let maxStart = max(lower, upper - blockFrames)
            var sampledAny = false
            for index in 0..<targetBlocks {
                try budget.check()
                let fraction = Double(index) / Double(max(1, targetBlocks - 1))
                let frameStart = lower + Int((Double(maxStart - lower) * fraction).rounded())
                guard PrimuseSeekAudioFile(file, AVAudioFramePosition(frameStart)) else { continue }
                let toRead = min(blockFrames, upper - frameStart)
                guard toRead > 0 else { continue }
                try file.read(into: buffer, frameCount: AVAudioFrameCount(toRead))
                guard buffer.frameLength > 0 else { continue }
                try appendBufferDirectly(buffer)
                sampledAny = true
                try budget.pace()
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastUpdate >= 0.12 {
                    progress(min(0.99, Double(index + 1) / Double(targetBlocks)))
                    lastUpdate = now
                }
            }
            guard sampledAny else { throw TrackInspection.Failure.incomplete }
        }

        private func appendBufferDirectly(_ buffer: AVAudioPCMBuffer) throws {
            guard let analyzer, buffer.format.sampleRate == rate, (1...2).contains(buffer.format.channelCount),
                  !buffer.format.isInterleaved, let data = buffer.floatChannelData else {
                throw TrackInspection.Failure.invalidPCM
            }
            let count = Int(buffer.frameLength)
            let left = UnsafeBufferPointer(start: data[0], count: count)
            let right = buffer.format.channelCount == 2 ? UnsafeBufferPointer(start: data[1], count: count) : nil
            try analyzer.append(left: left, right: right)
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
