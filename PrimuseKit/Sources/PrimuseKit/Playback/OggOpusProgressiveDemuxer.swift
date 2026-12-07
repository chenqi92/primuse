import Foundation

public struct OggOpusStreamHeader: Sendable, Equatable {
    public let version: UInt8
    public let channelCount: Int
    public let preSkip: Int
    public let inputSampleRate: UInt32
    public let outputGainDBQ8: Int16
    public let channelMappingFamily: UInt8

    public init(
        version: UInt8,
        channelCount: Int,
        preSkip: Int,
        inputSampleRate: UInt32,
        outputGainDBQ8: Int16,
        channelMappingFamily: UInt8
    ) {
        self.version = version
        self.channelCount = channelCount
        self.preSkip = preSkip
        self.inputSampleRate = inputSampleRate
        self.outputGainDBQ8 = outputGainDBQ8
        self.channelMappingFamily = channelMappingFamily
    }

    public var linearOutputGain: Float {
        guard outputGainDBQ8 != 0 else { return 1 }
        return Float(pow(10.0, Double(outputGainDBQ8) / (20.0 * 256.0)))
    }
}

public struct OggOpusPacket: Sendable, Equatable {
    public let data: Data
    public let sampleCount48kHz: Int

    public init(data: Data, sampleCount48kHz: Int) {
        self.data = data
        self.sampleCount48kHz = sampleCount48kHz
    }
}

public struct OggOpusDemuxBatch: Sendable, Equatable {
    public let header: OggOpusStreamHeader?
    public let packets: [OggOpusPacket]
    /// EOS 页带有效 granule position 时给出整条逻辑流应输出的有效 48 kHz 采样数(已扣掉 preSkip)。
    public let totalValidSamples48kHz: Int64?

    public init(
        header: OggOpusStreamHeader?,
        packets: [OggOpusPacket],
        totalValidSamples48kHz: Int64?
    ) {
        self.header = header
        self.packets = packets
        self.totalValidSamples48kHz = totalValidSamples48kHz
    }
}

public enum OggOpusDemuxError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidOggCapturePattern
    case unsupportedOggVersion(UInt8)
    case corruptedPageChecksum
    case invalidHeaderPageStructure
    case invalidOpusHeader
    case unsupportedOpusVersion(UInt8)
    case unsupportedChannelMapping(channels: Int, family: UInt8)
    case invalidOpusTags
    case packetTooLarge(Int)
    case invalidOpusPacket

    public var description: String {
        switch self {
        case .invalidOggCapturePattern:
            "Not an Ogg bitstream"
        case .unsupportedOggVersion(let version):
            "Unsupported Ogg page version \(version)"
        case .corruptedPageChecksum:
            "Ogg page CRC-32 mismatch"
        case .invalidHeaderPageStructure:
            "Malformed Ogg Opus header page"
        case .invalidOpusHeader:
            "Missing or truncated OpusHead packet"
        case .unsupportedOpusVersion(let version):
            "Unsupported Opus encapsulation version \(version)"
        case .unsupportedChannelMapping(let channels, let family):
            "Unsupported progressive Opus mapping (channels=\(channels), family=\(family))"
        case .invalidOpusTags:
            "Missing or malformed OpusTags packet"
        case .packetTooLarge(let byteCount):
            "Opus packet exceeds progressive safety limit (\(byteCount) bytes)"
        case .invalidOpusPacket:
            "Malformed Opus audio packet"
        }
    }
}

/// 按到达顺序解析服务端实时转码出的 Ogg Opus 字节流(RFC 3533 + RFC 7845 + RFC 6716)。
///
/// 只解单声道/双声道 `mapping family 0` 流；遇到非 Ogg 响应、多声道环绕映射或坏头时在产出音频前抛错，
/// 由上层回退到整首落盘后的通用解码器。`OpusTags` 只核对 8 字节签名即流式丢弃，不把大体积内嵌图片留在内存里。
public struct OggOpusProgressiveDemuxer: Sendable {
    public static let maximumAudioPacketBytes = 64 * 1_024
    private static let oggCaptureBytes: [UInt8] = [0x4F, 0x67, 0x67, 0x53] // "OggS"
    private static let opusHeadSignature = Data("OpusHead".utf8)
    private static let opusTagsSignature = Data("OpusTags".utf8)

