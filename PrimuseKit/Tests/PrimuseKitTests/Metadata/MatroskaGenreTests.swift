import Foundation
import Testing
@testable import PrimuseKit

/// MKV、WebM 的流派按偏移读:远端的大视频只取标签那一小段。
@Suite("Matroska genre tags")
struct MatroskaGenreTests {
    /// 记下读了哪些范围。
    private final class Ranges {
        var reads: [Range<Int>] = []
        var byteCount: Int { reads.reduce(0) { $0 + $1.count } }
    }

    private func genre(of file: Data, head headCount: Int, ranges: Ranges = Ranges()) async throws -> String? {
        try await EmbeddedTagMetadataParser.matroskaGenre(head: file.prefix(headCount), fileSize: Int64(file.count)) { offset, count in
            let range = Int(offset)..<Int(offset + count)
            ranges.reads.append(range)
            return file.subdata(in: range)
        }
    }

    /// ffmpeg、yt-dlp 把标签写在画面前面。
    @Test("Tags in front of the media data are read from the head alone")
    func tagsInFront() async throws {
        let file = segment([tracks, tags(simpleTag("ENCODER", "Lavf") + simpleTag("GENRE", "华语流行")), cluster(byteCount: 400_000)])
        let ranges = Ranges()
        #expect(try await genre(of: file, head: 8_192, ranges: ranges) == "华语流行")
        #expect(ranges.reads.isEmpty)
    }

    /// mkvmerge 把标签写在文件末尾,开头的索引里记着位置。
    @Test("Tags after the media data are found through the index without reading the media data")
    func tagsAtTheEnd() async throws {
        let file = indexedSegment(media: cluster(byteCount: 3_000_000), tags: tags(simpleTag("genre", "Rock") + simpleTag("GENRE", "民谣") + simpleTag("Genre", "rock")))
        let ranges = Ranges()
        #expect(try await genre(of: file, head: 4_096, ranges: ranges) == "Rock; 民谣")
        #expect(ranges.reads.count <= 3)
        #expect(ranges.byteCount < 2_048)
    }

    @Test("A video site's category is not a genre")
    func videoCategories() async throws {
        func read(_ value: String) async throws -> String? {
            try await genre(of: segment([tracks, tags(simpleTag("GENRE", value)), cluster(byteCount: 100)]), head: 4_096)
        }
        #expect(try await read("Music") == nil)
        #expect(try await read("People & Blogs") == nil)
        #expect(try await read("Music; Rock") == "Rock")
        #expect(try await read("World Music") == "World Music")
    }

    @Test("Chapter tags, other fields and files without tags give nothing")
    func nothingToRead() async throws {
        let chapter = element(0x7373, element(0x63C0, element(0x63C4, Data([7]))) + simpleTag("GENRE", "Jazz"))
        #expect(try await genre(of: segment([tracks, element(0x1254C367, chapter), cluster(byteCount: 100)]), head: 4_096) == nil)
        #expect(try await genre(of: segment([tracks, tags(simpleTag("TITLE", "Song")), cluster(byteCount: 100)]), head: 4_096) == nil)
        #expect(try await genre(of: segment([tracks, cluster(byteCount: 100)]), head: 4_096) == nil)
        #expect(try await genre(of: Data("ftypisom, not Matroska".utf8), head: 16) == nil)
        #expect(try await genre(of: Data(), head: 0) == nil)
    }

    /// 没有索引、标签又在画面后面:不为它把画面一段段走过去。
    @Test("Without an index the media data is not walked")
    func unindexedTagsAtTheEnd() async throws {
        let media = (0..<50).map { _ in cluster(byteCount: 20_000) }
        let ranges = Ranges()
        #expect(try await genre(of: segment([tracks] + media + [tags(simpleTag("GENRE", "Rock"))]), head: 4_096, ranges: ranges) == nil)
        #expect(ranges.reads.isEmpty)
    }

    @Test("A damaged length does not crash or read past the end")
    func damaged() async throws {
        var file = segment([tracks, tags(simpleTag("GENRE", "Rock"))])
        file.removeLast(6)
        _ = try? await genre(of: file, head: 4_096)
        _ = try? await genre(of: file.prefix(40), head: 40)
    }

    // MARK: 拼文件

    private var tracks: Data { element(0x1654AE6B, element(0xAE, element(0xD7, Data([1])) + element(0x83, Data([1])) + element(0x86, Data("V_AV1".utf8)))) }
    private var header: Data { element(0x1A45DFA3, element(0x4282, Data("matroska".utf8))) }

    private func segment(_ children: [Data]) -> Data { header + element(0x18538067, children.reduce(Data(), +)) }

    /// 开头是 SeekHead,记着 Tracks 与 Tags 相对于 Segment 内容的位置(固定写 8 字节,长度不随数值变)。
    private func indexedSegment(media: Data, tags: Data) -> Data {
        func seek(_ id: Int, _ position: Int) -> Data {
            element(0x4DBB, element(0x53AB, bytes(id, 4)) + element(0x53AC, bytes(position, 8)))
        }
        let indexLength = element(0x114D9B74, seek(0x1654AE6B, 0) + seek(0x1254C367, 0)).count
        let index = element(0x114D9B74, seek(0x1654AE6B, indexLength) + seek(0x1254C367, indexLength + tracks.count + media.count))
        return segment([index, tracks, media, tags])
    }

    private func cluster(byteCount: Int) -> Data { element(0x1F43B675, element(0xE7, Data([0])) + element(0xA3, Data(repeating: 0x81, count: byteCount))) }
    private func tags(_ simpleTags: Data) -> Data { element(0x1254C367, element(0x7373, element(0x63C0, Data()) + simpleTags)) }
    private func simpleTag(_ name: String, _ text: String) -> Data {
        element(0x67C8, element(0x45A3, Data(name.utf8)) + element(0x4487, Data(text.utf8)))
    }

    private func element(_ id: Int, _ body: Data) -> Data {
        let length = (1...8).first { body.count < (1 << (7 * $0)) - 1 }!
        return bytes(id, (Int.bitWidth - id.leadingZeroBitCount + 7) / 8) + bytes((1 << (7 * length)) | body.count, length) + body
    }

    private func bytes(_ value: Int, _ count: Int) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}
