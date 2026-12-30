import Foundation
import NaturalLanguage

/// 走字的接力：一段一段从可视区右沿外匀速滚到左沿外。
///
/// 每段（一段评论文字或一张评论卡）是独立的视图，各自一次线性动画走完；前一段的尾巴离开右沿、
/// 再空一个间距时放下一段，滚出去的就拿掉。同一时刻只有两三段在动，每段的宽度有上限——
/// 不把整批内容拼成几万点宽的一条：一层文字的位图太宽会超过 GPU 的纹理上限，也白占内存。
public struct TickerRelay: Equatable, Sendable {
    /// 晚放的那一段最多往里补几秒的路：再多就宁可间距大一点，不让它在可视区中间凭空冒出来。
    public static let maximumCatchUpSeconds: TimeInterval = 0.5

    public var viewportWidth: Double
    /// 每秒走多少点。
    public var speed: Double

    public init(viewportWidth: Double, speed: Double) {
        self.viewportWidth = viewportWidth.isFinite ? max(0, viewportWidth) : 0
        self.speed = speed.isFinite ? max(1, speed) : 1
    }

    /// 一段从右沿外进场、走到完全出了左沿要多久。
    public func travelDuration(itemWidth: Double) -> TimeInterval {
        remainingDuration(itemWidth: itemWidth, from: viewportWidth)
    }

    /// 这段左沿在 `position`（相对可视区左沿）时，走到完全出了左沿还要多久。
    public func remainingDuration(itemWidth: Double, from position: Double) -> TimeInterval {
        max(0, (position.isFinite ? position : viewportWidth) + Self.width(itemWidth)) / speed
    }

    /// 这一段放出去以后过多久放下一段：它的尾巴离开右沿，再空 `spacing`。
    public func launchInterval(itemWidth: Double, spacing: Double) -> TimeInterval {
        (Self.width(itemWidth) + Self.width(spacing)) / speed
    }

    /// 走 `distance` 点要多久（评论页下排比上排晚进场的那一截）。
    public func duration(forDistance distance: Double) -> TimeInterval {
        Self.width(distance) / speed
    }

    /// 从 `start` 放出去 `elapsed` 秒后这段左沿在哪；走完停在「刚好全出左沿」。
    public func position(itemWidth: Double, from start: Double, elapsed: TimeInterval) -> Double {
        let seconds = elapsed.isFinite ? max(0, elapsed) : 0
        return max(start - speed * seconds, -Self.width(itemWidth))
    }

    /// 本该早 `lateness` 秒放出的一段从哪起步：往里补上落下的路，和前一段的间距不变。
    public func launchPosition(lateness: TimeInterval) -> Double {
        let late = lateness.isFinite ? min(max(0, lateness), Self.maximumCatchUpSeconds) : 0
        return viewportWidth - speed * late
    }

    private static func width(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }
}

/// 横幅里的一条评论：作者、点赞、整理过的正文，以及接力用的几段。
public struct SongCommentTickerEntry: Equatable, Sendable, Identifiable {
    public let id: String
    public let author: String
    public let likedCount: Int?
    public let text: String
    /// 正文切成的几段（至少一段）。第一段前面由视图画作者和点赞，同一条的几段紧挨着放。
    public let segments: [String]

    public init(id: String, author: String, likedCount: Int?, text: String, segments: [String]) {
        self.id = id
        self.author = author
        self.likedCount = likedCount
        self.text = text
        self.segments = segments
    }
}

/// 评论页用列表还是横向滚动。
public enum SongCommentsLayout: String, CaseIterable, Sendable {
    case list
    case scroll

    /// 只存本机。
    public static let tvStorageKey = "primuse.tv.comments.layout.v1"
    public static let defaultValue = SongCommentsLayout.list
}

