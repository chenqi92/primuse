import Foundation

/// 从 MV 的文件名、标签和文件夹名读出的线索。这里只管「可能是什么」:一条读法在曲库里找到同名、
/// 艺人也对得上的歌才算数,所以宁可多给几条。
public struct MusicVideoNameClues: Equatable, Sendable {
    /// 一条读法:歌名与艺人各有几种写法(「陳試聲 Sean Tester」「陳試聲」「Sean Tester」)。
    public struct Reading: Equatable, Sendable {
        public var titles: [String]
        public var artists: [String]
    }

    public var readings: [Reading] = []
    /// 可能是艺人名的字样,按可信程度排;一组是同一个位置上的几种写法(「陳試聲 Sean Tester」「陳試聲」「Sean Tester」)。
    /// 找不到同一首歌时拿它们找艺人。
    public var artistGroups: [[String]] = []
    public var artists: [String] { artistGroups.flatMap { $0 } }
    /// 没有分隔符、按字数或词数猜的艺人名(「林小测某首歌」的头三个字)。多半不是,曲库里真有这位艺人才算。
    public var guessedArtists: [String] = []
    /// 文件名里写明的曲风、语种(「粤语版」「【国风】」「-国语-流行」)。
    public var note = MusicGenreMeaning.none
    /// 去掉附注之后的歌名与艺人,看写的是哪种文字。
    public var text = ""
}

