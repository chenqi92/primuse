import Foundation

/// 一段曲风文字说明了什么:哪些风格、哪个地区。
public struct MusicGenreMeaning: Equatable, Sendable {
    /// 按出现的先后,不重复。
    public var styles: [MusicVideoStyle]
    /// 提到的地区。提到两个说不准是哪个的(「日韩」)不算数,见 `region`。
    public var regions: Set<MusicVideoRegion>

    public init(styles: [MusicVideoStyle] = [], regions: Set<MusicVideoRegion> = []) {
        self.styles = styles
        self.regions = regions
    }

    public static let none = MusicGenreMeaning()

    public var isEmpty: Bool { styles.isEmpty && regions.isEmpty }

    public var region: MusicVideoRegion? {
        // 「粤语」也是华语:同时提到两个时只说得准是华语。
        regions == [.chinese, .cantonese] ? .chinese : (regions.count == 1 ? regions.first : nil)
    }

    /// 「华语流行」「K-Pop」这类:说清了地区,风格只是个笼统的流行。现场版、综艺版几乎都被标成它,
    /// 别处有更具体的曲风时让位。
    public var isRegionalPop: Bool { styles == [.pop] && !regions.isEmpty }

    /// 说得具体的曲风。
    public var specificStyles: [MusicVideoStyle] { isRegionalPop ? [] : styles }

    mutating func add(_ term: MusicGenreVocabulary.Term) {
        for style in term.styles where !styles.contains(style) { styles.append(style) }
        regions.formUnion(term.regions)
    }
}

/// 曲风的同义词表:「Hip-Hop」「嘻哈/饶舌」「說唱」「힙합」都是说唱,「Mandopop」「華語流行樂」都是华语流行。
///
/// 一段文字拆成词:有空格的文字(拉丁、西里尔)按单词,汉字、假名、谚文按一整串;从头往后,每处取表里
/// 最长的一条,取过的不再参与(「节奏蓝调」是 R&B,不会再认成蓝调)。词表在 `MusicGenreVocabulary+Terms.swift`。
public enum MusicGenreVocabulary {
    struct Term: Sendable {
        var styles: [MusicVideoStyle] = []
        var regions: Set<MusicVideoRegion> = []
        /// 「另类」「独立」「纯音乐」「世界」这类:旁边有别的曲风时只是修饰(「另类说唱」是说唱),单独出现才算数。
        var isModifier = false
        /// 「不插电」「钢琴」「伴奏」说的是编曲:写在文件名里时不拿来定曲风。
        var isArrangement = false
        /// 「音乐」「MV」「合集」:没有意思,只是不妨碍整段都认得出。
        var isFiller = false
        /// 「MV」「官方」「1080P」:没有意思,也不会是歌名。
        var isNoise = false
    }

    /// 流派标签里的一个值。认不出的部分跳过,「Music」「其他」这类假的曲风认不出任何东西。
    public static func meaning(ofTag value: String?) -> MusicGenreMeaning {
        guard let value, !value.isEmpty else { return .none }
        // 下载工具会把视频网站的一长串标签写进流派字段(「周杰伦, 翻唱, 钢琴, 摇滚…」)。
        // 那是关键词,不是流派:只收本身就是曲风名的那几个。
        let pieces = value.split(whereSeparator: { ",，、;；|｜/／".contains($0) })
        guard pieces.count <= maximumTagPieces else {
            var result = MusicGenreMeaning.none
            for piece in pieces {
                guard let meaning = meaning(ofLabel: String(piece)) else { continue }
                for style in meaning.styles where !result.styles.contains(style) { result.styles.append(style) }
                result.regions.formUnion(meaning.regions)
            }
            return limited(result)
        }
        return limited(scan(value).meaning)
    }

    /// 文件夹名、文件名里的附注:整段都由曲风、地区和「MV」「合集」「2023」这类字样组成才算
    /// (「中国摇滚现场」算,「爵士春秋」「Pop Will Eat Itself」不算),否则为 nil。
    public static func meaning(ofLabel text: String, ignoringArrangements: Bool = false) -> MusicGenreMeaning? {
        label(text, ignoringArrangements: ignoringArrangements).meaning
    }

    /// 一小段文字整个看是什么:曲风地区、没有意思的字样,还是别的(歌名、艺人)。
    enum Label: Equatable {
        case genre(MusicGenreMeaning)
        /// 「MV」「官方」「1080P」:没有意思,也不会是歌名。
        case noise
        /// 「Live」「New Song」「合集」:没有意思,但歌名里也会有。
        case filler
        case other

