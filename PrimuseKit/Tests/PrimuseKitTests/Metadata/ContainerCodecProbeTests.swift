import Foundation
import Testing
@testable import PrimuseKit

@Suite("Codec probe over byte ranges")
struct ContainerCodecProbeTests {
    @Test("AV3A audio tracks keep their own codec even with an MP4 or M4A extension")
    func audioVivid() {
        let file = ftyp() + mdat(200_000) + moov(tracks: [track(handler: "soun", entry: "av3a")])
        for container in [AudioFormat.m4a, .mp4] {
            #expect(probe(file, container: container).codec == .av3a)
        }
        #expect(AudioFormat.from(fileExtension: "AV3A") == .av3a)
        #expect(AudioFormat.av3a.prefersFFmpegDecoder)
        #expect(!AudioFormat.av3a.isLossless)
        #expect(ContainerAudioCodecPolicy.codec(named: "AV3A") == .av3a)
        #expect(ContainerAudioCodecPolicy.codec(coreAudioFormatID: 0x61763361) == .av3a)
    }

    @Test("E-AC-3 with Atmos objects is told apart from plain E-AC-3")
    func dolbyAtmos() {
        let atmos = ftyp() + moov(tracks: [track(handler: "soun", entry: "ec-3", boxes: DolbyFixtures.atmos)]) + mdat(200_000)
        let plain = ftyp() + moov(tracks: [track(handler: "soun", entry: "ec-3", boxes: DolbyFixtures.surround)]) + mdat(200_000)
        #expect(probe(atmos, container: .m4a).codec == .eac3Atmos)
        #expect(probe(atmos, container: .m4a).reads.count == 1)
        #expect(probe(plain, container: .mp4).codec == .eac3)
        #expect(probe(ftyp() + moov(tracks: [track(handler: "soun", entry: "ec-3")]), container: .m4a).codec == .eac3)

        // 第一窗恰好断在配置盒子前面:再读一段,不能当成普通 E-AC-3 记下来。
        let window = Int(ContainerCodecProbe.windowByteCount)
        func file(padding: Int) -> [UInt8] {
            ftyp() + moov(tracks: [track(handler: "soun", entry: "ec-3", padding: padding, boxes: DolbyFixtures.atmos)]) + mdat(1_000)
        }
        let base = file(padding: 1)
        let configuration = Data(base).range(of: Data("dec3".utf8))!.lowerBound
        for cut in [0, 4, 9] {
            let run = probe(file(padding: 1 + window - configuration - cut), container: .m4a)
            #expect(run.codec == .eac3Atmos)
            #expect(run.reads.count == 2)
        }
    }

    @Test("moov ahead of the audio is read in one window")
    func movieFirst() {
        let file = ftyp() + moov(tracks: [track(handler: "soun", entry: "alac")]) + mdat(200_000)
        let run = probe(file, container: .m4a)
        #expect(run.codec == .alac)
        #expect(run.reads.count == 1)
        #expect(run.reads.allSatisfy { $0.length <= ContainerCodecProbe.windowByteCount })
    }

    @Test("moov after mdat costs one more window, not the audio")
    func movieLast() {
        let file = ftyp() + mdat(3_000_000) + moov(tracks: [track(handler: "soun", entry: "mp4a")])
        let run = probe(file, container: .m4a)
        #expect(run.codec == .aac)
        #expect(run.reads.count == 2)
        #expect(run.bytesRead < 200_000)
    }

    @Test("A video track ahead of the audio is skipped, even past the first window")
    func videoTrackFirst() {
        let video = track(handler: "vide", entry: "avc1", padding: 150_000)
        let file = ftyp() + moov(tracks: [video, track(handler: "soun", entry: "alac")]) + mdat(10_000)
        let run = probe(file, container: .mp4)
        #expect(run.codec == .alac)
        #expect(run.reads.count == 2)
    }

    @Test("Unknown or missing sample entries are read-but-unknown")
    func unknown() {
        let encrypted = ftyp() + moov(tracks: [track(handler: "soun", entry: "enca")]) + mdat(1_000)
        #expect(probe(encrypted, container: .m4a).codec == nil)
        #expect(probe(encrypted, container: .m4a).finished)

        let noMovie = ftyp() + mdat(100_000)
        #expect(probe(noMovie, container: .m4a).codec == nil)
        #expect(probe(noMovie, container: .m4a).finished)

        let garbage = [UInt8](repeating: 0xFF, count: 4_096)
        #expect(probe(garbage, container: .m4a).codec == nil)
        #expect(probe(garbage, container: .m4a).reads.count == 1)
    }

    @Test("Formats outside the multi-codec containers are never read")
    func otherFormats() {
        let probe = ContainerCodecProbe(container: .flac, fileSize: 1_000)
        #expect(probe.step == .finished(nil))
    }

    @Test("CAF goes through the header parser")
    func caf() {
        var file = Array("caff".utf8) + [0, 1, 0, 0] + Array("desc".utf8) + be64(32)
        file += be64(Double(44_100).bitPattern) + Array("alac".utf8) + be32(1)
        file += be32(4_096) + be32(4_096) + be32(2) + be32(0)
        file += [UInt8](repeating: 0, count: 600_000)
        #expect(probe(file, container: .caf).codec == .alac)
    }

    // MARK: - Driver

