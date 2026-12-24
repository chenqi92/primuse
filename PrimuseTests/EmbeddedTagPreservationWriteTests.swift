import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 只存一项(封面、歌词、曲名、改艺人、改年份……)时,文件里别的标签一个字节都不变。
///
/// 样本是手工拼出来的小文件,带着各种写法的标签;存完用这里自己写的解析按条目逐个比,不经过 App 和标签库的读取代码。
/// 每种容器都把能改的项各存一遍,从同一份原文件开始。
final class EmbeddedTagPreservationWriteTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TagPreservation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: 一次存一项

    private enum Field: String, CaseIterable {
        case title, artist, albumArtist, album, genre, year, track, disc, cover, lyrics, comment, composer, bpm, mood, language

        var writebackField: TagMetadataWritebackField? {
            switch self {
            case .title: return .title
            case .artist: return .artist
            case .albumArtist: return .albumArtist
            case .album: return .album
            case .genre: return .genre
            case .year: return .year
            case .track: return .trackNumber
            case .disc: return .discNumber
            default: return nil
            }
        }

        /// 存进去的新值。
        var value: String {
            switch self {
            case .title: return "Harbour Light"
            case .artist: return "Mira Stone"
            case .albumArtist: return "The Quiet Pier"
            case .album: return "潮汐之间"
            case .genre: return "Ambient"
            case .year: return "2024"
            case .track: return "7"
            case .disc: return "2"
            case .cover: return ""
            case .lyrics: return "[00:01.00]Lanterns on the water\n[00:02.00]夜航"
            case .comment: return "Recorded by the sea"
            case .composer: return "Tomas Vale"
            case .bpm: return "96"
            case .mood: return "Calm"
            case .language: return "French"
            }
        }
    }

    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    private func edits(_ field: Field) -> EmbeddedMetadataEdits {
        var extended = EmbeddedMetadataEdits.ExtendedTagEdits()
        switch field {
        case .comment: extended.comment = .set(field.value)
        case .composer: extended.composer = .set(field.value)
        case .bpm: extended.bpm = .set(96)
        case .mood: extended.mood = .set(field.value)
        case .language: extended.language = .set(field.value)
        default: break
        }
        // 别的项故意给空的:曲库里的行常常没读全,不能拿它盖文件里的。
        let tags = EmbeddedMetadataEdits.Tags(
            title: field == .title ? field.value : "", artist: field == .artist ? field.value : nil,
            albumTitle: field == .album ? field.value : nil, genre: field == .genre ? field.value : nil,
            year: field == .year ? 2024 : nil, trackNumber: field == .track ? 7 : nil,
            discNumber: field == .disc ? 2 : nil, albumArtist: field == .albumArtist ? field.value : nil
        )
        return EmbeddedMetadataEdits(
            tags: field.writebackField == nil ? nil : tags,
            coverData: field == .cover ? Self.png : nil,
            lyrics: field == .lyrics ? .set(field.value) : .keep,
            changedFields: field.writebackField.map { [$0] },
            extended: extended
        )
    }

    private func save(_ field: Field, in file: Data, fileExtension: String) async throws -> Data {
        let url = directory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        try file.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await EmbeddedMetadataWriter.writeAndVerify(edits(field), to: url)
        return try Data(contentsOf: url)
    }

    // MARK: 按条目比

    private struct Entry: Equatable {
        let name: String
        let bytes: Data
    }

    /// 除了这次要改的,其余条目按名字分组后逐字节相同。
    private func assertUntouched(
        _ before: [Entry], _ after: [Entry], except asked: Set<String>, _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        func grouped(_ entries: [Entry]) -> [String: [Data]] {
            Dictionary(grouping: entries.filter { !asked.contains($0.name) }, by: \.name).mapValues { $0.map(\.bytes) }
        }
        let old = grouped(before), new = grouped(after)
        for name in Set(old.keys).union(new.keys).sorted() where old[name] != new[name] {
            func show(_ values: [Data]?) -> String {
                (values ?? []).map { $0.prefix(80).map { String(format: "%02x", $0) }.joined() }.joined(separator: " | ")
            }
            XCTFail("\(step): \(name) was [\(show(old[name]))] now [\(show(new[name]))]", file: file, line: line)
        }
    }

    private func bigEndian(_ value: Int, _ count: Int = 4) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }

    private func littleEndian(_ value: Int) -> Data { Data(bigEndian(value).reversed()) }

    /// 依次接起来。
    private func cat(_ parts: Data...) -> Data { parts.reduce(into: Data()) { $0.append($1) } }

    private func ascii(_ text: String) -> Data { Data(text.utf8) }

    private func zeros(_ count: Int) -> Data { Data(count: count) }

    private func number(_ data: Data, _ offset: Int, _ count: Int = 4) -> Int {
        data[(data.startIndex + offset)..<(data.startIndex + offset + count)].reduce(0) { $0 << 8 | Int($1) }
    }

    private func gbk(_ text: String) throws -> Data {
        try XCTUnwrap(text.data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))))
    }

    // MARK: - MP3

    private struct ID3File {
        var version = 0
        var frames: [Entry] = []
        var audio = Data()

        func payloads(_ name: String) -> [Data] { frames.filter { $0.name == name }.map { Data($0.bytes.dropFirst(2)) } }
    }

    /// 帧名;有说明的帧把语言和说明也算进名字。内容是两个标志字节加整个帧体。
    private func readID3(_ file: Data) throws -> ID3File {
        XCTAssertEqual(file.prefix(3), Data("ID3".utf8))
        XCTAssertEqual(file[5], 0, "tag flags")
        func syncsafe(_ offset: Int) -> Int { file[offset..<(offset + 4)].reduce(0) { $0 << 7 | Int($1) } }
        var result = ID3File(version: Int(file[3]))
        let end = 10 + syncsafe(6)
        var cursor = 10
        while cursor < end, file[cursor] != 0 {
            let old = result.version == 2
            let id = String(decoding: file[cursor..<(cursor + (old ? 3 : 4))], as: UTF8.self)
            let size = old ? number(file, cursor + 3, 3) : result.version == 4 ? syncsafe(cursor + 4) : number(file, cursor + 4)
            let start = cursor + (old ? 6 : 10)
            let flags = old ? Data(count: 2) : file.subdata(in: (cursor + 8)..<(cursor + 10))
            let payload = file.subdata(in: start..<(start + size))
            var name = id
            if ["TXXX", "TXX", "COMM", "COM", "USLT", "ULT"].contains(id) {
                let hasLanguage = !id.hasPrefix("T")
                if hasLanguage { name += ":" + String(decoding: payload[1..<4], as: UTF8.self) }
                name += ":" + text(payload, from: hasLanguage ? 4 : 1).value
            }
            result.frames.append(Entry(name: name, bytes: flags + payload))
            cursor = start + size
        }
        XCTAssertLessThanOrEqual(cursor, end)
        result.audio = Data(file[end...])
        return result
    }

    /// 从 `start` 起按帧的编码读到结束符;返回文字和它后面的位置。
    private func text(_ payload: Data, from start: Int = 1) -> (value: String, next: Int) {
        let encoding = payload[0]
        let width = encoding == 1 || encoding == 2 ? 2 : 1
        var end = start
        while end + width <= payload.count, !payload[end..<(end + width)].allSatisfy({ $0 == 0 }) { end += width }
        let bytes = payload.subdata(in: start..<min(end, payload.count))
        let value: String?
        switch encoding {
        case 1: value = String(data: bytes, encoding: .utf16)
        case 2: value = String(data: bytes, encoding: .utf16BigEndian)
        case 3: value = String(data: bytes, encoding: .utf8)
        default: value = String(data: bytes, encoding: .isoLatin1)
        }
        return (value ?? "", min(end + width, payload.count))
    }

    private static let mpegAudio = (0..<48).reduce(into: Data()) { audio, index in
        audio += Data([0xff, 0xfb, 0x90, 0x64]) + Data(repeating: 0, count: 412) + Data([UInt8(index)])
    }

    private func makeID3(version: Int, _ frames: [(String, Data)], flags: [String: Data] = [:], trailer: Data = Data()) -> Data {
        func syncsafe(_ value: Int) -> Data { Data([21, 14, 7, 0].map { UInt8((value >> $0) & 0x7f) }) }
        var body = Data()
        for (id, payload) in frames {
            body += Data(id.utf8)
            body += version == 2 ? bigEndian(payload.count, 3) : version == 4 ? syncsafe(payload.count) : bigEndian(payload.count)
            if version != 2 { body += flags[id] ?? Data(count: 2) }
            body += payload
        }
        body += Data(count: 64)
        return cat(ascii("ID3"), Data([UInt8(version), 0, 0]), syncsafe(body.count), body, Self.mpegAudio, trailer)
    }

    private func latin(_ text: String) -> Data { cat(Data([0]), text.data(using: .isoLatin1)!) }
    private func utf8(_ text: String) -> Data { cat(Data([3]), ascii(text)) }
    private func utf16(_ text: String) -> Data { cat(Data([1, 0xff, 0xfe]), text.data(using: .utf16LittleEndian)!) }

    /// 语言、说明、正文(备注与歌词);没有语言时是自定义文字和网址。
    private func described(_ language: String, _ description: String, _ text: String) -> Data {
        cat(Data([0]), ascii(language), ascii(description), zeros(1), text.data(using: .isoLatin1)!)
    }

    private func picture(role: UInt8, _ description: Data, _ image: Data) -> Data {
        cat(description.prefix(1), ascii("image/png"), Data([0, role]), Data(description.dropFirst()), zeros(description[0] == 1 ? 2 : 1), image)
    }

    private var popularimeter: Data { cat(ascii("listener@example.com"), Data([0, 196, 0, 0, 1, 7])) }

    /// v2.3 与 v2.4 都有的帧:标签库会合并、重排或丢掉的写法都带上一份。
    private func commonFrames(_ encoded: (String) -> Data) -> [(String, Data)] {
        var frames: [(String, Data)] = []
        func add(_ id: String, _ payload: Data) { frames.append((id, payload)) }
        add("TIT2", encoded("旧码头"))
        add("TALB", encoded("Low Water"))
        add("TCOM", encoded("Ines Marlow"))
        add("TRCK", latin("03/09"))
        add("TPOS", latin("1/2"))
        add("TBPM", latin("104.5"))
        add("TLAN", latin("eng"))
        add("TCMP", latin("1"))
        add("TSRC", latin("ZZABC2600001"))
        add("TSOP", encoded("Reed, Ada"))
        add("TSSE", latin("Fictional Encoder 1.0"))
        add("COMM", described("eng", "", "Pressed twice"))
        add("COMM", described("eng", "iTunNORM", " 00000A2B 00000A2C"))
        add("COMM", described("fra", "note", "Marée basse"))
        add("USLT", described("eng", "", "Old harbour words"))
        add("USLT", described("fra", "translation", "Les vieux mots"))
        add("TXXX", described("", "REPLAYGAIN_TRACK_GAIN", "-6.54 dB"))
        add("TXXX", described("", "MusicBrainz Album Id", "00000000-1111-2222-3333-444444444444"))
        add("TXXX", described("", "ARTISTS", "Ada Reed/Noor Field"))
        add("TXXX", described("", "ALBUM ARTIST", "Harbour Quartet"))
        add("TXXX", described("", "SHELF", "B-12"))
        add("POPM", popularimeter)
        add("POPM", cat(ascii("second@example.com"), Data([0, 64])))
        add("PCNT", Data([0, 0, 1, 7]))
        add("UFID", cat(ascii("http://example.com"), Data([0, 1, 2, 3])))
        add("PRIV", cat(ascii("example.com/private"), Data([0, 9, 8, 7])))
        add("WXXX", described("", "site", "https://example.com/a"))
        add("GEOB", cat(latin("text/plain"), zeros(1), ascii("note.txt"), zeros(1), ascii("about"), zeros(1), ascii("payload")))
        add("APIC", picture(role: 3, encoded("front 封面"), cat(Self.png, Data([1]))))
        add("APIC", picture(role: 4, encoded("back"), cat(Self.png, Data([2]))))
        return frames
    }

    private func id3Names(_ field: Field, in tag: ID3File) -> Set<String> {
        func matching(_ ids: [String], _ include: (String) -> Bool = { _ in true }) -> Set<String> {
            Set(tag.frames.map(\.name).filter { name in ids.contains { name.hasPrefix($0 + ":") } && include(name) })
        }
        switch field {
        case .title: return ["TIT2", "TT2"]
        case .artist: return ["TPE1", "TP1"]
        case .albumArtist: return ["TPE2", "TP2", "TXXX:ALBUM ARTIST", "TXX:ALBUM ARTIST"]
        case .album: return ["TALB", "TAL"]
        case .genre: return ["TCON", "TCO"]
        case .year: return ["TDRC", "TYER", "TDAT", "TIME", "TYE", "TDA", "TIM"]
        case .track: return ["TRCK", "TRK"]
        case .disc: return ["TPOS", "TPA"]
        case .cover: return ["APIC", "PIC"]
        case .lyrics: return matching(["USLT", "ULT"])
        case .comment: return matching(["COMM", "COM"]) { !$0.hasSuffix("iTunNORM") }
        case .composer: return ["TCOM", "TCM"]
        case .bpm: return ["TBPM", "TBP"]
        case .mood: return ["TMOO", "TXXX:MOOD", "TXX:MOOD"]
        case .language: return ["TLAN", "TLA"]
        }
    }

    private func assertID3(_ original: Data, version: Int) async throws {
        let before = try readID3(original)
        XCTAssertEqual(before.version, version)
        for field in Field.allCases {
            let step = "ID3v2.\(version) \(field.rawValue)"
            let saved: Data
            do { saved = try await save(field, in: original, fileExtension: "mp3") } catch { XCTFail("\(step): \(error)"); continue }
            let after = try readID3(saved)
            XCTAssertEqual(after.version, version, "\(step): the tag keeps its version")
            let asked = id3Names(field, in: before).union(id3Names(field, in: after))
            assertUntouched(before.frames, after.frames, except: asked, step)
            XCTAssertEqual(after.audio.prefix(Self.mpegAudio.count), Self.mpegAudio, "\(step): audio")
            let written = after.frames.filter { asked.contains($0.name) }
            if field == .cover {
                let old = before.frames.filter { asked.contains($0.name) }
                XCTAssertEqual(written.count, max(old.count, 1), step)
                XCTAssertEqual(written.first?.bytes.suffix(Self.png.count), Self.png, step)
                XCTAssertEqual(written.dropFirst(), old.dropFirst(), "\(step): the other picture stays")
                continue
            }
            XCTAssertEqual(written.count, 1, "\(step): one value and no stale second one, \(written.map(\.name))")
            guard let payload = written.first.map({ Data($0.bytes.dropFirst(2)) }) else { continue }
            if version != 4 { XCTAssertLessThan(payload[0], 2, "\(step): an encoding this version allows") }
            var start = 1
            if [.comment, .lyrics].contains(field) { start = text(payload, from: 4).next }
            if written[0].name.hasPrefix("TX") { start = text(payload).next }
            let value = text(payload, from: start).value
            switch field {
            case .year: XCTAssertEqual(value, "2024", step)
            case .track: XCTAssertEqual(value, "7/9", step)
            case .disc: XCTAssertEqual(value, "2/2", step)
            default: XCTAssertEqual(value, field.value, step)
            }
        }
    }

    func testSavingOneFieldKeepsEveryOtherID3v23FrameByteForByte() async throws {
        let own: [(String, Data)] = [
            ("TPE1", latin("Ada Reed/Noor Field")), ("TPE2", utf16("Harbour Quartet")), ("TCON", latin("(17)(13)Coastal")),
            ("TYER", latin("2019")), ("TDAT", latin("0405")), ("TIME", latin("1230")), ("TORY", latin("1998")),
            ("IPLS", described("", "producer", "Jo Marsh")), ("TSIZ", latin("123456")), ("EQUA", Data([16, 0, 10, 0, 1])),
        ]
        try await assertID3(makeID3(version: 3, commonFrames(utf16) + own, flags: ["PRIV": Data([0x40, 0])]), version: 3)
        // 没有封面和歌词的:这两项都是新加的。
        let plain: [(String, Data)] = [
            ("TIT2", utf16("旧码头")), ("TYER", latin("2019")), ("TDAT", latin("0405")), ("TIME", latin("1230")),
            ("TRCK", latin("3/9")), ("TPOS", latin("1/2")), ("COMM", described("eng", "", "Pressed twice")),
        ]
        try await assertID3(makeID3(version: 3, plain), version: 3)
    }

    func testSavingOneFieldKeepsEveryOtherID3v24FrameByteForByte() async throws {
        for date in ["2019", "2019-05", "2019-05-04T12:30"] {
            let volume = cat(ascii("album"), Data([0, 1, 0xfe, 0, 0]))
            let own: [(String, Data)] = [
                ("TPE1", utf8("Ada Reed\0Noor Field")), ("TPE2", utf8("Harbour Quartet")), ("TCON", utf8("Folk\0Coastal")),
                ("TDRC", latin(date)), ("TDOR", latin("1998")), ("TMOO", utf8("Bright\0Windy")),
                ("TIPL", utf8("producer\0Jo Marsh")), ("RVA2", volume), ("TIT1", utf8("Set one\0Set two")),
            ]
            try await assertID3(makeID3(version: 4, commonFrames(utf8) + own), version: 4)
        }
    }

    func testSavingOneFieldKeepsEveryOtherID3v22FrameByteForByte() async throws {
        let frames: [(String, Data)] = [
            ("TT2", utf16("旧码头")), ("TP1", latin("Ada Reed/Noor Field")), ("TP2", latin("Harbour Quartet")), ("TAL", latin("Low Water")),
            ("TYE", latin("2019")), ("TDA", latin("0405")), ("TRK", latin("03/09")), ("TPA", latin("1/2")), ("TCO", latin("(17)")),
            ("COM", described("eng", "", "Pressed twice")), ("COM", described("eng", "iTunNORM", " 00000A2B")),
            ("TXX", described("", "SHELF", "B-12")), ("TSI", latin("123456")), ("POP", popularimeter),
        ]
        try await assertID3(makeID3(version: 2, frames), version: 2)
        // 带封面和歌词的 v2.2 以前整个存不了。
        let words = described("eng", "", "Old harbour words")
        let pictures: [(String, Data)] = [(3, 1), (4, 2)].map { role, mark in
            ("PIC", cat(Data([0]), ascii("PNG"), Data([UInt8(role)]), ascii("scan"), zeros(1), Self.png, Data([UInt8(mark)])))
        }
        try await assertID3(makeID3(version: 2, frames + [("ULT", words)] + pictures), version: 2)
    }

    // MARK: 末尾的旧式标签

    private func ape(_ items: [(String, Int, Data)]) -> Data {
        let contents = items.reduce(into: Data()) { result, item in
            result += cat(littleEndian(item.2.count), littleEndian(item.1), ascii(item.0), zeros(1), item.2)
        }
        func frame(_ flags: Int) -> Data {
            cat(ascii("APETAGEX"), littleEndian(2000), littleEndian(contents.count + 32), littleEndian(items.count),
                littleEndian(flags), zeros(8))
        }
        return cat(frame(0xa000_0000), contents, frame(0x8000_0000))
    }

    private func id3v1(title: Data, artist: Data, comment: Data, track: UInt8?) -> Data {
        func padded(_ data: Data, _ length: Int) -> Data { cat(data.prefix(length), zeros(max(0, length - data.count))) }
        let note = track.map { cat(padded(comment, 28), Data([0, $0])) } ?? padded(comment, 30)
        return cat(ascii("TAG"), padded(title, 30), padded(artist, 30), padded(ascii("Low Water"), 30), ascii("2019"), note, Data([80]))
    }

    private func readAPE(_ tail: Data) throws -> [Entry] {
        let footer = Data(tail.suffix(32))
        XCTAssertEqual(footer.prefix(8), Data("APETAGEX".utf8))
        func little(_ data: Data, _ offset: Int) -> Int { number(Data(data[offset..<(offset + 4)].reversed()), 0) }
        let size = little(footer, 12)
        let items = Data(tail.suffix(size).dropLast(32))
        XCTAssertEqual(tail.prefix(8), Data("APETAGEX".utf8), "header")
        XCTAssertEqual(tail.count, size + 32)
        var cursor = 0
        var result: [Entry] = []
        for _ in 0..<little(footer, 16) {
            let length = little(items, cursor)
            let keyEnd = try XCTUnwrap(items[(cursor + 8)...].firstIndex(of: 0))
            result.append(Entry(name: String(decoding: items[(cursor + 8)..<keyEnd], as: UTF8.self).uppercased(),
                                bytes: items.subdata(in: (cursor + 4)..<(cursor + 8)) + items.subdata(in: (keyEnd + 1)..<(keyEnd + 1 + length))))
            cursor = keyEnd + 1 + length
        }
        XCTAssertEqual(cursor, items.count)
        return result
    }

    func testTrailingTagsOfAnMP3KeepEverythingThatWasNotAskedFor() async throws {
        let items: [(String, Int, Data)] = [
            ("Title", 0, ascii("Old Pier")), ("Artist", 0, ascii("Ada Reed\0Noor Field")), ("Year", 0, ascii("2019")),
            ("Track", 0, ascii("3/9")), ("MP3GAIN_MINMAX", 0, ascii("089,210")), ("REPLAYGAIN_TRACK_GAIN", 0, ascii("-6.540000 dB")),
            ("Shelf", 0, ascii("B-12\0C-3")), ("Related", 4, ascii("https://example.com/a")),
            ("Cover Art (Front)", 2, cat(ascii("front.png"), zeros(1), Self.png, Data([1]))),
        ]
        let apeTag = ape(items)
        let oldTitle = try gbk("旧码头"), oldArtist = try gbk("里德")
        for comment in ["Pressed twice at the old mill", "Short note"] {
            let v1 = id3v1(title: oldTitle, artist: oldArtist, comment: Data(comment.utf8), track: comment.count > 28 ? nil : 3)
            let file = makeID3(version: 3, [("TIT2", utf16("旧码头")), ("TYER", latin("2019"))], trailer: apeTag + v1)
            for field in Field.allCases {
                let step = "trailing \(field.rawValue)"
                let tail = Data(try readID3(try await save(field, in: file, fileExtension: "mp3")).audio.dropFirst(Self.mpegAudio.count))
                let asked: Set<String>
                switch field {
                case .title: asked = ["TITLE"]
                case .artist: asked = ["ARTIST"]
                case .year: asked = ["YEAR"]
                case .track: asked = ["TRACK"]
                case .cover: asked = ["COVER ART (FRONT)"]
                default: asked = []
                }
                let after = try readAPE(Data(tail.dropLast(128)))
                let before = try readAPE(apeTag)
                assertUntouched(before, after, except: asked, step)
                XCTAssertEqual(after.map(\.name), before.map(\.name), step)
                if let name = asked.first {
                    let value = try XCTUnwrap(after.first { $0.name == name }).bytes.dropFirst(4)
                    let expected = field == .cover ? cat(ascii("front.png"), zeros(1), Self.png) : ascii(field == .track ? "7/9" : field.value)
                    XCTAssertEqual(Data(value), expected, step)
                }
                var expected = v1
                func put(_ text: String, at offset: Int, _ length: Int) {
                    let bytes = Data(text.utf8.prefix(length))
                    expected.replaceSubrange(offset..<(offset + length), with: bytes + Data(count: length - bytes.count))
                }
                let saved = Data(tail.suffix(128))
                switch field {
                case .title: put(field.value, at: 3, 30)
                case .artist: put(field.value, at: 33, 30)
                case .album: expected.replaceSubrange(63..<93, with: saved[63..<93])
                case .year: put(field.value, at: 93, 4)
                case .genre: expected[127] = 26
                case .comment:
                    put(field.value, at: 97, 28)
                    if comment.count > 28 { expected.replaceSubrange(125..<127, with: saved[125..<127]) }
                case .track where comment.count <= 28: expected[126] = 7
                default: break
                }
                XCTAssertEqual(saved, expected, "\(step): ID3v1 with a \(comment.count)-byte comment")
            }
        }
    }

    // MARK: - FLAC

    private struct FLACFile {
        var entries: [Entry] = []
        var audio = Data()

        func values(_ name: String) -> [String] {
            entries.filter { $0.name == name }.map { String(decoding: $0.bytes.drop { $0 != 0x3d }.dropFirst(), as: UTF8.self) }
        }
    }

    private func readFLAC(_ file: Data) throws -> FLACFile {
        XCTAssertEqual(file.prefix(4), Data("fLaC".utf8))
        var result = FLACFile()
        var cursor = 4, commentBlocks = 0, last = false
        while !last {
            last = file[cursor] & 0x80 != 0
            let type = file[cursor] & 0x7f
            let length = number(file, cursor + 1, 3)
            let payload = file.subdata(in: (cursor + 4)..<(cursor + 4 + length))
            cursor += 4 + length
            switch type {
            case 1: continue
            case 4:
                func little(_ offset: Int) -> Int { number(Data(payload[offset..<(offset + 4)].reversed()), 0) }
                var position = 4 + little(0)
                result.entries.append(Entry(name: "vendor \(commentBlocks)", bytes: payload.subdata(in: 4..<position)))
                let count = little(position)
                position += 4
                for _ in 0..<count {
                    let size = little(position)
                    let comment = payload.subdata(in: (position + 4)..<(position + 4 + size))
                    position += 4 + size
                    let key = String(decoding: comment.prefix { $0 != 0x3d }, as: UTF8.self).uppercased()
                    result.entries.append(Entry(name: commentBlocks == 0 ? key : "\(key) (second block)", bytes: comment))
                }
                XCTAssertEqual(position, payload.count)
                commentBlocks += 1
            default: result.entries.append(Entry(name: type == 6 ? "picture" : "block \(type)", bytes: payload))
            }
        }
        result.audio = Data(file[cursor...])
        return result
    }

    private static let flacStream = Data(base64Encoded: "EgASAAAADgAAEArEQvAAAKxE0rEgGZAZtjnVp+KzRj6clw==")!
    private static let flacAudio = Data(base64Encoded: "//hZGABrAAAAAAAAEIr/+FkYAWwAAAAAAACH///4WRgCZQAAAAAAAL5l//hZGANiAAAAAAAAKRD/+FkYBHcAAAAAAADNUf/4WRgFcAAAAAAAAFok//hZGAZ5AAAAAAAAY77/+FkYB34AAAAAAAD0y//4WRgIUwAAAAAAACs5//h5GAkKQ3AAAAAAAACYhQ==")!

    private func commentBlock(vendor: String, _ comments: [Data]) -> Data {
        var block = cat(littleEndian(vendor.utf8.count), ascii(vendor), littleEndian(comments.count))
        for comment in comments { block += cat(littleEndian(comment.count), comment) }
        return block
    }

    private func flacPicture(role: Int, _ description: String, _ image: Data) -> Data {
        cat(bigEndian(role), bigEndian(9), ascii("image/png"), bigEndian(description.utf8.count), ascii(description),
            bigEndian(1), bigEndian(1), bigEndian(24), bigEndian(0), bigEndian(image.count), image)
    }

    private func makeFLAC(_ blocks: [(UInt8, Data)], trailer: Data = Data()) -> Data {
        var file = cat(ascii("fLaC"), Data([0]), bigEndian(Self.flacStream.count, 3), Self.flacStream)
        for (index, block) in blocks.enumerated() {
            let type: UInt8 = index == blocks.count - 1 ? block.0 | 0x80 : block.0
            file += cat(Data([type]), bigEndian(block.1.count, 3), block.1)
        }
        return cat(file, Self.flacAudio, trailer)
    }

    private func richComments() throws -> [Data] {
        let texts = [
            "ARTIST=Ada Reed", "ARTIST=Noor Field", "ALBUMARTIST=Harbour Quartet", "ALBUM ARTIST=Harbour Quartet", "Album=Low Water",
            "GENRE=Folk", "GENRE=Coastal", "DATE=2019-05-04", "ORIGINALDATE=1998", "TRACKNUMBER=03/09", "DISCNUMBER=1/2",
            "COMPOSER=Ines Marlow", "COMPOSER=Lio Brandt", "COMMENT=Pressed twice", "DESCRIPTION=Side B", "MOOD=Bright", "MOODS=Windy",
            "LANGUAGE=English", "BPM=104.5", "COMPILATION=yes", "RATING=4.5", "replaygain_track_gain=-6.5 dB",
            "LYRICS=Old harbour words", "LYRICS=More old words", "Shelf=B-12", "Shelf=C-3", "no separator",
            "MUSICBRAINZ_ARTISTID=one", "MUSICBRAINZ_ARTISTID=two",
        ]
        return [cat(ascii("TITLE="), try gbk("旧码头")), cat(ascii("PERFORMER="), try gbk("里德"))] + texts.map(ascii)
    }

    private func flacNames(_ field: Field) -> Set<String> {
        let names: Set<String>
        switch field {
        case .title: names = ["TITLE"]
        case .artist: names = ["ARTIST"]
        case .albumArtist: names = ["ALBUMARTIST", "ALBUM ARTIST"]
        case .album: names = ["ALBUM"]
        case .genre: names = ["GENRE"]
        case .year: names = ["DATE", "YEAR"]
        case .track: names = ["TRACKNUMBER"]
        case .disc: names = ["DISCNUMBER"]
        case .cover: names = ["picture"]
        case .lyrics: names = ["LYRICS"]
        case .comment: names = ["COMMENT", "DESCRIPTION"]
        case .composer: names = ["COMPOSER"]
        case .bpm: names = ["BPM", "TEMPO"]
        case .mood: names = ["MOOD", "MOODS"]
        case .language: names = ["LANGUAGE"]
        }
        return names.union(names.map { "\($0) (second block)" })
    }

    private func assertFLAC(_ original: Data, _ label: String) async throws {
        let before = try readFLAC(original)
        for field in Field.allCases {
            let step = "\(label) \(field.rawValue)"
            let saved: Data
            do { saved = try await save(field, in: original, fileExtension: "flac") } catch { XCTFail("\(step): \(error)"); continue }
            let after = try readFLAC(saved)
            let asked = flacNames(field)
            assertUntouched(before.entries, after.entries, except: asked, step)
            XCTAssertEqual(after.audio.prefix(Self.flacAudio.count), Self.flacAudio, "\(step): audio")
            if field == .cover {
                let pictures = after.entries.filter { $0.name == "picture" }
                let old = before.entries.filter { $0.name == "picture" }
                XCTAssertEqual(pictures.count, max(old.count, 1), step)
                XCTAssertEqual(pictures.first?.bytes.suffix(Self.png.count), Self.png, step)
                XCTAssertEqual(pictures.dropFirst(), old.dropFirst(), "\(step): the other picture stays")
                continue
            }
            XCTAssertEqual(after.entries.filter { asked.contains($0.name) }.count, 1, "\(step): one value and no stale second one")
            let value = after.values(try XCTUnwrap(after.entries.first { asked.contains($0.name) }).name).first
            let expected = field == .track && !before.values("TRACKNUMBER").isEmpty ? "7/09"
                : field == .disc && !before.values("DISCNUMBER").isEmpty ? "2/2" : field.value
            XCTAssertEqual(value, expected, step)
        }
    }

    func testSavingOneFieldKeepsEveryOtherFLACEntryByteForByte() async throws {
        let application = cat(ascii("Fict"), Data([1, 2, 3, 4]))
        let second = ["SHELFMARK=B-12", "ARTIST=Third Voice", "TITLE=Alternate"].map(ascii)
        let blocks: [(UInt8, Data)] = [
            (3, cat(zeros(16), Data([16, 0]))), (4, commentBlock(vendor: "Fictional Encoder 1.0", try richComments())),
            (4, commentBlock(vendor: "Second", second)), (6, flacPicture(role: 3, "front", cat(Self.png, Data([1])))),
            (2, application), (2, cat(application, Data([5]))), (6, flacPicture(role: 4, "back", cat(Self.png, Data([2])))),
            (1, zeros(512)),
        ]
        try await assertFLAC(makeFLAC(blocks), "FLAC")
    }

    func testFLACWithPicturesInItsCommentsOrWithoutCommentsKeepsWhatItHas() async throws {
        let embedded = cat(ascii("METADATA_BLOCK_PICTURE="), flacPicture(role: 3, "front", cat(Self.png, Data([1]))).base64EncodedData())
        let file = makeFLAC([(4, commentBlock(vendor: "Fictional", [ascii("TITLE=Old Pier"), embedded]))])
        for field in Field.allCases where field != .cover {
            let before = try readFLAC(file), after = try readFLAC(try await save(field, in: file, fileExtension: "flac"))
            assertUntouched(before.entries, after.entries, except: flacNames(field), "picture comment \(field.rawValue)")
        }
        let covered = try readFLAC(try await save(.cover, in: file, fileExtension: "flac"))
        XCTAssertEqual(covered.entries.filter { $0.name == "picture" }.map { $0.bytes.suffix(Self.png.count) }, [Self.png])
        XCTAssertTrue(covered.values("METADATA_BLOCK_PICTURE").isEmpty, "the replaced cover is gone")
        XCTAssertEqual(covered.values("TITLE"), ["Old Pier"])

        // 别的都没丢、只有总数会丢的文件。
        let plain = makeFLAC([(4, commentBlock(vendor: "Fictional", ["TITLE=Old Pier", "TRACKNUMBER=3/9"].map(ascii)))])
        for (field, number) in [(Field.track, "7/9"), (.title, "3/9")] {
            let saved = try readFLAC(try await save(field, in: plain, fileExtension: "flac"))
            XCTAssertEqual(saved.values("TRACKNUMBER"), [number])
        }

        let bare = makeFLAC([(2, cat(ascii("Fict"), Data([1, 2, 3, 4])))])
        let titled = try readFLAC(try await save(.title, in: bare, fileExtension: "flac"))
        XCTAssertEqual(titled.values("TITLE"), [Field.title.value])
        XCTAssertEqual(titled.entries.filter { $0.name == "block 2" }, try readFLAC(bare).entries.filter { $0.name == "block 2" })
    }

    func testID3v1BehindAFLACKeepsWhatWasNotAskedFor() async throws {
        let v1 = id3v1(title: try gbk("旧码头"), artist: try gbk("里德"), comment: Data("Short note".utf8), track: 3)
        let file = makeFLAC([(4, commentBlock(vendor: "Fictional", [ascii("ARTIST=Ada Reed")]))], trailer: v1)
        let cover = try await save(.cover, in: file, fileExtension: "flac")
        XCTAssertEqual(cover.suffix(128), v1)
        let titled = try await save(.title, in: file, fileExtension: "flac")
        XCTAssertEqual(titled.suffix(125).prefix(30), cat(ascii("Harbour Light"), zeros(17)))
        XCTAssertEqual(titled.suffix(95), v1.suffix(95))
    }

    // MARK: - M4A

    private func box(_ name: String, _ payload: Data) -> Data {
        cat(bigEndian(payload.count + 8), name.data(using: .isoLatin1)!, payload)
    }

    private func value(_ type: Int, _ bytes: Data) -> Data { box("data", cat(bigEndian(type), zeros(4), bytes)) }

    private func freeform(_ mean: String, _ name: String, _ values: [Data]) -> Data {
        var parts = cat(box("mean", cat(zeros(4), ascii(mean))), box("name", cat(zeros(4), ascii(name))))
        for value in values { parts += value }
        return box("----", parts)
    }

    private static let movieAudio = Data((0..<600).map { UInt8(truncatingIfNeeded: $0 * 7) })

    /// 最小的 M4A:一条音轨只有一个偏移表,指着音频开头;`list` 是标签列表的内容。
    private func makeM4A(meta: (Data) -> Data, list: Data, movieFirst: Bool = true, extraMovieBoxes: Data = Data()) -> Data {
        let type = box("ftyp", cat(ascii("M4A "), zeros(4), ascii("M4A mp42isom")))
        func movie(_ offset: Int) -> Data {
            let table = box("stbl", box("stco", cat(zeros(4), bigEndian(1), bigEndian(offset))))
            let track = box("trak", box("mdia", box("minf", table)))
            let user = box("udta", cat(box("chpl", Data([1, 0, 0, 0, 0, 0, 0, 0, 0])), meta(list), box("Xtra", ascii("shelf"))))
            return box("moov", cat(box("mvhd", zeros(100)), track, extraMovieBoxes, user))
        }
        let media = box("mdat", Self.movieAudio)
        return movieFirst ? cat(type, movie(type.count + movie(0).count + 8), media) : cat(type, media, movie(type.count + 8))
    }

    private func iTunesMeta(padding: Int) -> (Data) -> Data {
        { list in
            let handler = self.box("hdlr", self.cat(self.zeros(8), self.ascii("mdirappl"), self.zeros(9)))
            let free = padding > 0 ? self.box("free", self.zeros(padding)) : Data()
            return self.box("meta", self.cat(self.zeros(4), handler, self.box("ilst", list), free))
        }
    }

    private struct Box { let name: String; let raw: Data; let body: Data }

    private func boxes(_ data: Data) -> [Box] {
        var result: [Box] = []
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = number(data, cursor)
            guard size >= 8, cursor + size <= data.count else { XCTFail("box size"); break }
            result.append(Box(name: String(data: data[(cursor + 4)..<(cursor + 8)], encoding: .isoLatin1)!,
                              raw: data.subdata(in: cursor..<(cursor + size)), body: data.subdata(in: (cursor + 8)..<(cursor + size))))
            cursor += size
        }
        return result
    }

    private struct M4AFile {
        var items: [Entry] = []
        var others: [Entry] = []
        var audio = Data()
    }

    private func readM4A(_ file: Data) throws -> M4AFile {
        var result = M4AFile()
        let movie = try XCTUnwrap(boxes(file).first { $0.name == "moov" })
        for child in boxes(movie.body) {
            switch child.name {
            case "udta":
                for part in boxes(child.body) {
                    guard part.name == "meta" else { result.others.append(Entry(name: part.name, bytes: part.raw)); continue }
                    for entry in boxes(Data(part.body.dropFirst(4))) where entry.name == "ilst" || entry.name == "hdlr" {
                        guard entry.name == "ilst" else { result.others.append(Entry(name: entry.name, bytes: entry.raw)); continue }
                        for item in boxes(entry.body) {
                            var name = item.name
                            if name == "----" {
                                for part in boxes(item.body) where part.name != "data" { name += ":" + String(decoding: part.body.dropFirst(4), as: UTF8.self) }
                            }
                            result.items.append(Entry(name: name, bytes: item.raw))
                        }
                    }
                }
            case "trak":
                var body = child.body
                for name in ["mdia", "minf", "stbl", "stco"] { body = try XCTUnwrap(boxes(body).first { $0.name == name }).body }
                let offset = number(body, 8)
                result.audio = Data(file[offset..<min(file.count, offset + Self.movieAudio.count)])
            default: result.others.append(Entry(name: child.name, bytes: child.raw))
            }
        }
        return result
    }

    private func m4aNames(_ field: Field) -> Set<String> {
        switch field {
        case .title: return ["©nam"]
        case .artist: return ["©ART"]
        case .albumArtist: return ["aART"]
        case .album: return ["©alb"]
        case .genre: return ["©gen", "gnre"]
        case .year: return ["©day"]
        case .track: return ["trkn"]
        case .disc: return ["disk"]
        case .cover: return ["covr"]
        case .lyrics: return ["©lyr"]
        case .comment: return ["©cmt"]
        case .composer: return ["©wrt"]
        case .bpm: return ["tmpo"]
        case .mood: return ["----:com.apple.iTunes:MOOD"]
        case .language: return ["----:com.apple.iTunes:LANGUAGE"]
        }
    }

    private func richItems() throws -> Data {
        let title = try XCTUnwrap("旧码头".data(using: .utf16BigEndian))
        var list = Data()
        func add(_ name: String, _ type: Int, _ values: Data...) {
            list += box(name, values.reduce(into: Data()) { $0 += value(type, $1) })
        }
        add("©nam", 2, title)
        add("©ART", 1, ascii("Ada Reed"), ascii("Noor Field"))
        add("aART", 1, ascii("Harbour Quartet"))
        add("©alb", 1, ascii("Low Water"))
        add("gnre", 0, Data([0, 18]))
        add("©day", 1, ascii("2019-05-04T07:00:00Z"))
        add("trkn", 0, Data([0, 0, 0, 3, 0, 9, 0, 0]))
        add("disk", 0, Data([0, 0, 0, 1, 0, 2]))
        add("cpil", 21, Data([0]))
        add("pgap", 21, Data([1]))
        add("rtng", 21, Data([4]))
        add("tmpo", 21, Data([0, 104]))
        add("©too", 1, ascii("Fictional Encoder 1.0"))
        add("©wrt", 1, ascii("Ines Marlow"), ascii("Lio Brandt"))
        add("©cmt", 1, ascii("Pressed twice"))
        add("©lyr", 1, ascii("Old harbour words"))
        add("©grp", 1, ascii("Set one"))
        add("cprt", 1, ascii("2019 Fictional Records"))
        add("soar", 1, ascii("Reed, Ada"))
        add("XYZW", 0, Data([1, 2, 3]))
        list += freeform("com.apple.iTunes", "iTunNORM", [value(1, ascii(" 00000A2B"))])
        list += freeform("com.apple.iTunes", "ARTISTS", [value(1, ascii("Ada Reed")), value(1, ascii("Noor Field"))])
        list += freeform("com.apple.iTunes", "replaygain_track_gain", [value(1, ascii("-6.5 dB"))])
        list += freeform("com.example", "Shelf", [value(1, ascii("B-12"))])
        add("covr", 14, cat(Self.png, Data([1])), cat(Self.png, Data([2])))
        return list
    }

    func testSavingOneFieldKeepsEveryOtherM4AItemByteForByte() async throws {
        let list = try richItems()
        for (movieFirst, padding) in [(true, 2048), (true, 0), (false, 0)] {
            let original = makeM4A(meta: iTunesMeta(padding: padding), list: list, movieFirst: movieFirst)
            let before = try readM4A(original)
            XCTAssertEqual(before.audio, Self.movieAudio)
            for field in Field.allCases {
                let step = "M4A \(movieFirst ? "movie first" : "movie last") padding \(padding) \(field.rawValue)"
                let saved: Data
                do { saved = try await save(field, in: original, fileExtension: "m4a") } catch { XCTFail("\(step): \(error)"); continue }
                let after = try readM4A(saved)
                let asked = m4aNames(field)
                assertUntouched(before.items, after.items, except: asked, step)
                XCTAssertEqual(after.others, before.others, "\(step): the other boxes")
                XCTAssertEqual(after.audio, Self.movieAudio, "\(step): the offset table still points at the audio")
                let written = after.items.filter { asked.contains($0.name) }
                XCTAssertEqual(written.count, 1, "\(step): one item")
                let values = boxes(Data((written.first?.bytes ?? Data()).dropFirst(8))).filter { $0.name == "data" }.map { Data($0.body.dropFirst(8)) }
                switch field {
                case .cover: XCTAssertEqual(values, [Self.png, cat(Self.png, Data([2]))], step)
                case .track: XCTAssertEqual(values.map { $0.prefix(6) }, [Data([0, 0, 0, 7, 0, 9])], step)
                case .disc: XCTAssertEqual(values.map { $0.prefix(6) }, [Data([0, 0, 0, 2, 0, 2])], step)
                case .bpm: XCTAssertEqual(values.map { $0.reduce(0) { $0 << 8 | Int($1) } }, [96], step)
                default: XCTAssertEqual(values, [Data(field.value.utf8)], step)
                }
            }
        }
    }

    /// 标签按自定义键名存的 MP4(ffmpeg 的 `use_metadata_tags`):标签库存哪一项都会丢掉全部标签。
    func testM4AWithCustomKeysIsRefusedAndLeftAlone() async throws {
        let keys = ["title", "artist", "date", "shelf"]
        let list = keys.enumerated().reduce(into: Data()) { result, key in
            result += cat(bigEndian(16 + 8 + key.element.utf8.count), bigEndian(key.offset + 1), value(1, ascii(key.element)))
        }
        func meta(_ list: Data) -> Data {
            let names = keys.reduce(into: cat(zeros(4), bigEndian(keys.count))) { $0 += box("mdta", ascii($1)) }
            return box("meta", cat(zeros(4), box("hdlr", cat(zeros(8), ascii("mdta"), zeros(13))), box("keys", names), box("ilst", list)))
        }
        let file = makeM4A(meta: meta, list: list)
        for field in Field.allCases {
            let url = directory.appendingPathComponent("\(UUID().uuidString).m4a")
            try file.write(to: url)
            do {
                _ = try await EmbeddedMetadataWriter.writeAndVerify(edits(field), to: url)
                XCTFail("custom keys \(field.rawValue): saved")
            } catch let failure as OrderedTagContainer.Failure {
                XCTAssertEqual(failure.unsupportedLayoutCheck, "mp4.mdtaKeys", field.rawValue)
            }
            XCTAssertEqual(try Data(contentsOf: url), file, "custom keys \(field.rawValue): the file is untouched")
        }

        // 自定义键名的那一份在别处(moov/meta)、iTunes 标签另有一份时可以存,两份都留着。
        let both = makeM4A(meta: iTunesMeta(padding: 256), list: try richItems(), extraMovieBoxes: meta(list))
        let after = try readM4A(try await save(.lyrics, in: both, fileExtension: "m4a"))
        XCTAssertEqual(after.others.filter { $0.name == "meta" }.map(\.bytes), [meta(list)])
        assertUntouched(try readM4A(both).items, after.items, except: ["©lyr"], "both kinds")
    }

    // MARK: - 只改歌词字段、只换一张图的写法

    func testLyricsFieldAndPictureOnlyWritesKeepEveryOtherEntry() async throws {
        let own: [(String, Data)] = [("TPE1", latin("Ada Reed/Noor Field")), ("TYER", latin("2019"))]
        let blocks: [(UInt8, Data)] = [
            (4, commentBlock(vendor: "Fictional", try richComments())), (6, flacPicture(role: 3, "front", cat(Self.png, Data([1])))),
            (6, flacPicture(role: 4, "back", cat(Self.png, Data([2])))),
        ]
        let samples: [(String, Data)] = [
            ("mp3", makeID3(version: 3, commonFrames(utf16) + own)), ("flac", makeFLAC(blocks)),
            ("m4a", makeM4A(meta: iTunesMeta(padding: 2048), list: try richItems())),
        ]
        for (fileExtension, file) in samples {
            func read(_ file: Data) throws -> [Entry] {
                fileExtension == "mp3" ? try readID3(file).frames : fileExtension == "flac" ? try readFLAC(file).entries : try readM4A(file).items
            }
            func names(_ field: Field) throws -> Set<String> {
                fileExtension == "mp3" ? id3Names(field, in: try readID3(file)) : fileExtension == "flac" ? flacNames(field) : m4aNames(field)
            }
            let format = try XCTUnwrap(AudioFormat.from(fileExtension: fileExtension))
            let entry = try XCTUnwrap(EmbeddedLyricsArchive.entries(in: file, fileExtension: fileExtension).first)
            let picture = try XCTUnwrap(EmbeddedPictureArchive.pictures(in: file, format: format).last)
            let writes: [(String, Field, EmbeddedMetadataEdits)] = [
                ("one lyrics entry", .lyrics, .init(tags: nil, coverData: nil, lyrics: .ordered([entry.id: "New words"]))),
                ("lyrics field", .lyrics, .init(tags: nil, coverData: nil, lyrics: .field(.init(.replace(text: "New words", anchor: entry.text))))),
                ("second picture", .cover, .init(tags: nil, coverData: nil, lyrics: .keep, pictureEdits: [picture.id: Self.png])),
            ]
            for (name, field, edits) in writes {
                let url = directory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
                try file.write(to: url)
                _ = try await EmbeddedMetadataWriter.writeAndVerify(edits, to: url)
                let saved = try Data(contentsOf: url)
                XCTAssertNotEqual(saved, file)
                assertUntouched(try read(file), try read(saved), except: try names(field), "\(fileExtension) \(name)")
            }
        }
    }
}
