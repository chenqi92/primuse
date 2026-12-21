@preconcurrency import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

enum WordLyricsAudioLoader {
    static let targetSampleRate: Double = 16_000
    static let maximumDuration: TimeInterval = 15 * 60 // 15 min safety cap

    struct PreparedAudio: Sendable {
        let samples: [Float]
        let sampleRate: Double
        let isSeparatedVocal: Bool
        var isTruncatedPrefix: Bool = false
    }

    /// Loads 16 kHz mono vocal audio: prefers an existing HTDemucs vocal stem on disk;
    /// otherwise decodes the local/cached song file and runs fast stereo center-channel vocal emphasis.
    static func load(
        song: Song,
        audioFile: KaraokeAudioFile?
    ) throws -> PreparedAudio {
        defer {
            if let audioFile, audioFile.removeAfterDecoding {
                try? FileManager.default.removeItem(at: audioFile.url)
            }
        }
        try Task.checkCancellation()

        guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { throw CancellationError() }
        let stemURL = KaraokeSeparationService.stemURL(for: song)
        if let data = try? Data(contentsOf: stemURL, options: .mappedIfSafe),
           let samples = try decodeStem(data) {
            return PreparedAudio(samples: samples, sampleRate: targetSampleRate, isSeparatedVocal: true)
        }

        guard let audioFile, audioFile.url.isFileURL else { throw WordLyricsAlignmentError.unreadableAudio }
        let prefix = StreamingLyricsPrefixNaming.parse(url: audioFile.url)
        let start = max(0, song.cueStartTime.flatMap { $0.isFinite ? $0 : nil } ?? 0)
        let end = [song.cueEndTime, prefix.maxDurationCap].compactMap { $0 }.filter { $0.isFinite && $0 > start }.min()
        // DTS-CD 可带有合法的双声道 PCM 文件头。系统解码能读到结尾，却会把压缩帧当作人声样本。
        let dts = isDTSCarrier(audioFile.url, format: song.fileFormat)
        let decoders = dts ? [decodeWithFFmpeg] : [decodeWithAVAudioFile, decodeWithFFmpeg, decodeWithSFB]
        for decode in decoders {
            try Task.checkCancellation()
            do {
                let samples = try decode(audioFile.url, start, end)
                return PreparedAudio(samples: samples, sampleRate: targetSampleRate, isSeparatedVocal: false,
                                     isTruncatedPrefix: prefix.isTruncatedPrefix)
            } catch is CancellationError {
                throw CancellationError()
            } catch WordLyricsAlignmentError.tooLong {
                throw WordLyricsAlignmentError.tooLong
            } catch {
                continue
            }
        }
        throw WordLyricsAlignmentError.unreadableAudio
    }

    static func isDTSCarrier(_ url: URL, format: PrimuseKit.AudioFormat) -> Bool {
        let fileType = PrimuseKit.AudioFormat.from(fileExtension: url.pathExtension)
        if format == .dts || fileType == .dts { return true }
        guard format == .wav || fileType == .wav else { return false }
        return (try? FFmpegDecoderBridge.dtsSyncResult(for: url).boolValue) == true
    }

    static func decodeStem(_ data: Data) throws -> [Float]? {
        guard let header = KaraokeStemFile.header(of: data), header.frames > 0,
              supportedRates.contains(header.sampleRate),
              Double(header.frames) / header.sampleRate <= maximumDuration else { return nil }
        var stream = VocalStream(isSeparated: true)
        for start in stride(from: 0, to: header.frames, by: 8_192) {
            try Task.checkCancellation()
            let range = start..<min(header.frames, start + 8_192)
            guard let block = KaraokeStemFile.decodeFrames(data, range: range) else { return nil }
            for i in block.left.indices {
                stream.input.append(SIMD2((block.left[i] + block.right[i]) * 0.5, 0))
            }
            try stream.process(rate: header.sampleRate)
        }
        try stream.process(rate: header.sampleRate, final: true)
        return stream.samples.isEmpty ? nil : stream.samples
    }

    private static let supportedRates = 8_000.0...3_072_000.0

