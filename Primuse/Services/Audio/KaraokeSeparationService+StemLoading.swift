import AVFoundation
import Darwin
import Foundation
import PrimuseKit

// 分离缓存人声轨的流式读取与按需重采样:
// - 44.1 kHz 与高于 48 kHz 的高采样率 DAC(88.2/96/176.4/192/384 kHz)直接以文件映射方式保留原始 44.1 kHz 人声轨,
//   绝不把整首人声上采样成 350–1,400 MiB 的堆内存;渲染单元与对齐按比例实时重采样。
// - 48 kHz 整首通过 8,192 帧分块流式重采样写入即删临时文件并只读映射,避免常驻匿名脏页。

extension KaraokeSeparationService {
    /// Caps stored stem PCM at 48 kHz so high-rate USB DAC graphs (> 48 kHz) keep
    /// the native 44.1 kHz stem instead of upsampling a full track into RAM.
    nonisolated static func stemStorageSampleRate(
        for graphSampleRate: Double,
        nativeRate: Double = modelSampleRate
    ) -> Double {
        guard graphSampleRate.isFinite, graphSampleRate > 0 else { return nativeRate }
        if graphSampleRate > 48_000.5 {
            return nativeRate
        }
        return graphSampleRate
    }

    #if !os(tvOS)
    /// Read a complete track or a published interval for the playback graph's rate.
    func loadStem(
        for song: Song, graphSampleRate: Double, preview: KaraokeStemFile.Preview? = nil
    ) async -> KaraokeStemTrack? {
        let url = Self.stemURL(for: song)
        let task = Task.detached(priority: .userInitiated) { () -> KaraokeStemTrack? in
            do {
                guard graphSampleRate.isFinite, graphSampleRate > 0 else { return nil }
                // 记下最近用过:缓存超上限时从最久没用的删起(`trimCache`)。
                if preview == nil {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                }
                try Task.checkCancellation()

                if preview == nil {
                    let mapped = try NSData(contentsOf: url, options: .mappedIfSafe)
                    guard let header = KaraokeStemFile.header(of: mapped as Data),
                          header.sampleRate > 0, header.frames > 0 else { return nil }
                    let storageRate = Self.stemStorageSampleRate(for: graphSampleRate, nativeRate: header.sampleRate)
                    #if _endian(little)
                    if abs(storageRate - header.sampleRate) < 0.5 {
                        return KaraokeStemTrack(
                            mappedData: mapped,
                            byteOffset: KaraokeStemFile.payloadByteOffset,
                            frames: header.frames,
                            sampleRate: header.sampleRate,
                            graphSampleRate: graphSampleRate
                        )
                    }
                    #endif
                    let reader = try KaraokeStemPCMReader(data: mapped as Data)
                    let capacity = Int(ceil(Double(reader.frames) * storageRate / reader.sampleRate)) + 4_096
                    return try KaraokeStemTrack.makeMappedResampled(
                        sampleRate: storageRate,
                        graphSampleRate: graphSampleRate,
                        frameCapacity: capacity
                    ) { emitChunk in
                        var scratch = [Int16](repeating: 0, count: 8_192 * 2)
                        return try Self.readStemPCM(reader, sampleRate: storageRate) { left, right, count in
                            if scratch.count < count * 2 {
                                scratch = [Int16](repeating: 0, count: count * 2)
                            }
                            for index in 0..<count {
                                scratch[index * 2] = Int16(max(-32_768, min(32_767, (left[index] * 32_767).rounded())))
                                scratch[index * 2 + 1] = Int16(max(-32_768, min(32_767, (right[index] * 32_767).rounded())))
                            }
                            try scratch.withUnsafeBufferPointer { buffer in
                                try emitChunk(UnsafeBufferPointer(rebasing: buffer.prefix(count * 2)))
                            }
                        }
                    }
                }

                let reader = try KaraokeStemPCMReader(url: url, preview: preview)
                let storageRate = Self.stemStorageSampleRate(for: graphSampleRate, nativeRate: reader.sampleRate)
                let capacity = Int(ceil(Double(reader.frames) * storageRate / reader.sampleRate)) + 4_096
                return try KaraokeStemTrack(
                    sampleRate: storageRate,
                    graphSampleRate: graphSampleRate,
                    frameCapacity: capacity,
                    preview: preview
                ) { storage in
                    var offset = 0
                    return try Self.readStemPCM(reader, sampleRate: storageRate) { left, right, count in
                        guard offset + count <= capacity else { throw KaraokeSeparationError.unreadableAudio }
                        for index in 0..<count {
                            storage[(offset + index) * 2] = Int16(max(-32_768, min(32_767, (left[index] * 32_767).rounded())))
                            storage[(offset + index) * 2 + 1] = Int16(max(-32_768, min(32_767, (right[index] * 32_767).rounded())))
                        }
                        offset += count
                    }
                }
            } catch { return nil }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
    #endif

    func loadStemSamples(for song: Song, graphSampleRate: Double) async -> (left: [Float], right: [Float])? {
        let url = Self.stemURL(for: song)
        let task = Task.detached(priority: .userInitiated) { () -> (left: [Float], right: [Float])? in
            do {
                let reader = try KaraokeStemPCMReader(url: url)
                guard graphSampleRate.isFinite, graphSampleRate > 0 else { return nil }
                let capacity = Int(ceil(Double(reader.frames) * graphSampleRate / reader.sampleRate)) + 4_096
                var left: [Float] = [], right: [Float] = []
                left.reserveCapacity(capacity)
                right.reserveCapacity(capacity)
                _ = try Self.readStemPCM(reader, sampleRate: graphSampleRate) { l, r, count in
                    left.append(contentsOf: UnsafeBufferPointer(start: l, count: count))
                    right.append(contentsOf: UnsafeBufferPointer(start: r, count: count))
                }
                return (left, right)
            } catch { return nil }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    nonisolated static func readStemPCM(
        _ reader: KaraokeStemPCMReader,
        sampleRate: Double,
        consume: (UnsafePointer<Float>, UnsafePointer<Float>, Int) throws -> Void
    ) throws -> Int {
        var written = 0
        func emit(_ buffer: AVAudioPCMBuffer) throws {
            try Task.checkCancellation()
            guard let channels = buffer.floatChannelData else { throw KaraokeSeparationError.unreadableAudio }
            try consume(channels[0], channels[1], Int(buffer.frameLength))
            written += Int(buffer.frameLength)
        }
        if abs(reader.sampleRate - sampleRate) < 0.5 {
            while let buffer = try reader.read(frames: 8_192) { try emit(buffer) }
        } else {
            guard let target = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
                  let converter = AVAudioConverter(from: reader.format, to: target),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8_192) else {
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
                    try emit(output)
                    emptyPasses = 0
                } else {
                    emptyPasses += 1
                }
                if status == .endOfStream { break }
                guard emptyPasses < 3 else { throw KaraokeSeparationError.unreadableAudio }
            }
        }
        return written
    }
}

final class KaraokeStemPCMReader: @unchecked Sendable {
    let format: AVAudioFormat
    let frames: Int
    let sampleRate: Double
    var failure: Error?
    private let data: Data
    private let buffer: AVAudioPCMBuffer
    private var offset = 0

    convenience init(url: URL, preview: KaraokeStemFile.Preview? = nil) throws {
        let data = try preview?.read() ?? Data(contentsOf: url, options: .mappedIfSafe)
        try self.init(data: data)
    }

    init(data: Data) throws {
        guard let header = KaraokeStemFile.header(of: data), header.sampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: header.sampleRate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        self.data = data
        self.format = format
        self.buffer = buffer
        frames = header.frames
        sampleRate = header.sampleRate
    }

    func read(frames requested: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard offset < frames else { return nil }
        let count = min(frames - offset, Int(min(8_192, requested)))
        guard count > 0, let channels = buffer.floatChannelData,
              KaraokeStemFile.readFrames(
                data,
                range: offset..<(offset + count),
                left: channels[0],
                right: channels[1]
              ) else {
            throw KaraokeSeparationError.unreadableAudio
        }
        buffer.frameLength = AVAudioFrameCount(count)
        offset += count
        return buffer
    }
}

#if !os(tvOS)
// MARK: - 对齐(卡拉OK舞台与伴唱共用)

/// 一次对齐的结果:人声轨在哪儿,以及播放信号里含了多少倍的它(`KaraokeStemAligner.gain`)。
struct KaraokeStemAlignmentResult: Sendable {
    let match: KaraokeStemAligner.Match
    let gain: Double?

    /// 在主线程外算:互相关要做几次长 FFT。
    /// 当 `liveSampleRate` 高于人声轨存储采样率(例如 96/192 kHz DAC 对 44.1 kHz 人声轨)时,
    /// 只把这小段 live 窗口降采样到 `track.sampleRate`,保持人声轨本身零上采样。
    static func compute(
        track: KaraokeStemTrack,
        live: [Float],
        liveSampleRate: Double? = nil,
        windowLength: Int,
        predictedIndex: Int,
        radius: Int
    ) async -> KaraokeStemAlignmentResult? {
        await Task.detached(priority: .utility) { () -> KaraokeStemAlignmentResult? in
            let preparedLive: [Float]
            if let sourceRate = liveSampleRate, abs(sourceRate - track.sampleRate) >= 0.5 {
                guard let resampled = Self.resampleMonoWindow(live, from: sourceRate, to: track.sampleRate),
                      resampled.count >= 64 else { return nil }
                preparedLive = resampled
            } else {
                preparedLive = live
            }
            let effectiveWindow = preparedLive.count
            guard let range = KaraokeStemAligner.searchRange(
                stemLength: track.frames,
                windowLength: effectiveWindow,
                predictedIndex: predictedIndex - track.firstFrame,
                radius: radius
            ) else { return nil }
            let excerpt = track.monoExcerpt(range)
            guard var match = KaraokeStemAligner.match(
                live: preparedLive,
                excerpt: excerpt,
                excerptStart: range.lowerBound
            ) else { return nil }
            let gain = KaraokeStemAligner.gain(
                live: preparedLive,
                excerpt: excerpt,
                excerptStart: range.lowerBound,
                stemIndex: match.stemIndex
            )
            match.stemIndex += track.firstFrame
            return KaraokeStemAlignmentResult(match: match, gain: gain)
        }.value
    }

    private static func resampleMonoWindow(
        _ samples: [Float],
        from sourceRate: Double,
        to targetRate: Double
    ) -> [Float]? {
        guard !samples.isEmpty, sourceRate.isFinite, sourceRate > 0, targetRate.isFinite, targetRate > 0,
              let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: sourceRate, channels: 1),
              let targetFormat = AVAudioFormat(standardFormatWithSampleRate: targetRate, channels: 1),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 8_192),
              let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8_192) else {
            return nil
        }
        var result: [Float] = []
        result.reserveCapacity(Int(ceil(Double(samples.count) * targetRate / sourceRate)) + 128)
        var readOffset = 0
        var emptyPasses = 0
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, inputStatus in
                guard readOffset < samples.count, let channel = input.floatChannelData?[0] else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let count = min(samples.count - readOffset, Int(min(input.frameCapacity, requested)))
                samples.withUnsafeBufferPointer { raw in
                    guard let base = raw.baseAddress else { return }
                    channel.update(from: base + readOffset, count: count)
                }
                input.frameLength = AVAudioFrameCount(count)
                readOffset += count
                inputStatus.pointee = .haveData
                return input
            }
            if error != nil || status == .error { return nil }
            if output.frameLength > 0, let out = output.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: out, count: Int(output.frameLength)))
                emptyPasses = 0
            } else {
                emptyPasses += 1
            }
            if status == .endOfStream { break }
            guard emptyPasses < 3 else { return nil }
        }
        return result.isEmpty ? nil : result
    }
}

extension KaraokeStemGainEstimator {
    /// 舞台与伴唱共用,取法见 `scale(replayGainEnabled:exactGain:)`。
    @MainActor
    func scale(appliesTo player: AudioPlayerService) -> Double {
        scale(replayGainEnabled: player.playbackSettings.replayGainEnabled, exactGain: player.karaokeStemProgramGain)
    }
}
#endif
