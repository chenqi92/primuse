import Foundation

/// 逐字歌词里，紧跟原文、写在同一时间戳上的读音行（粤语歌的粤拼、日文歌的罗马字、
/// 韩文歌的罗马字）。
///
/// 有的工具导出逐字歌词时，原文下一行写这一句的读音，读音行也带逐字时间，每个字的起点
/// 和原文那个字相同（日文一个汉字读两三个音节时，原文每个字的起点仍落在读音的某个音节上）。
/// 双声部、对唱的两行各唱各的，逐字起点对不上，所以「拉丁字母写的、原文不是拉丁字母、
/// 音节不比原文少、原文每个字的起点都在读音里、原文夹的英文词读音里也有」的那一行可以
/// 放心认作读音：并进原文，保留它自己的逐字时间，播放时两行一起逐字高亮。其余带逐字时间的
/// 同时间戳行照旧不配对。
public enum LyricWordTimedReadingPolicy {
    /// 起点相差在这个范围内算同一时刻。同一个工具写的两行通常完全相同。
    static let startTolerance: TimeInterval = 0.03
    /// 原文至少这么多字的起点要在读音里找得到。
    static let minimumCoverage = 0.8
    /// 同一时间戳的判定，和双语配对用的一样。
    static let clusterTolerance: TimeInterval = 0.002

    /// `companion` 是不是 `source` 这一句带逐字时间的读音。
    public static func isReading(_ companion: LyricLine, of source: LyricLine) -> Bool {
        guard companion.isSynchronized,
              companion.voice == .primary,
              companion.background?.isEmpty != false else { return false }
        return isReading(syllables: companion.syllables, text: companion.text, of: source)
    }

    static func isReading(syllables: [LyricSyllable]?, text: String, of source: LyricLine) -> Bool {
        guard let syllables,
              let sourceSyllables = source.syllables,
              isLatinOnly(text),
              containsNonLatinLetter(source.text),
              latinWords(in: source.text).isSubset(of: latinWords(in: text)) else { return false }
        // 秒数相减可能把刚好 30 毫秒的间隔算得稍大。
        let tolerance = startTolerance + 1e-9
        // 读音按音节标，一个字至少一个音节；比原文少的是另一个声部。
        guard let sourceStarts = sungStarts(sourceSyllables),
              let readingStarts = sungStarts(syllables),
              sourceStarts.count >= 2,
              readingStarts.count >= sourceStarts.count,
              let sourceFirst = sourceStarts.first,
              let readingFirst = readingStarts.first,
              abs(sourceFirst - readingFirst) <= tolerance else { return false }
        var matched = 1
        var cursor = 1
        for start in sourceStarts.dropFirst() {
            while cursor < readingStarts.endIndex, readingStarts[cursor] - start < -tolerance {
                cursor += 1
            }
            guard cursor < readingStarts.endIndex else { break }
            if readingStarts[cursor] - start <= tolerance {
                matched += 1
                cursor += 1
            }
        }
        return Double(matched) >= Double(sourceStarts.count) * minimumCoverage
    }

    /// 转成 LRC 时留得下逐字时间的附属行：并进原文、逐字起点对得上的读音行。别的附属行
    /// 在 LRC 里只写文字（转换工具会提示逐字时间丢失）。
    static func keepsWordTimingInLRC(_ companion: LyricManualTranslation, of line: LyricLine) -> Bool {
        companion.source == .bilingualLRC
            && isReading(syllables: companion.syllables, text: companion.text, of: line)
    }

    /// 整份歌词转成 LRC 时附属行的逐字时间是不是都留得下。
    static func lrcKeepsCompanionWordTiming(_ lines: [LyricLine]) -> Bool {
        lines.allSatisfy { line in
            line.romanizationSyllables?.isEmpty != false
                && line.alternateRomanizations.allSatisfy { $0.syllables?.isEmpty != false }
                && line.allManualTranslations.allSatisfy {
                    $0.syllables?.isEmpty != false || keepsWordTimingInLRC($0, of: line)
                }
                && line.background?.isEmpty != false
        }
    }

    /// 配对后挂到原文上的附属行：逐字读音排在最前、带着自己的逐字时间，紧贴原文一起高亮；
    /// 其余照文件里的顺序，仍是整行文本。
    static func companions(_ rows: [LyricLine], of source: LyricLine) -> [LyricManualTranslation] {
        let readings = rows.filter { isReading($0, of: source) }
        let others = rows.filter { row in !readings.contains { $0.id == row.id } }
        return readings.map {
            LyricManualTranslation(id: $0.id, text: $0.text, source: .bilingualLRC, syllables: $0.syllables)
        } + others.map {
            LyricManualTranslation(id: $0.id, text: $0.text, source: .bilingualLRC)
        }
    }

    /// 已经并进原文、逐字起点对得上的读音行（`LyricManualTranslation.id`）。按时间对上就是
    /// 读音的证据，不必再看拼写像不像；粤拼这类拼写正则认不全的读音也算。
    public static func readingIDs(in lines: [LyricLine]) -> Set<String> {
        var ids: Set<String> = []
        for line in lines where line.syllables?.isEmpty == false {
            for translation in line.allManualTranslations
            where translation.source == .bilingualLRC
                && isReading(syllables: translation.syllables, text: translation.text, of: line) {
                ids.insert(translation.id)
            }
        }
        return ids
    }

