import Foundation
import Testing
@testable import PrimuseKit

/// 飞牛的一行曲目在整库扫描、歌单明细、收藏里都走同一个解析。改快之后必须和原来那一版逐个字段一样。
@Suite("Feiniu catalogue row parsing")
struct FnMusicCatalogTrackParsingTests {
    /// 造出来的行每次都一样。
    private struct Generator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }

        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
        mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }
    }

    private static let texts = [
        "Paper Harbor", "纸船过河", "  Quiet Compass \n", "", "   ", "ねこの时计", "\u{3000}全角空格开头", "Café Orbit",
        "Cafe\u{301} Orbit", "A\u{200B}B", "\u{FEFF}带标记", "Track 07", "07", "unknown", "未知标题", "第 3 轨", "Ａｂｃ",
        "雨\u{0301}", "tab\tinside", "line\nbreak", "e\u{0}f", "🎹 Lantern", "a/b", "x\\y", "한글 제목", "Привет", "ガ", "カ\u{3099}",
    ]
    private static let paths = [
        "/vol1/1000/Music/Paper Harbor/01 - Lantern.flac", "/vol2/音乐/纸船/02. 过河.mp3", "D:\\Music\\Lantern.ape", "Lantern.wav",
        "folder/inner/song.m4a", "//share/Music/a.flac", "/vol1/a%20b.flac", "https://fixture.invalid/a.mp3?token=x",
        "/vol1/token=abc/a.flac", "/vol1/Music/", "/vol1/Music/.hidden", "/vol1/..", " /vol1/空格/a.dsf ", "/vol1/a#1?.flac",
        "/vol1/e\u{301}/a.flac", "file:/vol1/a.flac", "a:b/c.flac", "noextension", "online/fixture/a.mp3", "/", "", "/a//b.mp3",
        "/vol1/disc.cue", "/vol1/\u{7}bell.flac", "~/a.flac", "/vol1/全角：冒号.flac",
    ]
    private static let formats = ["flac", "FLAC", "mp3", "mpeg", "audio/mpeg", "pcm_s16le", "alac", "aac", "cue", "", ".ape", "xyz", "m4a", "dsf"]

    /// 一个字段可能给成的各种样子:平常的、数字写成字符串、空、布尔、嵌套错了的。
    private static func value(_ generator: inout Generator, _ usual: (inout Generator) -> Any) -> Any? {
        switch generator.below(20) {
        case 0: return nil
        case 1: return NSNull()
        case 2: return generator.chance(50)
        case 3: return generator.pick(["12", " 7 ", "3.5", "-4", "abc", "true", "0", "1", "FALSE", "1e3"])
        case 4: return generator.pick([0, 1, 2, -1, 250_000, 9_007_199_254_740_993]) as Int
        case 5: return generator.pick([0.5, 3.0, 181.25, -2.5, 1e19])
        case 6: return [Any]()
        case 7: return [String: Any]()
        case 8: return [usual(&generator)]
        default: return usual(&generator)
        }
    }

    private static func text(_ generator: inout Generator) -> Any { generator.pick(texts) }
    private static func path(_ generator: inout Generator) -> Any { generator.pick(paths) }
    private static func format(_ generator: inout Generator) -> Any { generator.pick(formats) }
    private static func identifier(_ generator: inout Generator) -> Any { String(generator.next(), radix: 16) }
    private static func integer(_ generator: inout Generator) -> Any { generator.below(500_000) }

    private static func people(_ generator: inout Generator) -> Any {
        let count = generator.below(4)
        switch generator.below(4) {
        case 0: return (0..<count).map { _ in generator.pick(texts) }
        case 1: return (0..<count).map { index -> Any in index == 0 ? generator.pick(texts) : ["name": generator.pick(texts)] }
        default:
            return (0..<count).map { _ in
                [generator.pick(["name", "title"]): generator.pick(texts), generator.pick(["guid", "id"]): identifier(&generator)]
            }
        }
    }

    private static func object(_ generator: inout Generator, _ fields: [(String, Int, (inout Generator) -> Any)]) -> [String: Any] {
        var row: [String: Any] = [:]
        for (key, percent, usual) in fields where generator.chance(percent) { row[key] = value(&generator, usual) }
        return row
    }

    private static func audio(_ generator: inout Generator) -> Any {
        object(&generator, [
            ("path", 85, path), ("format", 80, format), ("codec", 70, format), ("container", 20, format), ("extension", 20, format),
            ("duration", 90, integer), ("size", 90, integer), ("bitrate", 80, integer), ("sampleRate", 80, integer), ("bitDepth", 60, integer),
        ])
    }

    private static func album(_ generator: inout Generator) -> Any {
        object(&generator, [
            ("guid", 85, identifier), ("id", 15, identifier), ("name", 85, text), ("title", 15, text), ("coverId", 60, identifier),
            ("albumArtist", 15, text), ("artistName", 15, text), ("artists", 30, people), ("artist", 15, people),
            ("originalReleaseYear", 30, integer), ("cover", 10, cover),
        ])
    }

    private static func cover(_ generator: inout Generator) -> Any {
        object(&generator, [("coverId", 50, identifier), ("guid", 50, identifier), ("id", 30, identifier)])
    }

    private static func coverURL(_ generator: inout Generator) -> Any {
        generator.pick(["/cover?coverId=abc&size=3", "https://fixture.invalid/c?size=1", "not a url %%", "/c?coverId=%20"])
    }

    private static func cueSheet(_ generator: inout Generator) -> Any {
        generator.pick([
            "FILE \"disc.flac\" WAVE\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\n  TRACK 02 AUDIO\n    INDEX 01 03:20:10\n",
            "not a cue sheet", " ",
        ])
    }

    private static func row(_ generator: inout Generator) -> [String: Any] {
        object(&generator, [
            ("guid", 92, identifier), ("id", 20, identifier), ("trackGUID", 10, identifier), ("songId", 10, identifier),
            ("title", 85, text), ("trackTitle", 10, text), ("name", 20, text), ("filename", 50, path), ("path", 30, path),
            ("audioSpec", 88, audio), ("album", 85, album), ("albumGUID", 10, identifier), ("albumId", 10, identifier),
            ("artists", 85, people), ("artist", 20, text), ("artistGUID", 10, identifier), ("artistId", 10, identifier),
            ("albumArtists", 25, people), ("albumArtist", 15, text), ("albumArtistName", 10, text),
            ("genres", 60, people), ("genre", 20, text), ("duration", 85, integer), ("trackNo", 80, integer), ("discNo", 60, integer),
            ("trackIndex", 15, integer), ("cueTrackIndex", 10, integer), ("isCue", 25, { $0.chance(70) }), ("cueSheet", 10, cueSheet),
            ("startTime", 15, integer), ("cueStartTime", 10, integer), ("endTime", 15, integer), ("cueEndTime", 10, integer),
            ("createdAt", 80, { 1_700_000_000 + $0.below(9_000_000) }), ("updatedAt", 80, { 1_700_000_000_000 + $0.below(9_000_000) }),
            ("year", 60, integer), ("coverId", 60, identifier), ("coverGUID", 5, identifier), ("coverUrl", 10, coverURL), ("cover", 10, cover),
            ("is_online", 15, { $0.chance(50) }), ("extension", 10, format), ("format", 10, format), ("codec", 10, format),
            ("size", 20, integer), ("bitrate", 10, integer), ("sampleRate", 10, integer), ("bitDepth", 10, integer),
        ])
    }

    /// 每个存储属性的名字和确切的值(`String(reflecting:)` 对小数、可选值、转义字符都写得出差别)。
    private static func fields<T>(of value: T?, except skipped: Set<String> = []) -> [String] {
        guard let value else { return ["nil"] }
        return Mirror(reflecting: value).children.compactMap { child in
            guard let label = child.label, !skipped.contains(label) else { return nil }
            return "\(label)=\(String(reflecting: child.value).unicodeScalars.map { $0.escaped(asASCII: true) }.joined())"
        }
    }

    private static func expectSame(_ json: [String: Any], _ parsed: FnMusicCatalogTrack?, _ comment: String) {
        let reference = ReferenceFnMusicCatalogTrack(json: json)
        #expect(fields(of: parsed) == fields(of: reference), "\(comment): \(json)")
        // 没有加入时间的歌用「此刻」顶上,两边不会是同一刻。
        let skipped: Set<String> = (reference?.createdAt ?? 0) > 0 ? [] : ["dateAdded"]
        #expect(
            fields(of: parsed?.makeSong(sourceID: "fixture"), except: skipped)
                == fields(of: reference?.makeSong(sourceID: "fixture"), except: skipped),
            "\(comment): \(json)"
        )
    }

    @Test func theFastParserAgreesWithTheOldOneOnEveryField() throws {
        var generator = Generator(state: 20_261_223)
        var parsedRows = 0
        var cueRows = 0
        for index in 0..<5_000 {
            let native = Self.row(&generator)
            Self.expectSame(native, FnMusicCatalogTrack(json: native), "native \(index)")
            // 服务端来的都经过 `JSONSerialization`:数字、布尔、字符串是另一种对象。
            let data = try JSONSerialization.data(withJSONObject: ["list": [native]])
            let page = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let bridged = try #require((page["list"] as? [[String: Any]])?.first)
            let rows = try #require(FnMusicCatalogTrack.rows(inList: page["list"]))
            #expect(rows.count == 1)
            Self.expectSame(bridged, rows[0], "bridged \(index)")
            if let track = rows[0] {
                parsedRows += 1
                if track.isCue { cueRows += 1 }
            }
        }
        #expect(parsedRows > 3_000)
        #expect(cueRows > 400)
    }

    @Test func aListThatIsNotMadeOfObjectsIsRefusedAndRowsWithoutAnIdentifierKeepTheirPlace() throws {
        #expect(FnMusicCatalogTrack.rows(inList: nil) == nil)
        #expect(FnMusicCatalogTrack.rows(inList: NSNull()) == nil)
        #expect(FnMusicCatalogTrack.rows(inList: ["guid": "a"]) == nil)
        #expect(FnMusicCatalogTrack.rows(inList: [["guid": "a"], "b"]) == nil)
        #expect(try #require(FnMusicCatalogTrack.rows(inList: [Any]())).isEmpty)
        let rows = try #require(FnMusicCatalogTrack.rows(inList: [["guid": "a"], ["title": "No identifier"], ["guid": " c "]]))
        #expect(rows.map { $0?.guid } == ["a", nil, "c"])
    }

    /// 快的那条路只在每个字符都平常时才答;挨个字符放在开头、结尾、中间,与原来的写法比字节。
    @Test func ordinaryTextAnswersMatchFoundationForEveryKindOfCharacter() {
        let everyScalar = [0x0...0x33FF, 0x4DC0...0x4E10, 0x9FF0...0xABFF, 0xD7A4...0xD7FF, 0xE000...0xE010, 0xF8F0...0x100FF]
            .flatMap(Array.init) + stride(from: 0x3400, to: 0x1_4000, by: 41) + stride(from: 0x1_F000, to: 0x10_FFFF, by: 977)
        var disagreements: [String] = []
        func bytes(_ text: String?) -> [UInt8]? { text.map { Array($0.utf8) } }
        for scalar in everyScalar.compactMap(Unicode.Scalar.init) {
            let name = String(format: "U+%04X", scalar.value)
            for text in ["\(scalar)", "\(scalar)a", "a\(scalar)", "a\(scalar)b"]
            where bytes(PlainTextFastPath.trimmed(text)) != bytes(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                disagreements.append("trimmed \(name)")
            }
            for path in ["/a/\(scalar)b.flac", "/a\(scalar)/b.flac", "a/b\(scalar)", "\(scalar)/b.mp3", "b\(scalar).mp3"] {
                if bytes(SongPathPresentationPolicy.providerPath(path)) != bytes(referenceProviderPath(path)) {
                    disagreements.append("path \(name)")
                }
                let last = (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
                if let fast = PlainTextFastPath.lastPathComponent(path), bytes(fast) != bytes(last) {
                    disagreements.append("name \(name)")
                }
            }
        }
        #expect(disagreements.isEmpty, "\(disagreements.prefix(20))")
        for path in Self.paths + Self.texts {
            #expect(bytes(SongPathPresentationPolicy.providerPath(path)) == bytes(referenceProviderPath(path)), "\(path)")
        }
        #expect(PlainTextFastPath.isOrdinaryPath("/vol1/1000/Music/纸船/01 - 过河.flac"), "the usual path takes the fast way")
    }

    /// 源里歌的 id 由它算出来,一个字都不能变,否则整库都会被当成新歌。
    @Test func songIdentifiersStayTheSame() {
        for guid in ["a", "0123456789abcdef0123456789abcdef", "纸船", "", "x/y z"] {
            #expect(FnMusicCatalogTrack.songID(sourceID: "fixture", guid: guid)
                == ReferenceFnMusicCatalogTrack.songID(sourceID: "fixture", guid: guid))
        }
        #expect(FnMusicCatalogTrack.songID(sourceID: "fixture", guid: "a").count == 64)
    }

    /// 一行要多久:改写之前约 70 微秒(优化过的构建,一页 500 行、一行约 1 KB)。只打印,不设门槛。
    @Test func rowCostIsReported() throws {
        var generator = Generator(state: 7)
        let list = (0..<500).map { index -> [String: Any] in
            ["guid": Self.identifier(&generator), "title": "Paper Harbor \(index)", "duration": 201_000, "trackNo": index % 12 + 1,
             "artists": [["guid": "artist-\(index % 9)", "name": "Lantern Keeper"]], "genres": [["guid": "g", "name": "Folk"]],
             "album": ["guid": "album-\(index % 40)", "name": "Quiet Compass", "coverId": "cover-\(index % 40)"],
             "audioSpec": ["path": "/vol1/1000/Music/Lantern Keeper/Quiet Compass/\(index).flac", "format": "flac", "codec": "flac",
                           "duration": 201_000, "size": 31_000_000, "bitrate": 1_411_000, "sampleRate": 44_100, "bitDepth": 16],
             "createdAt": 1_700_000_000, "updatedAt": 1_700_000_500, "year": 2_019]
        }
        let data = try JSONSerialization.data(withJSONObject: ["list": list])
        let page = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let clock = ContinuousClock()
        var count = 0
        let fast = clock.measure { for _ in 0..<4 { count += FnMusicCatalogTrack.rows(inList: page["list"])?.count ?? 0 } }
        let old = clock.measure {
            for _ in 0..<4 { count += (page["list"] as? [[String: Any]])?.compactMap(ReferenceFnMusicCatalogTrack.init(json:)).count ?? 0 }
        }
        #expect(count == 4_000)
        print("Feiniu catalogue row parsing: 2000 rows new=\(fast) old=\(old)")
    }
}
