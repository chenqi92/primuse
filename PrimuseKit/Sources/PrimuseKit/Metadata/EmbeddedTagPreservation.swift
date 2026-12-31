import Foundation

/// 一次保存要改音频文件里的哪几项。
public struct EmbeddedTagFields: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let title = Self(rawValue: 1 << 0)
    public static let artist = Self(rawValue: 1 << 1)
    public static let albumArtist = Self(rawValue: 1 << 2)
    public static let album = Self(rawValue: 1 << 3)
    public static let genre = Self(rawValue: 1 << 4)
    public static let year = Self(rawValue: 1 << 5)
    public static let trackNumber = Self(rawValue: 1 << 6)
    public static let discNumber = Self(rawValue: 1 << 7)
    public static let comment = Self(rawValue: 1 << 8)
    public static let composer = Self(rawValue: 1 << 9)
    public static let bpm = Self(rawValue: 1 << 10)
    public static let mood = Self(rawValue: 1 << 11)
    public static let language = Self(rawValue: 1 << 12)
    public static let lyrics = Self(rawValue: 1 << 13)
    public static let cover = Self(rawValue: 1 << 14)
}

/// 标签库存一次标签时会把它读得懂的全部重写一遍:同一项的第二个值、不是 UTF-8 的文字、「3/9」里的总数、
/// 只写了年份的日期、它不认识的条目都会丢。这里在它写完之后按条目还原:这次没要改的条目用原来文件里的字节,
/// 要改的那几项用刚写进去的,旧写法(别名、第二个值)一并换掉。
///
/// 每种容器都是同一条规则:原来的条目按原来的顺序走一遍,要改的那一项在它第一次出现的位置换成新的,原来没有的接在后面。
/// 两边没要改的条目本来就一样时,原样返回标签库写的那一份。
public enum EmbeddedTagPreservation {
    typealias Item = OrderedTagContainer.Item
    typealias Failure = OrderedTagContainer.Failure

    /// 标签库读不懂、一存就会全部丢掉的结构:改之前先拦下,文件不动。
    /// `original` 是写之前的标签(`OrderedTagContainer.tagSnapshot`)。
    public static func requireRestorable(_ original: Data, format: AudioFormat) throws {
        guard format == .m4a || format == .alac else { return }
        for path in try OrderedTagContainer.mp4Paths(original) where path.count == 4 {
            // `keys` 盒子表示条目按自定义键名存(mdta):标签库只认 iTunes 那种四个字母的条目。
            let meta = path[2].body
            if try OrderedTagContainer.boxes(original, in: (meta.lowerBound + 4)..<meta.upperBound).contains(where: { $0.key == "keys" }) {
                throw Failure.unsupportedLayout(check: "mp4.mdtaKeys")
            }
        }
    }

    /// 标签库把 ID3v2.2、v2.3 的标签一律存成 v2.4。两版的帧不能放进同一个标签,这时整个标签按原来的版本重建。
    public static func upgradesVersion(of original: Data, in saved: Data, format: AudioFormat) throws -> Bool {
        guard format == .mp3, !original.isEmpty, let version = try OrderedTagContainer.items(in: original, format: format).first?.majorVersion,
              let written = try OrderedTagContainer.items(in: saved, format: format).first?.majorVersion else { return false }
        return version != written
    }

    /// `saved` 是标签库写完之后的文件(或者装着标签的那一部分,见 `AudioTagImage`)。
    public static func restoring(
        from original: Data, in saved: Data, format: AudioFormat, changing fields: EmbeddedTagFields
    ) throws -> Data {
        guard !original.isEmpty else { return saved }
        switch format {
        case .mp3: return try restoringID3(original, in: saved, changing: fields)
        case .flac: return try restoringFLAC(original, in: saved, changing: fields)
        case .m4a, .alac: return try restoringMP4(original, in: saved, changing: fields)
        default: return saved
        }
    }