        var meaning: MusicGenreMeaning? {
            if case .genre(let meaning) = self { return meaning }
            return nil
        }
        var isFiller: Bool { self == .filler || self == .noise }
    }

    static func label(_ text: String, ignoringArrangements: Bool = false) -> Label {
        let scan = scan(text, ignoringArrangements: ignoringArrangements)
        if scan.hasLeftover { return .other }
        if !scan.meaning.isEmpty { return .genre(limited(scan.meaning)) }
        return scan.hasNoise || !text.contains(where: \.isLetter) ? .noise : .filler
    }

    private static let maximumTagPieces = 5
    /// 一支 MV 最多归进几档。写了一长串的取前面几个。
    private static let maximumStyles = 3

    private static func limited(_ meaning: MusicGenreMeaning) -> MusicGenreMeaning {
        MusicGenreMeaning(styles: Array(meaning.styles.prefix(maximumStyles)), regions: meaning.regions)
    }

    // MARK: - 扫描

    enum Piece: Equatable {
        case word(String)
        case run(String)
    }

    struct Scan {
        var meaning = MusicGenreMeaning.none
        /// 有表里没有的字。
        var hasLeftover = false
        var hasNoise = false
    }

    static func scan(_ text: String, ignoringArrangements: Bool = false) -> Scan {
        var result = Scan()
        var modifiers = MusicGenreMeaning.none
        func take(_ term: Term) {
            if term.isNoise { result.hasNoise = true }
            if term.isFiller || (ignoringArrangements && term.isArrangement) { return }
            if term.isModifier {
                modifiers.add(term)
                // 地区不受修饰影响:「印度流行」是流行,也是印度的。
                result.meaning.regions.formUnion(term.regions)
            } else {
                result.meaning.add(term)
            }
        }

        let pieces = pieces(of: normalized(text))
        let table = Table.shared
        var index = 0
        while index < pieces.count {
            switch pieces[index] {
            case .word(let word):
                var words = [word]
                while words.count < table.longestPhrase, index + words.count < pieces.count,
                      case .word(let next) = pieces[index + words.count] { words.append(next) }
                var matched = false
                while !words.isEmpty {
                    if let term = table.words[words.joined(separator: " ")] {
                        take(term)
                        index += words.count
                        matched = true
                        break
                    }
                    words.removeLast()
                }
                if matched { continue }
                if let term = compoundTerm(word) { take(term) } else if !word.allSatisfy(\.isNumber) { result.hasLeftover = true }
                index += 1
            case .run(let run):
                scanRun(run, table: table, take: take, leftover: { result.hasLeftover = true })
                index += 1
            }
        }
        if result.meaning.styles.isEmpty { result.meaning.styles = modifiers.styles }
        return result
    }

    private static func scanRun(_ run: String, table: Table, take: (Term) -> Void, leftover: () -> Void) {
        let characters = Array(run)
        var index = 0
        while index < characters.count {
            var length = min(table.longestRun, characters.count - index)
            while length > 0 {
                if let term = table.runs[String(characters[index..<(index + length)])] {
                    take(term)
                    break
                }
                length -= 1
            }
            if length == 0 { leftover() }
            index += max(1, length)
        }
    }

    /// 词表里没有的合成词:「electropunk」「artpop」「krautrock」「brostep」。
    private static func compoundTerm(_ word: String) -> Term? {
        guard word.count >= 6 else { return nil }
        let styles: [MusicVideoStyle]
        if word.hasSuffix("pop") { styles = [.pop] }
        else if word.hasSuffix("rock") || word.hasSuffix("metal") || word.hasSuffix("punk") { styles = [.rock] }
        else if word.hasSuffix("step") || word.hasSuffix("house") || word.hasSuffix("trance") || word.hasSuffix("techno")
                    || word.hasPrefix("electro") { styles = [.electronic] }
        else if word.hasSuffix("jazz") { styles = [.jazzBlues] }
        else if word.hasSuffix("folk") { styles = [.folk] }
        else { return nil }
        return Term(styles: styles)
    }

    // MARK: - 规整

