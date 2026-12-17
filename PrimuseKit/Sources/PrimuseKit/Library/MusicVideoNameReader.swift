import Foundation

/// 从 MV 的文件名、标签和文件夹名读出的线索。这里只管「可能是什么」:一条读法在曲库里找到同名、
/// 艺人也对得上的歌才算数,所以宁可多给几条。
public struct MusicVideoNameClues: Equatable, Sendable {
    /// 一条读法:歌名与艺人各有几种写法(「周杰倫 Jay Chou」「周杰倫」「Jay Chou」)。
    public struct Reading: Equatable, Sendable {
        public var titles: [String]
        public var artists: [String]
    }

    public var readings: [Reading] = []
    /// 可能是艺人名的字样,按可信程度排。找不到同一首歌时拿它们找艺人。
    public var artists: [String] = []
    /// 文件名里写明的曲风、语种(「粤语版」「【国风】」「-国语-流行」)。
    public var note = MusicGenreMeaning.none
    /// 去掉附注之后的歌名与艺人,看写的是哪种文字。
    public var text = ""
}

/// MV 文件名的读法。常见的写法有:`艺人 - 歌名`(也有不带空格、次序倒过来的)、`艺人【歌名】Official MV`、
/// `艺人《歌名》MV`、`歌名-艺人-国语-流行`、`[MV] 艺人 _ 歌名`,后面常带「Official Video」、清晰度和视频编号。
public enum MusicVideoNameReader {
    /// - Parameters:
    ///   - fileName: 文件名,带不带扩展名都行。
    ///   - title: 歌曲行上的歌名;没有标签时就是文件名。
    ///   - artist: 歌曲行上的艺人。
    ///   - folders: 所在的文件夹,近的在前。
    public static func clues(
        fileName: String?, title: String, artist: String?, folders: [String] = []
    ) -> MusicVideoNameClues {
        var clues = MusicVideoNameClues()
        let folderArtists = folders.prefix(maximumFolders).flatMap(artistTexts(inFolder:))
        let tagArtist = artist.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let sharedArtists = (tagArtist.isEmpty ? [] : variants(of: tagArtist)) + folderArtists

        var names: [String] = []
        for name in [fileName, title].compactMap({ $0 }) {
            let name = stem(of: name).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        var artistCandidates = tagArtist.isEmpty ? [] : variants(of: tagArtist)
        if !tagArtist.isEmpty { clues.add(titles: variants(of: title), artists: sharedArtists) }
        var texts: [String] = []
        for name in names {
            let parsed = parse(name)
            clues.note.add(parsed.note)
            texts.append(parsed.text)
            append(parsed, to: &clues, sharedArtists: sharedArtists, artistCandidates: &artistCandidates)
        }
        clues.text = texts.joined(separator: " ")
        clues.artists = uniqueArtistNames(artistCandidates + folderArtists)
        clues.readings = Array(clues.readings.prefix(maximumReadings))
        return clues
    }

    private static let maximumReadings = 24
    private static let maximumArtists = 12
    private static let maximumFolders = 3

    // MARK: - 组合读法

    /// `artistCandidates` 收的是已经展开成各种写法的名字。
    private static func append(
        _ parsed: ParsedName, to clues: inout MusicVideoNameClues, sharedArtists: [String], artistCandidates: inout [String]
    ) {
        let segments = parsed.segments
        let spellings = segments.map(variants(of:))
        for quote in parsed.quoted {
            let before = quote.before.isEmpty ? [] : variants(of: quote.before)
            clues.add(titles: variants(of: quote.text), artists: before + spellings.joined() + sharedArtists)
            artistCandidates += before
        }
        switch segments.count {
        case 0:
            break
        case 1:
            let bracketed = parsed.bracketed.flatMap(variants(of:))
            clues.add(titles: spellings[0], artists: bracketed + sharedArtists)
            // 没有分隔符的「周杰伦 告白气球」「Eminem Without Me」:在每个空格处断开试。
            let words = strippingFillers(segments[0]).split(separator: " ").map(String.init)
            if (2...6).contains(words.count) {
                for index in 1..<words.count {
                    let left = words[..<index].joined(separator: " ")
                    let right = words[index...].joined(separator: " ")
                    clues.add(titles: [right], artists: [left])
                    clues.add(titles: [left], artists: [right])
                }
                // 只有头一个词是汉字名时才当它可能是艺人:英文歌名的头一个词太容易撞上别的艺人(Queen of …)。
                if words[0].count >= 2, words[0].unicodeScalars.allSatisfy(MusicVideoScript.isWrittenWithoutSpaces) {
                    artistCandidates.append(words[0])
                }
            }
            if parsed.quoted.isEmpty { artistCandidates += bracketed }
        default:
            // 分隔符也可能是艺人名的一部分(A-Lin、Jay-Z):每一处都断开试,两种先后都试。
            for index in 1..<segments.count {
                let left = index == 1 ? spellings[0] : variants(of: segments[..<index].joined(separator: "-"))
                let right = index == segments.count - 1 ? spellings[index] : variants(of: segments[index...].joined(separator: "-"))
                clues.add(titles: right, artists: left + sharedArtists)
                clues.add(titles: left, artists: right + sharedArtists)
            }
            if segments.count > 2 {
                // 后面还跟着专辑、年份之类。
                clues.add(titles: spellings[1], artists: spellings[0] + sharedArtists)
                clues.add(titles: spellings[0], artists: spellings[1] + sharedArtists)
                artistCandidates.append(segments[..<2].joined(separator: "-"))
            }
            artistCandidates += spellings[0] + spellings[1]
        }
    }

    // MARK: - 拆文件名

    struct ParsedName: Equatable {
        struct Quote: Equatable {
            var text: String
            var before: String
            /// 书名号、引号里的一定是歌名;方头括号里的也可能是附注。
            var isTitle: Bool
        }

        /// 括号外的文字按分隔符断开,去掉了整段都是「MV」「1080P」「国语」「流行」的。段里面的尾巴还留着
        /// (「Your Song」的 Song 不是尾巴),由 `variants(of:)` 两种都给。
        var segments: [String] = []
        /// 书名号、引号、方头括号里的文字,多半就是歌名。
        var quoted: [Quote] = []
        /// 圆括号、方括号里的文字:可能是艺人(「屋顶(周杰伦、温岚)」)或外文名。
        var bracketed: [String] = []
        var note = MusicGenreMeaning.none

        /// 看文字用的歌名与艺人。已经有「艺人 - 歌名」时括号里的汉字不算:「Adele - Hello【中英字幕】」不是华语;
        /// 假名、谚文照算,那是歌的原名(「IU(아이유) _ Palette」)。
        var text: String {
            let named = segments.count >= 2
            let asides = quoted.filter { named && !$0.isTitle }.map(\.text) + bracketed
            return (segments.map(MusicVideoNameReader.strippingFillers)
                + quoted.filter { !named || $0.isTitle }.map(\.text)
                + asides.filter { $0.unicodeScalars.contains(where: MusicVideoScript.isPhonetic) }).joined(separator: " ")
        }
    }

    static func parse(_ name: String) -> ParsedName {
        var parsed = ParsedName()
        let cleaned = removingIdentifiers(name)
        var outside = ""
        var groups: [(text: String, before: String, bracket: Bracket)] = []
        var inner = ""
        var closers: [Character] = []
        var opened = Bracket(closer: " ", holds: .note)
        for character in cleaned {
            if let closer = closers.last {
                if character == closer { closers.removeLast() } else if let nested = brackets[character] { closers.append(nested.closer) }
                if closers.isEmpty {
                    groups.append((inner.trimmingCharacters(in: .whitespaces), outside, opened))
                    inner = ""
                    outside.append(" ")
                } else {
                    inner.append(character)
                }
            } else if let bracket = brackets[character] {
                closers = [bracket.closer]
                opened = bracket
            } else {
                outside.append(character)
            }
        }
        if !closers.isEmpty { outside += " " + inner }

        // 整段都是附注的去掉。去掉之后不剩两段时只去掉「MV」「1080P」:歌名也可能就叫「アイドル」「Live」「New Song」。
        // 一个字的段留着(「A-Lin」没有空格时会拆成 A 和 Lin)。
        let all = segments(of: outside).map { (text: $0, content: $0.count < 2 ? Content.other : content(of: $0)) }
        let named = all.filter { $0.content == .other }
        let dropsNotes = named.count >= 2
        for segment in all {
            guard case .note(let meaning) = segment.content, dropsNotes || meaning.styles.isEmpty else { continue }
            parsed.note.add(meaning)
        }
        parsed.segments = (dropsNotes ? named : all.filter { $0.content != .noise }).map(\.text)
        // 「富士山下 粤语版」:尾巴上写的语种记下来。
        for segment in parsed.segments {
            var rest = segment
            while let tail = trailingNote(of: rest) {
                if let meaning = tail.meaning { parsed.note.add(meaning) }
                rest = tail.rest
            }
        }

        for group in groups where !group.text.isEmpty {
            let content = content(of: group.text)
            if content == .noise || (content == .filler && group.bracket.holds != .title) { continue }
            let before = strippingFillers(group.before)
            // 「【古风】河图-倾尽天下」的方头括号是分类,「YOASOBI【アイドル】」的是歌名:看前面有没有艺人。
            let mayBeNote = group.bracket.holds != .title
                && (group.bracket.holds == .note || before.isEmpty || parsed.segments.count >= 2)
            if mayBeNote, case .note(let meaning) = content {
                parsed.note.add(meaning)
            } else if group.bracket.holds == .note {
                if MusicGenreVocabulary.meaning(ofLabel: group.text) == nil { parsed.bracketed.append(group.text) }
            } else {
                parsed.quoted.append(.init(text: group.text, before: before, isTitle: group.bracket.holds == .title))
            }
        }
        // 整个名字都像附注(歌名就叫「Live」):照原样当歌名。
        if parsed.segments.isEmpty, parsed.quoted.isEmpty, parsed.bracketed.isEmpty {
            let text = cleaned.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { parsed.segments = [text] }
        }
        return parsed
    }

    private enum Content: Equatable {
        /// 写明的曲风、语种。
        case note(MusicGenreMeaning)
        case noise
        case filler
        /// 歌名、艺人。
        case other
    }

    /// 文件名里的一小段是什么。地名不算附注:「Live in 香港」说的是在哪儿唱的,不是唱的什么;
    /// 编曲也不算(「钢琴版」「Remix」),见 `MusicGenreVocabulary.Term.isArrangement`。
    private static func content(of text: String) -> Content {
        switch MusicGenreVocabulary.label(text, ignoringArrangements: true) {
        case .noise: return .noise
        case .filler: return .filler
        case .other: return .other
        case .genre(let meaning):
            guard meaning.styles.isEmpty else { return .note(meaning) }
            let folded = MusicGenreVocabulary.normalized(text)
            return languageWords.contains(where: folded.contains) ? .note(meaning) : .other
        }
    }

    private static let languageWords = ["国语", "粤语", "普通话", "广东话", "华语", "中文", "闽南语", "台语", "cantonese", "mandarin", "chinese"]

    private struct Bracket {
        enum Holds { case title, titleOrNote, note }
        var closer: Character
        var holds: Holds
    }

    private static let brackets: [Character: Bracket] = [
        "《": .init(closer: "》", holds: .title), "〈": .init(closer: "〉", holds: .title),
        "「": .init(closer: "」", holds: .title), "『": .init(closer: "』", holds: .title), "“": .init(closer: "”", holds: .title),
        "【": .init(closer: "】", holds: .titleOrNote), "〖": .init(closer: "〗", holds: .titleOrNote),
        "(": .init(closer: ")", holds: .note), "（": .init(closer: "）", holds: .note), "[": .init(closer: "]", holds: .note),
        "［": .init(closer: "］", holds: .note), "{": .init(closer: "}", holds: .note),
    ]

    /// 去掉媒体文件的扩展名。不按路径拆:歌名里可以有斜杠(AC/DC)。
    private static func stem(of name: String) -> String {
        guard let dot = name.lastIndex(of: ".") else { return name }
        let ext = name[name.index(after: dot)...].lowercased()
        let isMedia = PrimuseConstants.supportedMusicVideoExtensions.contains(ext)
            || PrimuseConstants.supportedAudioExtensions.contains(ext)
        return isMedia ? String(name[..<dot]) : name
    }

    // MARK: 和歌名无关的编号

    // 一页可能有几千支 MV,正则预先编译好,先看有没有要找的字再跑。
    private static let musicVideoMark = try! NSRegularExpression(pattern: #"\bM[/_]V\b"#, options: .caseInsensitive)
    private static let bilibiliID = try! NSRegularExpression(pattern: #"\bBV[0-9A-Za-z]{10}\b"#)
    private static let youTubeID = try! NSRegularExpression(
        pattern: #"\s*[\[(](?=[0-9A-Za-z_-]*[0-9_-]|[0-9A-Za-z_-]+[A-Z])[0-9A-Za-z_-]{11}[\])]\s*$"#
    )
    private static let releaseTail = try! NSRegularExpression(pattern: #"\s(?:(?:19|20)\d{2}|\d{3,4}[pi])(?:\s.*)?$"#)
    private static let straightQuotes = try! NSRegularExpression(pattern: #"(?<=^|\s)(['"])((?:(?!\1).){2,})\1(?=\s|$)"#)
    private static let trackNumber = try! NSRegularExpression(pattern: #"^\s*(?:\d{1,3}\s*[.、)_-]+|0\d\s)\s*"#)

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// 去掉 `[dQw4w9WgXcQ]`、`BV1xx411c7mD`、开头的曲号。`M/V`、`M_V` 写回 MV,直引号换成书名号一类的括号
    /// (`'How You Like That'`);没有空格、用点隔开的(`Adele.Hello.2015.1080p.WEB-DL`)换成空格,年份、清晰度往后的不要。
    private static func removingIdentifiers(_ name: String) -> String {
        var text = name
        let bytes = name.utf8
        if bytes.contains(UInt8(ascii: "/")) || bytes.contains(UInt8(ascii: "_")) { text = replacing(musicVideoMark, in: text, with: "MV") }
        if text.contains("BV") { text = replacing(bilibiliID, in: text, with: " ") }
        if let last = text.last(where: { !$0.isWhitespace }), last == "]" || last == ")" { text = replacing(youTubeID, in: text, with: "") }
        if bytes.contains(UInt8(ascii: ".")), !text.contains(where: \.isWhitespace) {
            let pieces = text.split(separator: ".")
            if pieces.count > 2, pieces.allSatisfy({ $0.count >= 2 }) {
                text = replacing(releaseTail, in: pieces.joined(separator: " "), with: "")
            }
        }
        if bytes.contains(UInt8(ascii: "'")) || bytes.contains(UInt8(ascii: "\"")) { text = replacing(straightQuotes, in: text, with: "「$2」") }
        if text.first(where: { !$0.isWhitespace })?.isNumber == true {
            let unnumbered = replacing(trackNumber, in: text, with: "")
            if unnumbered.contains(where: \.isLetter) { text = unnumbered }
        }
        return text
    }

    // MARK: 分段与尾巴

    private static let separators: Set<Character> = ["-", "–", "—", "~", "_", "|", "｜"]
    /// 这几个不用带空格也是分隔符。
    private static let strongSeparators: Set<Character> = ["—", "|", "｜"]

    /// 先按带空格的分隔符断开;一处都没有时才按不带空格的断(`周杰伦-告白气球`),免得拆开 A-Lin、Jay-Z。
    private static func segments(of text: String) -> [String] {
        var spaced: [String] = [""]
        var all: [String] = [""]
        var gap = ""
        for character in text {
            if character.isWhitespace || separators.contains(character) {
                gap.append(character)
                continue
            }
            if !gap.isEmpty {
                let separates = gap.contains(where: separators.contains)
                let isSpaced = separates && gap.contains { $0.isWhitespace || strongSeparators.contains($0) }
                if isSpaced { spaced.append("") } else { spaced[spaced.count - 1] += gap }
                if separates { all.append("") } else { all[all.count - 1] += gap }
                gap = ""
            }
            spaced[spaced.count - 1].append(character)
            all[all.count - 1].append(character)
        }
        func cleaned(_ parts: [String]) -> [String] {
            parts.map { $0.trimmingCharacters(in: segmentTrim) }.filter { !$0.isEmpty }
        }
        let result = cleaned(spaced)
        return result.count > 1 ? result : cleaned(all)
    }

    private static let segmentTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—~_|｜:：,，.、'\"‘’"))

    /// 尾巴上的一个字样:隔着空格的一个词(「Official」「现场版」),或者贴在汉字后面的(「十年MV」「富士山下粤语版」)。
    /// 「摇滚」「流行」可能就是歌名的最后一个词,不算。
    private static func trailingNote(of text: String) -> (rest: String, meaning: MusicGenreMeaning?)? {
        if let space = text.lastIndex(of: " ") {
            let word = String(text[text.index(after: space)...])
            let rest = text[..<space].trimmingCharacters(in: segmentTrim)
            if !rest.isEmpty {
                switch content(of: word) {
                case .noise, .filler: return (rest, nil)
                case .note(let meaning) where meaning.styles.isEmpty: return (rest, meaning)
                case .note, .other: break
                }
            }
        }
        guard text.unicodeScalars.contains(where: MusicVideoScript.isWrittenWithoutSpaces) else { return nil }
        let lowered = text.lowercased()
        for suffix in attachedSuffixes where lowered.hasSuffix(suffix) {
            let rest = text.dropLast(suffix.count)
            guard rest.unicodeScalars.contains(where: MusicVideoScript.isWrittenWithoutSpaces) else { continue }
            if case .note(let meaning) = content(of: suffix) { return (rest.trimmingCharacters(in: segmentTrim), meaning) }
            return (rest.trimmingCharacters(in: segmentTrim), nil)
        }
        return nil
    }

    private static let attachedSuffixes = [
        "音乐视频", "官方mv", "演唱会", "完整版", "现场版", "官方版", "高清版", "字幕版", "歌词版", "纯享版", "修复版", "原版", "高清",
        "国语版", "粤语版", "中文版", "英文版", "日文版", "韩文版", "國語版", "粵語版", "現場版", "演唱會", "合集", "精选", "全集", "专辑", "mv",
    ]

    /// 去掉两头的「MV」「官方」「高清」之类。
    private static func strippingFillers(_ text: String) -> String {
        var result = text.trimmingCharacters(in: segmentTrim)
        while let tail = trailingNote(of: result) { result = tail.rest }
        while let space = result.firstIndex(of: " "), MusicGenreVocabulary.label(String(result[..<space])).isFiller {
            result = result[result.index(after: space)...].trimmingCharacters(in: segmentTrim)
        }
        return MusicGenreVocabulary.label(result).isFiller ? "" : result
    }

    // MARK: - 写法

    private static let featuring = try! NSRegularExpression(pattern: #"\s(?:ft|feat|featuring)\b\.?.*$"#, options: .caseInsensitive)

    /// 一段文字的几种写法:原样、去掉两头的字样和后面的 feat.、只留汉字(假名、谚文)、只留外文。
    static func variants(of text: String) -> [String] {
        var result: [String] = []
        func add(_ value: String) {
            let value = value.trimmingCharacters(in: segmentTrim)
            guard !value.isEmpty, !result.contains(value) else { return }
            result.append(value)
        }
        add(text)
        let mayFeature = text.range(of: " f", options: .caseInsensitive) != nil
        let stripped = strippingFillers(mayFeature ? replacing(featuring, in: text, with: "") : text)
        add(stripped)
        var native = ""
        var foreign = ""
        for character in stripped {
            guard let scalar = character.unicodeScalars.first else { continue }
            if MusicVideoScript.isWrittenWithoutSpaces(scalar) {
                native.append(character)
                foreign.append(" ")
            } else {
                foreign.append(character)
                native.append(" ")
            }
        }
        if native.contains(where: { !$0.isWhitespace }), foreign.contains(where: \.isLetter) {
            add(collapsed(native))
            add(collapsed(foreign))
        }
        return result
    }

    private static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// 文件夹名里可能的艺人:「周杰伦」「周杰伦MV合集」「周杰伦 - 床边故事」。「欧美」「MV」这类不是艺人。
    private static func artistTexts(inFolder name: String) -> [String] {
        let text = strippingFillers(name)
        guard !text.isEmpty, MusicGenreVocabulary.label(text) == .other else { return [] }
        let first = segments(of: text).first ?? text
        return first == text ? [text] : [first, text]
    }

    private static func uniqueArtistNames(_ texts: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for text in texts {
            for name in [text] + ExternalTrackMatchPolicy.artistNames(text) {
                guard seen.insert(ArtistIdentityPolicy.groupingKey(name)).inserted,
                      !MusicGenreVocabulary.label(name).isFiller, !PlaceholderArtistPolicy.isPlaceholder(name) else { continue }
                result.append(name)
                if result.count == maximumArtists { return result }
            }
        }
        return result
    }
}

private extension MusicVideoNameClues {
    mutating func add(titles: [String], artists: [String]) {
        guard !titles.isEmpty else { return }
        let reading = Reading(titles: titles, artists: artists)
        if !readings.contains(reading) { readings.append(reading) }
    }
}

private extension MusicGenreMeaning {
    mutating func add(_ other: MusicGenreMeaning) {
        styles += other.styles.filter { !styles.contains($0) }
        regions.formUnion(other.regions)
    }
}
