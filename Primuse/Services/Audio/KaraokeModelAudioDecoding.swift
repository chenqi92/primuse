import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

// 分离前把音频按块解码成模型要的 44.1 kHz 双声道。媒体服务器给的文件名可能是占位名,
// AVAudioFile 读不了时改用按内容打开的解码器。iOS 和 Mac 还可用 FFmpeg 读取其他格式。

extension KaraokeSeparationService {
    /// Apple's FLAC parser rejects a file carrying a metadata block of the
    /// forbidden type 127, which libFLAC plays past. Such a file is read with
    /// that block retagged as padding: in place when it is this job's own
    /// download, from a copy when it is borrowed.
    private nonisolated static func openForDecoding(
        _ file: KaraokeAudioFile
    ) -> (audioFile: AVAudioFile, repairedCopy: URL?)? {
        if let audioFile = try? AVAudioFile(forReading: file.url) { return (audioFile, nil) }
        guard let headers = try? FLACForbiddenBlockRepair.forbiddenHeaderOffsets(inFileAt: file.url),
              !headers.isEmpty else { return nil }
        var target = file.url
        var repairedCopy: URL?
        if !file.removeAfterDecoding {
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("karaoke-flac-\(UUID().uuidString).flac")
            guard (try? FileManager.default.copyItem(at: file.url, to: copy)) != nil else { return nil }
            target = copy
            repairedCopy = copy
        }
        guard (try? FLACForbiddenBlockRepair.repairFile(at: target)) == true,
              let audioFile = try? AVAudioFile(forReading: target) else {
            if let repairedCopy { try? FileManager.default.removeItem(at: repairedCopy) }
            return nil
        }
        plog("🎤 Karaoke: FLAC metadata block type 127 at \(headers) retagged as padding before decoding")
        return (audioFile, repairedCopy)
    }