    /// 走一遍原来的条目:没要改的留下,要改的在第一次出现的位置换成新的,原来没有的接在后面。
    private static func merged<Entry>(
        _ original: [Entry], with written: [Entry], changing fields: EmbeddedTagFields, fieldOf: (Entry) -> EmbeddedTagFields?
    ) -> [Entry] {
        let replacements = written.compactMap { entry in fieldOf(entry).map { ($0, entry) } }.filter { fields.contains($0.0) }
        var placed: EmbeddedTagFields = []
        var result: [Entry] = []
        for entry in original {
            guard let field = fieldOf(entry), fields.contains(field) else { result.append(entry); continue }
            guard !placed.contains(field) else { continue }
            placed.insert(field)
            result += replacements.filter { $0.0 == field }.map { $0.1 }
        }
        return result + replacements.filter { !placed.contains($0.0) }.map { $0.1 }
    }

    /// 没要改的条目按名字分组,组内保持先后。标签库会重排不同名字的条目,那不算改动。
    private static func untouched<Entry>(
        _ entries: [Entry], changing fields: EmbeddedTagFields, fieldOf: (Entry) -> EmbeddedTagFields?,
        name: (Entry) -> String, bytes: (Entry) -> Data
    ) -> [String: [Data]] {
        var result: [String: [Data]] = [:]
        for entry in entries {
            if let field = fieldOf(entry), fields.contains(field) { continue }
            result[name(entry), default: []].append(bytes(entry))
        }
        return result
    }
}

// MARK: - ID3v2

extension EmbeddedTagPreservation {
    static func id3Field(_ item: Item) -> EmbeddedTagFields? {
        switch item.key {
        case "TIT2", "TT2": return .title
        case "TPE1", "TP1": return .artist
        case "TPE2", "TP2": return .albumArtist
        case "TALB", "TAL": return .album
        case "TCON", "TCO": return .genre
        case "TDRC", "TYER", "TDAT", "TRDA", "TRD", "TIME", "TYE", "TDA", "TIM": return .year
        case "TRCK", "TRK": return .trackNumber
        case "TPOS", "TPA": return .discNumber
        case "COMM", "COM": return isToolComment(item.payload) ? nil : .comment
        case "TCOM", "TCM": return .composer
        case "TBPM", "TBP": return .bpm
        case "TMOO": return .mood
        case "TLAN", "TLA": return .language
        case "USLT", "ULT": return .lyrics
        case "APIC", "PIC": return .cover
        case "TXXX", "TXX":
            switch id3Description(in: item.payload, skippingLanguage: false)?.uppercased() {
            case "ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST": return .albumArtist
            case "COMMENT", "DESCRIPTION": return .comment
            case "COMPOSER": return .composer
            case "BPM", "TEMPO": return .bpm
            case "MOOD": return .mood
            case "LANGUAGE": return .language
            default: return nil
            }
        default: return nil
        }
    }

    /// 播放器和抓轨软件借备注帧存的数据(iTunes 的音量平衡、AccurateRip 等),不是用户写的备注。
    public static func isToolComment(_ payload: Data) -> Bool {
        guard let description = id3Description(in: payload, skippingLanguage: true)?.lowercased(), !description.isEmpty else { return false }
        return ["itun", "accuraterip", "musicmatch", "songs-db"].contains(where: description.hasPrefix) || description == "cddb"
    }