/// 播放页评论横幅与评论页滚动模式的取舍：放哪些评论、走多快、长评论怎么切段。
public enum SongCommentTickerPolicy {
    /// 播放页评论横幅开关：只存本机，默认关。
    public static let bannerEnabledKey = "primuse.tv.player.commentTicker.v1"
    public static let bannerEnabledByDefault = false
    /// 横幅每秒走多少点。
    public static let bannerSpeed: Double = 80
    /// 横幅里条与条之间空多宽（同一条评论切出来的几段之间是 0）。
    public static let bannerSpacing: Double = 96
    /// 评论页滚动模式：卡片每秒走多少点、卡与卡之间空多宽、下排比上排晚多远进场（错开半张卡）。
    public static let cardSpeed: Double = 40
    public static let cardSpacing: Double = 28
    public static let cardLaneStagger: Double = 280
    /// 横幅一轮最多放几条（热门第一页即可）。
    public static let maximumBannerEntries = 12
    /// 正文超过这么多字（字形簇）的评论不进横幅，去评论页看。
    public static let maximumBannerCharacters = 300
    /// 接力的一段最多多少字：一段一个视图，宽度有上限。
    public static let segmentCharacters = 100

    /// 横幅放哪些：热评优先，没有可用热评时用第一页的普通评论；正文折叠换行与连续空白，
    /// 空的、超过上限的、重复的不要；最多 `maximumBannerEntries` 条。调用方先按屏蔽名单过滤。
    public static func bannerEntries(hot: [SongCommentItem], regular: [SongCommentItem]) -> [SongCommentTickerEntry] {
        let preferred = bannerEntries(from: hot)
        return preferred.isEmpty ? bannerEntries(from: regular) : preferred
    }

    private static func bannerEntries(from items: [SongCommentItem]) -> [SongCommentTickerEntry] {
        var entries: [SongCommentTickerEntry] = []
        var seen = Set<String>()
        for item in items {
            guard entries.count < maximumBannerEntries else { break }
            guard !seen.contains(item.id), let text = bannerText(item.content) else { continue }
            seen.insert(item.id)
            entries.append(SongCommentTickerEntry(
                id: item.id,
                author: collapsedWhitespace(item.authorName),
                likedCount: item.likedCount.flatMap { $0 > 0 ? $0 : nil },
                text: text,
                segments: segments(of: text)
            ))
        }
        return entries
    }

    /// 一行显示的正文：换行和连续空白折成一个空格；空的、超过上限的返回 nil。
    public static func bannerText(_ content: String) -> String? {
        let text = collapsedWhitespace(content)
        guard !text.isEmpty, text.count <= maximumBannerCharacters else { return nil }
        return text
    }

    /// 长正文切成接力的几段，每段不超过 `maximum` 个字（字形簇），拼起来和原文一字不差。
    ///
    /// 切点先找句末标点之后，其次逗号一类的标点之后，再次空白之后，最后是两个词之间（按系统分词，
    /// 中日文也不切进一个词里）；同一级里取最靠后的，并尽量让一段至少有半段长。一对引号或括号
    /// 一段装得下就不从中间切。表情、带组合符号的字是一个字形簇，不会被拆开。没有任何可切的地方时
    /// （一长串不带空格的字母）才在上限处硬切。
    public static func segments(of text: String, maximum: Int = segmentCharacters) -> [String] {
        let characters = Array(text)
        guard !characters.isEmpty else { return [] }
        let limit = max(1, maximum)
        guard characters.count > limit else { return [text] }
        let candidates = breakCandidates(in: text, characters: characters)
        var pieces: [String] = []
        var start = 0
        while characters.count - start > limit {
            let cut = bestBreak(after: start, limit: limit, candidates: candidates)
            pieces.append(String(characters[start..<cut]))
            start = cut
        }
        pieces.append(String(characters[start...]))
        return pieces
    }

    /// 开着「减弱动态效果」时横幅一次放一条，每条停多久：字越多停越久，4 到 10 秒。
    public static func reducedMotionHoldSeconds(characterCount: Int) -> TimeInterval {
        min(max(3 + 0.12 * Double(max(0, characterCount)), 4), 10)
    }

