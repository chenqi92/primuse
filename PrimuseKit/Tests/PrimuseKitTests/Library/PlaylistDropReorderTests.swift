import Testing
@testable import PrimuseKit

@Suite("Dragging songs inside a playlist")
struct PlaylistDropReorderTests {
    private let list = ["a", "b", "c", "d", "e"]

    @Test("One song lands before or after the row it is dropped on")
    func singleSong() {
        #expect(PlaylistDropReorder.order(list, moving: ["e"], onto: "b", after: false) == ["a", "e", "b", "c", "d"])
        #expect(PlaylistDropReorder.order(list, moving: ["a"], onto: "c", after: true) == ["b", "c", "a", "d", "e"])
        #expect(PlaylistDropReorder.order(list, moving: ["a"], onto: "e", after: true) == ["b", "c", "d", "e", "a"])
    }

    @Test("Several songs keep their playlist order and land together")
    func severalSongs() {
        // 拖的时候选的先后不算,按它们在歌单里的先后放下。
        #expect(PlaylistDropReorder.order(list, moving: ["d", "a"], onto: "c", after: false) == ["b", "a", "d", "c", "e"])
        #expect(PlaylistDropReorder.order(list, moving: ["b", "e"], onto: "a", after: false) == ["b", "e", "a", "c", "d"])
    }

    @Test("Nothing changes: dropped on itself, in place, or songs from elsewhere")
    func noChange() {
        #expect(PlaylistDropReorder.order(list, moving: ["b"], onto: "b", after: true) == nil)
        #expect(PlaylistDropReorder.order(list, moving: ["b"], onto: "c", after: false) == nil)
        #expect(PlaylistDropReorder.order(list, moving: ["b"], onto: "a", after: true) == nil)
        #expect(PlaylistDropReorder.order(list, moving: ["x"], onto: "a", after: false) == nil)
        #expect(PlaylistDropReorder.order(list, moving: [], onto: "a", after: false) == nil)
        #expect(PlaylistDropReorder.order(list, moving: ["a"], onto: "missing", after: false) == nil)
    }
}

extension PlaylistDropReorderTests {
    @Test func ambiguousRowsCannotMoveMultipleCopiesByAccident() {
        let ids = ["a", "b", "a", "c", "d"]
        #expect(PlaylistDropReorder.order(ids, moving: ["a"], onto: "d", after: true) == nil)
        #expect(PlaylistDropReorder.order(ids, moving: ["d"], onto: "a", after: false) == nil)
        let moved = PlaylistDropReorder.order(ids, moving: ["d", "c", "d"], onto: "b", after: false)
        #expect(moved == ["a", "c", "d", "b", "a"])
    }
}