    /// `TXXX`、`COMM`、`USLT` 里用来区分同名帧的那段说明。
    public static func id3Description(in payload: Data, skippingLanguage: Bool) -> String? {
        let start = skippingLanguage ? 4 : 1
        guard payload.count > start, let range = ID3EmbeddedLyrics.terminatedString(in: payload, from: start, encoding: payload[0]) else { return nil }
        return id3Text(payload.subdata(in: range), encoding: payload[0])?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func id3Text(_ bytes: Data, encoding: UInt8) -> String? {
        switch encoding {
        case 1:
            let hasMark = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff])
            return String(data: bytes, encoding: hasMark ? .utf16 : .utf16LittleEndian)
        case 2: return String(data: bytes, encoding: .utf16BigEndian)
        default: return String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1)
        }
    }

    /// 标签库只接受完整时间戳。按原有 ID3 版本写回实际精度，避免把年份变成元旦。
    public static func settingID3Date(_ date: ArtistReleaseDate, in data: Data) throws -> Data {
        let source = try OrderedTagContainer.items(in: data, format: .mp3)
        guard data.count >= 10 else { throw Failure.invalidEntry }
        let version = Int(data[3])
        func frame(_ name: String, _ value: String) -> Item {
            Item(ordinal: 0, key: name, payload: Data([0]) + Data(value.utf8), majorVersion: version)
        }
        var frames: [Item]
        if version == 4 {
            frames = [frame("TDRC", date.text)]
        } else {
            frames = [frame(version == 3 ? "TYER" : "TYE", String(date.year))]
            if let month = date.month, let day = date.day {
                frames.append(frame(version == 3 ? "TDAT" : "TDA", String(format: "%02d%02d", day, month)))
            } else if date.month != nil {
                frames.append(frame(version == 3 ? "TRDA" : "TRD", date.text))
            }
        }
        let updated = merged(source, with: frames, changing: .year, fieldOf: id3Field)
        return try OrderedTagContainer.replacingID3Tag(in: data, header: data.prefix(6), frames: updated)
    }

    private static func restoringID3(_ original: Data, in saved: Data, changing fields: EmbeddedTagFields) throws -> Data {
        let source = try OrderedTagContainer.items(in: original, format: .mp3)
        // 空标签里没有要还原的;这时标签库会把末尾旧式标签的内容抄进来,留着它。
        guard let version = source.first?.majorVersion else { return saved }
        let written = try OrderedTagContainer.items(in: saved, format: .mp3)
        func untouched(_ items: [Item]) -> [String: [Data]] {
            Self.untouched(items, changing: fields, fieldOf: id3Field, name: { item in
                item.key.hasPrefix("TXX") ? "\(item.key):\(id3Description(in: item.payload, skippingLanguage: false) ?? "")" : item.key
            }, bytes: { OrderedTagContainer.integer(Int($0.flags), bytes: 2) + $0.payload })
        }
        let kept = untouched(source)
        let asked = written.filter { item in id3Field(item).map { fields.contains($0) } == true }
        // 标签库改年份时写两帧(只有年份的、补成完整日期的),别名里又留着旧值:一项只留标准的第一帧。
        var placed: EmbeddedTagFields = []
        let current = asked.filter { item in
            guard !isAlias(item), let field = id3Field(item) else { return false }
            return field == .comment || field == .lyrics || field == .cover || placed.insert(field).inserted
        }
        if written.first?.majorVersion == version, untouched(written) == kept, current.count == asked.count { return saved }

        // 标签库把旧版标签一律升级成 v2.4,旧帧改名、合并、重新编码。这里保持文件原来的版本,只把新写的那几帧换成同一版的写法。
        let frames = merged(source, with: try current.compactMap { try converted($0, to: version) }, changing: fields, fieldOf: id3Field)
        let result = try OrderedTagContainer.replacingID3Tag(in: saved, header: original.prefix(6), frames: frames)
        guard try untouched(OrderedTagContainer.items(in: result, format: .mp3)) == kept else { throw Failure.staleEntry }
        return result
    }

    /// 同一项的另一种写法(`TXXX:ALBUM ARTIST` 之于 `TPE2`)。标签库只改标准的那一帧,别名里留着旧值。
    private static func isAlias(_ item: Item) -> Bool {
        (item.key == "TXXX" || item.key == "TXX") && id3Field(item) != nil
    }

    /// 把 v2.4 的一帧换成旧版的写法。
    private static func converted(_ item: Item, to version: Int) throws -> Item? {
        guard item.majorVersion != version, let field = id3Field(item) else { return item }
        guard version == 2 || version == 3 else { throw Failure.unsupportedLayout(check: "id3.version") }
        let names: [EmbeddedTagFields: (String, String)] = [
            .title: ("TIT2", "TT2"), .artist: ("TPE1", "TP1"), .albumArtist: ("TPE2", "TP2"), .album: ("TALB", "TAL"),
            .genre: ("TCON", "TCO"), .year: ("TYER", "TYE"), .trackNumber: ("TRCK", "TRK"), .discNumber: ("TPOS", "TPA"),
            .comment: ("COMM", "COM"), .composer: ("TCOM", "TCM"), .bpm: ("TBPM", "TBP"), .mood: ("TXXX", "TXX"),
            .language: ("TLAN", "TLA"), .lyrics: ("USLT", "ULT"), .cover: ("APIC", "PIC"),
        ]
        guard let name = names[field], item.payload.count > 1 else { throw Failure.invalidEntry }
        func text(_ range: Range<Int>) throws -> String {
            guard let text = id3Text(item.payload.subdata(in: range), encoding: item.payload[0]) else { throw Failure.invalidEntry }
            return text.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        }
        let end = item.payload.count
        let payload: Data
        switch field {
        case .comment, .lyrics:
            // 语言三个字母、说明、正文。
            guard let description = ID3EmbeddedLyrics.terminatedString(in: item.payload, from: 4, encoding: item.payload[0]) else { throw Failure.invalidEntry }
            let start = min(description.upperBound + ID3EmbeddedLyrics.width(of: item.payload[0]), end)
            payload = try id3Payload([text(description), text(start..<end)], prefix: item.payload.subdata(in: 1..<4))
        case .cover:
            payload = try convertedPicture(item.payload, version: version)
        case .mood:
            payload = try id3Payload(["MOOD", text(1..<end)])
        case .year:
            // 旧版的年份帧只放四位年份。
            let digits = try text(1..<end).prefix(4)
            guard digits.count == 4, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            payload = try id3Payload([String(digits)])
        default:
            payload = try id3Payload([text(1..<end)])
        }
        return Item(ordinal: item.ordinal, key: version == 2 ? name.1 : name.0, payload: payload, majorVersion: version)
    }

    /// 几段文字拼成一帧:都是 ASCII 时按单字节写,否则按 v2.2、v2.3 认得的带字节序标记的 UTF-16 写。
    private static func id3Payload(_ texts: [String], prefix: Data = Data()) throws -> Data {
        let isASCII = texts.allSatisfy { $0.utf8.allSatisfy { $0 < 128 } }
        var payload = Data([isASCII ? 0 : 1]) + prefix
        for (index, text) in texts.enumerated() {
            if index > 0 { payload += Data(count: isASCII ? 1 : 2) }
            if isASCII {
                payload += Data(text.utf8)
            } else {
                guard let bytes = text.data(using: .utf16LittleEndian) else { throw Failure.invalidEntry }
                payload += Data([0xff, 0xfe]) + bytes
            }
        }
        return payload
    }

    private static func convertedPicture(_ payload: Data, version: Int) throws -> Data {
        guard let mimeEnd = payload.dropFirst().firstIndex(of: 0), mimeEnd + 2 < payload.count,
              let description = ID3EmbeddedLyrics.terminatedString(in: payload, from: mimeEnd + 2, encoding: payload[0]),
              let words = id3Text(payload.subdata(in: description), encoding: payload[0]) else { throw Failure.invalidEntry }
        let imageStart = description.upperBound + ID3EmbeddedLyrics.width(of: payload[0])
        guard imageStart < payload.count else { throw Failure.invalidEntry }
        let label = try id3Payload([words])
        let mime = payload.subdata(in: 1..<mimeEnd)
        var result = Data([label[0]])
        if version == 2 {
            let name = String(data: mime, encoding: .isoLatin1)?.lowercased() ?? ""
            result += Data((name.hasSuffix("png") ? "PNG" : name.hasSuffix("gif") ? "GIF" : "JPG").utf8)
        } else {
            result += mime + Data([0])
        }
        result.append(payload[mimeEnd + 1])
        result += label.dropFirst()
        result += Data(count: label[0] == 0 ? 1 : 2)
        result += payload[imageStart...]
        return result
    }
}

