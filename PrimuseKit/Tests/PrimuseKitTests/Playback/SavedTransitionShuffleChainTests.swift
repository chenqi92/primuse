import Foundation
import Testing
@testable import PrimuseKit

@Suite("Shuffle follows saved transitions (#519)")
struct SavedTransitionShuffleChainTests {
    /// SplitMix64: 同一个种子每次给出同一串数。
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// 列表里的一项写成「歌 id」或「歌 id#第几份」(派对歌单里同一首放几份)。
    private static func song(_ element: String, duration: TimeInterval = 200) -> SavedTransitionSong {
        let id = String(element.split(separator: "#")[0])
        return SavedTransitionSong(id: id, title: "Title \(id)", artist: "Artist", duration: duration)
    }

    private static func record(
        _ from: SavedTransitionSong,
        _ to: SavedTransitionSong,
        deleted: Bool = false
    ) -> SavedSongTransitionRecord {
        SavedSongTransitionRecord(
            from: from,
            to: to,
            transition: deleted ? nil : SavedSongTransition(blendStart: 180, blendLength: 8),
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    private static func links(_ pairs: [(String, String)]) -> SavedTransitionLinks {
        SavedTransitionLinks(records: pairs.map { record(song($0.0), song($0.1)) })
    }

    private static func chained(
        _ order: [String],
        _ links: SavedTransitionLinks,
        leading: Int = 0,
        after previous: String? = nil,
        blocks: Set<String> = [],
        seed: UInt64 = 7
    ) -> [String] {
        var generator = SeededGenerator(state: seed)
        return SavedTransitionShuffleChain.chained(
            order,
            preservingLeadingCount: leading,
            after: previous.map { song($0) },
            links: links,
            song: { song($0) },
            linked: { blocks.contains("\($0)>\($1)") },
            using: &generator
        )
    }

    @Test("A song with a saved transition pulls its partner up behind it")
    func followsForward() {
        let order = ["a", "x1", "x2", "b", "x3"]
        #expect(Self.chained(order, Self.links([("a", "b")])) == ["a", "b", "x1", "x2", "x3"])
    }

    @Test("A song reached first brings the song that transitions into it")
    func pullsThePredecessorForward() {
        let order = ["x1", "b", "x2", "a"]
        #expect(Self.chained(order, Self.links([("a", "b")])) == ["x1", "a", "b", "x2"])
    }

    @Test("Chains run on through several saved transitions")
    func followsAChain() {
        let order = ["c", "x1", "a", "x2", "b"]
        let links = Self.links([("a", "b"), ("b", "c")])
        #expect(Self.chained(order, links) == ["a", "b", "c", "x1", "x2"])
    }

    @Test("A song with several saved transitions picks among them, and every song is placed once")
    func branchesPickAmongTargets() {
        let order = ["a", "x1", "b", "c", "x2"]
        let links = Self.links([("a", "b"), ("a", "c")])
        var seconds = Set<String>()
        for seed in UInt64(1)...40 {
            let result = Self.chained(order, links, seed: seed)
            #expect(result.sorted() == order.sorted())
            #expect(result[0] == "a")
            seconds.insert(result[1])
        }
        #expect(seconds == ["b", "c"])
    }

    @Test("A loop of saved transitions is followed round once, then shuffle carries on")
    func loopsEnd() {
        let order = ["a", "x", "b"]
        let links = Self.links([("a", "b"), ("b", "a")])
        // 打头的 a 先把接进它的 b 拉到前面;b → a 接上后 a → b 已经用过,回到原先后。
        #expect(Self.chained(order, links) == ["b", "a", "x"])
    }

    @Test("A song listed twice can use each of its transitions")
    func duplicatesUseEveryTransition() {
        let order = ["a#1", "b", "a#2", "c"]
        let links = Self.links([("a", "b"), ("a", "c")])
        for seed in UInt64(1)...20 {
            let result = Self.chained(order, links, seed: seed)
            #expect(result.sorted() == order.sorted())
            for target in ["b", "c"] {
                let position = result.firstIndex(of: target)!
                #expect(position > 0 && result[position - 1].hasPrefix("a"), "\(result)")
            }
        }
    }

    @Test("The leading songs stay put and the last of them leads the chain")
    func keepsTheLeadingSongs() {
        let order = ["x1", "x2", "a", "y", "b"]
        let links = Self.links([("x2", "b"), ("b", "x1")])
        #expect(Self.chained(order, links, leading: 2) == ["x1", "x2", "b", "a", "y"])
    }

    @Test("Without leading songs the previous round's last song leads the chain")
    func previousSongLeads() {
        let order = ["x", "y", "b"]
        #expect(Self.chained(order, Self.links([("a", "b")]), after: "a") == ["b", "x", "y"])
    }

    @Test("Songs linked to play together (#335) move as one block")
    func keepsLinkedBlocks() {
        let order = ["a", "x1", "x2", "b1", "b2"]
        let blocks: Set<String> = ["b1>b2"]
        #expect(Self.chained(order, Self.links([("a", "b1")]), blocks: blocks) == ["a", "b1", "b2", "x1", "x2"])
        // 存的过渡接到一块的中间那首时不拆块,也不接。
        #expect(Self.chained(order, Self.links([("a", "b2")]), blocks: blocks) == order)
        // 块的最后一首往下接。
        let tailOrder = ["b1", "b2", "x", "c"]
        #expect(Self.chained(tailOrder, Self.links([("b2", "c")]), blocks: blocks) == ["b1", "b2", "c", "x"])
    }

    @Test("A block cut by the leading count stays whole in front")
    func leadingCountCoversItsBlock() {
        let order = ["p1", "p2", "x", "c"]
        let links = Self.links([("p2", "c")])
        #expect(Self.chained(order, links, leading: 1, blocks: ["p1>p2"]) == ["p1", "p2", "c", "x"])
    }

    @Test("A transition saved on another device matches by title and artist when the lengths agree")
    func matchesTwinsFromAnotherDevice() {
        let otherA = SavedTransitionSong(id: "other-a", title: "Title a", artist: "Artist", duration: 201)
        let otherB = SavedTransitionSong(id: "other-b", title: "Title b", artist: "Artist", duration: 199)
        let links = SavedTransitionLinks(records: [Self.record(otherA, otherB)])
        #expect(links.links(Self.song("a"), to: Self.song("b")))
        #expect(Self.chained(["a", "x", "b"], links) == ["a", "b", "x"])

        let longerB = SavedTransitionSong(id: "other-b", title: "Title b", artist: "Artist", duration: 260)
        let mismatched = SavedTransitionLinks(records: [Self.record(otherA, longerB)])
        #expect(!mismatched.links(Self.song("a"), to: Self.song("b")))
        #expect(Self.chained(["a", "x", "b"], mismatched) == ["a", "x", "b"])
    }

    @Test("Deleted transitions and an empty archive leave the order alone")
    func deletedOrEmptyChangeNothing() {
        let deleted = SavedTransitionLinks(records: [Self.record(Self.song("a"), Self.song("b"), deleted: true)])
        #expect(deleted.isEmpty)
        #expect(Self.chained(["a", "x", "b"], deleted) == ["a", "x", "b"])
        #expect(SavedTransitionLinks.empty.isEmpty)
        #expect(Self.chained(["b", "x", "a"], .empty) == ["b", "x", "a"])
    }
}
