import Foundation
import Testing
@testable import PrimuseKit

struct RadioMetadataDelimiterTests {
    @Test func whitespaceAndAlternateQuotingKeepTheTitleAndArtworkSeparate() {
        let raw = #"streamTitle = "Pearl's Bay; Lanterns"  ; StreamArtwork = 'https://example.invalid/tide.jpg' ;"#
        let metadata = RadioICYMetadataParser.parse(raw)
        #expect(metadata.streamTitle == "Pearl's Bay; Lanterns")
        #expect(metadata.artworkURL == "https://example.invalid/tide.jpg")
    }

    @Test func apostrophesAndQuotesWithinValuesDoNotEndTheField() {
        let raw = #"junk;StreamTitle='Don't Forget Sailin' Tonight';Album="The "Quiet" Sea";Station='West Pier'"#
        let fields = RadioICYMetadataParser.fields(in: raw)
        #expect(fields["streamtitle"] == "Don't Forget Sailin' Tonight")
        #expect(fields["album"] == #"The "Quiet" Sea"#)
        #expect(fields["station"] == "West Pier")
    }

    @Test func finalFieldAndLaterDuplicatesSurviveMissingSeparators() {
        let raw = "StreamTitle='Sun';\tSTREAMTITLE\t=  'Wind; At Dawn"
        #expect(RadioICYMetadataParser.parse(raw).streamTitle == "Wind; At Dawn")
        #expect(RadioICYMetadataParser.fields(in: "bad;  ; =''; incomplete").isEmpty)
    }
}
