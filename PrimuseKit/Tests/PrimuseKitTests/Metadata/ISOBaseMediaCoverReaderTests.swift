import Foundation
import Testing
@testable import PrimuseKit

@Suite("Reading only the cover out of an MP4")
struct ISOBaseMediaCoverReaderTests {
    private let picture = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })

    @Test("The sample tables of a long audiobook are stepped over, wherever its movie box sits", arguments: [true, false])
    func longAudiobook(movieComesFirst: Bool) async throws {
        let movie = movieBox(sampleTableByteCount: 9 * 1024 * 1024, tags: iTunesTags(cover: picture))
        let media = box("mdat", Data(count: 700_000))
        let source = RangeSource(movieComesFirst ? fileType + movie + media : fileType + media + movie)
        #expect(try await source.readCover() == .found(picture))
        #expect(source.fetchedByteCount < 400_000, "The picture and a few headers, not the whole movie box")
        #expect(source.requestCount <= 3)
    }

    @Test("A picture already in hand needs no request")
    func everythingInTheHead() async throws {
        let small = Data(picture.prefix(20_000))
        let source = RangeSource(fileType + movieBox(sampleTableByteCount: 40_000, tags: iTunesTags(cover: small)))
        #expect(try await source.readCover() == .found(small))
        #expect(source.requestCount == 0)
    }

    @Test("QuickTime writes the tag box without a version number")
    func quickTimeTagBox() async throws {
        let tags = box("meta", handler, box("ilst", item("covr", picture)))
        let source = RangeSource(fileType + movieBox(sampleTableByteCount: 1_000, tags: tags))
        #expect(try await source.readCover() == .found(picture))
    }

    @Test("Tags without a picture mean there is none", arguments: [0, 3_000_000])
    func noPicture(sampleTableByteCount: Int) async throws {
        let emptyBox = box("meta", version, handler, box("ilst", box("covr")))
        for tags in [iTunesTags(cover: nil), iTunesTags(cover: Data()), emptyBox] {
            let movie = movieBox(sampleTableByteCount: sampleTableByteCount, tags: tags)
            let source = RangeSource(fileType + movie + box("mdat", Data(count: 100)))
            #expect(try await source.readCover() == .absent)
        }
    }

    @Test("Layouts this reader does not know say nothing about the cover")
    func unknownLayouts() async throws {
        let numberedItem = be(24) + be(1) + Data(count: 16)
        let numbered = box("meta", version, handler, box("keys", Data(count: 8)), box("ilst", numberedItem))
        let cutShort = box("meta", version, handler, box("ilst", be(5_000), Data("covr".utf8)))
        let tagInside = box("meta", version, handler, box("ID32", Data(count: 20)))
        for tags in [numbered, cutShort, tagInside] {
            let source = RangeSource(fileType + movieBox(sampleTableByteCount: 1_000, tags: tags))
            #expect(try await source.readCover() == .incomplete)
        }
        let withoutMovie = RangeSource(fileType + box("mdat", Data(count: 5_000)))
        #expect(try await withoutMovie.readCover() == .incomplete)
        let webPage = RangeSource(Data("<!DOCTYPE html><html></html>".utf8))
        #expect(try await webPage.readCover() == .incomplete)
    }

    @Test("Without the file size nothing can be concluded")
    func unknownFileSize() async throws {
        let file = fileType + movieBox(sampleTableByteCount: 1_000, tags: iTunesTags(cover: nil))
        let search = try await ISOBaseMediaCoverReader.read(head: file, fileSize: 0) { _, _ in
            Issue.record("Unexpected range read")
            return Data()
        }
        #expect(search == .incomplete)
    }

    @Test("Short answers are read on, an empty one is a failed read")
    func shortAnswers() async throws {
        let movie = movieBox(sampleTableByteCount: 200_000, tags: iTunesTags(cover: picture))
        let file = fileType + box("mdat", Data(count: 400_000)) + movie
        let source = RangeSource(file, maximumAnswerByteCount: 50_000)
        #expect(try await source.readCover() == .found(picture))
        let head = Data(file.prefix(1_000)), size = Int64(file.count)
        await #expect(throws: ISOBaseMediaRangeReader.ReadError.self) {
            try await ISOBaseMediaCoverReader.read(head: head, fileSize: size) { _, _ in Data() }
        }
    }

    // MARK: - Files

    private var fileType: Data { box("ftyp", Data("M4B ".utf8), Data(count: 4), Data("M4B isom".utf8)) }
    private var handler: Data { box("hdlr", Data(count: 8), Data("mdirappl".utf8), Data(count: 9)) }
    private var version: Data { Data(count: 4) }

    private func movieBox(sampleTableByteCount: Int, tags: Data) -> Data {
        let track = box("trak", box("free", Data(count: sampleTableByteCount)))
        return box("moov", box("mvhd", Data(count: 100)), track, box("udta", box("chpl", Data(count: 60)), tags))
    }

    private func iTunesTags(cover: Data?) -> Data {
        var items = item("\u{A9}nam", Data("Paper boat".utf8)) + item("\u{A9}ART", Data("Paper Lanterns".utf8))
        if let cover { items += item("covr", cover) }
        return box("meta", version, handler, box("ilst", items), box("free", Data(count: 30)))
    }

    private func item(_ type: String, _ value: Data) -> Data {
        box(type, box("data", be(0), be(0), value))
    }

    private func box(_ type: String, _ parts: Data...) -> Data {
        let payload = parts.reduce(into: Data()) { $0.append($1) }
        var result = be(UInt32(payload.count + 8))
        result.append(contentsOf: type.unicodeScalars.map { UInt8($0.value) })
        result.append(payload)
        return result
    }

    private func be(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

/// 按段给出内存里的文件,记下给了几次、多少字节(开头那一段不算)。
private final class RangeSource {
    private let file: Data
    private let maximumAnswerByteCount: Int
    private(set) var requestCount = 0
    private(set) var fetchedByteCount = 0

    init(_ file: Data, maximumAnswerByteCount: Int = .max) {
        self.file = file
        self.maximumAnswerByteCount = maximumAnswerByteCount
    }

    func readCover() async throws -> EmbeddedCoverSearch {
        let head = Data(file.prefix(RemoteMetadataReadPolicy.initialHeadByteCount))
        return try await ISOBaseMediaCoverReader.read(head: head, fileSize: Int64(file.count)) { offset, length in
            #expect(offset >= head.count, "What is in the head must not be read again")
            #expect(offset + length <= file.count)
            requestCount += 1
            let start = Int(offset), end = start + min(Int(length), maximumAnswerByteCount)
            fetchedByteCount += end - start
            return file.subdata(in: start..<end)
        }
    }
}