// MARK: - FLAC

extension EmbeddedTagPreservation {
    static func vorbisField(_ comment: Data) -> EmbeddedTagFields? {
        switch EmbeddedTagMetadataParser.vorbisCommentField(comment)?.key.uppercased() {
        case "TITLE": return .title
        case "ARTIST": return .artist
        case "ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST": return .albumArtist
        case "ALBUM": return .album
        case "GENRE": return .genre
        case "DATE", "YEAR": return .year
        case "TRACKNUMBER", "TRACK": return .trackNumber
        case "DISCNUMBER", "DISC": return .discNumber
        case "COMMENT", "DESCRIPTION": return .comment
        case "COMPOSER": return .composer
        case "BPM", "TEMPO": return .bpm
        case "MOOD", "MOODS", "WM/MOOD": return .mood
        case "LANGUAGE": return .language
        case "LYRICS": return .lyrics
        default: return nil
        }
    }

    private static let vorbisAliases: Set<String> = ["ALBUM ARTIST", "ALBUM_ARTIST", "YEAR", "TRACK", "DISC"]
    private static let commentBlock = "4", pictureBlock = "6", paddingBlock = "1"

    private static func restoringFLAC(_ original: Data, in saved: Data, changing fields: EmbeddedTagFields) throws -> Data {
        let source = try OrderedTagContainer.items(in: original, format: .flac)
        let written = try OrderedTagContainer.items(in: saved, format: .flac)
        func name(_ comment: Data) -> String { EmbeddedTagMetadataParser.vorbisCommentField(comment)?.key.uppercased() ?? "" }

        let sourceBlocks = try source.filter { $0.key == commentBlock }.map { try EmbeddedLyricsArchive.VorbisBlock($0.payload) }
        let writtenComments = try written.filter { $0.key == commentBlock }.map { try EmbeddedLyricsArchive.VorbisBlock($0.payload) }.flatMap(\.comments)
        // 封面写在注释里的旧文件:标签库换封面时已经把它们搬进图片块,原来就有图片块的不搬。
        let movesPictures = fields.contains(.cover) && !source.contains { $0.key == pictureBlock }
        func field(_ comment: Data) -> EmbeddedTagFields? {
            if movesPictures, ["METADATA_BLOCK_PICTURE", "COVERART", "COVERARTMIME"].contains(name(comment)) { return .cover }
            return vorbisField(comment)
        }
        func untouched(_ items: [Item]) throws -> [String: [Data]] {
            var result: [String: [Data]] = [:]
            var blocks = 0
            for item in items {
                switch item.key {
                case paddingBlock: continue
                case pictureBlock where fields.contains(.cover): continue
                case commentBlock:
                    let block = try EmbeddedLyricsArchive.VorbisBlock(item.payload)
                    let kept = Self.untouched(block.comments, changing: fields, fieldOf: field, name: name, bytes: { $0 })
                    // 第二个注释块里只有要改的项、已经空了时不算。
                    guard blocks == 0 || !kept.isEmpty else { continue }
                    for (key, values) in kept { result["\(blocks):\(key)", default: []] += values }
                    blocks += 1
                default: result["block:\(item.key)", default: []].append(item.payload)
                }
            }
            return result
        }
        // 标签库只改标准的那个键,别名里留着旧值。
        var replacements = writtenComments.filter { comment in
            guard let field = field(comment), fields.contains(field) else { return true }
            return !vorbisAliases.contains(name(comment))
        }
        for number in [EmbeddedTagFields.trackNumber, .discNumber] where fields.contains(number) {
            guard let total = sourceBlocks.flatMap(\.comments).first(where: { vorbisField($0) == number }).flatMap(vorbisTotal) else { continue }
            // 「3/9」只改了前面的号,后面的总数不是这次要改的。
            replacements = replacements.map { vorbisField($0) == number && vorbisTotal($0) == nil ? $0 + total : $0 }
        }
        let kept = try untouched(source)
        if try untouched(written) == kept, replacements == writtenComments { return saved }

        var blocks: [Item] = []
        var remaining = replacements
        var placedPictures = false
        let pictures = written.filter { $0.key == pictureBlock }
        for item in source {
            switch item.key {
            case paddingBlock: continue
            case commentBlock:
                let block = try EmbeddedLyricsArchive.VorbisBlock(item.payload)
                let comments = merged(block.comments, with: remaining, changing: fields, fieldOf: field)
                remaining = []
                // 第二个注释块里只有要改的那几项时不留空块。
                if comments.isEmpty, blocks.contains(where: { $0.key == commentBlock }) { continue }
                blocks.append(Item(ordinal: 0, key: item.key, payload: try block.encoding(comments)))
            case pictureBlock where fields.contains(.cover):
                if !placedPictures { blocks += pictures }
                placedPictures = true
            default: blocks.append(item)
            }
        }
        if !remaining.isEmpty, let block = written.first(where: { $0.key == commentBlock }) {
            // 原来没有注释块。
            blocks.append(block)
        }
        if fields.contains(.cover), !placedPictures { blocks += pictures }
        blocks += written.filter { $0.key == paddingBlock }
        let result = try OrderedTagContainer.replacingFLACBlocks(in: saved, blocks: blocks)
        guard try untouched(OrderedTagContainer.items(in: result, format: .flac)) == kept else { throw Failure.staleEntry }
        return result
    }

