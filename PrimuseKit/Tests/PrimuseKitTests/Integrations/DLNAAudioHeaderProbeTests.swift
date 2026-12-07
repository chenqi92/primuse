import Foundation
import Testing
@testable import PrimuseKit

@Suite("DLNA 音频容器头解析")
struct DLNAAudioHeaderProbeTests {
    @Test("解析 24-bit / 96 kHz FLAC STREAMINFO 头")
    func parsesHiResFLACStreamInfo() throws {
        var data = Data("fLaC".utf8)
        // Metadata block header: last-block=1, type=0 (STREAMINFO), length=34 (0x000022)
        data.append(contentsOf: [0x80, 0x00, 0x00, 0x22])
        // minBlockSize=4096, maxBlockSize=4096, minFrameSize=0, maxFrameSize=0 (10 bytes)
        data.append(contentsOf: [0x10, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        // 8 bytes bitfield:
        // sampleRate = 96_000 (0x17700, 20 bits)
        // channels - 1 = 1 (2ch, 3 bits)
        // bitsPerSample - 1 = 23 (24-bit, 5 bits)
        // totalSamples = 9_600_000 (0x0000927C00, 36 bits) -> 100s
        let packed: UInt64 = (UInt64(96_000) << 44)
            | (UInt64(1) << 41)
            | (UInt64(23) << 36)
            | UInt64(9_600_000)
        var be = packed.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        // 16-byte MD5 signature
        data.append(Data(repeating: 0xAB, count: 16))

        let info = try #require(DLNAAudioHeaderProbe.parse(prefix: data))
        #expect(info.format == .flac)
        #expect(info.audioCodec == .flac)
        #expect(info.sampleRate == 96_000)
        #expect(info.bitDepth == 24)
        #expect(info.channels == 2)
        #expect(abs((info.duration ?? 0) - 100.0) < 0.001)
    }

    @Test("解析 24-bit / 192 kHz WAV fmt 与 data 块")
    func parsesHiResWAVHeader() throws {
        var data = Data("RIFF".utf8)
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        let dataBytes: UInt32 = 192_000 * 6 * 10 // 10 seconds of 2ch 24-bit
        appendLE(UInt32(36 + dataBytes))
        data.append(Data("WAVEfmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))           // PCM
        appendLE(UInt16(2))           // 2 channels
        appendLE(UInt32(192_000))     // 192 kHz
        appendLE(UInt32(192_000 * 6)) // byteRate
        appendLE(UInt16(6))           // blockAlign
        appendLE(UInt16(24))          // 24-bit
        data.append(Data("data".utf8))
        appendLE(dataBytes)

        let info = try #require(DLNAAudioHeaderProbe.parse(prefix: data))
        #expect(info.format == .wav)
        #expect(info.sampleRate == 192_000)
        #expect(info.bitDepth == 24)
        #expect(info.channels == 2)
        #expect(abs((info.duration ?? 0) - 10.0) < 0.01)
    }

    @Test("解析 AIFF 80-bit IEEE 754 扩展浮点采样率")
    func parsesAIFFExtendedFloatSampleRate() throws {
        var data = Data("FORM".utf8)
        func appendBE<T: FixedWidthInteger>(_ v: T) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        }
        appendBE(UInt32(46))
        data.append(Data("AIFFCOMM".utf8))
        appendBE(UInt32(18))
        appendBE(UInt16(2))         // channels = 2
        appendBE(UInt32(882_000))   // sampleFrames = 882,000 (10s @ 88.2kHz)
        appendBE(UInt16(24))        // sampleSize = 24-bit
        // 88,200 Hz in 80-bit extended:
        // 88200 = 1.3458251953125 * 2^16 -> exp = 16383 + 16 = 16399 (0x400F), mantissa = 0xAC44000000000000
        appendBE(UInt16(0x400F))
        appendBE(UInt64(0xAC44_0000_0000_0000))

        let info = try #require(DLNAAudioHeaderProbe.parse(prefix: data))
        #expect(info.format == .aiff)
        #expect(info.sampleRate == 88_200)
        #expect(info.bitDepth == 24)
        #expect(info.channels == 2)
        #expect(abs((info.duration ?? 0) - 10.0) < 0.01)
    }

    @Test("解析 DSF (DSD64) 与 DFF (DSD128) 容器头")
    func parsesDSFAndDFFHeaders() throws {
        var dsf = Data("DSD ".utf8)
        func appendLE<T: FixedWidthInteger>(_ v: T, to buf: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }
        appendLE(UInt64(28), to: &dsf)
        appendLE(UInt64(1_000_000), to: &dsf)
        appendLE(UInt64(0), to: &dsf)
        dsf.append(Data("fmt ".utf8))
        appendLE(UInt64(52), to: &dsf)
        appendLE(UInt32(1), to: &dsf)            // format version
        appendLE(UInt32(0), to: &dsf)            // format ID (DSD raw)
        appendLE(UInt32(2), to: &dsf)            // channel type (stereo)
        appendLE(UInt32(2), to: &dsf)            // channel num = 2
        appendLE(UInt32(2_822_400), to: &dsf)    // DSD64
        appendLE(UInt32(1), to: &dsf)            // 1-bit
        appendLE(UInt64(28_224_000), to: &dsf)   // 10s
        appendLE(UInt32(4096), to: &dsf)
        appendLE(UInt32(0), to: &dsf)

        let dsfInfo = try #require(DLNAAudioHeaderProbe.parse(prefix: dsf))
        #expect(dsfInfo.format == .dsf)
        #expect(dsfInfo.sampleRate == 2_822_400)
        #expect(dsfInfo.bitDepth == 1)
        #expect(dsfInfo.channels == 2)
        #expect(abs((dsfInfo.duration ?? 0) - 10.0) < 0.01)

        // DFF (DSDIFF) with DSD128 (5,644,800 Hz)
        var dff = Data("FRM8".utf8)
        func appendBE<T: FixedWidthInteger>(_ v: T, to buf: inout Data) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { buf.append(contentsOf: $0) }
        }
        var sndPayload = Data("SND ".utf8)
        sndPayload.append(Data("FS  ".utf8))
        appendBE(UInt64(4), to: &sndPayload)
        appendBE(UInt32(5_644_800), to: &sndPayload)
        sndPayload.append(Data("CHNL".utf8))
        appendBE(UInt64(2), to: &sndPayload)
        appendBE(UInt16(2), to: &sndPayload)

        appendBE(UInt64(4 + 12 + sndPayload.count), to: &dff)
        dff.append(Data("DSD ".utf8))
        dff.append(Data("PROP".utf8))
        appendBE(UInt64(sndPayload.count), to: &dff)
        dff.append(sndPayload)

        let dffInfo = try #require(DLNAAudioHeaderProbe.parse(prefix: dff))
        #expect(dffInfo.format == .dff)
        #expect(dffInfo.sampleRate == 5_644_800)
        #expect(dffInfo.bitDepth == 1)
        #expect(dffInfo.channels == 2)
    }

    @Test("解析 M4A 容器中的 24-bit / 192 kHz ALAC Magic Cookie 与 MP3 帧头")
    func parsesALACInM4AAndMP3Frame() throws {
        func atom(_ type: String, _ payload: Data) -> Data {
            var box = Data()
            var size = UInt32(8 + payload.count).bigEndian
            withUnsafeBytes(of: &size) { box.append(contentsOf: $0) }
            box.append(Data(type.utf8))
            box.append(payload)
            return box
        }
        func be32(_ v: UInt32) -> Data {
            var x = v.bigEndian
            return withUnsafeBytes(of: &x) { Data($0) }
        }
        func be16(_ v: UInt16) -> Data {
            var x = v.bigEndian
            return withUnsafeBytes(of: &x) { Data($0) }
        }

        // ftyp M4A
        var ftypBody = Data("M4A ".utf8)
        ftypBody.append(be32(0))
        let ftyp = atom("ftyp", ftypBody)

        // mdhd v0: timescale = 192,000, duration = 1,920,000 (10s)
        var mdhdBody = Data([0, 0, 0, 0]) // version + flags
        mdhdBody.append(be32(0))          // creation
        mdhdBody.append(be32(0))          // modification
        mdhdBody.append(be32(192_000))    // timescale
        mdhdBody.append(be32(1_920_000))  // duration
        mdhdBody.append(be32(0))          // lang + quality
        let mdhd = atom("mdhd", mdhdBody)

        // inner alac magic cookie box: 4 bytes fullbox flags + 24 bytes ALACSpecificConfig
        var cookieBody = Data([0, 0, 0, 0])
        cookieBody.append(be32(4096))              // frameLength
        cookieBody.append(contentsOf: [0, 24, 40, 10, 14]) // compatibleVersion=0, bitDepth=24, pb, mb, kb
        cookieBody.append(contentsOf: [2])         // numChannels = 2
        cookieBody.append(be16(255))               // maxRun
        cookieBody.append(be32(0))                 // maxFrameBytes
        cookieBody.append(be32(4_608_000))         // avgBitRate
        cookieBody.append(be32(192_000))           // sampleRate = 192 kHz
        let innerAlac = atom("alac", cookieBody)

        // AudioSampleEntry 'alac': 6 reserved + 2 dataRefIdx + 8 reserved + 2 ch + 2 sampleSize + 4 reserved + 4 srFixed
        var sampleEntry = Data(repeating: 0, count: 6)
        sampleEntry.append(be16(1))
        sampleEntry.append(Data(repeating: 0, count: 8))
        sampleEntry.append(be16(2))
        sampleEntry.append(be16(16))
        sampleEntry.append(Data(repeating: 0, count: 4))
        sampleEntry.append(be32(44_100 << 16))
        sampleEntry.append(innerAlac)
        let outerAlac = atom("alac", sampleEntry)

        var stsdBody = Data([0, 0, 0, 0])
        stsdBody.append(be32(1))
        stsdBody.append(outerAlac)
        let stsd = atom("stsd", stsdBody)
        let stbl = atom("stbl", stsd)
        let minf = atom("minf", stbl)
        let mdia = atom("mdia", mdhd + minf)
        let trak = atom("trak", mdia)
        let moov = atom("moov", trak)

        let m4aInfo = try #require(DLNAAudioHeaderProbe.parse(prefix: ftyp + moov))
        #expect(m4aInfo.format == .m4a)
        #expect(m4aInfo.audioCodec == .alac)
        #expect(m4aInfo.sampleRate == 192_000)
        #expect(m4aInfo.bitDepth == 24)
        #expect(m4aInfo.channels == 2)
        #expect(abs((m4aInfo.duration ?? 0) - 10.0) < 0.01)

        // MP3 with ID3v2 header + MPEG1 Layer3 320kbps 44.1kHz stereo frame (FF FB E0 00)
        var mp3 = Data("ID3".utf8)
        mp3.append(contentsOf: [0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04]) // 4 bytes body
        mp3.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        mp3.append(contentsOf: [0xFF, 0xFB, 0xE0, 0x00, 0x00, 0x00])
        let mp3Info = try #require(DLNAAudioHeaderProbe.parse(prefix: mp3))
        #expect(mp3Info.format == .mp3)
        #expect(mp3Info.sampleRate == 44_100)
        #expect(mp3Info.bitRateKbps == 320)
        #expect(mp3Info.channels == 2)
    }
}
