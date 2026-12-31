import Foundation
import Testing
@testable import PrimuseKit

/// 标签库写完之后按条目还原:没要改的用原来的字节,要改的用新写的那一份。这里的「写完」是手工拼的,不经过标签库;
/// 真正写文件的那一遍在 App 的 `EmbeddedTagPreservationWriteTests`。
@Suite("Restoring tags a save did not ask to change")
struct EmbeddedTagPreservationTests {
    private typealias Item = OrderedTagContainer.Item

    private func cat(_ parts: Data...) -> Data { parts.reduce(into: Data()) { $0.append($1) } }
    private func ascii(_ text: String) -> Data { Data(text.utf8) }
    private func be(_ value: Int, _ count: Int = 4) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }
    private func le(_ value: Int) -> Data { Data(be(value).reversed()) }

    // MARK: ID3v2

    private let audio = Data([0xff, 0xfb, 0x90, 0x64]) + Data(repeating: 7, count: 200)

    private func id3(_ version: Int, _ frames: [(String, Data)]) -> Data {
        func syncsafe(_ value: Int) -> Data { Data([21, 14, 7, 0].map { UInt8((value >> $0) & 127) }) }
        var body = Data()
        for (key, payload) in frames {
            let size = version == 2 ? be(payload.count, 3) : version == 4 ? syncsafe(payload.count) : be(payload.count)
            body += cat(ascii(key), size, version == 2 ? Data() : Data(count: 2), payload)
        }
        body += Data(count: 32)
        return cat(ascii("ID3"), Data([UInt8(version), 0, 0]), syncsafe(body.count), body)
    }

    private func frames(_ data: Data) throws -> [Item] { try OrderedTagContainer.items(in: data, format: .mp3) }

    @Test(arguments: [2, 3, 4])
    func partialID3DatesKeepTheirPrecisionAndOriginalVersion(version: Int) throws {
        let title = (version == 2 ? "TT2" : "TIT2", cat(Data([0]), ascii("Old Pier")))
        var file = id3(version, [title]) + audio
        for text in ["2024-02-29", "2024-03", "2024"] {
            let date = try #require(ArtistReleaseDate(text: text))
            file = try EmbeddedTagPreservation.settingID3Date(date, in: file)
            let parsed = try #require(ID3TextMetadataParser.parse(file))
            #expect(parsed.year == 2024)
            #expect(parsed.releaseDateTag == date.detailTag)
            #expect(parsed.title == "Old Pier")
            #expect(file[3] == UInt8(version))
            #expect(file.suffix(audio.count) == audio)
        }
    }

    @Test func anUpgradedTagGoesBackToItsOwnVersionWithOnlyTheAskedFramesConverted() throws {
        let volume = cat(ascii("album"), Data([0, 1, 2, 3]))
        let original = id3(3, [
            ("TIT2", cat(Data([0]), ascii("Old Pier"))), ("RVAD", volume), ("TYER", cat(Data([0]), ascii("2019"))),
            ("TDAT", cat(Data([0]), ascii("0405"))), ("TPE1", cat(Data([0]), ascii("Ada Reed"))),
        ])
        let saved = id3(4, [
            ("TIT2", cat(Data([3]), Data("夜航".utf8))), ("TDRC", cat(Data([0]), ascii("2024-01-01T00:00:00Z"))),
            ("TPE1", cat(Data([3]), ascii("Someone Else"))), ("TMOO", cat(Data([3]), ascii("Calm"))),
            ("COMM", cat(Data([3]), ascii("eng"), Data([0]), Data("海边".utf8))),
            ("USLT", cat(Data([3]), ascii("XXX"), Data([0]), ascii("Lanterns"))),
            ("APIC", cat(Data([3]), ascii("image/png"), Data([0, 3]), Data("封面".utf8), Data([0, 9, 8, 7]))),
        ]) + audio
        let fields: EmbeddedTagFields = [.title, .year, .mood, .comment, .lyrics, .cover]
        let result = try EmbeddedTagPreservation.restoring(from: original, in: saved, format: .mp3, changing: fields)
        #expect(result.prefix(6) == original.prefix(6))
        #expect(result.suffix(audio.count) == audio)
        let restored = try frames(result)
        #expect(restored.map(\.key) == ["TIT2", "RVAD", "TYER", "TPE1", "TXXX", "COMM", "USLT", "APIC"])
        #expect(restored[1].payload == volume)
        #expect(restored[2].payload == cat(Data([0]), ascii("2024")))
        #expect(restored[3].payload == cat(Data([0]), ascii("Ada Reed")))
        let mark = Data([0xff, 0xfe])
        func wide(_ text: String) throws -> Data { cat(mark, try #require(text.data(using: .utf16LittleEndian))) }
        #expect(restored[0].payload == cat(Data([1]), try wide("夜航")))
        #expect(restored[4].payload == cat(Data([0]), ascii("MOOD"), Data([0]), ascii("Calm")))
        #expect(restored[5].payload == cat(Data([1]), ascii("eng"), mark, Data([0, 0]), try wide("海边")))
        #expect(restored[6].payload == cat(Data([0]), ascii("XXX"), Data([0]), ascii("Lanterns")))
        #expect(restored[7].payload == cat(Data([1]), ascii("image/png"), Data([0, 3]), try wide("封面"), Data([0, 0, 9, 8, 7])))
    }

    @Test func aTwoPointTwoTagTakesThreeLetterFrames() throws {
        let original = id3(2, [("TT2", cat(Data([0]), ascii("Old Pier"))), ("TSI", cat(Data([0]), ascii("123")))])
        let saved = cat(id3(4, [
            ("TIT2", cat(Data([3]), ascii("Old Pier"))),
            ("APIC", cat(Data([3]), ascii("image/png"), Data([0, 3, 0, 9, 8, 7]))),
        ]), audio)
        let result = try EmbeddedTagPreservation.restoring(from: original, in: saved, format: .mp3, changing: .cover)
        let restored = try frames(result)
        #expect(restored.map(\.key) == ["TT2", "TSI", "PIC"])
        #expect(restored[2].payload == cat(Data([0]), ascii("PNG"), Data([3, 0, 9, 8, 7])))
        #expect(result.suffix(audio.count) == audio)
    }

    /// 标签库只剩它不认识的帧时会把整个标签去掉。
    @Test func aTagTheLibraryRemovedIsPutBack() throws {
        let size = ("TSI", cat(Data([0]), ascii("123")))
        let original = id3(2, [("TT2", cat(Data([0]), ascii("Old Pier"))), size])
        let result = try EmbeddedTagPreservation.restoring(from: original, in: audio, format: .mp3, changing: .title)
        #expect(try frames(result).map(\.key) == ["TSI"])
        #expect(try frames(result).first?.payload == size.1)
        #expect(result.suffix(audio.count) == audio)
        let titled = id3(4, [("TIT2", cat(Data([3]), ascii("Old Pier")))])
        #expect(try EmbeddedTagPreservation.restoring(from: titled, in: audio, format: .mp3, changing: .title) == audio)

        #expect(try EmbeddedTagPreservation.upgradesVersion(of: original, in: titled + audio, format: .mp3))
        #expect(try !EmbeddedTagPreservation.upgradesVersion(of: titled, in: titled + audio, format: .mp3))
        #expect(try !EmbeddedTagPreservation.upgradesVersion(of: original, in: audio, format: .mp3))
        #expect(try !EmbeddedTagPreservation.upgradesVersion(of: Data(), in: titled + audio, format: .mp3))
    }

    @Test func aTagThatLostNothingIsLeftExactlyAsSaved() throws {
        let artist = ("TPE1", cat(Data([3]), ascii("Ada Reed"), Data([0]), ascii("Noor Field")))
        let shelf = ("TXXX", cat(Data([0]), ascii("SHELF"), Data([0]), ascii("B-12")))
        let original = id3(4, [("TIT2", cat(Data([3]), ascii("Old Pier"))), artist, shelf])
        let saved = cat(id3(4, [shelf, artist, ("TIT2", cat(Data([3]), ascii("Harbour Light")))]), audio)
        #expect(try EmbeddedTagPreservation.restoring(from: original, in: saved, format: .mp3, changing: .title) == saved)
        #expect(try EmbeddedTagPreservation.restoring(from: Data(), in: saved, format: .mp3, changing: .title) == saved)
    }

    @Test func anOlderSpellingOfTheEditedFieldDoesNotStayBehind() throws {
        let alias = ("TXXX", cat(Data([0]), ascii("album artist"), Data([0]), ascii("Harbour Quartet")))
        let original = id3(4, [alias, ("TPE2", cat(Data([3]), ascii("Harbour Quartet")))])
        // 标签库改年份时写两帧。
        let dates = ["2024", "2024-01-01T00:00:00Z"].map { ("TDRC", cat(Data([0]), ascii($0))) }
        let saved = cat(id3(4, [alias, ("TPE2", cat(Data([3]), ascii("The Quiet Pier")))] + dates), audio)
        let result = try EmbeddedTagPreservation.restoring(from: original, in: saved, format: .mp3, changing: [.albumArtist, .year])
        #expect(try frames(result).map(\.key) == ["TPE2", "TDRC"])
        #expect(try frames(result).map(\.payload) == [cat(Data([3]), ascii("The Quiet Pier")), dates[0].1])
    }

    // MARK: FLAC

    private func comments(_ vendor: String, _ values: [Data]) -> Data {
        var block = cat(le(vendor.utf8.count), ascii(vendor), le(values.count))
        for value in values { block += cat(le(value.count), value) }
        return block
    }

    private func flac(_ blocks: [(UInt8, Data)]) -> Data {
        var file = cat(ascii("fLaC"), Data([0]), be(34, 3), Data(count: 34))
        for (index, block) in blocks.enumerated() {
            file += cat(Data([index == blocks.count - 1 ? block.0 | 128 : block.0]), be(block.1.count, 3), block.1)
        }
        return file
    }

    @Test func flacKeepsValuesEncodingsAndExtraBlocks() throws {
        let legacy = cat(ascii("PERFORMER="), Data([0xc0, 0xef, 0xb5, 0xc2]))
        let original = flac([
            (4, comments("Fictional", [ascii("Artist=Ada Reed"), ascii("Artist=Noor Field"), legacy, ascii("TRACKNUMBER=03/09"), ascii("YEAR=2019")])),
            (2, ascii("Fict1")), (4, comments("Second", [ascii("SHELF=B-12"), ascii("TRACKNUMBER=1")])), (2, ascii("Fict2")), (1, Data(count: 64)),
        ])
        let saved = flac([
            (4, comments("Fictional", [ascii("ARTIST=Ada Reed"), ascii("DATE=2024"), ascii("TRACKNUMBER=7"), ascii("YEAR=2019")])),
            (2, ascii("Fict1")), (1, Data(count: 100)),
        ]) + audio
        let result = try EmbeddedTagPreservation.restoring(from: original, in: saved, format: .flac, changing: [.trackNumber, .year])
        let items = try OrderedTagContainer.items(in: result, format: .flac)
        #expect(items.map(\.key) == ["0", "4", "2", "4", "2", "1"])
        #expect(items[1].payload == comments("Fictional", [
            ascii("Artist=Ada Reed"), ascii("Artist=Noor Field"), legacy, ascii("TRACKNUMBER=7/09"), ascii("DATE=2024"),
        ]))
        #expect(items[3].payload == comments("Second", [ascii("SHELF=B-12")]))
        #expect(items[2].payload == ascii("Fict1"))
        #expect(items[4].payload == ascii("Fict2"))
        #expect(result.suffix(audio.count) == audio)
    }

    // MARK: MP4

    private func box(_ name: String, _ payload: Data) -> Data {
        cat(be(payload.count + 8), name.data(using: .isoLatin1)!, payload)
    }

    private func value(_ text: String) -> Data { box("data", cat(be(1), be(0), ascii(text))) }

    private func movie(_ items: Data, padding: Int = 0, keys: Bool = false) -> Data {
        let names = keys ? box("keys", cat(be(0), be(1), box("mdta", ascii("title")))) : Data()
        let free = padding > 0 ? box("free", Data(count: padding)) : Data()
        return box("moov", cat(box("mvhd", Data(count: 100)), box("udta", box("meta", cat(be(0), names, box("ilst", items), free)))))
    }

    @Test func mp4ItemsGoBackWithoutMovingTheAudio() throws {
        let artist = box("©ART", cat(value("Ada Reed"), value("Noor Field")))
        let shelf = box("----", cat(box("mean", cat(be(0), ascii("com.example"))), box("name", cat(be(0), ascii("Shelf"))), value("B-12")))
        let original = movie(cat(artist, box("©nam", value("Old Pier")), shelf))
        let media = box("mdat", audio)
        for padding in [512, 0] {
            let head = cat(box("ftyp", ascii("M4A ")), movie(cat(box("©ART", value("Ada Reed Noor Field")), box("©nam", value("Night"))), padding: padding))
            let saved = cat(head, media)
            let result = try EmbeddedTagPreservation.restoring(from: original, in: saved, format: .m4a, changing: .title)
            let items = try OrderedTagContainer.items(in: result, format: .m4a)
            #expect(items.map(\.key) == ["©ART", "©nam", "----"])
            #expect(items[0].payload == cat(value("Ada Reed"), value("Noor Field")))
            #expect(items[1].payload == value("Night"))
            #expect(result.subdata(in: head.count..<(head.count + media.count)) == media)
            // 后面的空白够用时文件一个字节都不变长。
            #expect((result.count == saved.count) == (padding > 0))
        }
    }

    @Test func mp4TagsStoredUnderCustomKeysAreRefusedOnlyWhereTheLibraryWrites() throws {
        #expect(throws: OrderedTagContainer.Failure.unsupportedLayout(check: "mp4.mdtaKeys")) {
            try EmbeddedTagPreservation.requireRestorable(movie(Data(), keys: true), format: .m4a)
        }
        try EmbeddedTagPreservation.requireRestorable(movie(box("©nam", value("Old Pier"))), format: .m4a)
        let elsewhere = box("moov", cat(box("mvhd", Data(count: 100)),
                                        box("meta", cat(be(0), box("keys", cat(be(0), be(1), box("mdta", ascii("title")))), box("ilst", Data())))))
        try EmbeddedTagPreservation.requireRestorable(elsewhere, format: .m4a)
    }

    // MARK: 末尾的旧式标签

    private func ape(_ items: [(String, Data)], header: Bool) -> Data {
        var contents = Data()
        for (key, value) in items { contents += cat(le(value.count), le(0), ascii(key), Data([0]), value) }
        func frame(_ flags: Int) -> Data {
            cat(ascii("APETAGEX"), le(2000), le(contents.count + 32), le(items.count), le(flags), Data(count: 8))
        }
        return cat(header ? frame(0xa000_0000) : Data(), contents, frame(header ? 0x8000_0000 : 0))
    }

    @Test(arguments: [true, false]) func trailingTagsGoBackFieldByField(header: Bool) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("trailing-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: url) }
        let gain = ("MP3GAIN_MINMAX", ascii("089,210"))
        let old = ape([("Title", ascii("Old Pier")), gain, ("Track", ascii("3/9"))], header: header)
        var v1 = cat(ascii("TAG"), Data([0xbe, 0xc9]), Data(count: 122), Data([80]))
        try cat(audio, old, v1).write(to: url)
        let trailing = try TrailingTagPreservation(readingFrom: url, format: .mp3)

        // 标签库写完的样子:旧标签整个重写,前面的音频多了一截。
        var rewritten = Data(count: 128)
        rewritten.replaceSubrange(0..<8, with: ascii("TAGNight"))
        rewritten[126] = 7
        let longer = cat(audio, audio)
        func save() throws { try cat(longer, ape([("TITLE", ascii("Night")), gain, ("ARTIST", ascii("Extra"))], header: true), rewritten).write(to: url) }

        try save()
        try trailing.restore(at: url, format: .mp3, changing: .cover, values: .init(cover: audio))
        #expect(try Data(contentsOf: url) == cat(longer, old, v1))

        try save()
        let values = TrailingTagPreservation.Values(text: [.title: "Night", .trackNumber: "7"])
        try trailing.restore(at: url, format: .mp3, changing: [.title, .trackNumber], values: values)
        v1.replaceSubrange(3..<33, with: rewritten[3..<33])
        v1[126] = 7
        #expect(try Data(contentsOf: url) == cat(longer, ape([("Title", ascii("Night")), gain, ("Track", ascii("7/9"))], header: header), v1))

        try save()
        try trailing.restore(at: url, format: .mp3, changing: .title, values: .init())
        let cleared = try Data(contentsOf: url)
        #expect(cleared.range(of: ascii("Old Pier")) == nil)
        #expect(cleared.range(of: ascii("089,210")) != nil)
    }

    @Test func flacAudioBytesStartingWithTAGAtTailAreRestoredVerbatimWhileValidID3v1PreservesFields() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("trailing-flac-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }

        // 1. Raw compressed FLAC audio bytes starting with "TAG": must NOT be treated as ID3v1,
        // and if TagLib overwrites those 128 audio bytes with an ID3v1 tag, restore puts the raw audio bytes back verbatim.
        var flacTail = Data(count: 128)
        flacTail.replaceSubrange(0..<3, with: ascii("TAG"))
        for i in 3..<128 { flacTail[i] = UInt8((i * 19) & 0xFF) }
        #expect(!TrailingTagPreservation.isPlausibleID3v1(flacTail))
        let original = flac([(4, comments("Fictional", [ascii("TITLE=Old Pier")]))]) + audio + flacTail
        try original.write(to: url)

        let trailing = try TrailingTagPreservation(readingFrom: url, format: .flac)
        let prefix = flac([(4, comments("Fictional", [ascii("TITLE=Harbour Light")]))]) + audio
        // When untouched, restore is a no-op.
        try (prefix + flacTail).write(to: url)
        #expect(try trailing.restore(at: url, format: .flac, changing: .title, values: .init(text: [.title: "Harbour Light"])) == false)

        // When TagLib overwrote those 128 audio bytes with an ID3v1 tag, restore puts back exact audio bytes.
        var corruptedTagLibV1 = Data(count: 128)
        corruptedTagLibV1.replaceSubrange(0..<16, with: ascii("TAGHarbour Light"))
        corruptedTagLibV1[127] = 255
        try (prefix + corruptedTagLibV1).write(to: url)
        #expect(try trailing.restore(at: url, format: .flac, changing: .title, values: .init(text: [.title: "Harbour Light"])) == true)
        #expect(try Data(contentsOf: url) == prefix + flacTail)

        // 2. A genuine ID3v1 tag appended to a FLAC preserves unedited fields while updating changed fields.
        var validV1 = Data(count: 128)
        validV1.replaceSubrange(0..<3, with: ascii("TAG"))
        validV1.replaceSubrange(3..<7, with: Data([0xBE, 0xC9, 0xC2, 0xEB])) // GBK title
        validV1.replaceSubrange(33..<37, with: Data([0xC0, 0xEF, 0xB5, 0xC2])) // GBK artist
        validV1.replaceSubrange(63..<72, with: ascii("Low Water"))
        validV1.replaceSubrange(93..<97, with: ascii("2019"))
        validV1.replaceSubrange(97..<107, with: ascii("Short note"))
        validV1[125] = 0
        validV1[126] = 3
        validV1[127] = 80
        #expect(TrailingTagPreservation.isPlausibleID3v1(validV1))
        try (flac([(4, comments("Fictional", [ascii("ARTIST=Ada Reed")]))]) + audio + validV1).write(to: url)
        let trailingV1 = try TrailingTagPreservation(readingFrom: url, format: .flac)
        try (prefix + corruptedTagLibV1).write(to: url)
        #expect(try trailingV1.restore(at: url, format: .flac, changing: .title, values: .init(text: [.title: "Harbour Light"])) == true)
        let saved = try Data(contentsOf: url)
        #expect(saved.suffix(125).prefix(30) == corruptedTagLibV1[3..<33])
        #expect(saved.suffix(95) == validV1.suffix(95))
    }
}
