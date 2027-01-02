import Foundation
import Testing
@testable import PrimuseKit

@Suite("Subsonic album ledger store")
struct SubsonicAlbumLedgerStoreTests {
    private func makeStore() throws -> SubsonicAlbumLedgerStore {
        try SubsonicAlbumLedgerStore(path: ":memory:")
    }

    /// 一次完整走查:两张专辑、三首歌,服务端报 3 首。
    private func walk(_ store: SubsonicAlbumLedgerStore, generation: String = "walk-1", serverCount: Int? = 3) throws {
        try store.beginWalk(
            sourceID: "nav", generation: generation, committedGeneration: nil, serverItemCount: serverCount,
            signatures: ["al-1": "sig-1", "al-2": "sig-2"]
        )
        try store.recordWalk(sourceID: "nav", generation: generation, members: [("s1", "al-1"), ("s2", "al-1")])
        // 漂移重读同一首歌:转正时去重。
        try store.recordWalk(sourceID: "nav", generation: generation, members: [("s2", "al-1"), ("s3", "al-2")])
    }

    @Test("A walk becomes usable only once the committed marker names it")
    func walkPromotesOnFirstUse() throws {
        let store = try makeStore()
        try walk(store)
        #expect(try store.openWalkGeneration(sourceID: "nav") == "walk-1")
        // 标记还指着别的版本(那次提交没落地):用不了,待定区原样留着。
        #expect(try store.committed(sourceID: "nav", generation: "other") == nil)
        let committed = try #require(try store.committed(sourceID: "nav", generation: "walk-1"))
        #expect(committed.songCount == 3)
        #expect(committed.countComparable)
        #expect(try store.signatures(sourceID: "nav") == ["al-1": "sig-1", "al-2": "sig-2"])
        #expect(try store.members(sourceID: "nav", albumIDs: ["al-1"]) == ["s1": "al-1", "s2": "al-1"])
        #expect(try store.albumIDs(sourceID: "nav", songIDs: ["s3", "missing"]) == ["s3": "al-2"])
        // 转正之后待定区清空,再问一次直接用。
        #expect(try store.openWalkGeneration(sourceID: "nav") == nil)
        #expect(try store.committed(sourceID: "nav", generation: "walk-1") == committed)
    }

    @Test("A walk the server rescanned under keeps its ledger only when every count agrees")
    func driftedWalkCounts() throws {
        let store = try makeStore()
        try walk(store)
        // 三首歌(重读的那首只算一次)、开走时服务端也报 3 首:对得上。
        #expect(try store.walkCountsAgree(sourceID: "nav", generation: "walk-1", itemCount: 3))
        // 收尾时服务端报的数、或者暂存的条目数不是 3:留不下。
        #expect(try !store.walkCountsAgree(sourceID: "nav", generation: "walk-1", itemCount: 4))
        #expect(try !store.walkCountsAgree(sourceID: "nav", generation: "other", itemCount: 3))

        // 开走时服务端报的是 5 首:哪怕账本里正好 3 首、收尾也报 3 首,也不算对上。
        let shifted = try makeStore()
        try walk(shifted, serverCount: 5)
        #expect(try !shifted.walkCountsAgree(sourceID: "nav", generation: "walk-1", itemCount: 3))

        // 作废了的走查(某一页记不下)什么都不算。
        let invalid = try makeStore()
        try walk(invalid)
        try invalid.invalidateWalk(sourceID: "nav", generation: "walk-1")
        #expect(try !invalid.walkCountsAgree(sourceID: "nav", generation: "walk-1", itemCount: 3))
    }

    @Test("A walk whose count differs from the server is not comparable")
    func countComparability() throws {
        let store = try makeStore()
        try walk(store, serverCount: 5)
        #expect(try store.committed(sourceID: "nav", generation: "walk-1")?.countComparable == false)
    }

