import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home arrange panel reorders visible sections and leaves hidden ones in place")
struct HomeArrangeOrderTests {
    private let hidden: Set<String> = ["h1", "h2"]

    @Test("Visible sections fill the slots they occupied; hidden sections keep their indices")
    func reorderKeepsHiddenSlots() {
        let order = ["a", "h1", "b", "c", "h2", "d"]
        let result = HomeArrangeOrderPolicy.reorderingVisible(order, visibleOrder: ["d", "a", "c", "b"]) { !hidden.contains($0) }
        #expect(result == ["d", "h1", "a", "c", "h2", "b"])
    }

    @Test("A visible order that no longer matches the stored order leaves it unchanged")
    func mismatchedVisibleOrderIsIgnored() {
        let order = ["a", "h1", "b"]
        let isVisible: (String) -> Bool = { !hidden.contains($0) }
        #expect(HomeArrangeOrderPolicy.reorderingVisible(order, visibleOrder: ["b"], isVisible: isVisible) == order)
        #expect(HomeArrangeOrderPolicy.reorderingVisible(order, visibleOrder: ["b", "x"], isVisible: isVisible) == order)
        #expect(HomeArrangeOrderPolicy.reorderingVisible(order, visibleOrder: ["b", "b"], isVisible: isVisible) == order)
    }

    @Test("List-style moves use the before-the-move destination index")
    func listMoves() {
        let items = ["a", "b", "c", "d"]
        #expect(HomeArrangeOrderPolicy.moving(items, fromOffsets: [0], toOffset: 3) == ["b", "c", "a", "d"])
        #expect(HomeArrangeOrderPolicy.moving(items, fromOffsets: [0], toOffset: 4) == ["b", "c", "d", "a"])
        #expect(HomeArrangeOrderPolicy.moving(items, fromOffsets: [3], toOffset: 0) == ["d", "a", "b", "c"])
        #expect(HomeArrangeOrderPolicy.moving(items, fromOffsets: [1, 2], toOffset: 4) == ["a", "d", "b", "c"])
        #expect(HomeArrangeOrderPolicy.moving(items, fromOffsets: [9], toOffset: 0) == items)
    }

    @Test("Moving and placing within the visible sections skips hidden ones")
    func visibleMovesAndPlacement() {
        let order = ["a", "h1", "b", "c"]
        let isVisible: (String) -> Bool = { !hidden.contains($0) }
        #expect(HomeArrangeOrderPolicy.movingVisible(order, fromOffsets: [2], toOffset: 0, isVisible: isVisible) == ["c", "h1", "a", "b"])
        #expect(HomeArrangeOrderPolicy.placingVisible(order, id: "a", atVisiblePosition: 99, isVisible: isVisible) == ["b", "h1", "c", "a"])
        #expect(HomeArrangeOrderPolicy.placingVisible(order, id: "h1", atVisiblePosition: 0, isVisible: isVisible) == order)
    }

    @Test("Freeform schemes reorder visible blocks and keep hidden blocks where they were")
    func freeformSchemeReorder() {
        let a = HomeFreeformBlock(id: "a", source: .dynamicFeed(.recentlyPlayed))
        let hiddenBlock = HomeFreeformBlock(id: "h", isVisible: false, source: .dynamicFeed(.favorites))
        let b = HomeFreeformBlock(id: "b", source: .dynamicFeed(.forYou))
        var scheme = HomeFreeformScheme(name: "Test", blocks: [a, hiddenBlock, b])
        scheme.reorderVisibleBlocks(["b", "a"])
        #expect(scheme.blocks.map(\.id) == ["b", "h", "a"])
        scheme.reorderVisibleBlocks(["a"])
        #expect(scheme.blocks.map(\.id) == ["b", "h", "a"])
    }
}
