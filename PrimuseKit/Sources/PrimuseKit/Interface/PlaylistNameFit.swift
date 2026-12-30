import Foundation

/// 歌单名印在封套、碟片上怎么排：分成几行、在哪儿断、字多大。
///
/// 字尽量大；只在调用方给的断点上断行（拉丁字母的单词不拆开），几行的长短尽量接近，中文不会剩一个字单独成行。
/// 每一段多宽由调用方量好传进来，这里不碰字体。
public struct PlaylistNameFit: Equatable, Sendable {
    /// 从上到下的几行。名字太长、最小的字也放不下时，剩下的全在最后一行，由界面截断。
    public let lines: [String]
    public let fontSize: Double

    /// 两个断点之间、不能再拆的一段字。
    public struct Segment: Equatable, Sendable {
        public let text: String
        /// 跟在后面的空白，断在这里时不写。
        public let trailingSpace: String
        /// 字号为 1 时的宽度。
        public let width: Double
        public let trailingSpaceWidth: Double

        public init(text: String, trailingSpace: String = "", width: Double, trailingSpaceWidth: Double = 0) {
            self.text = text
            self.trailingSpace = trailingSpace
            self.width = width
            self.trailingSpaceWidth = trailingSpaceWidth
        }
    }

    /// 能放字的地方。
    public struct Box: Hashable, Sendable {
        public let width: Double
        public let height: Double
        public let maximumLines: Int
        public let maximumFontSize: Double
        public let minimumFontSize: Double

        public init(width: Double, height: Double, maximumLines: Int, maximumFontSize: Double, minimumFontSize: Double) {
            self.width = width
            self.height = height
            self.maximumLines = maximumLines
            self.maximumFontSize = maximumFontSize
            self.minimumFontSize = minimumFontSize
        }
    }

    /// 一行占字号的几倍高。
    public static let lineHeight = 1.16
    /// 多分一行，字至少要大到原来的这么多倍才值得：四个字能排成一行时不拆成两行。
    static let gainForAnotherLine = 1.16
}

extension PlaylistNameFit {
    public static func fitting(_ segments: [Segment], in box: Box) -> PlaylistNameFit {
        guard !segments.isEmpty, box.width > 0, box.height > 0 else {
            return PlaylistNameFit(lines: [], fontSize: box.maximumFontSize)
        }
        // 前几段连同后面的空白一共多宽，用来直接算任意几段连在一起的宽度。
        var offsets: [Double] = [0]
        for segment in segments {
            offsets.append(offsets[offsets.count - 1] + segment.width + segment.trailingSpaceWidth)
        }
        func width(_ range: Range<Int>) -> Double {
            offsets[range.upperBound] - offsets[range.lowerBound] - segments[range.upperBound - 1].trailingSpaceWidth
        }
        func text(_ range: Range<Int>) -> String {
            range.map { index in
                index == range.upperBound - 1 ? segments[index].text : segments[index].text + segments[index].trailingSpace
            }.joined()
        }

        let maximumLines = max(1, box.maximumLines)
        let smallestLine = box.width / box.minimumFontSize
        // 最小的字排满每一行也不够：不用试怎么断更匀，直接按最小的字往下填。
        if width(0..<segments.count) <= smallestLine * Double(maximumLines) {
            var chosen: (lines: [Range<Int>], fontSize: Double)?
            for count in 1...min(maximumLines, segments.count) {
                let lines = evenLines(segments.count, into: count, width: width)
                let widest = max(lines.map(width).max() ?? 0, 0.01)
                let size = min(box.maximumFontSize, box.width / widest, box.height / (Double(count) * lineHeight))
                if let chosen, size < chosen.fontSize * gainForAnotherLine { continue }
                chosen = (lines, size)
            }
            if let chosen, chosen.fontSize >= box.minimumFontSize {
                return PlaylistNameFit(lines: chosen.lines.map(text), fontSize: chosen.fontSize)
            }
        }

        var lines: [Range<Int>] = []
        var start = 0
        while start < segments.count {
            var end = start + 1
            if lines.count == maximumLines - 1 {
                end = segments.count
            } else {
                while end < segments.count, width(start..<(end + 1)) <= smallestLine { end += 1 }
            }
            lines.append(start..<end)
            start = end
        }
        return PlaylistNameFit(lines: lines.map(text), fontSize: box.minimumFontSize)
    }

    /// 把 `total` 段分成 `count` 行：最长的一行尽量短；一样短时几行越匀越好；还一样就让前面的行长一些。
    private static func evenLines(_ total: Int, into count: Int, width: (Range<Int>) -> Double) -> [Range<Int>] {
        guard count > 1 else { return [0..<total] }
        var lines = Array(repeating: 0..<0, count: count)
        var best = Array(repeating: 0..<0, count: count)
        var bestWidth = Double.infinity
        var bestUnevenness = Double.infinity

        // 依次枚举每行的结束位置，只保留当前这一种排法和最好的排法。
        func visit(line: Int, start: Int, widest: Double, unevenness: Double) {
            let remaining = count - line - 1
            let firstEnd = remaining == 0 ? total : start + 1
            for end in firstEnd...(total - remaining) {
                let range = start..<end
                let measured = width(range)
                let nextWidth = max(widest, measured)
                if nextWidth > bestWidth + 0.001 { continue }
                let nextUnevenness = unevenness + measured * measured
                lines[line] = range
                if remaining > 0 {
                    visit(line: line + 1, start: end, widest: nextWidth, unevenness: nextUnevenness)
                } else {
                    if nextWidth > bestWidth - 0.001, nextUnevenness > bestUnevenness + 0.001 { continue }
                    bestWidth = nextWidth
                    bestUnevenness = nextUnevenness
                    for index in lines.indices { best[index] = lines[index] }
                }
            }
        }
        visit(line: 0, start: 0, widest: -.infinity, unevenness: 0)
        return best
    }
}