    /// 大小写、变音符、全半角、繁简都不论。词表里的词也过这一遍,两边口径一致。
    static func normalized(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
        var value = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: foldingLocale
        ).lowercased()
        if value.unicodeScalars.contains(where: MusicVideoScript.isHan),
           let simplified = value.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) {
            value = simplified
        }
        return value
    }

    private static let foldingLocale = Locale(identifier: "en_US_POSIX")
    private static let apostrophes: Set<Unicode.Scalar> = ["'", "’", "‘", "`", "´", "ʼ"]
    /// 连接词不参与拼词:「drum and bass」「rock 'n' roll」「rhythm & blues」。
    private static let connectives: Set<String> = ["and", "n", "the", "of", "y", "e", "und", "et"]

    static func pieces(of text: String) -> [Piece] {
        var pieces: [Piece] = []
        var current = String.UnicodeScalarView()
        var currentIsRun = false
        func flush() {
            guard !current.isEmpty else { return }
            let value = String(current)
            current = String.UnicodeScalarView()
            if currentIsRun { pieces.append(.run(value)) } else if !connectives.contains(value) { pieces.append(.word(value)) }
        }
        let scalars = Array(text.unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            if apostrophes.contains(scalar) { continue }
            let isRun = !scalar.isASCII && MusicVideoScript.isWrittenWithoutSpaces(scalar)
            let isWord = scalar.isASCII
                ? (0x61...0x7A).contains(scalar.value) || (0x30...0x39).contains(scalar.value)
                : scalar.properties.isAlphabetic || scalar.properties.numericType != nil
            guard isRun || isWord else {
                // 「ビッグ・バンド」「빅 밴드」是一个词,中间的间隔号、空格不断开。
                if currentIsRun, let last = current.last, index + 1 < scalars.count,
                   scalar == " " || scalar == "・" || scalar == "·",
                   MusicVideoScript.isPhonetic(last), MusicVideoScript.isPhonetic(scalars[index + 1]) { continue }
                flush()
                continue
            }
            if isRun != currentIsRun { flush() }
            currentIsRun = isRun
            current.append(scalar)
        }
        flush()
        return pieces
    }

    // MARK: - 词表

    struct Table: Sendable {
        var words: [String: Term] = [:]
        var runs: [String: Term] = [:]
        var longestPhrase = 1
        var longestRun = 1

        static let shared = Table()

        private init() {
            for (style, list) in MusicGenreVocabulary.styleTerms {
                for text in Self.texts(list) { update(text) { $0.styles.append(style) } }
            }
            for (region, list) in MusicGenreVocabulary.regionTerms {
                for text in Self.texts(list) { update(text) { $0.regions.insert(region) } }
            }
            for text in Self.texts(MusicGenreVocabulary.modifierTerms) { update(text) { $0.isModifier = true } }
            for text in Self.texts(MusicGenreVocabulary.arrangementTerms) { update(text) { $0.isArrangement = true } }
            for text in Self.texts(MusicGenreVocabulary.noiseTerms) {
                update(text) {
                    $0.isFiller = $0.styles.isEmpty && $0.regions.isEmpty
                    $0.isNoise = true
                }
            }
            for text in Self.texts(MusicGenreVocabulary.fillerTerms) { update(text) { $0.isFiller = $0.styles.isEmpty && $0.regions.isEmpty } }
        }

        private static func texts(_ list: String) -> [Substring] {
            list.split(whereSeparator: { $0 == "|" || $0.isNewline })
        }

        private mutating func update(_ text: Substring, _ change: (inout Term) -> Void) {
            let pieces = MusicGenreVocabulary.pieces(of: MusicGenreVocabulary.normalized(text.trimmingCharacters(in: .whitespaces)))
            if pieces.count == 1, case .run(let run) = pieces[0] {
                change(&runs[run, default: Term()])
                longestRun = max(longestRun, run.count)
                return
            }
            let words = pieces.compactMap { piece -> String? in
                if case .word(let word) = piece { return word }
                return nil
            }
            // 一条要么全是单词,要么是连着的一串字;混着写的拆成两条。
            assert(!words.isEmpty && words.count == pieces.count, "genre term mixes spaced and unspaced scripts: \(text)")
            change(&self.words[words.joined(separator: " "), default: Term()])
            longestPhrase = max(longestPhrase, words.count)
        }
    }
}

/// 文字属于哪种书写系统。
enum MusicVideoScript {
    static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: true
        default: false
        }
    }

    static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3041...0x309F, 0x30A1...0x30FA, 0x30FC...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D: true
        default: false
        }
    }

    static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xAC00...0xD7A3, 0x1100...0x11FF, 0x3131...0x318E: true
        default: false
        }
    }

    static func isPhonetic(_ scalar: Unicode.Scalar) -> Bool {
        isKana(scalar) || isHangul(scalar)
    }

    static func isWrittenWithoutSpaces(_ scalar: Unicode.Scalar) -> Bool {
        isHan(scalar) || isPhonetic(scalar)
    }
}
