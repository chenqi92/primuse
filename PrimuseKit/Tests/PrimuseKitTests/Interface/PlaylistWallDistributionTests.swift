import Testing
@testable import PrimuseKit

struct PlaylistWallDistributionTests {
    @Test func sparseWallsStillShowArtworkInEveryRow() {
        for columns in [5, 7, 9] {
            let count = columns * 6
            let tiles = PlaylistCoverWallPolicy.tiles(count: count, columns: columns, covers: 4, highlight: columns + 2)
            #expect(tiles[columns + 2] == 0)
            #expect(tiles.filter { $0 == 0 }.count == 1)
            #expect(tiles.compactMap { $0 }.count == 7)
            for row in 0..<6 {
                #expect(tiles[(row * columns)..<((row + 1) * columns)].contains { $0 != nil })
            }
        }
    }

    @Test func aShortGridUsesDistinctCoversBeforeRepetition() {
        for columns in 3...10 {
            let count = columns * 3
            for lit: Int? in [nil, count / 2, count - 1] {
                let tiles = PlaylistCoverWallPolicy.tiles(count: count, columns: columns, covers: count, highlight: lit)
                #expect(Set(tiles.compactMap { $0 }).count == count)
            }
        }
    }
}
