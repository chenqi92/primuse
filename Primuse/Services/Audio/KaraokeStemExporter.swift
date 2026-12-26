import AVFoundation
import Foundation
import PrimuseKit

/// 把 AI 分离好的伴奏或人声写成一首 WAV 或 M4A(#362),分享出去或存到「文件」里当一首单独的歌用。
///
/// 人声直接取缓存里的人声轨;伴奏把原曲按分离时同一种解码重新解一遍,再减去人声轨
/// (`KaraokeStemExportPolicy`)。只认分离好的歌:分离要整首跑一遍模型,在卡拉OK舞台上做。
enum KaraokeStemExporter {
    enum Phase: Equatable, Sendable {
        case fetchingAudio
        case writing
    }

    enum Failure: LocalizedError {
        case notSeparated
        case unreadableAudio

        var errorDescription: String? {
            switch self {
            case .notSeparated: String(localized: "karaoke_export_error_not_separated")
            case .unreadableAudio: String(localized: "clip_export_error_unreadable")
            }
        }
    }

    /// 这部分在菜单里和文件名里的叫法。
    static func label(for part: KaraokeStemExportPolicy.Part) -> String {
        switch part {
        case .instrumental: String(localized: "karaoke_export_part_instrumental")
        case .vocals: String(localized: "karaoke_export_part_vocals")
        }
    }

    /// 菜单里各格式的叫法。
    static func title(for format: KaraokeStemExportPolicy.Format) -> String {
        switch format {
        case .wav: String(localized: "karaoke_export_format_wav")
        case .m4a: String(localized: "karaoke_export_format_m4a")
        }
    }