    nonisolated static func decodeModelAudioFile(
        file: KaraokeAudioFile,
        start: TimeInterval?,
        end: TimeInterval?
    ) async throws -> KaraokeModelAudioFile {
        defer {
            if file.removeAfterDecoding { try? FileManager.default.removeItem(at: file.url) }
        }
        try Task.checkCancellation()
        let first = start ?? 0
        guard first >= 0, Int64(exactly: (first * modelSampleRate).rounded()) != nil,
              end.map({ $0.isFinite && $0 > first }) ?? true else { throw KaraokeSeparationError.unreadableAudio }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("karaoke-model-audio-\(UUID().uuidString).caf")
        let task = Task.detached(priority: .utility) {
            var completed = false
            defer { if !completed { try? FileManager.default.removeItem(at: destination) } }
            try Task.checkCancellation()
            if let opened = openForDecoding(file) {
                defer {
                    if let repairedCopy = opened.repairedCopy { try? FileManager.default.removeItem(at: repairedCopy) }
                }
                do {
                    let source = opened.audioFile
                    let frames = try decodePCM(
                        rate: source.processingFormat.sampleRate, length: source.length,
                        start: start, end: end, to: destination
                    ) { first, count in
                        guard PrimuseSeekAudioFile(source, first) else { throw KaraokeSeparationError.unreadableAudio }
                        return try KaraokeModelAudioReader(file: source, remaining: count)
                    }
                    completed = true
                    return KaraokeModelAudioFile(url: destination, frames: frames)
                } catch let failure as ModelAudioWriteFailure {
                    throw failure.underlying
                } catch {
                    try Task.checkCancellation()
                    guard canRetryDecoding(error) else { throw error }
                    plog("🎤 Karaoke: native decode failed, reopening by content code=\((error as NSError).code)")
                }
            }
            try Task.checkCancellation()
            if let input = openByContent(file.url) {
                defer { try? input.decoder.close() }
                do {
                    let decoder = input.decoder
                    let frames = try decodePCM(
                        rate: decoder.processingFormat.sampleRate, length: decoder.length,
                        start: start, end: end, to: destination
                    ) { first, count in
                        if first > 0 { try decoder.seek(to: first) }
                        return try KaraokeModelAudioReader(decoder: decoder, remaining: count, exactLength: input.isFLAC)
                    }
                    plog("🎤 Karaoke: decoded by content decoder=\(input.isFLAC ? "FLAC" : "CoreAudio") frames=\(frames)")
                    completed = true
                    return KaraokeModelAudioFile(url: destination, frames: frames)
                } catch let failure as ModelAudioWriteFailure {
                    throw failure.underlying
                } catch is CancellationError {
                    throw CancellationError()
                } catch KaraokeSeparationError.tooLong {
                    throw KaraokeSeparationError.tooLong
                } catch {
                    try Task.checkCancellation()
                    plog("🎤 Karaoke: content decode failed flac=\(input.isFLAC) code=\((error as NSError).code)")
                    // FLAC 的 STREAMINFO 给出了精确帧数。短读不能交给会跳过坏包的解码器当作整首缓存。
                    if input.isFLAC { throw KaraokeSeparationError.unreadableAudio }
                }
            }
            #if os(tvOS)
            throw KaraokeSeparationError.unreadableAudio
            #else
            try Task.checkCancellation()
            let written = try await decodeWithFFmpeg(url: file.url, start: start, end: end, to: destination)
            completed = true
            return KaraokeModelAudioFile(url: destination, frames: written)
            #endif
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            return result
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Core Audio 的回调输入没有文件名提示。FLAC 用 libFLAC 读到 STREAMINFO 声明的末帧,
    /// 避免把音频之后的 ID3v1 / APE 标签送给音频解码器。
    private nonisolated static func openByContent(_ url: URL) -> (decoder: SFBAudioEngine.AudioDecoder, isFLAC: Bool)? {
        do {
            let source = try SFBAudioEngine.InputSource(for: url)
            try source.open()
            let header = try source.readHeader(ofLength: 4, skipID3v2Tag: true)
            let isFLAC = AudioFileSignaturePolicy.inspect(header) == .flac
            let decoder = try SFBAudioEngine.AudioDecoder(inputSource: source, decoderName: isFLAC ? .FLAC : .coreAudio)
            try decoder.open()
            guard decoder.length > 0 else { try? decoder.close(); return nil }
            return (decoder, isFLAC)
        } catch {
            return nil
        }
    }

    nonisolated static func canRetryDecoding(_ error: Error) -> Bool {
        if case KaraokeSeparationError.unreadableAudio = error { return true }
        let domain = (error as NSError).domain
        return domain == NSOSStatusErrorDomain || domain == AVFoundationErrorDomain
    }

    // AVAudioFile uses the same error domain for the input and the temporary
    // file. Switching decoders cannot recover a failed write.
    private struct ModelAudioWriteFailure: Error {
        let underlying: Error
    }

    private nonisolated static func writingModelAudio<T>(_ write: () throws -> T) throws -> T {
        do { return try write() }
        catch { throw ModelAudioWriteFailure(underlying: error) }
    }

    private nonisolated static func decodePCM(
        rate: Double, length: AVAudioFramePosition, start: TimeInterval?, end: TimeInterval?, to destination: URL,
        makeReader: (AVAudioFramePosition, AVAudioFramePosition) throws -> KaraokeModelAudioReader
    ) throws -> Int {
        guard rate.isFinite, rate > 0,
              let firstFrame = AVAudioFramePosition(exactly: ((start ?? 0) * rate).rounded()), firstFrame >= 0,
              let lastFrame = end.map({ AVAudioFramePosition(exactly: ($0 * rate).rounded()) }) ?? length,
              min(length, lastFrame) > firstFrame else { throw KaraokeSeparationError.unreadableAudio }
        let frames = min(length, lastFrame) - firstFrame
        guard Double(frames) / rate <= maximumDuration else { throw KaraokeSeparationError.tooLong }
        let reader = try makeReader(firstFrame, frames)
        guard let targetFormat = AVAudioFormat(standardFormatWithSampleRate: modelSampleRate, channels: 2) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        let outputFile = try writingModelAudio { try AVAudioFile(forWriting: destination, settings: targetFormat.settings) }
        var written = 0
        if abs(rate - modelSampleRate) < 0.5 {
            while let buffer = try reader.read(frames: 8192) {
                try Task.checkCancellation()
                try writingModelAudio { try outputFile.write(from: buffer) }
                written += Int(buffer.frameLength)
            }
        } else {
            guard let converter = AVAudioConverter(from: reader.stereoFormat, to: targetFormat),
                  let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8192) else {
                throw KaraokeSeparationError.unreadableAudio
            }
            var emptyPasses = 0
            while true {
                try Task.checkCancellation()
                output.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: output, error: &conversionError) { count, inputStatus in
                    do {
                        guard let buffer = try reader.read(frames: count) else {
                            inputStatus.pointee = .endOfStream
                            return nil
                        }
                        inputStatus.pointee = .haveData
                        return buffer
                    } catch {
                        reader.failure = error
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let failure = reader.failure { throw failure }
                if let conversionError { throw conversionError }
                guard status != .error else { throw KaraokeSeparationError.unreadableAudio }
                if output.frameLength > 0 {
                    try writingModelAudio { try outputFile.write(from: output) }
                    written += Int(output.frameLength)
                    emptyPasses = 0
                } else {
                    emptyPasses += 1
                }
                if status == .endOfStream { break }
                guard emptyPasses < 3 else { throw KaraokeSeparationError.unreadableAudio }
            }
        }
        try Task.checkCancellation()
        guard written > 0 else { throw KaraokeSeparationError.unreadableAudio }
        return written
    }

    /// Full-buffer access remains for stem export; separation reads the prepared file by segment.
    nonisolated static func decodeForModel(
        file: KaraokeAudioFile,
        start: TimeInterval?,
        end: TimeInterval?
    ) async throws -> (left: [Float], right: [Float]) {
        let prepared = try await decodeModelAudioFile(file: file, start: start, end: end)
        defer { try? FileManager.default.removeItem(at: prepared.url) }
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let file = try AVAudioFile(forReading: prepared.url)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(prepared.frames)) else {
                throw KaraokeSeparationError.unreadableAudio
            }
            try file.read(into: buffer)
            try Task.checkCancellation()
            guard let channels = buffer.floatChannelData else { throw KaraokeSeparationError.unreadableAudio }
            return (
                left: Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))),
                right: Array(UnsafeBufferPointer(start: channels[1], count: Int(buffer.frameLength)))
            )
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    #if !os(tvOS)
    /// 提前分离只备已经在这台设备上的文件:放在 iCloud 云盘、还没下到本机的不算(不为提前分离整首下载;
    /// 轮到它放时起播会把它下回来,那时再分离)。
    nonisolated static func isReadableWithoutDownload(_ url: URL?) async -> Bool {
        guard let url else { return false }
        let needsDownload = await UbiquitousPlaybackFile.needsDownload(url)
        return !needsDownload
    }

    /// FFmpeg 把这首解码到 44.1 kHz,单声道复制成两路,多声道取前两路;只读 `start`...`end` 那一段。
    /// 读不出来是 `unreadableAudio`,超过 `maximumDuration` 是 `tooLong`,返回写了多少帧。
    nonisolated static func decodeWithFFmpeg(
        url: URL,
        start: TimeInterval?,
        end: TimeInterval?,
        to destination: URL
    ) async throws -> Int {
        let decoder = FFmpegAudioDecoder()
        let info: AudioFileInfo
        do {
            info = try await decoder.fileInfo(for: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plog("🎤 Karaoke: FFmpeg cannot open .\(url.pathExtension.lowercased()) for separation: \(error.localizedDescription)")
            throw KaraokeSeparationError.unreadableAudio
        }
        try Task.checkCancellation()
        let startTime = max(0, start ?? 0)
        let span = end.map { $0 - startTime } ?? (info.duration.isFinite ? info.duration - startTime : 0)
        guard span <= maximumDuration + 1 else { throw KaraokeSeparationError.tooLong }
        let channels: AVAudioChannelCount = info.channelCount == 1 ? 1 : 2
        guard let decodeFormat = AVAudioFormat(standardFormatWithSampleRate: modelSampleRate, channels: channels),
              let targetFormat = AVAudioFormat(standardFormatWithSampleRate: modelSampleRate, channels: 2) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        let maximumFrames = Int((maximumDuration * modelSampleRate).rounded())
        let limit = end.map { max(0, Int((($0 - startTime) * modelSampleRate).rounded())) } ?? maximumFrames + 1
        let outputFile = try AVAudioFile(forWriting: destination, settings: targetFormat.settings)
        let stream = decoder.decode(
            from: url,
            outputFormat: decodeFormat,
            startingAt: startTime > 0 ? startTime : nil,
            onResolveSourceLength: nil
        )
        var written = 0
        do {
            for try await buffer in stream {
                try Task.checkCancellation()
                let frames = min(Int(buffer.frameLength), limit - written)
                guard frames > 0 else { break }
                try outputFile.write(from: stereoModelBuffer(from: buffer, frames: frames, format: targetFormat))
                written += frames
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard written > 0 else {
                plog("🎤 Karaoke: FFmpeg could not decode .\(url.pathExtension.lowercased()) for separation: \(error.localizedDescription)")
                throw KaraokeSeparationError.unreadableAudio
            }
            throw error
        }
        try Task.checkCancellation()
        if end == nil, written > maximumFrames { throw KaraokeSeparationError.tooLong }
        guard written > 0 else { throw KaraokeSeparationError.unreadableAudio }
        plog("🎤 Karaoke: decoded .\(url.pathExtension.lowercased()) through FFmpeg for separation channels=\(info.channelCount) rate=\(Int(info.sampleRate)) frames=\(written)")
        return written
    }

    /// 写进模型输入文件的那一块:双声道、`frames` 帧。本来就是双声道且整块都要时原样交出。
    private nonisolated static func stereoModelBuffer(
        from buffer: AVAudioPCMBuffer,
        frames: Int,
        format: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        if buffer.format == format, Int(buffer.frameLength) == frames { return buffer }
        guard frames > 0,
              let capacity = AVAudioFrameCount(exactly: frames),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let source = buffer.floatChannelData,
              let target = output.floatChannelData,
              buffer.format.channelCount > 0 else {
            throw KaraokeSeparationError.unreadableAudio
        }
        output.frameLength = capacity
        let right = buffer.format.channelCount >= 2 ? 1 : 0
        target[0].update(from: source[0], count: frames)
        target[1].update(from: source[right], count: frames)
        return output
    }
    #endif
}

final class KaraokeModelAudioReader: @unchecked Sendable {
    let stereoFormat: AVAudioFormat
    var failure: Error?
    private let readInput: (AVAudioPCMBuffer, AVAudioFrameCount) throws -> Void
    private let exactLength: Bool
    private let input: AVAudioPCMBuffer
    private let stereo: AVAudioPCMBuffer
    private var remaining: AVAudioFramePosition

    convenience init(file: AVAudioFile, remaining: AVAudioFramePosition) throws {
        try self.init(
            format: file.processingFormat, remaining: remaining,
            exactLength: file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatFLAC
        ) { buffer, count in
            try file.read(into: buffer, frameCount: count)
        }
    }

    convenience init(decoder: SFBAudioEngine.AudioDecoder, remaining: AVAudioFramePosition, exactLength: Bool) throws {
        let source = decoder.processingFormat
        guard let floats = AVAudioFormat.standardFloatPCM(
            sampleRate: source.sampleRate,
            channels: source.channelCount,
            channelLayout: source.channelLayout
        ) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        if source == floats {
            try self.init(format: floats, remaining: remaining, exactLength: exactLength) { buffer, count in
                try decoder.decode(into: buffer, length: count)
            }
        } else {
            // libFLAC 交出的是高位对齐的整数。这里只转样本格式,截取和重采样仍共用同一条路径。
            guard let raw = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8192),
                  let converter = AVAudioConverter(from: source, to: floats) else {
                throw KaraokeSeparationError.unreadableAudio
            }
            try self.init(format: floats, remaining: remaining, exactLength: exactLength) { buffer, count in
                try decoder.decode(into: raw, length: count)
                buffer.frameLength = 0
                if raw.frameLength > 0 { try converter.convert(to: buffer, from: raw) }
            }
        }
    }

    private init(
        format source: AVAudioFormat, remaining: AVAudioFramePosition, exactLength: Bool,
        readInput: @escaping (AVAudioPCMBuffer, AVAudioFrameCount) throws -> Void
    ) throws {
        self.remaining = remaining
        self.exactLength = exactLength
        self.readInput = readInput
        guard let format = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 2),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 8192),
              let stereo = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        stereoFormat = format; self.input = input; self.stereo = stereo
    }

    func read(frames requested: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard remaining > 0 else { return nil }
        let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(min(8192, requested))))
        guard count > 0 else { throw KaraokeSeparationError.unreadableAudio }
        do { try readInput(input, count) }
        catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == Int(kAudioFileEndOfFileError) {
            if exactLength { throw KaraokeSeparationError.unreadableAudio }
            remaining = 0; return nil
        }
        if exactLength && input.frameLength == 0 { throw KaraokeSeparationError.unreadableAudio }
        guard input.frameLength > 0 else { remaining = 0; return nil }
        guard let channels = input.floatChannelData, let output = stereo.floatChannelData else { throw KaraokeSeparationError.unreadableAudio }
        remaining -= AVAudioFramePosition(input.frameLength)
        stereo.frameLength = input.frameLength
        let right = input.format.channelCount >= 2 ? channels[1] : channels[0]
        for index in 0..<Int(input.frameLength) {
            let center: Float = input.format.channelCount > 2 ? channels[2][index] * 0.707 : 0
            output[0][index] = channels[0][index] + center
            output[1][index] = right[index] + center
        }
        return stereo
    }
}
