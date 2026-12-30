import Testing
@testable import PrimuseKit

struct CoverWallIdentityTests {
    @Test func repeatSuffixesCannotDisplaceRealIdentifiers() {
        let ids = ["sky", "sky#1", "sky#2", "mist", "cloud", "sky"]
        for step in [0, 1, 2, 3, 12, Int.max] {
            let wall = CoverWallLayoutPolicy.stageComposition(coverIDs: ids, step: step, isLandscape: true)
            #expect(Set(wall.tiles.map(\.id)).count == wall.tiles.count)
            for id in Set(ids) {
                #expect(wall.tiles.first(where: { $0.coverID == id })?.id == id)
            }
        }
    }

    @Test func focusedArtStaysUniqueEvenWhenNeighborsExhaustThePool() {
        let ids = ["day", "night", "morning", "sky"]
        for focus in ids {
            for step in [0, 1, 2, 3, 4, 5, 6, 7, Int.max] {
                let tiles = CoverWallLayoutPolicy.composition(coverIDs: ids, step: step, focusID: focus).tiles
                #expect(tiles.first?.coverID == focus)
                #expect(tiles.first?.isFocus == true)
                #expect(!tiles.dropFirst().contains { $0.coverID == focus })
                #expect(tiles.count > ids.count)
            }
        }
    }
}