    /// 写出 `song` 的伴奏或人声,返回临时目录里的文件。全程按块流式读写,不把整首歌放进内存。
    @MainActor
    static func export(
        song: Song,
        part: KaraokeStemExportPolicy.Part,
        format: KaraokeStemExportPolicy.Format,
        sourceManager: SourceManager,
        onPhase: @escaping @MainActor (Phase) -> Void
    ) async throws -> URL {
        let separation = KaraokeSeparationService.shared
        guard separation.state(for: song) == .ready else { throw Failure.notSeparated }
        AudioClipExporter.removeStaleExports()
        let stemURL = KaraokeSeparationService.stemURL(for: song)
        let stemValid = await Task.detached(priority: .userInitiated) {
            (try? Data(contentsOf: stemURL, options: .mappedIfSafe))
                .flatMap { KaraokeStemFile.header(of: $0) }
                .map { $0.sampleRate > 0 && $0.frames > 0 } ?? false
        }.value
        guard stemValid else { throw Failure.notSeparated }
        try Task.checkCancellation()

        let sampleRate = KaraokeSeparationService.modelSampleRate
        onPhase(part == .instrumental ? .fetchingAudio : .writing)
        let preparedMix: KaraokeModelAudioFile?
        if part == .instrumental {
            let file = try await KaraokeSeparationService.sourceAudioFile(for: song, sourceManager: sourceManager)
            do {
                preparedMix = try await KaraokeSeparationService.decodeModelAudioFile(
                    file: file,
                    start: song.cueStartTime,
                    end: song.cueEndTime
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure.unreadableAudio
            }
            try Task.checkCancellation()
            onPhase(.writing)
        } else {
            preparedMix = nil
        }
        defer {
            if let preparedMix { try? FileManager.default.removeItem(at: preparedMix.url) }
        }
        try Task.checkCancellation()
        let fileName = KaraokeStemExportPolicy.fileName(
            title: song.title,
            artist: song.artistName,
            partLabel: label(for: part),
            format: format
        )
        let mixURL = preparedMix?.url
        return try await Task.detached(priority: .userInitiated) {
            try streamExport(
                stemURL: stemURL,
                mixURL: mixURL,
                sampleRate: sampleRate,
                format: format,
                fileName: fileName
            )
        }.value
    }

    /// Streams `.kvst` (and optional prepared 44.1 kHz stereo mix file for instrumental subtraction)
    /// into the output audio file using fixed 8,192-frame working buffers.
    nonisolated static func streamExport(
        stemURL: URL,
        mixURL: URL?,
        sampleRate: Double,
        format: KaraokeStemExportPolicy.Format,
        fileName: String
    ) throws -> URL {
        let stemReader = try StreamingStemReader(url: stemURL, targetSampleRate: sampleRate)
        let mixFile = try mixURL.map { try AVAudioFile(forReading: $0) }
        let directory = AudioClipExporter.exportDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(fileName)
        var keepsFile = false
        defer { if !keepsFile { try? FileManager.default.removeItem(at: directory) } }

        let chunkFrames = 8_192
        var writtenFrames = 0
        do {
            let output = try makeOutputFile(at: destination, sampleRate: sampleRate, format: format)
            defer { output.close() }
            guard let vocalBuffer = AVAudioPCMBuffer(
                pcmFormat: output.processingFormat,
                frameCapacity: AVAudioFrameCount(chunkFrames)
            ) else { throw Failure.unreadableAudio }

            if let mixFile {
                guard let mixBuffer = AVAudioPCMBuffer(
                    pcmFormat: output.processingFormat,
                    frameCapacity: AVAudioFrameCount(chunkFrames)
                ) else { throw Failure.unreadableAudio }
                var mixRemaining = Int(mixFile.length)
                while mixRemaining > 0 {
                    try Task.checkCancellation()
                    let request = min(chunkFrames, mixRemaining)
                    let vocalCount = try stemReader.read(frames: request, into: vocalBuffer)
                    guard vocalCount > 0 else { break }
                    mixBuffer.frameLength = 0
                    try mixFile.read(into: mixBuffer, frameCount: AVAudioFrameCount(vocalCount))
                    let count = min(Int(mixBuffer.frameLength), vocalCount)
                    guard count > 0,
                          let mixChannels = mixBuffer.floatChannelData,
                          let vocalChannels = vocalBuffer.floatChannelData else { break }
                    KaraokeStemExportPolicy.subtractVocals(vocalChannels[0], from: mixChannels[0], count: count)
                    KaraokeStemExportPolicy.subtractVocals(vocalChannels[1], from: mixChannels[1], count: count)
                    mixBuffer.frameLength = AVAudioFrameCount(count)
                    try output.write(from: mixBuffer)
                    writtenFrames += count
                    mixRemaining -= count
                }
            } else {
                while true {
                    try Task.checkCancellation()
                    let count = try stemReader.read(frames: chunkFrames, into: vocalBuffer)
                    guard count > 0 else { break }
                    vocalBuffer.frameLength = AVAudioFrameCount(count)
                    try output.write(from: vocalBuffer)
                    writtenFrames += count
                }
            }
        }

        guard writtenFrames > 0 else { throw Failure.unreadableAudio }
        // 写进去的要读得回来,长度对得上才交出去。
        let expected = Double(writtenFrames) / sampleRate
        let check = try AVAudioFile(forReading: destination)
        let encoded = check.fileFormat.sampleRate > 0 ? Double(check.length) / check.fileFormat.sampleRate : 0
        guard AudioClipExportPolicy.writtenLengthIsComplete(expected: expected, actual: encoded) else {
            plog(String(format: "🎤 Karaoke: stem export encoded %.2fs of %.2fs", encoded, expected))
            throw Failure.unreadableAudio
        }
        keepsFile = true
        plog(String(format: "🎤 Karaoke: exported %@ (%.1fs)", fileName, encoded))
        return destination
    }

    private final class StreamingStemReader: @unchecked Sendable {
        private let data: Data
        private let totalFrames: Int
        private let chunkCapacity: AVAudioFrameCount = 8_192
        private var sourceOffset = 0
        private var converter: AVAudioConverter?
        private var sourceBuffer: AVAudioPCMBuffer?
        private var staging: AVAudioPCMBuffer?
        private var stagingOffset = 0
        private var stagingCount = 0
        private var reachedEOF = false
        private var failure: Error?

        init(url: URL, targetSampleRate: Double) throws {
            let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
            guard let header = KaraokeStemFile.header(of: mapped),
                  header.sampleRate > 0, header.frames > 0,
                  let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: header.sampleRate, channels: 2),
                  let targetFormat = AVAudioFormat(standardFormatWithSampleRate: targetSampleRate, channels: 2) else {
                throw Failure.notSeparated
            }
            data = mapped
            totalFrames = header.frames
            if abs(header.sampleRate - targetSampleRate) >= 0.5 {
                guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
                      let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkCapacity),
                      let staging = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkCapacity) else {
                    throw Failure.unreadableAudio
                }
                self.converter = converter
                self.sourceBuffer = sourceBuffer
                self.staging = staging
            }
        }

        func read(frames requested: Int, into destination: AVAudioPCMBuffer) throws -> Int {
            guard requested > 0, let destChannels = destination.floatChannelData else { return 0 }
            let limit = min(requested, Int(destination.frameCapacity))
            if converter == nil {
                let count = min(limit, totalFrames - sourceOffset)
                guard count > 0 else {
                    destination.frameLength = 0
                    return 0
                }
                guard KaraokeStemFile.readFrames(
                    data,
                    range: sourceOffset..<(sourceOffset + count),
                    left: destChannels[0],
                    right: destChannels[1]
                ) else { throw Failure.unreadableAudio }
                sourceOffset += count
                destination.frameLength = AVAudioFrameCount(count)
                return count
            }

            var copied = 0
            while copied < limit {
                if stagingOffset < stagingCount, let stagingChannels = staging?.floatChannelData {
                    let take = min(limit - copied, stagingCount - stagingOffset)
                    (destChannels[0] + copied).update(from: stagingChannels[0] + stagingOffset, count: take)
                    (destChannels[1] + copied).update(from: stagingChannels[1] + stagingOffset, count: take)
                    stagingOffset += take
                    copied += take
                    continue
                }
                if reachedEOF { break }
                try refillStaging()
            }
            destination.frameLength = AVAudioFrameCount(copied)
            return copied
        }

        private func refillStaging() throws {
            guard let converter, let sourceBuffer, let staging else {
                reachedEOF = true
                return
            }
            var emptyPasses = 0
            while true {
                try Task.checkCancellation()
                staging.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: staging, error: &conversionError) { count, inputStatus in
                    guard self.sourceOffset < self.totalFrames,
                          let srcChannels = sourceBuffer.floatChannelData else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    let take = min(self.totalFrames - self.sourceOffset, Int(min(self.chunkCapacity, count)))
                    guard take > 0, KaraokeStemFile.readFrames(
                        self.data,
                        range: self.sourceOffset..<(self.sourceOffset + take),
                        left: srcChannels[0],
                        right: srcChannels[1]
                    ) else {
                        self.failure = Failure.unreadableAudio
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    sourceBuffer.frameLength = AVAudioFrameCount(take)
                    self.sourceOffset += take
                    inputStatus.pointee = .haveData
                    return sourceBuffer
                }
                if let failure { throw failure }
                if let conversionError { throw conversionError }
                guard status != .error else { throw Failure.unreadableAudio }
                if staging.frameLength > 0 {
                    stagingOffset = 0
                    stagingCount = Int(staging.frameLength)
                    if status == .endOfStream { reachedEOF = true }
                    return
                }
                if status == .endOfStream {
                    stagingOffset = 0
                    stagingCount = 0
                    reachedEOF = true
                    return
                }
                emptyPasses += 1
                guard emptyPasses < 3 else { throw Failure.unreadableAudio }
            }
        }
    }

    private static func makeOutputFile(
        at url: URL,
        sampleRate: Double,
        format: KaraokeStemExportPolicy.Format
    ) throws -> AVAudioFile {
        switch format {
        case .m4a:
            return try AudioClipExporter.makeOutputFile(at: url, sampleRate: sampleRate, channelCount: 2)
        case .wav:
            // 文件里是 16 位整数,写入时由浮点转过去。
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            return try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        }
    }
}
