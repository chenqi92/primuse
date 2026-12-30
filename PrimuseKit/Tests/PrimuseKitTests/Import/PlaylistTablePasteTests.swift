import Testing
@testable import PrimuseKit

struct PlaylistTablePasteTests {
    @Test func blankCellsDoNotMoveAnAlbumIntoArtistOrTitle() {
        let rows = "\u{FEFF} # skip\r\n1. Bay\t\tHarbor\n\tPaper\tForest\n2、Pier\t Moss & Lake \tRiver\n4096"
        let parsed = ExternalPlaylistTextParser.parse(rows)
        #expect(parsed.map(\.title) == ["Bay", "Pier", "4096"])
        #expect(parsed.map(\.artists) == [[], ["Moss", "Lake"], []])
    }

    @Test func reversedColumnsRetainEmptyArtistAndPlainTitles() {
        let rows = "\tNorth\tCart\nCloud\t\tMoon\n\u{FEFF}Wind\tSouth\tSky\nWest\nWind - East - Live"
        let parsed = ExternalPlaylistTextParser.parse(rows, order: .artistFirst)
        #expect(parsed.map(\.title) == ["North", "South", "West", "East - Live"])
        #expect(parsed.map(\.artists) == [[], ["Wind"], [], ["Wind"]])
    }

    @Test func onlyValidTitlesUseTheImportBudget() {
        let limit = ExternalPlaylistTextParser.maximumLines
        let rows = String(repeating: "\tIgnored\n", count: 3)
            + String(repeating: "Mist\tHill\n", count: limit - 1) + "Field\t\nFence\t"
        let parsed = ExternalPlaylistTextParser.parse(rows)
        #expect(parsed.count == limit && parsed.last?.title == "Field")
    }
}