    /// 旧缓存里还单独成行、没并进原文的逐字读音：有就要按新规则重新配对一遍。
    static func containsUnpairedReading(in lines: [LyricLine]) -> Bool {
        for (index, source) in lines.enumerated() where source.syllables?.isEmpty == false {
            var next = index + 1
            while next < lines.count, abs(lines[next].timestamp - source.timestamp) <= clusterTolerance {
                if isReading(lines[next], of: source) { return true }
                next += 1
            }
        }
        return false
    }

    /// 「这一句没有译文、没有读音」的占位写法：整行只有 `//`。音乐平台导出的译文里，
    /// 署名、前奏这类不用翻的行就写这个；当成译文显示出来就是一行斜杠。
    public static func isEmptyTranslationMarker(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == "//"
    }

    /// 生成工具给「这一句没有读音、没有译文」留的空位，不是歌词：只有逐字时间标记没有字的行
    /// （旧版本把标记原样当成了歌词文字），跟在上一行同一时间戳后面、只写着 `//` 的行，以及
    /// 旧版本从单独的译文里并进来的 `//` 译文。
    /// 第一行带着整份文档的信息，它被去掉时挪到新的第一行上。
    public static func removingPlaceholderRows(from lines: [LyricLine]) -> [LyricLine] {
        var kept: [LyricLine] = []
        kept.reserveCapacity(lines.count)
        var changed = false
        for var line in lines {
            guard !isPlaceholder(line, after: kept.last) else {
                changed = true
                continue
            }
            let translations = line.allManualTranslations
            if translations.contains(where: { isEmptyTranslationMarker($0.text) }) {
                let real = translations.filter { !isEmptyTranslationMarker($0.text) }
                line.manualTranslation = real.first
                line.alternateManualTranslations = Array(real.dropFirst())
                changed = true
            }
            kept.append(line)
        }
        guard changed else { return lines }
        if let original = lines.first, !kept.isEmpty, kept[0].id != original.id {
            kept[0].metadataLines = kept[0].metadataLines ?? original.metadataLines
            kept[0].documentSource = kept[0].documentSource ?? original.documentSource
            kept[0].documentIsLocalOverride = kept[0].documentIsLocalOverride || original.documentIsLocalOverride
        }
        return kept
    }

    private static func isPlaceholder(_ line: LyricLine, after previous: LyricLine?) -> Bool {
        guard line.syllables?.isEmpty != false, line.allManualTranslations.isEmpty else { return false }
        if LyricsContentParser.carriesOnlyWordMarkers(line.text) { return true }
        guard let previous,
              previous.isSynchronized,
              line.isSynchronized,
              abs(previous.timestamp - line.timestamp) <= clusterTolerance else { return false }
        return isEmptyTranslationMarker(line.text)
    }

    /// 起点按唱出来的音节算，只有空格的音节不算。
    private static func sungStarts(_ syllables: [LyricSyllable]) -> [TimeInterval]? {
        var starts: [TimeInterval] = []
        starts.reserveCapacity(syllables.count)
        for syllable in syllables where !syllable.text.allSatisfy(\.isWhitespace) {
            guard syllable.start.isFinite, syllable.start >= (starts.last ?? -.infinity) else { return nil }
            starts.append(syllable.start)
        }
        return starts
    }

    /// 原文里夹的英文词（两个字母以上），读音行里应该原样出现。
    private static func latinWords(in text: String) -> Set<String> {
        Set(text.lowercased().split { !($0.isASCII && $0.isLetter) }.filter { $0.count >= 2 }.map(String.init))
    }

    private static func isLatinOnly(_ text: String) -> Bool {
        var hasLetter = false
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            guard isLatin(scalar.value) else { return false }
            hasLetter = true
        }
        return hasLetter
    }

    private static func containsNonLatinLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic && !isLatin($0.value) }
    }

    private static func isLatin(_ value: UInt32) -> Bool {
        switch value {
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0x0250...0x02AF,
             0x1E00...0x1EFF, 0xFF21...0xFF3A, 0xFF41...0xFF5A:
            return true
        default:
            return false
        }
    }
}

extension LyricsContentParser {
    /// 只有逐字时间标记、没有一个字的行体（`<00:15.70> <00:17.45>`、`<00:10.78><00:12.93>`）。
    public static func carriesOnlyWordMarkers(_ body: String) -> Bool {
        guard body.contains("<") else { return false }
        let stripped = body.replacing(/<\d+:\d{2}(?:[.:]\d{1,3})?>|<\d+,\d+(?:,\d+)?>/, with: "")
        return stripped.count < body.count && stripped.allSatisfy(\.isWhitespace)
    }

    /// 读音行带着逐字时间时，写回成逐字行体；拼不回这一行文字就只写文字。
    static func wordTimedCompanionBody(_ syllables: [LyricSyllable]?, text: String) -> String? {
        guard let syllables, !syllables.isEmpty,
              syllables.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return wordTimedBody(syllables)
    }
}
