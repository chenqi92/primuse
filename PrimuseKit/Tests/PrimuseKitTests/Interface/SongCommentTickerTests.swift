import Foundation
import Testing
@testable import PrimuseKit

@Suite("Song comment ticker")
struct SongCommentTickerTests {
    private let banner = TickerRelay(viewportWidth: 820, speed: SongCommentTickerPolicy.bannerSpeed)

    private func close(_ value: Double, _ expected: Double) -> Bool {
        abs(value - expected) < 1e-9
    }

    // MARK: - 接力

    @Test("Each piece crosses the banner on its own and the next one follows one gap behind its tail")
    func relayTiming() {
        // 820 点宽的横幅、每秒 80 点：一段 1,000 点宽的评论从右沿外走到左沿外要 22.75 秒。
        #expect(close(banner.travelDuration(itemWidth: 1_000), 22.75))
        // 尾巴离开右沿再空 96 点放下一段：13.7 秒后。
        #expect(close(banner.launchInterval(itemWidth: 1_000, spacing: SongCommentTickerPolicy.bannerSpacing), 13.7))
        // 同一条评论切出来的下一段紧挨着：间距 0。
        #expect(close(banner.launchInterval(itemWidth: 1_000, spacing: 0), 12.5))
        // 评论页的卡片：每秒 40 点，下排晚 280 点进场 = 7 秒。
        let cards = TickerRelay(viewportWidth: 1_188, speed: SongCommentTickerPolicy.cardSpeed)
        #expect(close(cards.duration(forDistance: SongCommentTickerPolicy.cardLaneStagger), 7))
        #expect(close(cards.travelDuration(itemWidth: 640), 45.7))
    }

    @Test("Position follows the clock and stops once the piece has fully left")
    func relayPosition() {
        #expect(banner.position(itemWidth: 300, from: 820, elapsed: 0) == 820)
        #expect(banner.position(itemWidth: 300, from: 820, elapsed: 5) == 420)
        #expect(banner.position(itemWidth: 300, from: 820, elapsed: 60) == -300)
        // 停在半路以后接着走：剩下的路按同样的速度。
        #expect(close(banner.remainingDuration(itemWidth: 300, from: 420), 9))
        #expect(close(banner.remainingDuration(itemWidth: 300, from: 820), banner.travelDuration(itemWidth: 300)))
        #expect(banner.remainingDuration(itemWidth: 300, from: -400) == 0)
    }

    @Test("A late piece starts a little inside the edge so the gap stays the same, but never far inside")
    func relayCatchUp() {
        #expect(banner.launchPosition(lateness: 0) == 820)
        #expect(close(banner.launchPosition(lateness: 0.05), 816))
        #expect(close(banner.launchPosition(lateness: 30), 820 - 80 * TickerRelay.maximumCatchUpSeconds))
        #expect(banner.launchPosition(lateness: -1) == 820)
        #expect(banner.launchPosition(lateness: .nan) == 820)
    }

    @Test("Odd sizes and speeds do not trap or run backwards")
    func relayOddInputs() {
        let odd = TickerRelay(viewportWidth: .nan, speed: 0)
        #expect(odd.viewportWidth == 0 && odd.speed == 1)
        #expect(odd.travelDuration(itemWidth: -50) == 0)
        #expect(odd.launchInterval(itemWidth: .infinity, spacing: .nan) == 0)
        #expect(odd.position(itemWidth: 10, from: 0, elapsed: .nan) == 0)
    }

    // MARK: - 放哪些评论

    private func item(_ id: String, _ content: String, likes: Int? = nil, author: String = "Listener") -> SongCommentItem {
        SongCommentItem(id: id, authorName: author, content: content, likedCount: likes)
    }

    @Test("Hot comments come first; regular ones fill in only when there are no hot ones")
    func bannerPrefersHotComments() {
        let hot = [item("h1", "最爱这一段", likes: 1_200)]
        let regular = [item("r1", "路过")]
        #expect(SongCommentTickerPolicy.bannerEntries(hot: hot, regular: regular).map(\.id) == ["h1"])
        #expect(SongCommentTickerPolicy.bannerEntries(hot: [], regular: regular).map(\.id) == ["r1"])
        #expect(SongCommentTickerPolicy.bannerEntries(hot: [], regular: []).isEmpty)
    }

    @Test("Text is folded onto one line; empty, overlong and repeated comments are left out; at most twelve")
    func bannerCleansUp() {
        let long = String(repeating: "长", count: SongCommentTickerPolicy.maximumBannerCharacters + 1)
        let longest = String(repeating: "满", count: SongCommentTickerPolicy.maximumBannerCharacters)
        let entries = SongCommentTickerPolicy.bannerEntries(hot: [
            item("a", "  第一行\n\n第二行\t 结尾  ", likes: 0, author: " 小 明 \n"),
            item("b", " \n "),
            item("c", long),
            item("a", "重复"),
            item("d", longest, likes: 7),
        ], regular: [])
        #expect(entries.map(\.id) == ["a", "d"])
        #expect(entries[0].text == "第一行 第二行 结尾")
        #expect(entries[0].author == "小 明")
        #expect(entries[0].likedCount == nil)
        #expect(entries[1].likedCount == 7)
        #expect(entries[1].segments.joined() == longest)
        #expect(entries[1].segments.allSatisfy { $0.count <= SongCommentTickerPolicy.segmentCharacters })
        let many = (0..<30).map { item("m\($0)", "第 \($0) 条") }
        #expect(SongCommentTickerPolicy.bannerEntries(hot: many, regular: []).count == SongCommentTickerPolicy.maximumBannerEntries)
    }