    /// 「3/9」里从斜杠起的那一段。
    private static func vorbisTotal(_ comment: Data) -> Data? {
        guard let value = EmbeddedTagMetadataParser.vorbisCommentField(comment)?.value,
              let slash = value.firstIndex(of: 0x2f), slash + 1 < value.endIndex else { return nil }
        return Data(value[slash...])
    }
}

// MARK: - MP4

extension EmbeddedTagPreservation {
    private struct Atom {
        let key: String
        let raw: Data
        /// `----` 条目自己的名字。
        let name: String?
    }

    private static func mp4Field(_ atom: Atom) -> EmbeddedTagFields? {
        switch atom.key {
        case "\u{a9}nam": return .title
        case "\u{a9}ART": return .artist
        case "aART": return .albumArtist
        case "\u{a9}alb", "\u{a9}ALB": return .album
        case "\u{a9}gen", "gnre": return .genre
        case "\u{a9}day": return .year
        case "trkn": return .trackNumber
        case "disk": return .discNumber
        case "\u{a9}cmt": return .comment
        case "\u{a9}wrt": return .composer
        case "tmpo": return .bpm
        case "\u{a9}lan", "elng": return .language
        case "\u{a9}lyr": return .lyrics
        case "covr": return .cover
        case "----":
            switch atom.name?.uppercased() {
            case "COMMENT", "DESCRIPTION": return .comment
            case "COMPOSER": return .composer
            case "BPM", "TEMPO": return .bpm
            case "MOOD": return .mood
            case "LANGUAGE": return .language
            default: return nil
            }
        default: return nil
        }
    }

