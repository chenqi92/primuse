@preconcurrency import AVFoundation
import AudioToolbox
import Darwin
import Foundation
import PrimuseKit

/// 喂给 AVAudioConverter 的一份输入: 交出一次, 之后回 `.noDataNow`(流的结尾回 `.endOfStream`)。
private final class ProgressiveConverterFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioBuffer?
    private let endOfStream: Bool

    init(_ buffer: AVAudioBuffer?, endOfStream: Bool) {
        self.buffer = buffer
        self.endOfStream = endOfStream
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.withLock {
            if let buffer {
                self.buffer = nil
                status.pointee = .haveData
                return buffer
            }
            status.pointee = endOfStream ? .endOfStream : .noDataNow
            return nil
        }
    }
}

/// 按到达顺序喂进来的流式转码字节(MP3 / ADTS AAC / Ogg Opus) → 播放图要的 PCM。
final class ProgressiveAudioFrameDecoder {
    private static let outputFrameCapacity: AVAudioFrameCount = 8_192

    private enum Backend {
        case audioFileStream
        case oggOpus
    }

    private let outputFormat: AVAudioFormat
    private let fileExtension: String
    private let backend: Backend
    private let defaultFramesPerPacket: UInt32
    private var streamID: AudioFileStreamID?
    private var sourceDescription = AudioStreamBasicDescription()
    private var compressedFormat: AVAudioFormat?
    private var decodedFormat: AVAudioFormat?
    private var codec: AVAudioConverter?
    private var resampler: AVAudioConverter?
    private var configurationError: (any Error)?
    private var pendingBytes = Data()
    private var pendingDescriptions: [AudioStreamPacketDescription] = []
    /// 第一帧之前的字节数(ID3 标签或 Ogg Opus 头/注释页等)。
    private var streamAudioDataOffset: Int64 = 0
    private var decodedPacketBytes: Int64 = 0
    private var decodedPacketCount: Int64 = 0
    private var decodedSourceFrames: Int64 = 0

    // MARK: - Ogg Opus 状态

    private var opusDemuxer = OggOpusProgressiveDemuxer()
    private var remainingOpusPreSkip = 0
    private var opusLinearGain: Float = 1
    private var rawDecodedOpus48kFrames: Int64 = 0
    private var emittedOpus48kFrames: Int64 = 0
    private var eosMaxValidOpus48kFrames: Int64?

    var audioDataOffset: Int64 {
        switch backend {
        case .audioFileStream:
            streamAudioDataOffset
        case .oggOpus:
            opusDemuxer.audioDataOffset
        }
    }

    var hasProducedAudio: Bool {
        switch backend {
        case .audioFileStream:
            decodedSourceFrames > 0
        case .oggOpus:
            emittedOpus48kFrames > 0
        }
    }

    /// 播放每秒用掉多少字节, 按已经解出的帧算。
    var audioBytesPerSecond: Double? {
        switch backend {
        case .audioFileStream:
            let seconds = Double(decodedPacketCount) * Double(framesPerPacket) / sourceDescription.mSampleRate
            guard decodedPacketCount > 0, seconds.isFinite, seconds > 0 else { return nil }
            return Double(decodedPacketBytes) / seconds
        case .oggOpus:
            let seconds = Double(rawDecodedOpus48kFrames) / 48_000.0
            guard rawDecodedOpus48kFrames > 0,
                  opusDemuxer.audioContainerBytes > 0,
                  seconds.isFinite,
                  seconds > 0 else { return nil }
            return Double(opusDemuxer.audioContainerBytes) / seconds
        }
    }

    private var framesPerPacket: UInt32 {
        sourceDescription.mFramesPerPacket > 0 ? sourceDescription.mFramesPerPacket : defaultFramesPerPacket
    }

