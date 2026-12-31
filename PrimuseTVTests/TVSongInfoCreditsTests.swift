import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVSongInfoCreditsTests: XCTestCase {
    func testTVOptionsMetadataLinesShowCreditsOnlyWhenPresentAndDeduplicated() {
        var song = Song(
            id: "tv-credits-1",
            title: "Harbor Signal",
            albumTitle: "Coastal Routes",
            artistName: "Harbor Band",
            albumArtistName: "Coastal Collective",
            duration: 210,
            fileFormat: .flac,
            filePath: "/music/harbor-signal.flac",
            sourceID: "local"
        )
        song.lyricist = " Artist 5 ; Artist 6 ; artist 5 "
        song.composer = " Artist 3; Artist 4; artist 3 "

        let rows = TVOptionsSongMetadataLines.rows(
            for: song,
            artistNameConfiguration: .defaultValue
        )
        XCTAssertEqual(rows.map(\.id), ["albumArtist", "lyricist", "composer"])
        XCTAssertEqual(rows.dropFirst().map(\.value), ["Artist 5, Artist 6", "Artist 3, Artist 4"])

        song.lyricist = "  ; /  "
        song.composer = nil
        let omitted = TVOptionsSongMetadataLines.rows(
            for: song,
            artistNameConfiguration: .defaultValue
        )
        XCTAssertEqual(omitted.map(\.id), ["albumArtist"])
    }

    func testTVSubsonicScanAndEnrichmentCarryComposerAndLyricistWithoutMixingArtists() async throws {
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let connector = SubsonicSource(
            sourceID: "tv-navidrome",
            sourceType: .navidrome,
            host: "tv-credits.invalid",
            port: nil,
            useSsl: true,
            basePath: nil,
            username: "qa",
            password: "qa",
            excludedLibraryIDs: [],
            session: session,
            albumCatalogStore: nil
        )
        let payload = #"""
        {
          "id": "tv-song-1",
          "title": "Harbor Signal",
          "artist": "Harbor Band",
          "displayArtist": "Harbor Band",
          "artists": [{"id": "a-1", "name": "Harbor Band"}],
          "suffix": "flac",
          "displayComposer": "Artist 3, Artist 4",
          "contributors": [
            {"role": "composer", "artist": {"id": "123", "name": "Artist 3"}},
            {"role": "lyricist", "artist": {"id": "5", "name": "Artist 5"}}
          ]
        }
        """#
        let child = try JSONDecoder().decode(SubsonicChild.self, from: Data(payload.utf8))
        let candidate = await connector.buildSong(from: child)
        XCTAssertEqual(candidate.composer, "Artist 3, Artist 4")
        XCTAssertEqual(candidate.lyricist, "Artist 5")
        XCTAssertEqual(candidate.artistName, "Harbor Band")
        XCTAssertEqual(candidate.sourceArtistNames, ["Harbor Band"])

        var existing = candidate
        existing.composer = nil
        existing.lyricist = nil
        let reconciled = TVScanPipelinePolicy.reconciledSkeleton(existing: existing, candidate: candidate)
        XCTAssertEqual(reconciled.composer, "Artist 3, Artist 4")
        XCTAssertEqual(reconciled.lyricist, "Artist 5")

        let reread = TVSourceScanner.rereadServerSong(existing: existing, incoming: candidate)
        XCTAssertEqual(reread.composer, "Artist 3, Artist 4")
        XCTAssertEqual(reread.lyricist, "Artist 5")

        var fileMetadata = FileMetadataReader.Metadata()
        fileMetadata.mergeContentTags(
            EmbeddedTagMetadata(composer: "Mira Sol", lyricist: "Lin Qing; Chen Mo"),
            inspectedCredits: true
        )
        let enriched = TVMetadataEnricher.applying(fileMetadata, to: existing, duration: 210)
        XCTAssertEqual(enriched.composer, "Mira Sol")
        XCTAssertEqual(enriched.lyricist, "Lin Qing; Chen Mo")
    }
}
