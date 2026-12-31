import Foundation
import Testing
@testable import PrimuseKit

@Suite("Song composer and lyricist credits")
struct SongCreditsPolicyTests {
    @Test("Display formatting trims whitespace, deduplicates case-insensitively, and drops blanks")
    func displayFormatting() {
        #expect(SongCreditsPolicy.displayText(from: nil) == nil)
        #expect(SongCreditsPolicy.displayText(from: "") == nil)
        #expect(SongCreditsPolicy.displayText(from: "   \t\n  ") == nil)
        #expect(SongCreditsPolicy.displayText(from: " ; / , 、 ") == nil)
        #expect(SongCreditsPolicy.displayText(from: "  Artist 3  ") == "Artist 3")
        #expect(SongCreditsPolicy.displayText(from: "Artist 3; Artist 4; artist 3;  ") == "Artist 3, Artist 4")
        #expect(SongCreditsPolicy.displayText(from: "Sun/Moon; Vale, Kieran; Vale, Mara") == "Sun/Moon, Vale, Kieran, Vale, Mara")
    }

    @Test("Tag joining preserves single-value commas and artist names")
    func tagJoining() {
        #expect(SongCreditsPolicy.joinedTagValues(["  ", ";", "/"]) == nil)
        #expect(SongCreditsPolicy.joinedTagValues(["Vale, Kieran"]) == "Vale, Kieran")
        #expect(SongCreditsPolicy.joinedTagValues(["Mira Sol", "  ", "mira sol", "Kieran Vale"]) == "Mira Sol; Kieran Vale")
        #expect(SongCreditsPolicy.joinedTagValues(["Sun/Moon"]) == "Sun/Moon")
    }

    @Test("Song lyricist and composer survive JSON and SQLite catalog persistence without growing Song stride")
    func persistenceAndLegacyCompatibility() throws {
        #expect(MemoryLayout<Song>.stride <= 64)

        let legacyJSON = Data(#"{"isFileInspectionComplete":true,"composer":"Kieran Vale"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(SongContentMetadata.self, from: legacyJSON)
        #expect(decodedLegacy.composer == "Kieran Vale")
        #expect(decodedLegacy.lyricist == nil)

        var song = Song(
            id: "credits-song",
            title: "Harbor Lights",
            artistName: "Harbor Band",
            duration: 210,
            fileFormat: .flac,
            filePath: "/music/harbor-lights.flac",
            sourceID: "local"
        )
        song.composer = "  Artist 3 ; Artist 4 ; artist 3 "
        song.lyricist = " Artist 5 ; Artist 6 ; artist 5 "
        #expect(song.displayComposer == "Artist 3, Artist 4")
        #expect(song.displayLyricist == "Artist 5, Artist 6")

        let jsonRoundTrip = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(song))
        #expect(jsonRoundTrip.composer == song.composer)
        #expect(jsonRoundTrip.lyricist == song.lyricist)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalog = try LibraryCatalog(path: directory.appendingPathComponent("library.sqlite").path)
        try catalog.apply(upserts: [song])
        let restored = try #require(try catalog.song(id: song.id))
        #expect(restored == song)
        #expect(restored.composer == song.composer)
        #expect(restored.lyricist == song.lyricist)
        #expect(restored.displayComposer == "Artist 3, Artist 4")
        #expect(restored.displayLyricist == "Artist 5, Artist 6")
    }

    @Test("Rescan merge adopts new server credits, preserves prior values when omitted, and protects CUE tracks")
    func rescanMergeAndCueProtection() {
        var existing = Song(
            id: "srv-1",
            title: "Night Signal",
            artistName: "Signal Ensemble",
            duration: 195,
            fileFormat: .flac,
            filePath: "/songs/srv-1.flac",
            sourceID: "navidrome",
            revision: "v1"
        )
        var incoming = existing
        incoming.composer = "Artist 3, Artist 4"
        incoming.lyricist = "Artist 5"

        let adopted = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
        #expect(adopted.composer == "Artist 3, Artist 4")
        #expect(adopted.lyricist == "Artist 5")
        #expect(adopted.artistName == "Signal Ensemble")

        var incomingWithoutCredits = existing
        incomingWithoutCredits.contentMetadata = nil
        let preserved = ServerSongCatalogMergePolicy.merged(existing: adopted, incoming: incomingWithoutCredits)
        #expect(preserved.composer == "Artist 3, Artist 4")
        #expect(preserved.lyricist == "Artist 5")

        existing.userMetadataEditedAt = Date()
        existing.composer = "Custom Composer"
        let userMerged = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: incoming)
        #expect(userMerged.composer == "Custom Composer")
        #expect(userMerged.lyricist == "Artist 5")
        for custom in ["Custom Composer", nil] {
            existing.composer = custom
            let refreshed = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
            let television = TVScanPipelinePolicy.reconciledSkeleton(existing: existing, candidate: incoming)
            for result in [refreshed, television] {
                #expect(result.composer == custom)
                #expect(result.lyricist == "Artist 5")
            }
        }

        var cueTrack = Song(
            id: "cue-1",
            title: "Track 01",
            fileFormat: .flac,
            filePath: "Album.flac",
            sourceID: "local",
            cueSheetPath: "Album.cue",
            cueStartTime: 0
        )
        let wholeImage = SongContentMetadata(releaseType: "album", composer: "Image Composer", lyricist: "Image Lyricist")
        let mergedCue = SongContentMetadata.mergingTrackMetadata(for: cueTrack, incoming: wholeImage)
        #expect(mergedCue?.composer == nil)
        #expect(mergedCue?.lyricist == nil)
        #expect(mergedCue?.releaseType == "album")

        cueTrack.lyricist = "Track Lyricist"
        let keptCue = SongContentMetadata.mergingTrackMetadata(for: cueTrack, incoming: wholeImage)
        #expect(keptCue?.lyricist == "Track Lyricist")
    }
}