    @Test("A walk without a complete album listing or album ids leaves no ledger")
    func invalidWalks() throws {
        let store = try makeStore()
        try store.beginWalk(sourceID: "nav", generation: "w", committedGeneration: nil, serverItemCount: 1, signatures: nil)
        try store.recordWalk(sourceID: "nav", generation: "w", members: [("s1", "al-1")])
        #expect(try store.openWalkGeneration(sourceID: "nav") == nil)
        #expect(try store.committed(sourceID: "nav", generation: "w") == nil)

        try store.beginWalk(sourceID: "nav", generation: "w2", committedGeneration: nil, serverItemCount: 1, signatures: ["al-1": "a"])
        try store.recordWalk(sourceID: "nav", generation: "w2", members: [("s1", nil)])
        #expect(try store.openWalkGeneration(sourceID: "nav") == nil)
        // 别的会话的页不记。
        try store.beginWalk(sourceID: "nav", generation: "w3", committedGeneration: nil, serverItemCount: 1, signatures: ["al-1": "a"])
        try store.recordWalk(sourceID: "nav", generation: "stale", members: [("s1", "al-1")])
        #expect(try store.committed(sourceID: "nav", generation: "w3")?.songCount == 0)
    }

    @Test("A delta applies on top of the version it was based on")
    func deltaPromotion() throws {
        let store = try makeStore()
        try walk(store)
        _ = try store.committed(sourceID: "nav", generation: "walk-1")
        try store.stageDelta(
            sourceID: "nav", baseGeneration: "walk-1", generation: "delta-1",
            albumUpdates: ["al-1": "sig-1b", "al-2": nil, "al-3": "sig-3"],
            memberUpdates: ["s2": nil, "s3": nil, "s4": "al-3", "s1": "al-1"],
            songCount: 2
        )
        // 没提交(标记还是 walk-1):照旧用 walk-1,待定的增量丢在一边。
        #expect(try store.signatures(sourceID: "nav")["al-2"] == "sig-2")
        let promoted = try #require(try store.committed(sourceID: "nav", generation: "delta-1"))
        #expect(promoted.songCount == 2)
        #expect(promoted.countComparable)
        #expect(try store.signatures(sourceID: "nav") == ["al-1": "sig-1b", "al-3": "sig-3"])
        #expect(try store.members(sourceID: "nav", albumIDs: ["al-1", "al-2", "al-3"]) == ["s1": "al-1", "s4": "al-3"])
        // 基于旧版本的增量写不进来。
        #expect(throws: SubsonicAlbumLedgerStore.Failure.staleBase) {
            try store.stageDelta(sourceID: "nav", baseGeneration: "walk-1", generation: "x",
                                 albumUpdates: [:], memberUpdates: [:], songCount: 0)
        }
    }

    @Test("Starting a walk first promotes what the marker already committed, then replaces the pending area")
    func beginWalkPromotesCommittedPending() throws {
        let store = try makeStore()
        try walk(store)
        try store.beginWalk(sourceID: "nav", generation: "walk-2", committedGeneration: "walk-1",
                            serverItemCount: 1, signatures: ["al-9": "z"])
        // walk-1 已经转正;walk-2 还在记,没提交前不影响现有账本。
        #expect(try store.committed(sourceID: "nav", generation: "walk-1")?.songCount == 3)
        #expect(try store.openWalkGeneration(sourceID: "nav") == "walk-2")
        try store.discard(sourceID: "nav")
        #expect(try store.committed(sourceID: "nav", generation: "walk-1") == nil)
        #expect(try store.openWalkGeneration(sourceID: "nav") == nil)
    }

    @Test("A six-figure album library can be recorded and compared one page at a time")
    func largeListing() throws {
        let store = try makeStore()
        let metadata = ServerCatalogAlbumMetadata(id: "100000", artist: "Artist", created: nil, libraryID: "library")
        func pages() -> [[String: String]] {
            stride(from: 0, through: 100_000, by: 2_000).map { start in
                Dictionary(uniqueKeysWithValues: (start..<min(start + 2_000, 100_001)).map { (String($0), "same") })
            }
        }
        try store.beginListing(sourceID: "nav", generation: "walk", committedGeneration: nil, serverItemCount: 1)
        for page in pages() {
            try store.appendListing(sourceID: "nav", generation: "walk", signatures: page,
                                    metadata: page["100000"] == nil ? [:] : ["100000": metadata])
        }
        #expect(try store.openWalkGeneration(sourceID: "nav") == nil)
        try store.finishListing(sourceID: "nav", generation: "walk")
        #expect(try store.walkMetadata(sourceID: "nav", generation: "walk", albumIDs: ["100000"])["100000"] == metadata)
        try store.recordWalk(sourceID: "nav", generation: "walk", members: [("s", "100000")])
        #expect(try store.committed(sourceID: "nav", generation: "walk")?.songCount == 1)
        #expect(try store.signatures(sourceID: "nav").count == 100_001)

        try store.beginComparison(sourceID: "nav", generation: "check", base: "walk")
        for (index, page) in pages().enumerated() {
            var page = page
            if index == 0 { page["12"] = nil }
            if index == 50 { page["100000"] = "new" }
            let changed = try store.compareListing(sourceID: "nav", generation: "check", signatures: page)
            #expect(changed == (index == 50 ? ["100000"] : []))
        }
        #expect(try store.vanishedAlbums(sourceID: "nav", generation: "check", limit: 10) == ["12"])
    }

    @Test("A duplicate or an interrupted listing never replaces the committed library")
    func incompleteListing() throws {
        let store = try makeStore()
        try walk(store)
        try store.beginListing(sourceID: "nav", generation: "incomplete", committedGeneration: "walk-1", serverItemCount: 3)
        try store.appendListing(sourceID: "nav", generation: "incomplete", signatures: ["al-1": "a"])
        #expect(throws: SubsonicAlbumLedgerStore.Failure.duplicateAlbum) {
            try store.appendListing(sourceID: "nav", generation: "incomplete", signatures: ["al-1": "b"])
        }
        #expect(try store.committed(sourceID: "nav", generation: "incomplete") == nil)
        try store.beginListing(sourceID: "nav", generation: "retry", committedGeneration: "walk-1", serverItemCount: 3)
        #expect(throws: SubsonicAlbumLedgerStore.Failure.staleBase) {
            try store.finishListing(sourceID: "nav", generation: "incomplete")
        }
        #expect(throws: SubsonicAlbumLedgerStore.Failure.staleBase) {
            try store.appendListing(sourceID: "nav", generation: "incomplete", signatures: ["al-2": "b"])
        }
        #expect(try store.committed(sourceID: "nav", generation: "walk-1")?.songCount == 3)
    }

    @Test("A comparison picks up where it stopped only while the version it compares against is still the committed one")
    func resumedComparison() throws {
        let store = try makeStore()
        try walk(store)
        #expect(throws: SubsonicAlbumLedgerStore.Failure.staleBase) {
            try store.beginComparison(sourceID: "nav", generation: "check", base: "unknown")
        }
        try store.beginComparison(sourceID: "nav", generation: "check", base: "walk-1")
        #expect(try store.compareListing(sourceID: "nav", generation: "check", signatures: ["al-1": "sig-1b"]) == ["al-1"])
        #expect(store.canResumeComparison(sourceID: "nav", generation: "check", base: "walk-1"))
        // 已经比过的一页再来一次:服务端忽略了偏移,不能当成新的一页。
        #expect(throws: SubsonicAlbumLedgerStore.Failure.duplicateAlbum) {
            try store.compareListing(sourceID: "nav", generation: "check", signatures: ["al-1": "sig-1b"])
        }
        #expect(try store.compareListing(sourceID: "nav", generation: "check", signatures: ["al-9": "sig-9"]) == ["al-9"])
        #expect(try store.vanishedAlbums(sourceID: "nav", generation: "check", limit: 5) == ["al-2"])

        // 别的完整走查换了账本:旧的那份比对作废。
        try walk(store, generation: "walk-2")
        _ = try store.committed(sourceID: "nav", generation: "walk-2")
        #expect(!store.canResumeComparison(sourceID: "nav", generation: "check", base: "walk-1"))
        #expect(throws: SubsonicAlbumLedgerStore.Failure.staleBase) {
            try store.compareListing(sourceID: "nav", generation: "check", signatures: ["al-3": "x"])
        }
        try store.beginComparison(sourceID: "nav", generation: "next", base: "walk-2")
        try store.discard(sourceID: "nav")
        #expect(!store.canResumeComparison(sourceID: "nav", generation: "next", base: "walk-2"))
    }

    @Test("Repeating a complete walk changes only the songs and albums that moved", arguments: [0, 3, 900])
    func repeatedWalk(moved: Int) throws {
        let store = try makeStore()
        var members = (0..<2_000).map { (songID: "s\($0)", albumID: Optional("al-\($0 % 40)")) }
        func record(_ generation: String, committed: String?, signatures: [String: String]) throws {
            try store.beginWalk(sourceID: "nav", generation: generation, committedGeneration: committed,
                                serverItemCount: members.count, signatures: signatures)
            // 漂移重读:先记成另一张专辑,再读到真正的那张,以后读到的为准。
            try store.recordWalk(sourceID: "nav", generation: generation, members: [(members[7].songID, "al-drift")])
            try store.recordWalk(sourceID: "nav", generation: generation, members: members)
        }
        var signatures = Dictionary(uniqueKeysWithValues: (0..<40).map { ("al-\($0)", "sig") })
        try record("w1", committed: nil, signatures: signatures)
        #expect(try store.committed(sourceID: "nav", generation: "w1")?.songCount == 2_000)
        // 别的源的账本不受影响。
        try store.beginWalk(sourceID: "other", generation: "o1", committedGeneration: nil, serverItemCount: 1, signatures: ["al-1": "o"])
        try store.recordWalk(sourceID: "other", generation: "o1", members: [("s1", "al-1")])
        _ = try store.committed(sourceID: "other", generation: "o1")

        for index in 0..<moved { members[index].albumID = "al-\((index + 1) % 40)" }
        members.removeLast(5)
        members.append(("new", "al-new"))
        signatures["al-3"] = nil
        signatures["al-4"] = "changed"
        signatures["al-new"] = "sig"
        try record("w2", committed: "w1", signatures: signatures)
        let committed = try #require(try store.committed(sourceID: "nav", generation: "w2"))
        #expect(committed.songCount == 1_996)
        #expect(committed.countComparable)
        #expect(try store.signatures(sourceID: "nav") == signatures)
        let expected = Dictionary(uniqueKeysWithValues: members.map { ($0.songID, $0.albumID!) })
        #expect(try store.albumIDs(sourceID: "nav", songIDs: expected.keys) == expected)
        #expect(try store.albumIDs(sourceID: "nav", songIDs: ["s1999"]).isEmpty)
        #expect(try store.members(sourceID: "nav", albumIDs: signatures.keys).count
            == expected.values.filter { signatures[$0] != nil }.count)
        #expect(try store.members(sourceID: "other", albumIDs: ["al-1"]) == ["s1": "al-1"])
    }

    /// 真机上 10.9 万张专辑、37 万首的库,每次服务端重扫之后核对一遍都写了几百 MB,曲库其实没变
    /// (每页两千张随机 id 各改一页)。写入量要跟着变化走,不跟着曲库大小走。
    @Test("An unchanged library is checked without writing, and a small change writes little")
    func writeVolumeFollowsChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-writes-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-journal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let store = try SubsonicAlbumLedgerStore(path: url.path)
        func randomID(_ index: Int) -> String {
            // 与服务端的 id 一样没有顺序。
            String((UInt64(index) &+ 1) &* 0x9E37_79B9_7F4A_7C15, radix: 36) + "-\(index)"
        }
        // 源 id 与真的一样长;歌的那张表要比页缓存大,随机写才看得出来。
        let source = UUID().uuidString
        let albums = (0..<20_000).map(randomID), songs = (20_000..<140_000).map(randomID)
        func pages(_ signature: (Int) -> String) -> [[String: String]] {
            stride(from: 0, to: albums.count, by: 2_000).map { start in
                Dictionary(uniqueKeysWithValues: (start..<start + 2_000).map { (albums[$0], signature($0)) })
            }
        }
        func list(_ generation: String, committed: String?) throws {
            try store.beginListing(sourceID: source, generation: generation, committedGeneration: committed, serverItemCount: songs.count)
            for page in pages({ "sig-\($0)" }) { try store.appendListing(sourceID: source, generation: generation, signatures: page) }
            try store.finishListing(sourceID: source, generation: generation)
        }
        func walk(_ generation: String) throws {
            for start in stride(from: 0, to: songs.count, by: 2_000) {
                try store.recordWalk(sourceID: source, generation: generation,
                                     members: (start..<start + 2_000).map { (songs[$0], albums[$0 / 6]) })
            }
            #expect(try store.committed(sourceID: source, generation: generation)?.countComparable == true)
        }
        func written(_ work: () throws -> Void) throws -> Int {
            let before = try store.databasePagesWritten()
            try work()
            return try store.databasePagesWritten() - before
        }
        func pagesOnDisk() throws -> Int {
            try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) / 4_096
        }

        // 第一次完整走查:列表和歌曲都整份写,但一页只写一两遍。照随机的 id 直接插,一页要重写几遍到几十遍。
        let listed = try written { try list("walk-1", committed: nil) }
        let listedPages = try pagesOnDisk()
        #expect(listed < listedPages * 3 / 2, "listing wrote \(listed) pages into a \(listedPages)-page file")
        let first = try written { try walk("walk-1") }
        let filePages = try pagesOnDisk()
        #expect(first < filePages * 3 / 2, "first walk wrote \(first) pages into a \(filePages)-page file")

        // 内容没变,服务端又扫了一次:比对本身一页都不写,收尾只记一条版本。
        try store.beginComparison(sourceID: source, generation: "check-1", base: "walk-1")
        let compared = try written { () throws -> Void in
            for page in pages({ "sig-\($0)" }) {
                #expect(try store.compareListing(sourceID: source, generation: "check-1", signatures: page).isEmpty)
            }
            #expect(try store.vanishedAlbums(sourceID: source, generation: "check-1", limit: 10).isEmpty)
        }
        #expect(compared == 0)
        let settled = try written {
            try store.stageDelta(sourceID: source, baseGeneration: "walk-1", generation: "delta-1",
                                 albumUpdates: [:], memberUpdates: [:], songCount: songs.count)
            _ = try store.committed(sourceID: source, generation: "delta-1")
        }
        #expect(settled < 40, "an unchanged check wrote \(settled) pages")

        // 20 张专辑变了、多了 20 首:只写这些行所在的页。
        try store.beginComparison(sourceID: source, generation: "check-2", base: "delta-1")
        let small = try written {
            var changed = Set<String>()
            for page in pages({ $0 % 1_000 == 0 ? "changed" : "sig-\($0)" }) {
                changed.formUnion(try store.compareListing(sourceID: source, generation: "check-2", signatures: page))
            }
            #expect(changed.count == 20)
            try store.stageDelta(
                sourceID: source, baseGeneration: "delta-1", generation: "delta-2",
                albumUpdates: Dictionary(uniqueKeysWithValues: changed.map { ($0, .some("changed")) }),
                memberUpdates: Dictionary(uniqueKeysWithValues: changed.map { ("added-" + $0, .some($0)) }),
                songCount: songs.count + 20
            )
            #expect(try store.committed(sourceID: source, generation: "delta-2")?.songCount == songs.count + 20)
        }
        #expect(small < 300, "20 changed albums wrote \(small) pages")

        // 再完整走查一遍,歌和专辑只有上面那几处不同:正式表不整份重写。
        try list("walk-2", committed: "delta-2")
        let again = try written { try walk("walk-2") }
        #expect(again < first * 3 / 4, "repeating the walk wrote \(again) pages, the first one \(first)")
        #expect(try store.signatures(sourceID: source) == Dictionary(uniqueKeysWithValues: albums.indices.map { (albums[$0], "sig-\($0)") }))
    }

    @Test("Lookups split long id lists into chunks")
    func chunkedLookups() throws {
        let store = try makeStore()
        let members = (0..<1_234).map { (songID: "s\($0)", albumID: Optional("al-\($0 % 7)")) }
        try store.beginWalk(sourceID: "nav", generation: "w", committedGeneration: nil, serverItemCount: 1_234,
                            signatures: Dictionary(uniqueKeysWithValues: (0..<7).map { ("al-\($0)", "sig") }))
        try store.recordWalk(sourceID: "nav", generation: "w", members: members)
        #expect(try store.committed(sourceID: "nav", generation: "w")?.songCount == 1_234)
        #expect(try store.albumIDs(sourceID: "nav", songIDs: members.map(\.songID)).count == 1_234)
        #expect(try store.members(sourceID: "nav", albumIDs: ["al-0"]).count == 177)
    }
}
