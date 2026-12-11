import Foundation

/// 从远程流首段字节（如 64 KB HTTP Range 探测块）解析出的容器与音频规格。
public struct DLNAProbedAudioInfo: Sendable, Equatable {
    public var format: AudioFormat?
    public var audioCodec: AudioFormat?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var channels: Int?
    public var bitRateKbps: Int?
    public var duration: TimeInterval?

    public init(
        format: AudioFormat? = nil,
        audioCodec: AudioFormat? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        channels: Int? = nil,
        bitRateKbps: Int? = nil,
        duration: TimeInterval? = nil
    ) {
        self.format = format
        self.audioCodec = audioCodec
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.bitRateKbps = bitRateKbps
        self.duration = duration
    }
}

/// 零外部依赖的流首段音频头部解析器，使 DLNA 接收端在起播前即可获知源采样率与位深，
/// 驱动 `AudioPlayerService.configureOutputPipeline` 完成外接 DAC 采样率/位深跟随与 DoP 判断。
public enum DLNAAudioHeaderProbe {
    public static func parse(prefix data: Data) -> DLNAProbedAudioInfo? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data)
        if matchesASCII(bytes, at: 0, "fLaC") {
            return parseFLAC(bytes)
        }
        if matchesASCII(bytes, at: 0, "RIFF"), matchesASCII(bytes, at: 8, "WAVE") {
            return parseWAV(bytes)
        }
        if matchesASCII(bytes, at: 0, "FORM"),
           matchesASCII(bytes, at: 8, "AIFF") || matchesASCII(bytes, at: 8, "AIFC") {
            return parseAIFF(bytes)
        }
        if matchesASCII(bytes, at: 0, "DSD ") {
            return parseDSF(bytes)
        }
        if matchesASCII(bytes, at: 0, "FRM8"), data.count >= 16, matchesASCII(bytes, at: 12, "DSD ") {
            return parseDFF(bytes)
        }
        if matchesASCII(bytes, at: 4, "ftyp") {
            return parseMP4(bytes)
        }
        if matchesASCII(bytes, at: 0, "OggS") {
            return parseOgg(bytes)
        }
        if let mp3 = parseMP3(bytes) {
            return mp3
        }
        return nil
    }

    // MARK: - FLAC

    private static func parseFLAC(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        var offset = 4
        while offset + 4 <= b.count {
            let header = b[offset]
            let isLast = (header & 0x80) != 0
            let blockType = header & 0x7F
            let length = (Int(b[offset + 1]) << 16) | (Int(b[offset + 2]) << 8) | Int(b[offset + 3])
            offset += 4
            guard length >= 0, offset + length <= b.count else { break }
            if blockType == 0, length >= 34 {
                let packed = u64BE(b, offset + 10)
                let sr = Int((packed >> 44) & 0xFFFFF)
                let ch = Int((packed >> 41) & 0x07) + 1
                let bits = Int((packed >> 36) & 0x1F) + 1
                let totalSamples = packed & ((UInt64(1) << 36) - 1)
                let dur: TimeInterval? = (sr > 0 && totalSamples > 0)
                    ? Double(totalSamples) / Double(sr)
                    : nil
                return DLNAProbedAudioInfo(
                    format: .flac,
                    audioCodec: .flac,
                    sampleRate: sr > 0 ? sr : nil,
                    bitDepth: bits > 0 ? bits : nil,
                    channels: ch > 0 ? ch : nil,
                    duration: dur
                )
            }
            if isLast { break }
            offset += length
        }
        return DLNAProbedAudioInfo(format: .flac)
    }

    // MARK: - WAV (RIFF)

    private static func parseWAV(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        var offset = 12
        var sampleRate: Int?
        var bitDepth: Int?
        var channels: Int?
        var byteRate: UInt32 = 0
        var dataSize: UInt32 = 0

        while offset + 8 <= b.count {
            let chunkSize = u32LE(b, offset + 4)
            let bodyOffset = offset + 8
            if matchesASCII(b, at: offset, "fmt "), chunkSize >= 16, bodyOffset + 16 <= b.count {
                let fmtTag = u16LE(b, bodyOffset)
                let ch = Int(u16LE(b, bodyOffset + 2))
                let sr = Int(u32LE(b, bodyOffset + 4))
                byteRate = u32LE(b, bodyOffset + 8)
                var bits = Int(u16LE(b, bodyOffset + 14))
                if fmtTag == 0xFFFE, chunkSize >= 20, bodyOffset + 20 <= b.count {
                    let validBits = Int(u16LE(b, bodyOffset + 18))
                    if validBits > 0 { bits = validBits }
                }
                channels = ch > 0 ? ch : nil
                sampleRate = sr > 0 ? sr : nil
                bitDepth = bits > 0 ? bits : nil
            } else if matchesASCII(b, at: offset, "data") {
                dataSize = chunkSize
                break
            }
            let padded = Int(chunkSize) + (Int(chunkSize) & 1)
            guard padded >= 0, bodyOffset <= b.count - padded else { break }
            offset = bodyOffset + padded
        }
        let duration: TimeInterval? = (byteRate > 0 && dataSize > 0 && dataSize != 0xFFFF_FFFF)
            ? Double(dataSize) / Double(byteRate)
            : nil
        return DLNAProbedAudioInfo(
            format: .wav,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            channels: channels,
            bitRateKbps: byteRate > 0 ? Int((Double(byteRate) * 8 / 1000).rounded()) : nil,
            duration: duration
        )
    }

    // MARK: - AIFF / AIFC

    private static func parseAIFF(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        var offset = 12
        while offset + 8 <= b.count {
            let chunkSize = Int(u32BE(b, offset + 4))
            let body = offset + 8
            guard chunkSize >= 0 else { break }
            if matchesASCII(b, at: offset, "COMM"), chunkSize >= 18, body + 18 <= b.count {
                let ch = Int(u16BE(b, body))
                let frames = u32BE(b, body + 2)
                let bits = Int(u16BE(b, body + 6))
                let sr = parseIEEEExtended80(b, body + 8)
                let srInt = sr.flatMap { $0 > 0 && $0 < 10_000_000 ? Int($0.rounded()) : nil }
                let dur: TimeInterval? = (srInt != nil && srInt! > 0 && frames > 0)
                    ? Double(frames) / Double(srInt!)
                    : nil
                return DLNAProbedAudioInfo(
                    format: .aiff,
                    sampleRate: srInt,
                    bitDepth: bits > 0 ? bits : nil,
                    channels: ch > 0 ? ch : nil,
                    duration: dur
                )
            }
            let padded = chunkSize + (chunkSize & 1)
            guard body + padded <= b.count else { break }
            offset = body + padded
        }
        return DLNAProbedAudioInfo(format: .aiff)
    }

    // MARK: - DSD (DSF & DFF)

    private static func parseDSF(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        guard b.count >= 80, matchesASCII(b, at: 28, "fmt ") else {
            return DLNAProbedAudioInfo(format: .dsf, bitDepth: 1)
        }
        let channels = Int(u32LE(b, 52))
        let sampleRate = Int(u32LE(b, 56))
        let bits = Int(u32LE(b, 60))
        let sampleCount = u64LE(b, 64)
        let duration: TimeInterval? = (sampleRate > 0 && sampleCount > 0)
            ? Double(sampleCount) / Double(sampleRate)
            : nil
        return DLNAProbedAudioInfo(
            format: .dsf,
            sampleRate: sampleRate > 0 ? sampleRate : nil,
            bitDepth: bits > 0 ? bits : 1,
            channels: channels > 0 ? channels : nil,
            duration: duration
        )
    }

    private static func parseDFF(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        var offset = 16
        var sampleRate: Int?
        var channels: Int?
        while offset + 12 <= b.count {
            let rawSize = u64BE(b, offset + 4)
            let body = offset + 12
            if matchesASCII(b, at: offset, "PROP"), rawSize >= 4, body + 4 <= b.count {
                let propEnd = min(b.count, body + Int(min(rawSize, UInt64(b.count - body))))
                if matchesASCII(b, at: body, "SND ") {
                    var sub = body + 4
                    while sub + 12 <= propEnd {
                        let subSize = Int(min(u64BE(b, sub + 4), UInt64(propEnd - sub - 12)))
                        let subBody = sub + 12
                        if matchesASCII(b, at: sub, "FS  "), subSize >= 4, subBody + 4 <= propEnd {
                            let sr = Int(u32BE(b, subBody))
                            if sr > 0 { sampleRate = sr }
                        } else if matchesASCII(b, at: sub, "CHNL"), subSize >= 2, subBody + 2 <= propEnd {
                            let ch = Int(u16BE(b, subBody))
                            if ch > 0 { channels = ch }
                        }
                        let padded = subSize + (subSize & 1)
                        guard padded >= 0, subBody + padded <= propEnd else { break }
                        sub = subBody + padded
                    }
                }
                break
            }
            guard rawSize <= UInt64(b.count - body) else { break }
            let sizeInt = Int(rawSize)
            offset = body + sizeInt + (sizeInt & 1)
        }
        return DLNAProbedAudioInfo(
            format: .dff,
            sampleRate: sampleRate,
            bitDepth: 1,
            channels: channels
        )
    }

    // MARK: - MP4 / M4A (ALAC / AAC)

    private static func parseMP4(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        var info = DLNAProbedAudioInfo(format: .m4a)
        scanMP4Boxes(b, range: 0..<b.count, depth: 0, into: &info)
        return info
    }

    private static func scanMP4Boxes(_ b: [UInt8], range: Range<Int>, depth: Int, into info: inout DLNAProbedAudioInfo) {
        guard depth <= 6 else { return }
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            let size32 = u32BE(b, offset)
            let typeStart = offset + 4
            var headerLen = 8
            let boxSize: Int
            if size32 == 1 {
                guard offset + 16 <= range.upperBound else { break }
                let size64 = u64BE(b, offset + 8)
                headerLen = 16
                boxSize = Int(min(size64, UInt64(range.upperBound - offset)))
            } else if size32 == 0 {
                boxSize = range.upperBound - offset
            } else {
                boxSize = Int(size32)
            }
            guard boxSize >= headerLen else { break }
            let boxEnd = min(range.upperBound, offset + boxSize)
            let bodyStart = offset + headerLen

            if matchesASCII(b, at: typeStart, "moov")
                || matchesASCII(b, at: typeStart, "trak")
                || matchesASCII(b, at: typeStart, "mdia")
                || matchesASCII(b, at: typeStart, "minf")
                || matchesASCII(b, at: typeStart, "stbl") {
                scanMP4Boxes(b, range: bodyStart..<boxEnd, depth: depth + 1, into: &info)
            } else if matchesASCII(b, at: typeStart, "mdhd"), bodyStart + 20 <= boxEnd {
                let version = b[bodyStart]
                if version == 0, bodyStart + 20 <= boxEnd {
                    let scale = u32BE(b, bodyStart + 12)
                    let dur = u32BE(b, bodyStart + 16)
                    if scale > 0 {
                        if info.sampleRate == nil { info.sampleRate = Int(scale) }
                        if dur > 0, dur != 0xFFFF_FFFF { info.duration = Double(dur) / Double(scale) }
                    }
                } else if version == 1, bodyStart + 32 <= boxEnd {
                    let scale = u32BE(b, bodyStart + 20)
                    let dur = u64BE(b, bodyStart + 24)
                    if scale > 0 {
                        if info.sampleRate == nil { info.sampleRate = Int(scale) }
                        if dur > 0, dur != .max { info.duration = Double(dur) / Double(scale) }
                    }
                }
            } else if matchesASCII(b, at: typeStart, "stsd"), bodyStart + 16 <= boxEnd {
                let entryStart = bodyStart + 8
                let entrySize = Int(u32BE(b, entryStart))
                let entryEnd = min(boxEnd, entryStart + max(entrySize, 0))
                if entryStart + 36 <= entryEnd {
                    let ch = Int(u16BE(b, entryStart + 24))
                    let sampleSize = Int(u16BE(b, entryStart + 26))
                    let fixedSR = Int(u32BE(b, entryStart + 32) >> 16)
                    if ch > 0 { info.channels = ch }
                    if fixedSR > 0, info.sampleRate == nil { info.sampleRate = fixedSR }

                    if matchesASCII(b, at: entryStart + 4, "alac") {
                        info.audioCodec = .alac
                        if sampleSize > 0 { info.bitDepth = sampleSize }
                        // ALAC specific box follows the 36-byte AudioSampleEntry:
                        // [size:4]['alac':4][ver/flags:4][frameLength:4][compatVer:1][bitDepth:1]...[sampleRate:4 at +20]
                        let cookieBox = entryStart + 36
                        if cookieBox + 36 <= entryEnd, matchesASCII(b, at: cookieBox + 4, "alac") {
                            let cookieBits = Int(b[cookieBox + 17])
                            let cookieCh = Int(b[cookieBox + 21])
                            let cookieSR = Int(u32BE(b, cookieBox + 32))
                            if cookieBits > 0 { info.bitDepth = cookieBits }
                            if cookieCh > 0 { info.channels = cookieCh }
                            if cookieSR > 0 { info.sampleRate = cookieSR }
                        }
                    } else if matchesASCII(b, at: entryStart + 4, "mp4a") {
                        info.audioCodec = .aac
                    } else if matchesASCII(b, at: entryStart + 4, "fLaC") {
                        info.audioCodec = .flac
                    }
                }
            }
            guard offset + boxSize > offset else { break }
            offset += boxSize
        }
    }

    // MARK: - Ogg (Opus / Vorbis)

    private static func parseOgg(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        guard b.count >= 47 else { return DLNAProbedAudioInfo(format: .ogg) }
        let segCount = Int(b[26])
        let payload = 27 + segCount
        if payload + 19 <= b.count, matchesASCII(b, at: payload, "OpusHead") {
            let ch = Int(b[payload + 9])
            return DLNAProbedAudioInfo(format: .opus, sampleRate: 48_000, channels: ch > 0 ? ch : nil)
        }
        if payload + 16 <= b.count, b[payload] == 0x01, matchesASCII(b, at: payload + 1, "vorbis") {
            let ch = Int(b[payload + 11])
            let sr = Int(u32LE(b, payload + 12))
            return DLNAProbedAudioInfo(
                format: .ogg,
                sampleRate: sr > 0 ? sr : nil,
                channels: ch > 0 ? ch : nil
            )
        }
        return DLNAProbedAudioInfo(format: .ogg)
    }

    // MARK: - MP3

    private static func parseMP3(_ b: [UInt8]) -> DLNAProbedAudioInfo? {
        var offset = 0
        let hadID3 = matchesASCII(b, at: 0, "ID3")
        if hadID3, b.count >= 10 {
            let tagSize = (Int(b[6] & 0x7F) << 21)
                | (Int(b[7] & 0x7F) << 14)
                | (Int(b[8] & 0x7F) << 7)
                | Int(b[9] & 0x7F)
            offset = 10 + tagSize
            if offset >= b.count {
                return DLNAProbedAudioInfo(format: .mp3)
            }
        }
        let scanLimit = min(b.count - 4, offset + 16_384)
        var pos = max(0, offset)
        while pos <= scanLimit {
            if let first = parseMPEGFrameHeader(b, at: pos) {
                let nextPos = pos + first.frameLength
                if nextPos + 4 <= b.count {
                    if parseMPEGFrameHeader(b, at: nextPos)?.sampleRate == first.sampleRate {
                        return DLNAProbedAudioInfo(
                            format: .mp3,
                            sampleRate: first.sampleRate,
                            channels: first.channels,
                            bitRateKbps: first.kbps
                        )
                    }
                } else if hadID3 {
                    return DLNAProbedAudioInfo(
                        format: .mp3,
                        sampleRate: first.sampleRate,
                        channels: first.channels,
                        bitRateKbps: first.kbps
                    )
                }
            }
            pos += 1
        }
        return hadID3 ? DLNAProbedAudioInfo(format: .mp3) : nil
    }

    private static func parseMPEGFrameHeader(
        _ b: [UInt8],
        at i: Int
    ) -> (sampleRate: Int, kbps: Int, channels: Int, frameLength: Int)? {
        guard i + 4 <= b.count, b[i] == 0xFF, (b[i + 1] & 0xE0) == 0xE0 else { return nil }
        let versionBits = (b[i + 1] >> 3) & 0x03
        let layerBits = (b[i + 1] >> 1) & 0x03
        let bitrateIdx = Int((b[i + 2] >> 4) & 0x0F)
        let srIdx = Int((b[i + 2] >> 2) & 0x03)
        let padding = Int((b[i + 2] >> 1) & 0x01)
        let channelMode = (b[i + 3] >> 6) & 0x03
        // Only accept Layer III (0b01) with valid version, bitrate and sampleRate index
        guard versionBits != 1, layerBits == 1, bitrateIdx > 0, bitrateIdx < 15, srIdx < 3 else {
            return nil
        }
        let mpeg1Rates = [44_100, 48_000, 32_000]
        let mpeg2Rates = [22_050, 24_000, 16_000]
        let mpeg25Rates = [11_025, 12_000, 8_000]
        let mpeg1Kbps = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
        let mpeg2Kbps = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]

        let sr: Int
        let kbps: Int
        let coeff: Int
        switch versionBits {
        case 3: // MPEG 1
            sr = mpeg1Rates[srIdx]; kbps = mpeg1Kbps[bitrateIdx]; coeff = 144
        case 2: // MPEG 2
            sr = mpeg2Rates[srIdx]; kbps = mpeg2Kbps[bitrateIdx]; coeff = 72
        default: // MPEG 2.5
            sr = mpeg25Rates[srIdx]; kbps = mpeg2Kbps[bitrateIdx]; coeff = 72
        }
        let frameLen = (coeff * kbps * 1_000) / sr + padding
        guard frameLen >= 24 else { return nil }
        return (sr, kbps, channelMode == 3 ? 1 : 2, frameLen)
    }

    // MARK: - Byte helpers

    private static func matchesASCII(_ b: [UInt8], at offset: Int, _ ascii: StaticString) -> Bool {
        let count = ascii.utf8CodeUnitCount
        guard offset >= 0, offset + count <= b.count else { return false }
        return ascii.withUTF8Buffer { ptr in
            for idx in 0..<count where b[offset + idx] != ptr[idx] { return false }
            return true
        }
    }

    private static func u16LE(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    private static func u32LE(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    private static func u64LE(_ b: [UInt8], _ i: Int) -> UInt64 {
        UInt64(u32LE(b, i)) | (UInt64(u32LE(b, i + 4)) << 32)
    }

    private static func u16BE(_ b: [UInt8], _ i: Int) -> UInt16 {
        (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    private static func u32BE(_ b: [UInt8], _ i: Int) -> UInt32 {
        (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    private static func u64BE(_ b: [UInt8], _ i: Int) -> UInt64 {
        (UInt64(u32BE(b, i)) << 32) | UInt64(u32BE(b, i + 4))
    }

    private static func parseIEEEExtended80(_ b: [UInt8], _ i: Int) -> Double? {
        let exp = Int(((UInt16(b[i]) & 0x7F) << 8) | UInt16(b[i + 1]))
        let mantissa = u64BE(b, i + 2)
        if exp == 0 && mantissa == 0 { return 0 }
        if exp == 0x7FFF { return nil }
        let sign = (b[i] & 0x80) != 0 ? -1.0 : 1.0
        return sign * Double(mantissa) * pow(2.0, Double(exp - 16383 - 63))
    }
}