    static func decodeWithAVAudioFile(url: URL, start: TimeInterval, end: TimeInterval?) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        let length = file.length
        guard supportedRates.contains(rate),
              let first = AVAudioFramePosition(exactly: (start * rate).rounded()), first >= 0,
              let last = end.map({ AVAudioFramePosition(exactly: ($0 * rate).rounded()) }) ?? length,
              min(length, last) > first else { throw WordLyricsAlignmentError.unreadableAudio }
        var remaining = min(length, last) - first
        // Streaming snapshots may carry the length of the original, much longer file.
        if Double(remaining) / rate > maximumDuration, !StreamingLyricsPrefixNaming.parse(url: url).isTruncatedPrefix {
            throw WordLyricsAlignmentError.tooLong
        }
        guard PrimuseSeekAudioFile(file, first),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else {
            throw WordLyricsAlignmentError.unreadableAudio
        }
        var collector = PCMWindowCollector(start: 0, end: nil)
        while remaining > 0 {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(remaining, 16_384))
            do { try file.read(into: buffer, frameCount: count) } catch {
                if collector.duration >= 1.5 { break }
                throw error
            }
            guard buffer.frameLength > 0 else { break }
            if try collector.append(buffer) { break }
            remaining -= AVAudioFramePosition(buffer.frameLength)
        }
        return try collector.finish()
    }

    static func decodeWithFFmpeg(url: URL, start: TimeInterval, end: TimeInterval?) throws -> [Float] {
        let bridge = try FFmpegDecoderBridge(url: url, ioTimeout: 10)
        var collector = PCMWindowCollector(start: start, end: end)
        while true {
            try Task.checkCancellation()
            let done = try autoreleasepool {
                guard let buffer = (try? bridge.readNextBuffer())?.buffer, buffer.frameLength > 0 else { return true }
                return try collector.append(buffer)
            }
            if done { break }
        }
        return try collector.finish()
    }

    static func decodeWithSFB(url: URL, start: TimeInterval, end: TimeInterval?) throws -> [Float] {
        let decoder: AudioDecoder
        if AudioFormat.from(fileExtension: url.pathExtension)?.isTrackerModule == true {
            decoder = try AudioDecoder(url: url, decoderName: .module)
        } else {
            decoder = try AudioDecoder(url: url)
        }
        try decoder.open()
        defer { try? decoder.close() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: decoder.processingFormat, frameCapacity: 8_192) else {
            throw WordLyricsAlignmentError.unreadableAudio
        }
        var collector = PCMWindowCollector(start: start, end: end)
        while true {
            try Task.checkCancellation()
            do { try decoder.decode(into: buffer, length: 8_192) } catch {
                if collector.duration >= 1.5 { break }
                throw error
            }
            if buffer.frameLength == 0 { break }
            if try collector.append(buffer) { break }
        }
        return try collector.finish()
    }

    struct PCMWindowCollector {
        let start: TimeInterval
        let end: TimeInterval?
        let maxDuration: TimeInterval
        private var rate: Double = 0
        private var position = 0
        private var collected = 0
        private var stream = VocalStream()
        var duration: TimeInterval { rate > 0 ? Double(collected) / rate : 0 }
        var bufferedSourceFrames: Int { stream.input.count }

        init(start: TimeInterval, end: TimeInterval?, maxDuration: TimeInterval = maximumDuration) {
            self.start = start
            self.end = end
            self.maxDuration = maxDuration
        }

        mutating func append(_ buffer: AVAudioPCMBuffer) throws -> Bool {
            let format = buffer.format
            let channels = Int(format.channelCount)
            let frames = Int(buffer.frameLength)
            if rate == 0 {
                rate = format.sampleRate
                stream.stereo = channels >= 2
            }
            guard supportedRates.contains(rate), format.sampleRate == rate, channels > 0,
                  (channels >= 2) == stream.stereo,
                  let first = Int(exactly: (start * rate).rounded(.up)), first >= 0,
                  let last = end.map({ Int(exactly: ($0 * rate).rounded(.up)) }) ?? Int.max,
                  last > first, position <= Int.max - frames else { throw WordLyricsAlignmentError.unreadableAudio }
            let lower = max(0, first - position)
            let upper = min(frames, last - position)
            position += frames
            guard upper > lower else { return position >= last }
            guard Double(collected + upper - lower) / rate <= maxDuration else { throw WordLyricsAlignmentError.tooLong }

            let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let stride = format.isInterleaved ? channels : 1
            let rightIndex = format.isInterleaved || channels == 1 ? 0 : 1
            let bytes = Int(format.streamDescription.pointee.mBytesPerFrame)
            guard buffers.count > rightIndex, bytes > 0,
                  upper <= Int(buffers[0].mDataByteSize) / bytes,
                  upper <= Int(buffers[rightIndex].mDataByteSize) / bytes,
                  let left = buffers[0].mData, let right = buffers[rightIndex].mData else {
                throw WordLyricsAlignmentError.unreadableAudio
            }
            let rightOffset = stride > 1 ? 1 : 0
            let common = format.commonFormat
            @inline(__always)
            func sample(_ pointer: UnsafeMutableRawPointer, _ index: Int) throws -> Float {
                switch common {
                case .pcmFormatFloat32: return pointer.assumingMemoryBound(to: Float.self)[index]
                case .pcmFormatFloat64: return Float(pointer.assumingMemoryBound(to: Double.self)[index])
                case .pcmFormatInt16: return Float(pointer.assumingMemoryBound(to: Int16.self)[index]) / 32_768
                case .pcmFormatInt32: return Float(pointer.assumingMemoryBound(to: Int32.self)[index]) / 2_147_483_648
                default: throw WordLyricsAlignmentError.unreadableAudio
                }
            }
            for frame in lower..<upper {
                let index = frame * stride
                let l = try sample(left, index)
                let r = stream.stereo ? try sample(right, index + rightOffset) : 0
                stream.input.append(SIMD2(l, r))
                if stream.input.count >= 16_384 { try stream.process(rate: rate) }
            }
            collected += upper - lower
            try stream.process(rate: rate)
            return position >= last
        }

        mutating func finish() throws -> [Float] {
            guard collected > 0 else { throw WordLyricsAlignmentError.unreadableAudio }
            try stream.process(rate: rate, final: true)
            guard !stream.samples.isEmpty else { throw WordLyricsAlignmentError.unreadableAudio }
            return stream.samples
        }
    }

    /// Keep the resampling clock in source frames across decoder packets. Only the
    /// next filter's support and a small 16 kHz FFT window survive each packet.
    private struct VocalStream {
        var isSeparated = false
        var stereo = false
        var input: [SIMD2<Float>] = []
        var samples: [Float] = []
        var base = 0
        var produced = 0
        var left: [Float] = []
        var right: [Float] = []
        var skip = 0

        mutating func process(rate: Double, final: Bool = false) throws {
            try Task.checkCancellation()
            guard WordLyricsAlignmentRuntimeGate.shared.isForegroundPermitted else { throw CancellationError() }
            let ratio = rate / targetSampleRate
            let width = Int(ceil(ratio))
            let total = base + input.count
            let count = Int(Double(total) / ratio)
            while produced < count {
                let center = Double(produced) * ratio
                let index = Int(center)
                if !final && index + width >= total { break }
                let value: SIMD2<Float>
                if ratio > 1.05 {
                    var sum = SIMD2<Double>.zero
                    var weights = 0.0
                    for j in max(0, index - width)...min(total - 1, index + width) {
                        let weight = 1 - abs(Double(j) - center) / ratio
                        if weight <= 0 { continue }
                        sum += SIMD2<Double>(input[j - base]) * weight
                        weights += weight
                    }
                    value = SIMD2<Float>(sum / weights)
                } else {
                    let fraction = Float(center - Double(index))
                    value = input[index - base] * (1 - fraction) + input[min(total - 1, index + 1) - base] * fraction
                }
                produced += 1
                if isSeparated {
                    samples.append(value.x)
                } else {
                    left.append(value.x)
                    if stereo { right.append(value.y) }
                    if left.count == 65_536 { extract(final: false) }
                }
            }
            let next = max(base, Int(Double(produced) * ratio) - width)
            input.removeFirst(next - base)
            base = next
            if final && !isSeparated { extract(final: true) }
        }

        // At 16 kHz the mask uses 512-sample FFTs with a 128-sample hop. Give
        // each seam one FFT on either side and emit the center exactly once.
        mutating func extract(final: Bool) {
            let margin = 512
            let mono = StereoVocalPreprocessor.extractVocalMono(left: left, right: stereo ? right : nil, sampleRate: targetSampleRate)
            let end = final ? mono.count : mono.count - margin
            samples.append(contentsOf: mono[skip..<end])
            if !final {
                left.removeFirst(end - margin)
                if stereo { right.removeFirst(end - margin) }
                skip = margin
            }
        }
    }
}
