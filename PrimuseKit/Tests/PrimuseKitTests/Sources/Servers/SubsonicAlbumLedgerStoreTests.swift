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
        for comparing in [false, true] {
            let token = comparing ? "check" : "walk"
            try store.beginListing(sourceID: "nav", generation: token, committedGeneration: nil, serverItemCount: 100_001)
            for start in stride(from: 0, through: 100_000, by: 2_000) {
                let end = min(start + 2_000, 100_001)
                var page = Dictionary(uniqueKeysWithValues: (start..<end).map { (String($0), "same") })
                if comparing, start == 0 { page["12"] = nil }
                if comparing, start == 100_000 { page["100000"] = "new" }
                let changed = try store.appendListing(sourceID: "nav", generation: token, signatures: page,
                    metadata: start == 100_000 && !comparing ? ["100000": metadata] : [:], comparing: comparing)
                #expect(changed == (comparing && start == 100_000 ? ["100000"] : []))
            }
            #expect(try store.openWalkGeneration(sourceID: "nav") == nil)
            if comparing {
                #expect(try store.vanishedAlbums(sourceID: "nav", generation: token, limit: 10) == ["12"])
            } else {
                try store.finishListing(sourceID: "nav", generation: token)
                #expect(try store.walkMetadata(sourceID: "nav", generation: token, albumIDs: ["100000"])["100000"] == metadata)
                try store.recordWalk(sourceID: "nav", generation: token, members: [("s", "100000")])
                #expect(try store.committed(sourceID: "nav", generation: token)?.songCount == 1)
            }
        }
    }

    @Test("A duplicate or an interrupted listing never replaces the committed library")
    func incompleteListing() throws {
        let store = try makeStore()
        try walk(store)
        try store.beginListing(sourceID: "nav", generation: "incomplete", committedGeneration: "walk-1", serverItemCount: 3)
        _ = try store.appendListing(sourceID: "nav", generation: "incomplete", signatures: ["al-1": "a"], comparing: false)
        #expect(throws: (any Error).self) {
            try store.appendListing(sourceID: "nav", generation: "incomplete", signatures: ["al-1": "b"], comparing: false)
        }
        #expect(try store.committed(sourceID: "nav", generation: "incomplete") == nil)
        try store.beginListing(sourceID: "nav", generation: "retry", committedGeneration: "walk-1", serverItemCount: 3)
        #expect(throws: SubsonicAlbumLedgerStore.Failure.staleBase) {
            try store.finishListing(sourceID: "nav", generation: "incomplete")
        }
        #expect(try store.committed(sourceID: "nav", generation: "walk-1")?.songCount == 3)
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