    // MARK: - 长评论切段

    @Test("Short text stays whole; long text is split under the limit and joins back exactly")
    func segmentsRoundTrip() {
        #expect(SongCommentTickerPolicy.segments(of: "").isEmpty)
        #expect(SongCommentTickerPolicy.segments(of: "好听") == ["好听"])
        let text = String(repeating: "这首歌陪我走过了很多个夜晚，", count: 12)
        let pieces = SongCommentTickerPolicy.segments(of: text, maximum: 100)
        #expect(pieces.count >= 2)
        #expect(pieces.joined() == text)
        #expect(pieces.allSatisfy { !$0.isEmpty && $0.count <= 100 })
    }

    @Test("Cuts land right after the furthest sentence end within a piece")
    func segmentsPreferSentenceEnds() {
        let sentence = String(repeating: "很", count: 38) + "好。"
        let text = String(repeating: sentence, count: 4)
        let pieces = SongCommentTickerPolicy.segments(of: text, maximum: 100)
        #expect(pieces.map(\.count) == [80, 80])
        #expect(pieces.allSatisfy { $0.hasSuffix("。") })
    }

    @Test("English is cut at spaces, never inside a word")
    func segmentsKeepWordsWhole() {
        let text = String(repeating: "Lovely melody and the lyrics really hit hard ", count: 7)
        let pieces = SongCommentTickerPolicy.segments(of: text, maximum: 100)
        #expect(pieces.joined() == text)
        #expect(pieces.count >= 3)
        for (piece, next) in zip(pieces, pieces.dropFirst()) {
            #expect(piece.last == " " || next.first == " ")
        }
    }

    @Test("A quoted passage that fits in one piece is not split, and no piece starts with punctuation")
    func segmentsKeepQuotesTogether() {
        let quote = "「" + String(repeating: "引", count: 40) + "」"
        let text = String(repeating: "前", count: 45) + "，" + quote + "，" + String(repeating: "后", count: 60)
        let pieces = SongCommentTickerPolicy.segments(of: text, maximum: 100)
        #expect(pieces.joined() == text)
        #expect(pieces.contains { $0.contains("「") && $0.contains("」") })
        for piece in pieces.dropFirst() {
            #expect(!"，。」”".contains(piece.first!))
        }
    }

    @Test("Emoji sequences and combining marks are never split")
    func segmentsKeepGraphemesWhole() {
        let family = "👨‍👩‍👧‍👦"
        let accented = "e\u{301}"
        let text = String(repeating: family + accented, count: 80)
        let pieces = SongCommentTickerPolicy.segments(of: text, maximum: 100)
        #expect(pieces.joined() == text)
        #expect(pieces.allSatisfy { $0.count <= 100 })
        for piece in pieces {
            #expect(piece.allSatisfy { String($0) == family || String($0) == accented })
            let first = piece.unicodeScalars.first!
            #expect(first != "\u{301}" && first != "\u{200D}")
        }
    }

    @Test("A single word longer than a piece is cut at the limit")
    func segmentsHardCutLongWords() {
        let word = String(repeating: "a", count: 250)
        #expect(SongCommentTickerPolicy.segments(of: word, maximum: 100).map(\.count) == [100, 100, 50])
    }

    // MARK: - 其它

    @Test("Reduce Motion holds each comment longer the more it says, within four to ten seconds")
    func reducedMotionHold() {
        #expect(SongCommentTickerPolicy.reducedMotionHoldSeconds(characterCount: 0) == 4)
        #expect(close(SongCommentTickerPolicy.reducedMotionHoldSeconds(characterCount: 20), 5.4))
        #expect(SongCommentTickerPolicy.reducedMotionHoldSeconds(characterCount: 300) == 10)
        #expect(SongCommentTickerPolicy.reducedMotionHoldSeconds(characterCount: -5) == 4)
    }

    @Test("Cards alternate between the two lanes")
    func lanes() {
        let five = SongCommentTickerPolicy.lanes(count: 5)
        #expect(five.top == [0, 2, 4])
        #expect(five.bottom == [1, 3])
        let one = SongCommentTickerPolicy.lanes(count: 1)
        #expect(one.top == [0] && one.bottom.isEmpty)
        let none = SongCommentTickerPolicy.lanes(count: 0)
        #expect(none.top.isEmpty && none.bottom.isEmpty)
    }

    @Test("Preference keys stay local to this device and default to off and the list")
    func preferences() {
        #expect(SongCommentTickerPolicy.bannerEnabledKey == "primuse.tv.player.commentTicker.v1")
        #expect(SongCommentTickerPolicy.bannerEnabledByDefault == false)
        #expect(SongCommentsLayout.tvStorageKey == "primuse.tv.comments.layout.v1")
        #expect(SongCommentsLayout.defaultValue == .list)
        #expect(SongCommentsLayout(rawValue: "scroll") == .scroll)
    }
}

extension SongCommentTickerTests {
    @Test func unusableHotItemsDoNotHideRegularCommentsOrReserveIDs() {
        let hot = [item("a", "\n "), item("b", String(repeating: "x", count: 301))]
        let regular = [item("a", " Evening \n breeze "), item("a", "Again"), item("c", "Dawn")]
        let fallback = SongCommentTickerPolicy.bannerEntries(hot: hot, regular: regular)
        #expect(fallback.map(\.text) == ["Evening breeze", "Dawn"])
        let preferred = SongCommentTickerPolicy.bannerEntries(hot: hot + [item("a", "Night")], regular: regular)
        #expect(preferred.map(\.text) == ["Night"])
    }
}
