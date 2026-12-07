import Foundation
import Testing
@testable import PrimuseKit

@Suite("OggOpusProgressiveDemuxer")
struct OggOpusProgressiveDemuxerTests {
    private static func makeOpusHead(
        version: UInt8 = 1,
        channels: UInt8 = 2,
        preSkip: UInt16 = 312,
        inputSampleRate: UInt32 = 48_000,
        outputGainDBQ8: Int16 = 0,
        mappingFamily: UInt8 = 0
    ) -> Data {
        var head = Data("OpusHead".utf8)
        head.append(version)
        head.append(channels)
        head.append(UInt8(truncatingIfNeeded: preSkip))
        head.append(UInt8(truncatingIfNeeded: preSkip >> 8))
        head.append(UInt8(truncatingIfNeeded: inputSampleRate))
        head.append(UInt8(truncatingIfNeeded: inputSampleRate >> 8))
        head.append(UInt8(truncatingIfNeeded: inputSampleRate >> 16))
        head.append(UInt8(truncatingIfNeeded: inputSampleRate >> 24))
        let rawGain = UInt16(bitPattern: outputGainDBQ8)
        head.append(UInt8(truncatingIfNeeded: rawGain))
        head.append(UInt8(truncatingIfNeeded: rawGain >> 8))
        head.append(mappingFamily)
        return head
    }

    private static func segments(forPacketLengths lengths: [Int]) -> [UInt8] {
        var table: [UInt8] = []
        for length in lengths {
            var remaining = length
            while remaining >= 255 {
                table.append(255)
                remaining -= 255
            }
            table.append(UInt8(remaining))
        }
        return table
    }

    @Test("Reassembles multi-segment and cross-page Opus packets across 1-byte chunks")
    func reassemblesFragmentedPacketsAcrossArbitraryChunks() throws {
        let serial: UInt32 = 0x51A2_B3C4
        let headBody = Self.makeOpusHead(channels: 2, preSkip: 312, outputGainDBQ8: 256)
        let page0 = OggOpusProgressiveDemuxer.makeOggPage(
            headerType: 0x02,
            granulePosition: 0,
            serialNumber: serial,
            pageSequenceNumber: 0,
            segmentLengths: [UInt8(headBody.count)],
            body: headBody
        )

        // OpusTags 跨两个 Ogg 页，模拟带大段注释或封面的转码头。
        var tagsPart1 = Data("OpusTags".utf8)
        tagsPart1.append(Data(repeating: 0x41, count: 255 * 2 - 8))
        let page1 = OggOpusProgressiveDemuxer.makeOggPage(
            headerType: 0x00,
            granulePosition: 0,
            serialNumber: serial,
            pageSequenceNumber: 1,
            segmentLengths: [255, 255],
            body: tagsPart1
        )
        let tagsPart2 = Data(repeating: 0x42, count: 40)
        let page2 = OggOpusProgressiveDemuxer.makeOggPage(
            headerType: 0x01,
            granulePosition: 0,
            serialNumber: serial,
            pageSequenceNumber: 2,
            segmentLengths: [40],
            body: tagsPart2
        )

        // 包 1 恰好 510 字节(255 + 255 + 0)，包 2 跨页(前半页 255 字节，后半页 90 字节)。
        var pkt1 = Data([0xFC]) // CELT FB 20ms stereo, 1 frame -> 960 samples
        pkt1.append(Data(repeating: 0x11, count: 509))

        var pkt2 = Data([0xFD]) // CELT FB 20ms stereo, code 1 (2 frames) -> 1920 samples
        pkt2.append(Data(repeating: 0x22, count: 344)) // 255 + 90 = 345 bytes

        var page3Body = Data()
        page3Body.append(pkt1)
        page3Body.append(pkt2.prefix(255))
        let page3 = OggOpusProgressiveDemuxer.makeOggPage(
            headerType: 0x00,
            granulePosition: 960 + 312,
            serialNumber: serial,
            pageSequenceNumber: 3,
            segmentLengths: [255, 255, 0, 255],
            body: page3Body
        )

        let pkt3 = Data([0xFC, 0xFF, 0xFE]) // 960 samples
        var page4Body = Data(pkt2.dropFirst(255))
        page4Body.append(pkt3)
        // 总计 960 + 1920 + 960 = 3840 采样；设 EOS 有效采样为 3500(含 preSkip 为 3812)。
        let page4 = OggOpusProgressiveDemuxer.makeOggPage(
            headerType: 0x01 | 0x04,
            granulePosition: 3_500 + 312,
            serialNumber: serial,
            pageSequenceNumber: 4,
            segmentLengths: [90, UInt8(pkt3.count)],
            body: page4Body
        )

        var stream = Data()
        stream.append(page0)
        stream.append(page1)
        stream.append(page2)
        stream.append(page3)
        stream.append(page4)

        var demuxer = OggOpusProgressiveDemuxer()
        var header: OggOpusStreamHeader?
        var packets: [OggOpusPacket] = []
        var validSamples: Int64?

        // 逐 7 字节零碎喂入，覆盖任意分块边界。
        var offset = 0
        while offset < stream.count {
            let end = min(offset + 7, stream.count)
            let batch = try demuxer.push(stream[offset..<end])
            if let h = batch.header { header = h }
            packets.append(contentsOf: batch.packets)
            if let total = batch.totalValidSamples48kHz { validSamples = total }
            offset = end
        }

        let resolvedHeader = try #require(header)
        #expect(resolvedHeader.channelCount == 2)
        #expect(resolvedHeader.preSkip == 312)
        #expect(resolvedHeader.outputGainDBQ8 == 256)
        #expect(abs(resolvedHeader.linearOutputGain - pow(10.0, 1.0 / 20.0)) < 0.0001)
        #expect(demuxer.audioDataOffset == Int64(page0.count + page1.count + page2.count))
        #expect(demuxer.audioContainerBytes == Int64(page3.count + page4.count))
        #expect(packets.count == 3)
        #expect(packets[0] == OggOpusPacket(data: pkt1, sampleCount48kHz: 960))
        #expect(packets[1] == OggOpusPacket(data: pkt2, sampleCount48kHz: 1_920))
        #expect(packets[2] == OggOpusPacket(data: pkt3, sampleCount48kHz: 960))
        #expect(validSamples == 3_500)

        // 同时验证 64KB 级大块切片(Data.startIndex 非 0)下的 CRC-32 与续页计算。
        var padded = Data(repeating: 0xAA, count: 40_000)
        padded.append(stream)
        let nonZeroSlice = padded[40_000...]
        var sliceDemuxer = OggOpusProgressiveDemuxer()
        let splitPoint = nonZeroSlice.startIndex + page0.count + page1.count + 10
        let firstHalf = try sliceDemuxer.push(nonZeroSlice[nonZeroSlice.startIndex..<splitPoint])
        let secondHalf = try sliceDemuxer.push(nonZeroSlice[splitPoint..<nonZeroSlice.endIndex])
        #expect(firstHalf.header == resolvedHeader)
        #expect(firstHalf.packets + secondHalf.packets == packets)
        #expect(secondHalf.totalValidSamples48kHz == 3_500)
    }