/// MV 文件名的读法。常见的写法有:`艺人 - 歌名`(也有不带空格、次序倒过来的)、`艺人【歌名】Official MV`、
/// `艺人《歌名》MV`、`【艺人】歌名`、`歌名 艺人`、`艺人.歌名`、`艺人歌名`、`歌名-艺人-国语-流行`、`[MV] 艺人 _ 歌名`,
/// 后面常带「Official Video」「MTV」、清晰度和视频编号。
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
        let folderArtists = folders.prefix(maximumFolders).map(artistTexts(inFolder:))
        let tagArtist = artist.map { variants(of: $0) } ?? []
        let sharedArtists = tagArtist + folderArtists.joined()

        var names: [String] = []
        for name in [fileName, title].compactMap({ $0 }) {
            let name = stem(of: name).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        var candidates = ArtistCandidates()
        if !tagArtist.isEmpty { clues.add(titles: variants(of: title), artists: sharedArtists) }
        var texts: [String] = []
        for name in names {
            for parsed in parses(name) {
                clues.note.add(parsed.note)
                texts.append(parsed.text)
                append(parsed, to: &clues, sharedArtists: sharedArtists, candidates: &candidates)
            }
        }
        clues.text = texts.joined(separator: " ")
        // 「艺人 - 歌名」最常见:前面一段和文件夹都不是曲库里的艺人,才轮到后面一段。
        clues.artistGroups = uniqueArtistNames([tagArtist] + candidates.leading + folderArtists + candidates.trailing)
        clues.guessedArtists = uniqueArtistNames([candidates.guessed]).joined().filter { !clues.artists.contains($0) }
        clues.readings = Array(clues.readings.prefix(maximumReadings))
        return clues
    }

    private static let maximumReadings = 24
    private static let maximumArtists = 12
    private static let maximumFolders = 3

    // MARK: - 组合读法

    /// 可能是艺人的几处,每处已经展开成各种写法。
    private struct ArtistCandidates {
        var leading: [[String]] = []
        /// 后面那一段、括号里的:也可能是歌名。
        var trailing: [[String]] = []
        var guessed: [String] = []
    }

    private static func append(
        _ parsed: ParsedName, to clues: inout MusicVideoNameClues, sharedArtists: [String], candidates: inout ArtistCandidates
    ) {
        let segments = parsed.segments
        let spellings = segments.map(variants(of:))
        let bracketed = parsed.bracketed.flatMap(variants(of:))
        let quotes = parsed.quoted.map { variants(of: $0.text) }
        for (index, quote) in parsed.quoted.enumerated() {
            let before = quote.before.isEmpty ? [] : variants(of: quote.before)
            // 「【林小测】《某首歌》MV」:别的括号里也可能是艺人。
            let others = quotes.indices.filter { $0 != index }.flatMap { quotes[$0] }
            clues.add(titles: quotes[index], artists: before + spellings.joined() + others + sharedArtists)
            candidates.leading.append(before)
            // 「【林小测】某首歌」:打头的方头括号里是艺人。
            if before.isEmpty, !quote.isTitle {
                for spelling in spellings { clues.add(titles: spelling, artists: quotes[index]) }
                candidates.leading.append(quotes[index])
            }
        }
        switch segments.count {
        case 0:
            break
        case 1:
            clues.add(titles: spellings[0], artists: bracketed + sharedArtists)
            // 「测试五人 Testfive [ 某首歌 ]」:方括号里也可能是歌名。
            clues.add(titles: bracketed, artists: spellings[0])
            // 「《某首歌》林小测」:歌名在书名号里,剩下的就是艺人。
            if parsed.quoted.contains(where: \.isTitle) {
                candidates.leading.append(spellings[0])
            } else {
                appendUnseparated(strippingFillers(segments[0]), isDotted: parsed.isDotted, to: &clues, candidates: &candidates)
                candidates.trailing.append(bracketed)
            }
        default:
            // 分隔符也可能是艺人名的一部分(A-Tes、Tes-T):每一处都断开试,两种先后都试。
            for index in 1..<segments.count {
                let left = index == 1 ? spellings[0] : variants(of: segments[..<index].joined(separator: "-"))
                let right = index == segments.count - 1 ? spellings[index] : variants(of: segments[index...].joined(separator: "-"))
                clues.add(titles: right, artists: left + sharedArtists)
                clues.add(titles: left, artists: right + sharedArtists)
            }
            if segments.count > 2 {
                // 前面有「华语经典」、后面跟着专辑和年份之类:挨着的两段也各试一遍。
                for index in 1..<segments.count {
                    clues.add(titles: spellings[index], artists: spellings[index - 1] + sharedArtists)
                    clues.add(titles: spellings[index - 1], artists: spellings[index] + sharedArtists)
                }
                candidates.leading.append([segments[..<2].joined(separator: "-")])
            }
            candidates.leading.append(spellings[0])
            // 「TU(테스트) _ Sample」:括号里是艺人的另一个名字。
            candidates.trailing += [spellings[1], bracketed]
        }
    }

    /// 没有分隔符的一段:在每个空格(间隔号)处断开试(「陈试声 某首歌」「某首歌 陈试声」「Testora Some Sample」);连空格也没有的
    /// 在中外文交界处断(「Testora某首歌」),全是汉字的试头尾两到四个字(「林小测某首歌」「某首歌林小测」)。
    private static func appendUnseparated(
        _ text: String, isDotted: Bool, to clues: inout MusicVideoNameClues, candidates: inout ArtistCandidates
    ) {
        func add(_ left: String, _ right: String) {
            let (left, right) = (variants(of: left), variants(of: right))
            clues.add(titles: right, artists: left)
            clues.add(titles: left, artists: right)
        }
        func isNative(_ word: String) -> Bool { word.unicodeScalars.allSatisfy(MusicVideoScript.isWrittenWithoutSpaces) }

        let words = text.split(whereSeparator: { " ·•".contains($0) }).map(String.init)
        if (2...6).contains(words.count) {
            for index in 1..<words.count {
                add(words[..<index].joined(separator: " "), words[index...].joined(separator: " "))
            }
            // 头尾是汉字名时才当它可能是艺人:英文歌名的头一个词太容易撞上别的艺人(Sample of …),全是英文时至少要两个词
            // 连着;用点隔开的(`Testora.Sample.2015.1080p`)头一个词就是艺人。
            func names(_ word: String) -> [[String]] { word.count >= 2 && isNative(word) ? [[word]] : [] }
            candidates.leading += names(words[0])
            candidates.trailing += names(words[words.count - 1])
            if !words.contains(where: isNative) {
                if isDotted { candidates.guessed += [3, 2, 1].filter { $0 < words.count }.map { words.prefix($0).joined(separator: " ") } }
                if words.count > 2 { candidates.guessed += [words.prefix(2), words.suffix(2)].map { $0.joined(separator: " ") } }
            }
        } else if words.count == 1, isNative(text) {
            let characters = Array(text)
            for length in 2...4 where characters.count >= length + 2 {
                let head = (String(characters.prefix(length)), String(characters.dropFirst(length)))
                let tail = (String(characters.dropLast(length)), String(characters.suffix(length)))
                add(head.0, head.1)
                add(tail.0, tail.1)
                // 两个字的太容易是歌名里的词(「银杏树下的路口」里的「银杏」),只在歌名也对得上时算。
                if length > 2 { candidates.guessed += [head.0, tail.1] }
            }
        }
        // 「Testora某首歌」「TEST 某首歌」「Sample 陈试声」:外文、汉字各一截。
        if let (left, right) = splitAtScriptChange(text) {
            if words.count == 1 { add(left, right) }
            candidates.leading.append([left])
            candidates.trailing.append([right])
        }
    }

    /// 前半截全是外文、后半截全是汉字(假名、谚文),或者反过来;来回换的不算(「Official試奏dism」)。
    private static func splitAtScriptChange(_ text: String) -> (String, String)? {
        let characters = Array(text)
        func isNative(_ character: Character) -> Bool? {
            guard let scalar = character.unicodeScalars.first else { return nil }
            if MusicVideoScript.isWrittenWithoutSpaces(scalar) { return true }
            return character.isLetter || character.isNumber ? false : nil
        }
        var boundary: Int?
        var last: Bool?
        for (index, character) in characters.enumerated() {
            guard let native = isNative(character) else { continue }
            if let last, last != native {
                guard boundary == nil else { return nil }
                boundary = index
            }
            last = native
        }
        guard let boundary else { return nil }
        let left = String(characters[..<boundary]).trimmingCharacters(in: segmentTrim)
        let right = String(characters[boundary...]).trimmingCharacters(in: segmentTrim)
        return left.count >= 2 && right.count >= 2 ? (left, right) : nil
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
        /// (「Sample Song」的 Song 不是尾巴),由 `variants(of:)` 两种都给。
        var segments: [String] = []
        /// 书名号、引号、方头括号里的文字,多半就是歌名。
        var quoted: [Quote] = []
        /// 圆括号、方括号里的文字:可能是艺人(「某首歌(陈试声、林小测)」)或外文名。
        var bracketed: [String] = []
        var note = MusicGenreMeaning.none
        /// 原来是用点隔开的(`Testora.Sample.2015.1080p`)。
        var isDotted = false

        /// 看文字用的歌名与艺人。已经有「艺人 - 歌名」时括号里的汉字不算:「Testora - Sample【中英字幕】」不是华语;
        /// 假名、谚文照算,那是歌的原名(「TU(테스트) _ Sample」)。
        var text: String {
            let named = segments.count >= 2
            let asides = quoted.filter { named && !$0.isTitle }.map(\.text) + bracketed
            return (segments.map(MusicVideoNameReader.strippingFillers)
                + quoted.filter { !named || $0.isTitle }.map(\.text)
                + asides.filter { $0.unicodeScalars.contains(where: MusicVideoScript.isPhonetic) }).joined(separator: " ")
        }
    }

    /// 去掉编号和开头的曲号再拆。三位以上的数字也可能是艺人或歌名(「283 - Some Sample」「2974 - 陈试声」),
    /// 连数字再读一遍。
    private static func parses(_ name: String) -> [ParsedName] {
        let (text, isDotted) = removingIdentifiers(name)
        let unnumbered = removingTrackNumber(text)
        var texts = [(text: unnumbered, keepsNumbers: false)]
        if unnumbered != text, !text.hasPrefix("0"), text.prefix(3).allSatisfy(\.isNumber) { texts.append((text, true)) }
        return texts.map { text, keepsNumbers in
            var parsed = parse(text, keepingNumbers: keepsNumbers)
            parsed.isDotted = isDotted
            return parsed
        }
    }

    private static func parse(_ cleaned: String, keepingNumbers: Bool) -> ParsedName {
        var parsed = ParsedName()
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

        // 整段都是附注的去掉。去掉之后不剩两段时只去掉「MV」「1080P」:歌名也可能就叫「アニメ」「Live」「New Song」。
        // 一个字的段留着(「A-Tes」没有空格时会拆成 A 和 Tes)。
        let all = segments(of: outside).map { text in
            let isName = text.count < 2 || (keepingNumbers && text.allSatisfy(\.isNumber))
            return (text: text, content: isName ? Content.other : content(of: text))
        }
        var named = all.filter { $0.content == .other }
        // 「100123-陈试声-某首歌」「陈试声-某首歌-2003」:编号、年份。只剩两段时留着,歌名也可能就叫「2974」。
        while named.count > 2, let number = named.firstIndex(where: { $0.text.allSatisfy(\.isNumber) }) { named.remove(at: number) }
        let dropsNotes = named.count >= 2
        for segment in all {
            guard case .note(let meaning) = segment.content, dropsNotes || meaning.styles.isEmpty else { continue }
            parsed.note.add(meaning)
        }
        parsed.segments = (dropsNotes ? named : all.filter { $0.content != .noise }).map(\.text)
        // 「某首歌 粤语版」:尾巴上写的语种记下来。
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
            // 「【古风】陈试声-某首歌」的方头括号是分类,「TESTORA【アニメ】」的是歌名:看前面有没有艺人。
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

    /// 去掉媒体文件的扩展名。不按路径拆:歌名里可以有斜杠(XY/ZW)。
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
    private static let trackNumber = try! NSRegularExpression(pattern: #"^\s*(?:\d{1,4}\s*[.、)_-]+|\d{3}\s|0\d{1,3}(?=\p{Han})|0\d{1,3}\s)\s*"#)

    private static func replacing(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    /// 去掉 `[aB3dE6gH9jK]`、`BV1aB2cD3eF4`。`M/V`、`M_V` 写回 MV,直引号换成书名号一类的括号(`'Some Sample Title'`);
    /// 没有空格、用点隔开的(`林小测.某首歌`、`Testora.Sample.2015.1080p.WEB-DL`)换成空格,年份、清晰度往后的不要。
    private static func removingIdentifiers(_ name: String) -> (text: String, isDotted: Bool) {
        var text = name
        var isDotted = false
        let bytes = name.utf8
        if bytes.contains(UInt8(ascii: "/")) || bytes.contains(UInt8(ascii: "_")) { text = replacing(musicVideoMark, in: text, with: "MV") }
        if text.contains("BV") { text = replacing(bilibiliID, in: text, with: " ") }
        if let last = text.last(where: { !$0.isWhitespace }), last == "]" || last == ")" { text = replacing(youTubeID, in: text, with: "") }
        if bytes.contains(UInt8(ascii: ".")), !text.contains(where: \.isWhitespace) {
            let pieces = text.split(separator: ".")
            // 「林小测.某首歌」两段就算;英文要三段以上(「Mr.Right」不拆)。一个字母的段是缩写(T.S.T)。
            let isHan = text.unicodeScalars.contains(where: MusicVideoScript.isHan)
            if pieces.count > (isHan ? 1 : 2), pieces.allSatisfy({ $0.count >= 2 || $0.unicodeScalars.allSatisfy(MusicVideoScript.isHan) }) {
                text = replacing(releaseTail, in: pieces.joined(separator: " "), with: "")
                isDotted = true
            }
        }
        if bytes.contains(UInt8(ascii: "'")) || bytes.contains(UInt8(ascii: "\"")) { text = replacing(straightQuotes, in: text, with: "「$2」") }
        return (text.trimmingCharacters(in: .whitespaces), isDotted)
    }

    private static func removingTrackNumber(_ text: String) -> String {
        guard text.first(where: { !$0.isWhitespace })?.isNumber == true else { return text }
        let unnumbered = replacing(trackNumber, in: text, with: "")
        return unnumbered.contains(where: \.isLetter) ? unnumbered : text
    }

    // MARK: 分段与尾巴

    private static let separators: Set<Character> = ["-", "–", "—", "~", "_", "|", "｜", "：", "－"]
    /// 这几个不用带空格也是分隔符。
    private static let strongSeparators: Set<Character> = ["—", "|", "｜", "：", "－"]

    /// 先按带空格的分隔符断开;一处都没有时才按不带空格的断(`陈试声-某首歌`),免得拆开 A-Tes、Tes-T。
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
        if result.count > 1 { return result }
        let parts = cleaned(all)
        // 加号也是艺人名的一部分(Nora + The Samples),别处都断不开时才按它断。
        return parts.count > 1 ? parts : cleaned(text.split(separator: "+").map(String.init))
    }

    private static let segmentTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—~_|｜－:：,，.、'\"‘’"))

    /// 尾巴上的一个字样:隔着空格的一个词(「Official」「现场版」),或者贴在汉字后面的(「某首歌MV」「某首歌粤语版」)。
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
        "国语版", "粤语版", "中文版", "英文版", "日文版", "韩文版", "國語版", "粵語版", "現場版", "演唱會", "合集", "精选", "全集", "专辑", "mtv", "mv",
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

    /// 文件夹名里可能的艺人:「陈试声」「陈试声MV合集」「陈试声 - 某张专辑」。「欧美」「MV」这类不是艺人。
    private static func artistTexts(inFolder name: String) -> [String] {
        let text = strippingFillers(name)
        guard !text.isEmpty, MusicGenreVocabulary.label(text) == .other else { return [] }
        let first = segments(of: text).first ?? text
        return first == text ? [text] : [first, text]
    }

    private static func uniqueArtistNames(_ groups: [[String]]) -> [[String]] {
        var remaining = maximumArtists
        var seen = Set<String>()
        return groups.compactMap { texts in
            var names: [String] = []
            for name in texts.flatMap({ [$0] + ExternalTrackMatchPolicy.artistNames($0) }) where remaining > 0 {
                guard seen.insert(ArtistIdentityPolicy.groupingKey(name)).inserted,
                      !MusicGenreVocabulary.label(name).isFiller, !PlaceholderArtistPolicy.isPlaceholder(name) else { continue }
                names.append(name)
                remaining -= 1
            }
            return names.isEmpty ? nil : names
        }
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