    private enum Phase: Sendable {
        case expectingHead
        case expectingTags
        case audio
    }

    private var phase: Phase = .expectingHead
    private var buffer = Data()
    private var streamSerialNumber: UInt32 = 0
    private var parsedHeader: OggOpusStreamHeader?
    private var tagsPrefix = Data()
    private var inContinuedTagsPacket = false
    private var pendingAudioPacket = Data()
    private var inContinuedAudioPacket = false
    private var sawStreamEOS = false

    /// 已完整消费的字节数。
    private var totalConsumedBytes: Int64 = 0
    /// 第一页音频之前的字节数(`OpusHead` + `OpusTags` 全部 Ogg 页)。
    public private(set) var audioDataOffset: Int64 = 0
    /// 已解包音频页的容器总字节数，用于和下载进度同一口径估算每秒消耗字节数。
    public private(set) var audioContainerBytes: Int64 = 0
    /// 已产出的压缩包对应的原始 48 kHz 采样数总和。
    public private(set) var decodedPacketSamples48kHz: Int64 = 0

    public init() {}

    public var header: OggOpusStreamHeader? { parsedHeader }

    public mutating func push(_ chunk: Data) throws -> OggOpusDemuxBatch {
        guard !chunk.isEmpty else {
            return OggOpusDemuxBatch(header: nil, packets: [], totalValidSamples48kHz: nil)
        }
        buffer.append(chunk)

        var emittedHeader: OggOpusStreamHeader?
        var emittedPackets: [OggOpusPacket] = []
        var eosValidSamples: Int64?
        var cursor = 0

        defer {
            if cursor > 0 {
                if cursor >= buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                } else {
                    buffer.removeSubrange(0..<cursor)
                }
            }
        }