    @Test("Computes RFC 6716 sample counts across SILK, Hybrid and CELT frame codes")
    func rfc6716PacketSampleCounts() throws {
        // SILK 10/20/40/60ms, code 0 (1 frame)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x00])) == 480)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x08])) == 960)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x10])) == 1_920)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x18])) == 2_880)

        // Hybrid 10/20ms, code 2 (2 frames)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x62])) == 960)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x6A])) == 1_920)

        // CELT 2.5/5/10/20ms, code 3 (arbitrary frame count)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0x83, 0x04])) == 480)
        #expect(try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0xFF, 0x06])) == 5_760)

        // Invalid: 0 frames or > 120ms (5760 samples)
        #expect(throws: OggOpusDemuxError.invalidOpusPacket) {
            _ = try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0xFF, 0x00]))
        }
        #expect(throws: OggOpusDemuxError.invalidOpusPacket) {
            _ = try OggOpusProgressiveDemuxer.packetSampleCount48kHz(Data([0xFF, 0x07]))
        }
    }

    @Test("Rejects non-Ogg bodies, bad checksums and surround mappings before audio output")
    func rejectsUnsupportedOrCorruptInputs() {
        var jsonDemuxer = OggOpusProgressiveDemuxer()
        #expect(throws: OggOpusDemuxError.invalidOggCapturePattern) {
            _ = try jsonDemuxer.push(Data("{\"subsonic-response\":{\"status\":\"failed\"}}".utf8))
        }

        let surroundHead = Self.makeOpusHead(channels: 6, mappingFamily: 1)
        let surroundPage = OggOpusProgressiveDemuxer.makeOggPage(
            headerType: 0x02,
            granulePosition: 0,
            serialNumber: 1,
            pageSequenceNumber: 0,
            segmentLengths: [UInt8(surroundHead.count)],
            body: surroundHead
        )
        var surroundDemuxer = OggOpusProgressiveDemuxer()
        #expect(throws: OggOpusDemuxError.unsupportedChannelMapping(channels: 6, family: 1)) {
            _ = try surroundDemuxer.push(surroundPage)
        }

        var corrupted = surroundPage
        corrupted[corrupted.count - 1] ^= 0xFF
        var crcDemuxer = OggOpusProgressiveDemuxer()
        #expect(throws: OggOpusDemuxError.corruptedPageChecksum) {
            _ = try crcDemuxer.push(corrupted)
        }
    }
}