    init(outputFormat: AVAudioFormat, fileExtension: String) throws {
        self.outputFormat = outputFormat
        let normalized = fileExtension.lowercased()
        self.fileExtension = normalized.isEmpty ? "mp3" : normalized
        if normalized == "opus" {
            self.backend = .oggOpus
            self.defaultFramesPerPacket = 960
            return
        }

        self.backend = .audioFileStream
        let fileTypeHint: AudioFileTypeID = normalized == "aac" ? kAudioFileAAC_ADTSType : kAudioFileMP3Type
        self.defaultFramesPerPacket = normalized == "aac" ? 1_024 : 1_152
        var opened: AudioFileStreamID?
        let status = AudioFileStreamOpen(
            Unmanaged.passUnretained(self).toOpaque(),
            { clientData, _, propertyID, _ in
                Unmanaged<ProgressiveAudioFrameDecoder>.fromOpaque(clientData)
                    .takeUnretainedValue()
                    .streamReported(propertyID)
            },
            { clientData, byteCount, packetCount, data, descriptions in
                let packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>? = descriptions
                Unmanaged<ProgressiveAudioFrameDecoder>.fromOpaque(clientData)
                    .takeUnretainedValue()
                    .streamDelivered(
                        byteCount: byteCount,
                        packetCount: packetCount,
                        data: data,
                        descriptions: packetDescriptions
                    )
            },
            fileTypeHint,
            &opened
        )
        guard status == noErr, let opened else {
            throw AudioDecoderError.decodingFailed("AudioFileStreamOpen failed: \(status)")
        }
        streamID = opened
    }

    deinit {
        if let streamID { AudioFileStreamClose(streamID) }
    }

