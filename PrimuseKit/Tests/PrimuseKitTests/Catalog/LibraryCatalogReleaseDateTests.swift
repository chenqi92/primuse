import Foundation
import Testing
@testable import PrimuseKit

@Suite("Release date precision")
struct LibraryCatalogReleaseDateTests {
    @Test func datesKeepTheirPrecisionWithoutTimeZoneConversion() throws {
        for (input, expected) in [("2024", "2024"), ("202402", "2024-02"), ("2024/2/29", "2024-02-29"),
                                  ("20240229", "2024-02-29"), ("2024-9", "2024-09")] {
            #expect(ArtistReleaseDate(text: input)?.text == expected)
        }
        for invalid in ["1900-02-29", "2023-02-29", "2024-00", "2024-04-31", "2024--10", "2024-01-", "2024-01-01x"] {
            #expect(ArtistReleaseDate(text: invalid) == nil)
        }
        #expect(ArtistReleaseDate.detailTag(from: "2024-02-29T23:00:00-08:00") == 20240229)
    }

    @Test func sameYearEditSurvivesReimportAndRoundTrips() throws {
        let temp = try TemporaryCatalog()
        let original = Song(id: "test", title: "Song", fileFormat: .flac, filePath: "/song.flac", sourceID: "src", year: 2024)
        #expect(original.releaseDateText == "2024")
        var edited = original
        edited.releaseDateTag = 20240229
        #expect(ScrapeField.year.changed(from: original.scrapeFields, to: edited.scrapeFields))
        edited = SongUserMetadataPolicy.stampingUserEdit(original: original, updated: edited)
        #expect(edited.userMetadataEditedAt != nil)
        try temp.catalog.apply(upserts: [edited])
        let stored = try #require(try temp.catalog.song(id: "test"))
        #expect(stored.year == 2024)
        #expect(stored.releaseDateText == "2024-02-29")
        let restored = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(stored))
        let reimport = SongUserMetadataPolicy.preservingUserEdits(from: restored, in: original)
        #expect(reimport.releaseDateText == "2024-02-29")
        var revised = reimport
        revised.year = 2025
        revised.year = 2024
        #expect(revised.releaseDateText == "2024")
        #expect(revised.releaseDateTag == nil)
    }
}