    /// 评论页滚动模式分上下两排：按顺序交替分，返回两排各自的下标。
    public static func lanes(count: Int) -> (top: [Int], bottom: [Int]) {
        guard count > 0 else { return ([], []) }
        let indices = Array(0..<count)
        return (indices.filter { $0.isMultiple(of: 2) }, indices.filter { !$0.isMultiple(of: 2) })
    }

    static func collapsedWhitespace(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - 切段

    private struct Break {
        /// 3 句末标点之后，2 逗号一类之后，1 空白之后，0 两个词之间。
        let priority: Int
        let isInsideQuotes: Bool
    }

    private static let sentenceEnds: Set<Character> = ["。", "！", "？", "!", "?", "…", "；", ";", "．", "."]
    private static let clauseMarks: Set<Character> = ["，", "、", ",", "：", ":", "～", "~", "·"]
    private static let openers: Set<Character> = ["“", "‘", "「", "『", "（", "(", "《", "〈", "【", "〔", "[", "{"]
    private static let closers: Set<Character> = ["”", "’", "」", "』", "）", ")", "》", "〉", "】", "〕", "]", "}"]

    /// 每个位置（切在第 i 个字之前）能不能切、切在这里有多好。
    private static func breakCandidates(in text: String, characters: [Character]) -> [Break?] {
        let count = characters.count
        var insideWord = [Bool](repeating: false, count: count + 1)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = min(count, text.distance(from: text.startIndex, to: range.upperBound))
            if upper - lower > 1 {
                for index in (lower + 1)..<upper { insideWord[index] = true }
            }
            return true
        }
        var result = [Break?](repeating: nil, count: count + 1)
        var depth = 0
        var straightQuoteOpen = false
        for index in 1..<count {
            let previous = characters[index - 1]
            var justOpened = openers.contains(previous)
            if justOpened {
                depth += 1
            } else if closers.contains(previous) {
                depth = max(0, depth - 1)
            } else if previous == "\"" {
                straightQuoteOpen.toggle()
                justOpened = straightQuoteOpen
            }
            let next = characters[index]
            // 不切进一个词里，不让一段以开引号结尾，也不让下一段以标点或闭引号开头。
            guard !insideWord[index], !justOpened, !closers.contains(next),
                  !sentenceEnds.contains(next), !clauseMarks.contains(next) else { continue }
            let priority: Int
            if sentenceEnds.contains(previous)
                || (closers.contains(previous) && index >= 2 && sentenceEnds.contains(characters[index - 2])) {
                priority = 3
            } else if clauseMarks.contains(previous) {
                priority = 2
            } else if previous.isWhitespace {
                priority = 1
            } else {
                priority = 0
            }
            result[index] = Break(priority: priority, isInsideQuotes: depth > 0 || straightQuoteOpen)
        }
        return result
    }

    /// 从 `start` 起这一段切在哪：引号外、至少半段长的地方优先；同一级取最靠后的。
    private static func bestBreak(after start: Int, limit: Int, candidates: [Break?]) -> Int {
        let upper = start + limit
        let longEnough = start + max(1, limit / 2)
        func pick(_ range: ClosedRange<Int>, insideQuotes: Bool) -> Int? {
            var best: (index: Int, priority: Int)?
            for index in range {
                guard let candidate = candidates[index], candidate.isInsideQuotes == insideQuotes else { continue }
                if let current = best, candidate.priority < current.priority { continue }
                best = (index, candidate.priority)
            }
            return best?.index
        }
        return pick(longEnough...upper, insideQuotes: false)
            ?? pick((start + 1)...upper, insideQuotes: false)
            ?? pick(longEnough...upper, insideQuotes: true)
            ?? pick((start + 1)...upper, insideQuotes: true)
            ?? upper
    }
}