    private static func atoms(in data: Data) throws -> [Atom]? {
        guard let list = try OrderedTagContainer.mp4Paths(data).first(where: { $0.count == 4 })?.last else { return nil }
        return try OrderedTagContainer.boxes(data, in: list.body).map { box in
            var name: String?
            if box.key == "----" {
                let part = try OrderedTagContainer.boxes(data, in: box.body).first { $0.key == "name" }
                name = part.flatMap { String(data: data[$0.body].dropFirst(4), encoding: .utf8) }
            }
            return Atom(key: box.key, raw: data.subdata(in: box.range), name: name)
        }
    }

    private static func restoringMP4(_ original: Data, in saved: Data, changing fields: EmbeddedTagFields) throws -> Data {
        // 早先版本写坏的专辑条目、空条目照旧先修好(见 `M4AMetadataAtomRepair`),再和存完的比。
        let snapshot = M4AMetadataAtomRepair.repaired(original)?.data ?? original
        guard let source = try atoms(in: snapshot) else { return saved }
        func untouched(_ atoms: [Atom]) -> [String: [Data]] {
            Self.untouched(atoms, changing: fields, fieldOf: mp4Field, name: { "\($0.key):\($0.name ?? "")" }, bytes: \.raw)
        }
        let kept = untouched(source)
        let written = try atoms(in: saved) ?? []
        guard untouched(written) != kept else { return saved }
        let contents = merged(source, with: written, changing: fields, fieldOf: mp4Field).reduce(into: Data()) { $0 += $1.raw }
        let result = try OrderedTagContainer.replacingITunesList(in: saved, contents: contents)
        guard try untouched(atoms(in: result) ?? []) == kept else { throw Failure.staleEntry }
        return result
    }
}
