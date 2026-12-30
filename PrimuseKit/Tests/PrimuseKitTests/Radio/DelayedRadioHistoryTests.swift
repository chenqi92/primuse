import Foundation
import Testing
@testable import PrimuseKit

struct DelayedRadioHistoryTests {
    private func heard(_ text: String, _ time: TimeInterval) -> RadioHeardTitle {
        RadioHeardTitle(text: text, heardAt: Date(timeIntervalSince1970: time))
    }

    @Test func lateArrivalDoesNotDisplaceCurrentTrackOrRefreshItsDate() throws {
        let newest = heard("Night Ferry", 60)
        let earlier = heard("Rain", 10)
        let station = RadioStationHeardTitles(entries: [newest, earlier], updatedAt: newest.heardAt)
        let log = ["bay": station]
        let late = heard("Dusk", 30)
        let result = try #require(RadioHeardTitlePolicy.recording(late, stationID: "bay", in: log)?["bay"])
        #expect(result.entries == [newest, late, earlier])
        #expect(result.updatedAt == newest.heardAt)
        for repeated in [" NIGHT FERRY ", "Raín"] {
            #expect(RadioHeardTitlePolicy.recording(heard(repeated, 30), stationID: "bay", in: log) == nil)
        }
        #expect(RadioHeardTitlePolicy.recording(heard("Blue", 5), stationID: "bay", in: log, maximumEntries: 2) == nil)
    }

    @Test func equalTimesPreferNewArrivalAndSeparatedRepeatsAreKept() throws {
        let newest = heard("Night Ferry", 60)
        let previous = heard("Rain", 30)
        let log = ["bay": RadioStationHeardTitles(entries: [newest, previous], updatedAt: newest.heardAt)]
        let late = heard("Night Ferry", 10)
        let first = try #require(RadioHeardTitlePolicy.recording(late, stationID: "bay", in: log))
        #expect(first["bay"]?.entries == [newest, previous, late])
        let simultaneous = heard("Dusk", 60)
        let second = RadioHeardTitlePolicy.recording(simultaneous, stationID: "bay", in: first, maximumEntries: 3)
        #expect(second?["bay"]?.entries == [simultaneous, newest, previous])
    }
}
