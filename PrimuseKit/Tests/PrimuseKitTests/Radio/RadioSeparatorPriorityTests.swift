import Testing
@testable import PrimuseKit

struct RadioSeparatorPriorityTests {
    @Test func remixSuffixStaysWithTheTitleRegardlessOfSeparatorOrder() {
        for separator in [" — ", " – ", " | ", " / ", " -- "] {
            let line = "North-Star\(separator)Fog - Studio Take"
            let parsed = RadioStreamTitleParser.parse(line)
            #expect(parsed?.artist == "North-Star")
            #expect(parsed?.title == "Fog - Studio Take")
            #expect(parsed?.rawText == line)
        }
    }

    @Test func parentheticalArtistCreditsAndStationAnnouncements() {
        let live = RadioStreamTitleParser.parse("North (Sea - Shore) | Dawn")
        #expect(live?.artist == "North (Sea - Shore)" && live?.title == "Dawn")
        #expect(RadioStreamTitleParser.parse("North-Dawn")?.title == "Dawn")
        #expect(RadioStreamTitleParser.parse("“Lake / Pine” — Sky - Night")?.artist == "“Lake / Pine”")
        #expect(RadioStreamTitleParser.parse("North（Sea / West） | Dawn")?.title == "Dawn")
        #expect(RadioStreamTitleParser.parse("North-Star — ?")?.looksLikeTrack == false)
        #expect(RadioStreamTitleParser.parse("North (Sea - Shore)")?.looksLikeTrack == false)
        #expect(RadioStreamTitleParser.parse("Quiet-Bay.fm | On the Pier - Live")?.looksLikeTrack == false)
    }
}
