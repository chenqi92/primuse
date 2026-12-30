import Foundation
import Testing
@testable import PrimuseKit

struct SiriRadioCandidateTests {
    @Test func unavailableCopiesDoNotHidePlayableStationsOrUseExtraSlots() {
        var first = RadioStation(id: "a", name: "Cloud FM", streamURL: "https://radio.example/a")
        first.lastPlayedAt = Date(timeIntervalSince1970: 10)
        var deleted = first
        deleted.isDeleted = true
        let second = RadioStation(id: "b", name: "Cloud FM", streamURL: "https://radio.example/b")
        let rows = [deleted, first, first, second]
        let suggestions = SiriRadioStationCatalog.appShortcutStations(from: rows, enabledSourceIDs: [], limit: 2)
        #expect(suggestions.map(\.id) == ["a", "b"])
        #expect(SiriRadioStationCatalog.namedItems(from: rows, enabledSourceIDs: []).count == 2)
        #expect(SiriRadioStationCatalog.shuffledStations(from: rows, enabledSourceIDs: []).map(\.id) == ["b", "a"])
    }

    @Test func zeroResultsNeverReturnsAnUnrequestedAlternative() throws {
        let station = RadioStation(id: "s", name: "Valley", streamURL: "https://radio.example/s")
        let items = SiriRadioStationCatalog.namedItems(from: [station], enabledSourceIDs: [])
        let match = try #require(SiriNamedMediaResolver.resolve(query: "Valley", namespace: "radio", items: items))
        #expect(SiriRadioStationCatalog.rankedStations(for: match, in: [station], limit: 0).isEmpty)
    }
}