    func decode(_ chunk: Data) throws -> [AVAudioPCMBuffer] {
        guard !chunk.isEmpty else { return [] }
        switch backend {
        case .audioFileStream:
            guard let streamID else { return [] }
            let status = chunk.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return noErr }
                return AudioFileStreamParseBytes(streamID, UInt32(raw.count), base, [])
            }
            if let configurationError { throw configurationError }
            guard status == noErr else {
                throw AudioDecoderError.decodingFailed("AudioFileStreamParseBytes failed: \(status)")
            }
            return try decodePendingPackets()
        case .oggOpus:
            return try decodeOpusChunk(chunk)
        }
    }

    /// 流结束: 把解码器和重采样里压着的尾巴都倒出来。
    func finish() throws -> [AVAudioPCMBuffer] {
        guard let codec, let decodedFormat else { return [] }
        switch backend {
        case .audioFileStream:
            var outputs = try resampled(Self.run(codec, input: nil, endOfStream: true, outputFormat: decodedFormat))
            if let resampler {
                outputs += try Self.run(resampler, input: nil, endOfStream: true, outputFormat: outputFormat)
            }
            return outputs
        case .oggOpus:
            if let resampler {
                return try Self.run(resampler, input: nil, endOfStream: true, outputFormat: outputFormat)
            }
            return []
        }
    }

    // MARK: - AudioFileStream (MP3 / ADTS AAC)

    fileprivate func streamReported(_ propertyID: AudioFileStreamPropertyID) {
        guard let streamID else { return }
        switch propertyID {
        case kAudioFileStreamProperty_DataOffset:
            var offset: Int64 = 0
            var size = UInt32(MemoryLayout<Int64>.size)
            if AudioFileStreamGetProperty(streamID, propertyID, &size, &offset) == noErr {
                streamAudioDataOffset = max(0, offset)
            }
        case kAudioFileStreamProperty_ReadyToProducePackets:
            configureAudioFileStreamDecoder(streamID)
        default:
            break
        }
    }

    fileprivate func streamDelivered(
        byteCount: UInt32,
        packetCount: UInt32,
        data: UnsafeRawPointer,
        descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard packetCount > 0 else { return }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        if let descriptions {
            for index in 0..<Int(packetCount) {
                var description = descriptions[index]
                let start = Int(description.mStartOffset)
                let size = Int(description.mDataByteSize)
                guard size > 0, start >= 0, start <= Int(byteCount) - size else { continue }
                description.mStartOffset = Int64(pendingBytes.count)
                pendingBytes.append(bytes + start, count: size)
                pendingDescriptions.append(description)
            }
        } else {
            let packetSize = Int(sourceDescription.mBytesPerPacket)
            guard packetSize > 0 else { return }
            for index in 0..<Int(packetCount) where (index + 1) * packetSize <= Int(byteCount) {
                pendingDescriptions.append(AudioStreamPacketDescription(
                    mStartOffset: Int64(pendingBytes.count),
                    mVariableFramesInPacket: 0,
                    mDataByteSize: UInt32(packetSize)
                ))
                pendingBytes.append(bytes + index * packetSize, count: packetSize)
            }
        }
    }

    /// `AVAudioCompressedBuffer` 前置条件仅接受压缩数据包格式;
    /// 线性 PCM、`aLaw`、`uLaw` 等非压缩格式传入会触发未捕获的 `NSInvalidArgumentException`,
    /// 此处提前拒绝并交回完整文件解码器兜底。
    nonisolated static func supportsCompressedPacketBuffer(
        _ description: AudioStreamBasicDescription,
        format: AVAudioFormat
    ) -> Bool {
        guard description.mSampleRate > 0,
              description.mChannelsPerFrame > 0,
              format.commonFormat == .otherFormat,
              !format.isStandard else {
            return false
        }
        switch description.mFormatID {
        case kAudioFormatLinearPCM,
             kAudioFormatALaw,
             kAudioFormatULaw,
             kAudioFormat60958AC3,
             kAudioFormatTimeCode,
             kAudioFormatMIDIStream,
             kAudioFormatParameterValueStream:
            return false
        default:
            return true
        }
    }

    private func configureAudioFileStreamDecoder(_ streamID: AudioFileStreamID) {
        guard codec == nil, configurationError == nil else { return }
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_DataFormat, &size, &description) == noErr,
              description.mSampleRate > 0, description.mChannelsPerFrame > 0,
              let compressed = AVAudioFormat(streamDescription: &description),
              Self.supportsCompressedPacketBuffer(description, format: compressed) else {
            configurationError = AudioDecoderError.unsupportedFormat(fileExtension)
            return
        }
        var magicCookie: Data?
        var cookieSize: UInt32 = 0
        if AudioFileStreamGetPropertyInfo(streamID, kAudioFileStreamProperty_MagicCookieData, &cookieSize, nil) == noErr,
           cookieSize > 0 {
            var cookie = Data(count: Int(cookieSize))
            let status = cookie.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_MagicCookieData, &cookieSize, base)
            }
            if status == noErr { magicCookie = cookie }
        }
        do {
            try installConverters(
                compressedFormat: compressed,
                sourceSampleRate: description.mSampleRate,
                sourceChannels: description.mChannelsPerFrame,
                magicCookie: magicCookie,
                disableCodecPriming: false
            )
            sourceDescription = description
        } catch {
            configurationError = error
        }
    }

    /// 每批帧数控制在输出缓冲装得下的范围内, 解码器每次都把这一批吃完。
    private func decodePendingPackets() throws -> [AVAudioPCMBuffer] {
        guard !pendingDescriptions.isEmpty else { return [] }
        defer {
            pendingBytes.removeAll(keepingCapacity: true)
            pendingDescriptions.removeAll(keepingCapacity: true)
        }
        guard let codec, let compressedFormat, let decodedFormat else {
            throw configurationError ?? AudioDecoderError.unsupportedFormat(fileExtension)
        }
        let packetsPerBatch = max(1, Int(Self.outputFrameCapacity / framesPerPacket))
        var outputs: [AVAudioPCMBuffer] = []
        var first = 0
        while first < pendingDescriptions.count {
            let last = min(first + packetsPerBatch, pendingDescriptions.count)
            let batch = Array(pendingDescriptions[first..<last])
            let byteStart = Int(batch[0].mStartOffset)
            let byteEnd = batch.reduce(byteStart) { max($0, Int($1.mStartOffset) + Int($1.mDataByteSize)) }
            let largestPacket = batch.reduce(0) { max($0, Int($1.mDataByteSize)) }
            let maxPacketSize = max(Int(sourceDescription.mBytesPerPacket), largestPacket)
            guard !batch.isEmpty,
                  maxPacketSize > 0,
                  Self.supportsCompressedPacketBuffer(sourceDescription, format: compressedFormat),
                  byteStart >= 0,
                  byteEnd > byteStart,
                  byteEnd <= pendingBytes.count else {
                throw AudioDecoderError.decodingFailed("Invalid compressed packet batch")
            }
            let input = AVAudioCompressedBuffer(
                format: compressedFormat,
                packetCapacity: AVAudioPacketCount(batch.count),
                maximumPacketSize: maxPacketSize
            )
            guard byteEnd - byteStart <= Int(input.byteCapacity) else {
                throw AudioDecoderError.decodingFailed("Compressed packet batch exceeds buffer capacity")
            }
            pendingBytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                input.data.copyMemory(from: base + byteStart, byteCount: byteEnd - byteStart)
            }
            if let target = input.packetDescriptions {
                for (index, description) in batch.enumerated() {
                    var rebased = description
                    rebased.mStartOffset = description.mStartOffset - Int64(byteStart)
                    target[index] = rebased
                }
            }
            input.packetCount = AVAudioPacketCount(batch.count)
            input.byteLength = UInt32(byteEnd - byteStart)
            let decoded = try Self.run(codec, input: input, endOfStream: false, outputFormat: decodedFormat)
            decodedPacketCount += Int64(batch.count)
            decodedPacketBytes += Int64(batch.reduce(0) { $0 + Int($1.mDataByteSize) })
            outputs += try resampled(decoded)
            first = last
        }
        return outputs
    }

    // MARK: - Ogg Opus 渐进解码

    private func decodeOpusChunk(_ chunk: Data) throws -> [AVAudioPCMBuffer] {
        let batch = try opusDemuxer.push(chunk)
        if let header = batch.header {
            try configureOpusDecoder(header)
        }
        if let totalValid = batch.totalValidSamples48kHz {
            eosMaxValidOpus48kFrames = totalValid
        }
        guard batch.packets.contains(where: { !$0.data.isEmpty }) else { return [] }
        guard let codec, let compressedFormat, let decodedFormat,
              Self.supportsCompressedPacketBuffer(compressedFormat.streamDescription.pointee, format: compressedFormat) else {
            throw AudioDecoderError.unsupportedFormat(fileExtension)
        }

        var decoded48k: [AVAudioPCMBuffer] = []
        var packetIndex = 0
        while packetIndex < batch.packets.count {
            guard let output = AVAudioPCMBuffer(pcmFormat: decodedFormat, frameCapacity: Self.outputFrameCapacity) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            var conversionError: NSError?
            let status = codec.convert(to: output, error: &conversionError) { requestedPackets, inputStatus in
                while packetIndex < batch.packets.count, batch.packets[packetIndex].data.isEmpty {
                    packetIndex += 1
                }
                guard requestedPackets > 0, packetIndex < batch.packets.count else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                let packet = batch.packets[packetIndex]
                packetIndex += 1
                let input = AVAudioCompressedBuffer(
                    format: compressedFormat,
                    packetCapacity: 1,
                    maximumPacketSize: packet.data.count
                )
                packet.data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    input.data.copyMemory(from: base, byteCount: packet.data.count)
                }
                input.packetDescriptions?[0] = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: UInt32(packet.sampleCount48kHz),
                    mDataByteSize: UInt32(packet.data.count)
                )
                input.packetCount = 1
                input.byteLength = UInt32(packet.data.count)
                inputStatus.pointee = .haveData
                return input
            }
            if let conversionError { throw conversionError }
            if status == .error {
                throw AudioDecoderError.decodingFailed("Progressive Opus conversion failed")
            }
            if output.frameLength > 0 {
                decoded48k.append(output)
            } else if status != .haveData {
                break
            }
        }
        return try processDecodedOpus48kBuffers(decoded48k)
    }

    private func configureOpusDecoder(_ header: OggOpusStreamHeader) throws {
        guard codec == nil else { return }
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 0,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(header.channelCount),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let compressed = AVAudioFormat(streamDescription: &description) else {
            throw AudioDecoderError.unsupportedFormat(fileExtension)
        }
        try installConverters(
            compressedFormat: compressed,
            sourceSampleRate: 48_000,
            sourceChannels: UInt32(header.channelCount),
            magicCookie: nil,
            disableCodecPriming: true
        )
        sourceDescription = description
        remainingOpusPreSkip = header.preSkip
        opusLinearGain = header.linearOutputGain
    }

    private func processDecodedOpus48kBuffers(_ decoded: [AVAudioPCMBuffer]) throws -> [AVAudioPCMBuffer] {
        var trimmed: [AVAudioPCMBuffer] = []
        trimmed.reserveCapacity(decoded.count)

        for buffer in decoded where buffer.frameLength > 0 {
            rawDecodedOpus48kFrames += Int64(buffer.frameLength)

            if remainingOpusPreSkip > 0 {
                let count = Int(buffer.frameLength)
                if count <= remainingOpusPreSkip {
                    remainingOpusPreSkip -= count
                    continue
                }
                let keep = count - remainingOpusPreSkip
                if let channels = buffer.floatChannelData {
                    let byteCount = keep * MemoryLayout<Float>.stride
                    for ch in 0..<Int(buffer.format.channelCount) {
                        let ptr = channels[ch]
                        _ = memmove(ptr, ptr.advanced(by: remainingOpusPreSkip), byteCount)
                    }
                }
                buffer.frameLength = AVAudioFrameCount(keep)
                remainingOpusPreSkip = 0
            }

            if let maxValid = eosMaxValidOpus48kFrames {
                let remainingValid = max(0, maxValid - emittedOpus48kFrames)
                if Int64(buffer.frameLength) > remainingValid {
                    buffer.frameLength = AVAudioFrameCount(remainingValid)
                }
            }
            guard buffer.frameLength > 0 else { continue }

            if opusLinearGain != 1, let channels = buffer.floatChannelData {
                let gain = opusLinearGain
                let frames = Int(buffer.frameLength)
                for ch in 0..<Int(buffer.format.channelCount) {
                    let ptr = channels[ch]
                    for index in 0..<frames {
                        ptr[index] *= gain
                    }
                }
            }

            emittedOpus48kFrames += Int64(buffer.frameLength)
            trimmed.append(buffer)
        }

        guard !trimmed.isEmpty else { return [] }
        guard let resampler else { return trimmed }
        var outputs: [AVAudioPCMBuffer] = []
        for buffer in trimmed {
            outputs += try Self.run(resampler, input: buffer, endOfStream: false, outputFormat: outputFormat)
        }
        return outputs
    }

    // MARK: - Converter 装配与运行

    private func installConverters(
        compressedFormat: AVAudioFormat,
        sourceSampleRate: Double,
        sourceChannels: UInt32,
        magicCookie: Data?,
        disableCodecPriming: Bool
    ) throws {
        // 采样率与声道数和播放图一样时直接解成它要的格式, 不再多换一次。
        let matchesOutput = sourceSampleRate == outputFormat.sampleRate
            && sourceChannels == outputFormat.channelCount
            && outputFormat.commonFormat == .pcmFormatFloat32
            && !outputFormat.isInterleaved
        let decoded = matchesOutput ? outputFormat : AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRate,
            channels: sourceChannels,
            interleaved: false
        )
        guard let decoded, let codec = AVAudioConverter(from: compressedFormat, to: decoded) else {
            throw AudioDecoderError.converterCreationFailed
        }
        if let magicCookie {
            codec.magicCookie = magicCookie
        }
        if disableCodecPriming {
            // CoreAudio Opus 默认裁掉首包 120 帧；关掉内置 priming，改按 OpusHead.preSkip 与 EOS granule 精确裁剪。
            codec.primeMethod = .none
            codec.primeInfo = AVAudioConverterPrimeInfo(leadingFrames: 0, trailingFrames: 0)
        }
        if !matchesOutput {
            guard let converter = AVAudioConverter(from: decoded, to: outputFormat) else {
                throw AudioDecoderError.converterCreationFailed
            }
            converter.usePlaybackResampling()
            if AudioChannelConversionPolicy.requiresDownmix(
                sourceChannelCount: Int(decoded.channelCount),
                outputChannelCount: Int(outputFormat.channelCount)
            ) {
                converter.downmix = true
            }
            resampler = converter
        }
        self.compressedFormat = compressedFormat
        self.decodedFormat = decoded
        self.codec = codec
    }

    private func resampled(_ decoded: [AVAudioPCMBuffer]) throws -> [AVAudioPCMBuffer] {
        decodedSourceFrames += decoded.reduce(Int64(0)) { $0 + Int64($1.frameLength) }
        guard !decoded.isEmpty else { return [] }
        guard let resampler else { return decoded }
        var outputs: [AVAudioPCMBuffer] = []
        for buffer in decoded {
            outputs += try Self.run(resampler, input: buffer, endOfStream: false, outputFormat: outputFormat)
        }
        return outputs
    }

    /// 把一份输入(nil 表示流的结尾)交给转换器, 收下它这次产出的全部缓冲。
    private static func run(
        _ converter: AVAudioConverter,
        input: AVAudioBuffer?,
        endOfStream: Bool,
        outputFormat: AVAudioFormat
    ) throws -> [AVAudioPCMBuffer] {
        let feed = ProgressiveConverterFeed(input, endOfStream: endOfStream)
        let ratio = outputFormat.sampleRate / max(1, converter.inputFormat.sampleRate)
        // 输出要装得下这一份输入换出来的全部帧, 转换器每次都把输入吃完。
        let inputFrames = max(outputFrameCapacity, (input as? AVAudioPCMBuffer)?.frameLength ?? 0)
        let capacity = AVAudioFrameCount(Double(inputFrames) * max(1, ratio)) + 4_096
        var outputs: [AVAudioPCMBuffer] = []
        for _ in 0..<256 {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
                throw AudioDecoderError.bufferAllocationFailed
            }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                feed.next(inputStatus)
            }
            if let error { throw error }
            if status == .error {
                throw AudioDecoderError.decodingFailed("Progressive stream conversion failed")
            }
            if output.frameLength > 0 { outputs.append(output) }
            guard status == .haveData, output.frameLength > 0 else { break }
        }
        return outputs
    }
}