        while buffer.count - cursor >= 4 {
            // 尽早拒收非 Ogg 响应(例如 HTTP 200 JSON/XML 错误体、WebM 或裸 MP3)。
            let captureBase = buffer.startIndex + cursor
            guard buffer[captureBase] == Self.oggCaptureBytes[0],
                  buffer[captureBase + 1] == Self.oggCaptureBytes[1],
                  buffer[captureBase + 2] == Self.oggCaptureBytes[2],
                  buffer[captureBase + 3] == Self.oggCaptureBytes[3] else {
                throw OggOpusDemuxError.invalidOggCapturePattern
            }

            guard buffer.count - cursor >= 27 else { break }
            let version = buffer[captureBase + 4]
            guard version == 0 else {
                throw OggOpusDemuxError.unsupportedOggVersion(version)
            }

            let segmentCount = Int(buffer[captureBase + 26])
            let headerLength = 27 + segmentCount
            guard buffer.count - cursor >= headerLength else { break }

            var bodyLength = 0
            for index in 0..<segmentCount {
                bodyLength += Int(buffer[captureBase + 27 + index])
            }
            let pageLength = headerLength + bodyLength
            guard buffer.count - cursor >= pageLength else { break }

            let pageRange = captureBase..<(captureBase + pageLength)
            let expectedCRC = Self.readUInt32LE(in: buffer, at: captureBase + 22)
            let computedCRC = Self.computePageCRC32(in: buffer, range: pageRange)
            guard expectedCRC == computedCRC else {
                throw OggOpusDemuxError.corruptedPageChecksum
            }

            let headerType = buffer[captureBase + 5]
            let granulePosition = Int64(bitPattern: Self.readUInt64LE(in: buffer, at: captureBase + 6))
            let serialNumber = Self.readUInt32LE(in: buffer, at: captureBase + 14)
            let segmentTableStart = captureBase + 27
            let bodyStart = captureBase + headerLength

            switch phase {
            case .expectingHead:
                guard (headerType & 0x01) == 0, (headerType & 0x02) != 0 else {
                    throw OggOpusDemuxError.invalidHeaderPageStructure
                }
                let head = try Self.parseOpusHeadPage(
                    in: buffer,
                    segmentTableStart: segmentTableStart,
                    segmentCount: segmentCount,
                    bodyStart: bodyStart,
                    bodyLength: bodyLength
                )
                streamSerialNumber = serialNumber
                parsedHeader = head
                emittedHeader = head
                totalConsumedBytes += Int64(pageLength)
                audioDataOffset = totalConsumedBytes
                if (headerType & 0x04) != 0 {
                    throw OggOpusDemuxError.invalidHeaderPageStructure
                }
                phase = .expectingTags

            case .expectingTags:
                guard serialNumber == streamSerialNumber else {
                    totalConsumedBytes += Int64(pageLength)
                    audioDataOffset = totalConsumedBytes
                    cursor += pageLength
                    continue
                }
                let isContinuation = (headerType & 0x01) != 0
                guard isContinuation == inContinuedTagsPacket else {
                    throw OggOpusDemuxError.invalidOpusTags
                }
                var bodyCursor = bodyStart
                var finishedTagsAtSegment: Int?
                for segIndex in 0..<segmentCount {
                    let segLen = Int(buffer[segmentTableStart + segIndex])
                    if tagsPrefix.count < Self.opusTagsSignature.count, segLen > 0 {
                        let needed = min(Self.opusTagsSignature.count - tagsPrefix.count, segLen)
                        tagsPrefix.append(buffer[bodyCursor..<(bodyCursor + needed)])
                        if tagsPrefix.count == Self.opusTagsSignature.count,
                           tagsPrefix != Self.opusTagsSignature {
                            throw OggOpusDemuxError.invalidOpusTags
                        }
                    }
                    bodyCursor += segLen
                    if segLen < 255 {
                        guard tagsPrefix == Self.opusTagsSignature else {
                            throw OggOpusDemuxError.invalidOpusTags
                        }
                        inContinuedTagsPacket = false
                        finishedTagsAtSegment = segIndex
                        break
                    } else {
                        inContinuedTagsPacket = true
                    }
                }

                totalConsumedBytes += Int64(pageLength)
                if let finishedSegment = finishedTagsAtSegment {
                    // RFC 7845 规定 OpusTags 独占其完成页；若后续无非空段，从下一页起计入音频字节。
                    let hasTrailingData = ((finishedSegment + 1)..<segmentCount).contains {
                        buffer[segmentTableStart + $0] > 0
                    }
                    if hasTrailingData {
                        throw OggOpusDemuxError.invalidOpusTags
                    }
                    audioDataOffset = totalConsumedBytes
                    phase = .audio
                    if (headerType & 0x04) != 0 {
                        sawStreamEOS = true
                        if let head = parsedHeader, granulePosition >= Int64(head.preSkip) {
                            eosValidSamples = granulePosition - Int64(head.preSkip)
                        }
                    }
                } else if (headerType & 0x04) != 0 {
                    throw OggOpusDemuxError.invalidOpusTags
                }

            case .audio:
                totalConsumedBytes += Int64(pageLength)
                guard serialNumber == streamSerialNumber, !sawStreamEOS else {
                    cursor += pageLength
                    continue
                }
                let isContinuation = (headerType & 0x01) != 0
                guard isContinuation == inContinuedAudioPacket else {
                    throw OggOpusDemuxError.invalidOpusPacket
                }
                var bodyCursor = bodyStart
                for segIndex in 0..<segmentCount {
                    let segLen = Int(buffer[segmentTableStart + segIndex])
                    if pendingAudioPacket.count + segLen > Self.maximumAudioPacketBytes {
                        throw OggOpusDemuxError.packetTooLarge(pendingAudioPacket.count + segLen)
                    }
                    if segLen > 0 {
                        pendingAudioPacket.append(buffer[bodyCursor..<(bodyCursor + segLen)])
                        bodyCursor += segLen
                    }
                    if segLen == 255 {
                        inContinuedAudioPacket = true
                    } else {
                        inContinuedAudioPacket = false
                        if !pendingAudioPacket.isEmpty {
                            let packetData = pendingAudioPacket
                            pendingAudioPacket.removeAll(keepingCapacity: true)
                            let samples = try Self.packetSampleCount48kHz(packetData)
                            emittedPackets.append(OggOpusPacket(data: packetData, sampleCount48kHz: samples))
                            decodedPacketSamples48kHz += Int64(samples)
                        }
                    }
                }
                audioContainerBytes += Int64(pageLength)
                if (headerType & 0x04) != 0 {
                    sawStreamEOS = true
                    if let head = parsedHeader {
                        if granulePosition > Int64(head.preSkip) {
                            eosValidSamples = granulePosition - Int64(head.preSkip)
                        } else if granulePosition == Int64(head.preSkip),
                                  decodedPacketSamples48kHz <= Int64(head.preSkip) {
                            eosValidSamples = 0
                        }
                    }
                }
            }

            cursor += pageLength
        }

