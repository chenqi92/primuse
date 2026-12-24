import Foundation
import NaturalLanguage

extension PlaylistNameFit {
    /// 名字再长也只看前面这么多个字：封套上最多写得下三行。
    private static let maximumLength = 120

    /// 把名字拆成可以在后面断行的一段段。`measure` 给出字号为 1 时的宽度，`widest` 是用最小的字时一行能放多宽。
    ///
    /// 能断的地方由系统给（标点不落在行首，拉丁字母按单词），再去掉落在词中间的：「深夜电台节目」断成
    /// 「深夜电台 / 节目」，不断成「深夜电 / 台节目」。一个词自己就放不进一行时退回系统给的断点，还放不下才逐字拆。
    public static func segments(of name: String, widest: Double, measure: (String) -> Double) -> [Segment] {
        let words = name.prefix(maximumLength).split(whereSeparator: \.isWhitespace)
        let text = words.joined(separator: " ")
        let string = text as NSString
        guard string.length > 0 else { return [] }

        let spaceWidth = max(0, measure("a a") - measure("aa"))
        func segment(_ range: Range<Int>) -> Segment {
            let whole = string.substring(with: NSRange(location: range.lowerBound, length: range.count))
            guard whole.hasSuffix(" ") else { return Segment(text: whole, width: measure(whole)) }
            let word = String(whole.dropLast())
            return Segment(text: word, trailingSpace: " ", width: measure(word), trailingSpaceWidth: spaceWidth)
        }

        let breaks = lineBreaks(in: text)
        let insideWords = offsetsInsideWords(of: text)
        var result: [Segment] = []
        for word in pieces(of: 0..<string.length, cutAt: breaks.filter { !insideWords.contains($0) }) {
            let whole = segment(word)
            guard whole.width > widest else {
                result.append(whole)
                continue
            }
            for part in pieces(of: word, cutAt: breaks) {
                let smaller = segment(part)
                if smaller.width <= widest {
                    result.append(smaller)
                } else {
                    result += pieces(of: part, cutAt: characterStarts(in: string, range: part)).map(segment)
                }
            }
        }
        return result
    }

    private static func pieces(of range: Range<Int>, cutAt breaks: [Int]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = range.lowerBound
        for offset in breaks where offset > start && offset < range.upperBound {
            result.append(start..<offset)
            start = offset
        }
        result.append(start..<range.upperBound)
        return result
    }

    /// 系统认可的断行位置（UTF-16 偏移），从前往后。
    private static func lineBreaks(in text: String) -> [Int] {
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            text as CFString,
            CFRange(location: 0, length: text.utf16.count),
            kCFStringTokenizerUnitLineBreak,
            nil
        ) else { return [] }
        var result: [Int] = []
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if range.location != kCFNotFound, range.location > 0 { result.append(range.location) }
        }
        return result
    }

    /// 落在一个词中间的位置（UTF-16 偏移）。
    private static func offsetsInsideWords(of text: String) -> Set<Int> {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var result = Set<Int>()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let lower = range.lowerBound.utf16Offset(in: text)
            let upper = range.upperBound.utf16Offset(in: text)
            if upper - lower > 1 { result.formUnion((lower + 1)..<upper) }
            return true
        }
        return result
    }

    private static func characterStarts(in string: NSString, range: Range<Int>) -> [Int] {
        var result: [Int] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            result.append(offset)
            offset = NSMaxRange(string.rangeOfComposedCharacterSequence(at: offset))
        }
        return result
    }
}
