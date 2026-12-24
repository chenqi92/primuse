import Foundation
import Testing
@testable import PrimuseKit

/// 改标签时音频不进内存:交给改写的只有装着标签的那一部分,写回的文件与整个文件放进内存改出来的一字节不差。
@Suite struct AudioTagImageTests {
    private static let audio = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })

    private static func box(_ key: String, _ payload: Data) -> Data {
        OrderedTagContainer.integer(payload.count + 8, bytes: 4) + key.data(using: .isoLatin1)! + payload
    }

    /// 64 位长度的 `mdat`。
    private static func largeMedia(_ payload: Data) -> Data {
        OrderedTagContainer.integer(1, bytes: 4) + Data("mdat".utf8)
            + OrderedTagContainer.integer(payload.count + 16, bytes: 8) + payload
    }

    private static let movie: Data = {
        let title = box("\u{00A9}nam", box("data", Data([0, 0, 0, 1, 0, 0, 0, 0]) + Data("Sample".utf8)))
        return box("moov", box("mvhd", Data(count: 100))
            + box("udta", box("meta", Data(count: 4) + box("ilst", title))))
    }()

    private static let flac: Data = {
        let vendor = Data("test".utf8)
        let comments = Data([UInt8(vendor.count), 0, 0, 0]) + vendor + Data(count: 4)
        return Data("fLaC".utf8) + Data([0, 0, 0, 34]) + Data(count: 34)
            + Data([0x84]) + OrderedTagContainer.integer(comments.count, bytes: 3) + comments + audio
    }()

    private static let mp3: Data = {
        let text = Data([3]) + Data("Sample".utf8)
        let frame = Data("TIT2".utf8) + Data([0, 0, 0, UInt8(text.count), 0, 0]) + text
        return Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, UInt8(frame.count)]) + frame + audio
    }()

    private struct Sample {
        let name: String
        let format: AudioFormat
        let file: Data
        let added: OrderedTagContainer.Item
    }

    private static let samples: [Sample] = {
        let atom = OrderedTagContainer.Item(ordinal: 0, key: "\u{00A9}cmt", payload: box("data", Data(count: 8) + Data(count: 5_000)))
        let start = box("ftyp", Data("M4A ".utf8))
        return [
            Sample(name: "flac", format: .flac, file: flac, added: .init(ordinal: 0, key: "2", payload: Data("testtext".utf8))),
            Sample(name: "mp3", format: .mp3, file: mp3, added: .init(ordinal: 0, key: "TALB", payload: Data([3]) + Data("Album".utf8))),
            // 标签在音频前面:变长之后搬到文件末尾,原处变成空白。
            Sample(name: "movie first", format: .m4a, file: start + movie + box("mdat", audio), added: atom),
            Sample(name: "movie last", format: .m4a, file: start + box("mdat", audio) + movie, added: atom),
            Sample(name: "several media boxes", format: .m4a,
                   file: start + largeMedia(audio) + movie + box("free", Data(count: 40)) + box("mdat", audio.prefix(9)), added: atom),
        ]
    }()

    private static func withFile(_ data: Data, _ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tag-image-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Song.bin")
        try data.write(to: url)
        try body(url)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Song.bin"], "nothing is left beside the file")
    }

    @Test func rewritesTheSameBytesWithoutTheAudioInMemory() throws {
        for sample in Self.samples {
            let expected = try OrderedTagContainer.replacing(
                in: sample.file, format: sample.format, replacements: [:], appending: [sample.added]
            )
            try Self.withFile(sample.file) { url in
                var handed: [Int] = []
                let changed = try OrderedTagContainer.rewriteTags(at: url, format: sample.format) { data in
                    handed.append(data.count)
                    return try OrderedTagContainer.replacing(
                        in: data, format: sample.format, replacements: [:], appending: [sample.added]
                    )
                }
                #expect(changed)
                #expect(handed.count == 1 && handed[0] < 200_000, "\(sample.name): only the tags are read")
                #expect(try Data(contentsOf: url) == expected, "\(sample.name)")
            }
        }
    }

    @Test func leavesTheFileAloneWhenNothingChanged() throws {
        for sample in Self.samples {
            try Self.withFile(sample.file) { url in
                let identity = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
                let unchanged = try OrderedTagContainer.rewriteTags(at: url, format: sample.format) { data in data }
                let declined = try OrderedTagContainer.rewriteTags(at: url, format: sample.format) { _ in nil }
                #expect(!unchanged && !declined)
                #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int == identity)
            }
        }
    }

    @Test func layoutsWithoutASeparateTagAreEditedWhole() throws {
        // 没有 ID3 头的 MP3、长度写成「到文件末尾」的 `mdat`:分不出来,整个文件交给改写。
        let unbounded = Data(count: 4) + Data("mdat".utf8) + Self.audio
        for (file, format) in [(Self.audio, AudioFormat.mp3), (Self.movie + unbounded, .m4a)] {
            #expect(AudioTagImage(file, format: format) == nil)
            try Self.withFile(file) { url in
                var handed = 0
                let changed = try OrderedTagContainer.rewriteTags(at: url, format: format) { data in
                    handed = data.count
                    return data + Data([1])
                }
                #expect(changed && handed == file.count)
                #expect(try Data(contentsOf: url) == file + Data([1]))
            }
        }
    }

    @Test func refusesAnEditThatTouchedTheAudio() throws {
        for sample in Self.samples {
            let image = try #require(AudioTagImage(sample.file, format: sample.format))
            #expect(image.pieces(of: Data(image.bytes.dropLast())) == nil, "\(sample.name)")
            guard sample.format == .m4a else { continue }
            // 音频前面多出一块:音轨里记的位置全错了。
            #expect(image.pieces(of: Self.box("free", Data(count: 8)) + image.bytes) == nil, "\(sample.name): the audio moved")
        }
    }
}