        return OggOpusDemuxBatch(
            header: emittedHeader,
            packets: emittedPackets,
            totalValidSamples48kHz: eosValidSamples
        )
    }

    // MARK: - OpusHead & RFC 6716 TOC

    private static func parseOpusHeadPage(
        in data: Data,
        segmentTableStart: Int,
        segmentCount: Int,
        bodyStart: Int,
        bodyLength: Int
    ) throws -> OggOpusStreamHeader {
        guard segmentCount > 0, bodyLength >= 19 else {
            throw OggOpusDemuxError.invalidOpusHeader
        }
        // RFC 7845 §5.1: OpusHead 必须在第 0 页独立完整结束。
        for index in 0..<(segmentCount - 1) where data[segmentTableStart + index] < 255 {
            throw OggOpusDemuxError.invalidHeaderPageStructure
        }
        guard data[segmentTableStart + segmentCount - 1] < 255 else {
            throw OggOpusDemuxError.invalidHeaderPageStructure
        }
        guard data[bodyStart..<(bodyStart + 8)] == opusHeadSignature else {
            throw OggOpusDemuxError.invalidOpusHeader
        }
        let version = data[bodyStart + 8]
        guard (version & 0xF0) == 0 else {
            throw OggOpusDemuxError.unsupportedOpusVersion(version)
        }
        let channels = Int(data[bodyStart + 9])
        let preSkip = Int(readUInt16LE(in: data, at: bodyStart + 10))
        let inputSampleRate = readUInt32LE(in: data, at: bodyStart + 12)
        let outputGain = Int16(bitPattern: readUInt16LE(in: data, at: bodyStart + 16))
        let mappingFamily = data[bodyStart + 18]
        guard (1...2).contains(channels), mappingFamily == 0 else {
            throw OggOpusDemuxError.unsupportedChannelMapping(channels: channels, family: mappingFamily)
        }
        return OggOpusStreamHeader(
            version: version,
            channelCount: channels,
            preSkip: preSkip,
            inputSampleRate: inputSampleRate,
            outputGainDBQ8: outputGain,
            channelMappingFamily: mappingFamily
        )
    }

    /// RFC 6716 §3.1: 根据 TOC 字节与可选帧数字节计算单个 Opus 包在 48 kHz 下的采样数。
    public static func packetSampleCount48kHz(_ packet: Data) throws -> Int {
        guard let toc = packet.first else {
            throw OggOpusDemuxError.invalidOpusPacket
        }
        let frameSamples: Int
        if (toc & 0x80) != 0 {
            // CELT-only (configs 16...31): 2.5, 5, 10, 20 ms
            frameSamples = 120 << Int((toc >> 3) & 0x03)
        } else if (toc & 0x60) == 0x60 {
            // Hybrid (configs 12...15): 10, 20 ms
            frameSamples = (toc & 0x08) != 0 ? 960 : 480
        } else {
            // SILK-only (configs 0...11): 10, 20, 40, 60 ms
            let sizeCode = Int((toc >> 3) & 0x03)
            frameSamples = sizeCode == 3 ? 2_880 : (480 << sizeCode)
        }

        let frameCount: Int
        switch toc & 0x03 {
        case 0:
            frameCount = 1
        case 1, 2:
            frameCount = 2
        default:
            guard packet.count >= 2 else {
                throw OggOpusDemuxError.invalidOpusPacket
            }
            let second = packet[packet.startIndex + 1]
            frameCount = Int(second & 0x3F)
        }
        let totalSamples = frameCount * frameSamples
        // RFC 6716 §3.2.5: 至少 1 帧，单包总长不超过 120 ms(5760 @ 48 kHz)。
        guard frameCount >= 1, totalSamples <= 5_760 else {
            throw OggOpusDemuxError.invalidOpusPacket
        }
        return totalSamples
    }

    // MARK: - Ogg CRC-32 & Page Builder

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var remainder = UInt32(index) << 24
        for _ in 0..<8 {
            if (remainder & 0x8000_0000) != 0 {
                remainder = (remainder << 1) ^ 0x04C1_1DB7
            } else {
                remainder <<= 1
            }
        }
        return remainder
    }

    public static func computePageCRC32(in data: Data, range: Range<Int>) -> UInt32 {
        let baseStart = data.startIndex
        let rawLower = range.lowerBound - baseStart
        let rawUpper = range.upperBound - baseStart
        let crcStart = rawLower + 22
        let crcEnd = rawLower + 26
        var crc: UInt32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for rawIndex in rawLower..<rawUpper {
                let byte: UInt8 = (rawIndex >= crcStart && rawIndex < crcEnd) ? 0 : base[rawIndex]
                let lookup = Int(((crc >> 24) & 0xFF) ^ UInt32(byte))
                crc = (crc << 8) ^ crcTable[lookup]
            }
        }
        return crc
    }

    /// 构造带合法 CRC-32 的单个 Ogg 页(用于流测试夹具校验)。
    public static func makeOggPage(
        headerType: UInt8,
        granulePosition: Int64,
        serialNumber: UInt32,
        pageSequenceNumber: UInt32,
        segmentLengths: [UInt8],
        body: Data
    ) -> Data {
        precondition(segmentLengths.count <= 255)
        precondition(segmentLengths.reduce(0) { $0 + Int($1) } == body.count)
        var page = Data(capacity: 27 + segmentLengths.count + body.count)
        page.append(contentsOf: oggCaptureBytes)
        page.append(0) // stream_structure_version
        page.append(headerType)
        appendUInt64LE(UInt64(bitPattern: granulePosition), to: &page)
        appendUInt32LE(serialNumber, to: &page)
        appendUInt32LE(pageSequenceNumber, to: &page)
        appendUInt32LE(0, to: &page) // CRC placeholder
        page.append(UInt8(segmentLengths.count))
        page.append(contentsOf: segmentLengths)
        page.append(body)
        let crc = computePageCRC32(in: page, range: 0..<page.count)
        page[22] = UInt8(truncatingIfNeeded: crc)
        page[23] = UInt8(truncatingIfNeeded: crc >> 8)
        page[24] = UInt8(truncatingIfNeeded: crc >> 16)
        page[25] = UInt8(truncatingIfNeeded: crc >> 24)
        return page
    }

    private static func readUInt16LE(in data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(in data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(in data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(in: data, at: offset))
            | (UInt64(readUInt32LE(in: data, at: offset + 4)) << 32)
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private static func appendUInt64LE(_ value: UInt64, to data: inout Data) {
        appendUInt32LE(UInt32(truncatingIfNeeded: value), to: &data)
        appendUInt32LE(UInt32(truncatingIfNeeded: value >> 32), to: &data)
    }
}