    private struct Run {
        var codec: AudioFormat?
        var finished = false
        var reads: [(offset: Int64, length: Int64)] = []
        var bytesRead: Int64 { reads.reduce(0) { $0 + $1.length } }
    }

    private func probe(_ file: [UInt8], container: AudioFormat) -> Run {
        var probe = ContainerCodecProbe(container: container, fileSize: Int64(file.count))
        var run = Run()
        while case .read(let offset, let length) = probe.step, run.reads.count < 20 {
            run.reads.append((offset, length))
            let start = Int(offset)
            let end = min(file.count, start + Int(length))
            probe.consume(start < end ? Data(file[start..<end]) : Data())
        }
        if case .finished(let codec) = probe.step {
            run.codec = codec
            run.finished = true
        }
        return run
    }

    // MARK: - Fixtures

    private func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    private func be32(_ v: Int) -> [UInt8] { (0..<4).reversed().map { UInt8((v >> (8 * $0)) & 0xFF) } }
    private func be64(_ v: UInt64) -> [UInt8] { (0..<8).reversed().map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }

    private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        be32(8 + payload.count) + Array(type.utf8) + payload
    }

    private func ftyp() -> [UInt8] {
        box("ftyp", Array("M4A ".utf8) + be32(0) + Array("M4A mp42isom".utf8))
    }

    private func mdat(_ count: Int) -> [UInt8] {
        box("mdat", [UInt8](repeating: 0x5A, count: count))
    }

    private func moov(tracks: [[UInt8]]) -> [UInt8] {
        box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + tracks.flatMap { $0 }
            + box("udta", box("meta", [UInt8](repeating: 0, count: 64))))
    }

    /// `padding` 撑大 stsd 前面的盒子,模拟视频轨很长的采样表。
    private func track(handler: String, entry: String, padding: Int = 0, boxes: [UInt8] = []) -> [UInt8] {
        let hdlr = box("hdlr", [0, 0, 0, 0] + be32(0) + Array(handler.utf8) + [UInt8](repeating: 0, count: 13))
        let sampleEntry = box(entry, [UInt8](repeating: 0, count: 6) + be16(1) + [UInt8](repeating: 0, count: 8)
            + be16(2) + be16(16) + [0, 0, 0, 0] + be32(44_100 << 16) + boxes)
        let stsd = box("stsd", [0, 0, 0, 0] + be32(1) + sampleEntry)
        let stbl = box("stbl", stsd + box("stts", be32(0) + be32(0)))
        let filler = padding > 0 ? box("free", [UInt8](repeating: 0, count: padding)) : []
        let minf = box("minf", box("smhd", [UInt8](repeating: 0, count: 8)) + filler + stbl)
        let mdia = box("mdia", box("mdhd", [UInt8](repeating: 0, count: 24)) + hdlr + minf)
        return box("trak", box("tkhd", [UInt8](repeating: 0, count: 84)) + mdia)
    }
}

/// `dec3` 盒子:768 kbps、一条 5.1 独立子流;全景声那份末尾带着扩展标志和复杂度 16。
enum DolbyFixtures {
    static let surround: [UInt8] = [0, 0, 0, 13] + Array("dec3".utf8) + [0x18, 0x00, 0x20, 0x0F, 0x00]
    static let atmos: [UInt8] = [0, 0, 0, 15] + Array("dec3".utf8) + [0x18, 0x00, 0x20, 0x0F, 0x00, 0x01, 0x10]
}

@Suite("Codec from server catalogue numbers")
struct ContainerCodecCatalogTests {
    @Test("A bit rate no AAC stream can reach marks the M4A lossless")
    func aboveAACCeiling() {
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 850, sampleRate: 44_100, channelCount: 2, container: .m4a
        ) == .alac)
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 2_400, sampleRate: 96_000, channelCount: 2, container: .m4a
        ) == .alac)
        // 96 kHz 立体声 AAC 的上限是 1152 kbps:1000 kbps 还说不准。
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 1_000, sampleRate: 96_000, channelCount: 2, container: .m4a
        ) == nil)
    }

    @Test("Lossy-range, multichannel or incomplete numbers settle nothing")
    func undecided() {
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 256, sampleRate: 44_100, channelCount: 2, container: .m4a
        ) == nil)
        // 44.1 kHz 立体声超过 AAC 上限 529 kbps,但没到 AC-3 的 640 kbps。
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 600, sampleRate: 44_100, channelCount: 2, container: .m4a
        ) == nil)
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 768, sampleRate: 48_000, channelCount: 6, container: .m4a
        ) == nil)
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 900, sampleRate: 44_100, channelCount: nil, container: .m4a
        ) == nil)
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 900, sampleRate: nil, channelCount: 2, container: .m4a
        ) == nil)
        #expect(ContainerAudioCodecPolicy.codec(
            catalogBitRateKbps: 900, sampleRate: 44_100, channelCount: 2, container: .wma
        ) == nil)
    }

    @Test("Only M4A rows whose bit rate leaves the codec open are queued for a header read")
    func headerReadQueue() {
        #expect(!ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(bitRateKbps: 256, container: .m4a))
        #expect(!ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(bitRateKbps: 320, container: .mp4))
        #expect(ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(bitRateKbps: 480, container: .m4a))
        #expect(ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(bitRateKbps: nil, container: .m4a))
        #expect(ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(bitRateKbps: 0, container: .m4a))
        #expect(ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(bitRateKbps: 192, container: .wma))
    }
}
