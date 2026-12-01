import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scraper stage routing and UTF-8 preview policy")
struct ScraperStageRoutingPolicyTests {
    @Test("Skips direct lyrics and lyrics-only custom configs when lyrics are not needed")
    func skipsLyricsOnlySourcesWithoutLyricsNeed() {
        #expect(!ScraperStageRoutingPolicy.shouldIncludeSource(
            needsMetadata: true,
            needsCover: true,
            needsLyrics: false,
            usesDirectLyricsLookup: true,
            isLyricsOnlyCustom: false
        ))
        #expect(!ScraperStageRoutingPolicy.shouldIncludeSource(
            needsMetadata: true,
            needsCover: false,
            needsLyrics: false,
            usesDirectLyricsLookup: false,
            isLyricsOnlyCustom: true
        ))
        #expect(ScraperStageRoutingPolicy.shouldIncludeSource(
            needsMetadata: false,
            needsCover: false,
            needsLyrics: true,
            usesDirectLyricsLookup: true,
            isLyricsOnlyCustom: true
        ))
    }

    @Test("Identifies over-declared LRCLIB/AMLL custom configs and lyrics-only capabilities")
    func identifiesLyricsOnlyCustomConfigs() {
        #expect(ScraperStageRoutingPolicy.isLyricsOnlyCustomConfig(
            capabilities: ["lyrics", "lyricsWordLevel"],
            endpointURLs: ["https://custom.example.org/lyrics"]
        ))
        #expect(ScraperStageRoutingPolicy.isLyricsOnlyCustomConfig(
            capabilities: ["metadata", "lyrics"],
            endpointURLs: [
                "https://lrclib.net/api/search",
                "https://lrclib.net/api/get/{{id}}",
            ]
        ))
        #expect(ScraperStageRoutingPolicy.isLyricsOnlyCustomConfig(
            capabilities: ["metadata", "lyrics"],
            endpointURLs: ["https://api.amll.dev/v1/search"]
        ))
        #expect(!ScraperStageRoutingPolicy.isLyricsOnlyCustomConfig(
            capabilities: ["metadata", "cover", "lyrics"],
            endpointURLs: ["https://music.163.com/api/search/get"]
        ))
    }

    @Test("Skips custom metadata search when rules cannot produce any requested tag field")
    func checksMetadataFieldProducibility() {
        let searchOnlyIdentity = ScraperJSONRule(
            format: .json,
            path: "data",
            fields: [
                "id": .init(path: "id"),
                "title": .init(path: "trackName"),
                "artist": .init(path: "artistName"),
                "album": .init(path: "albumName"),
                "durationMs": .init(path: "duration", scale: 1000),
            ],
            array: true
        )
        #expect(!ScraperStageRoutingPolicy.canProduceAnyMetadataField(
            [.year, .genre, .albumArtist, .disc, .track],
            searchRule: searchOnlyIdentity,
            detailRule: nil,
            hasLiveDetailEndpoint: false
        ))
        #expect(ScraperStageRoutingPolicy.canProduceAnyMetadataField(
            [.album],
            searchRule: searchOnlyIdentity,
            detailRule: nil,
            hasLiveDetailEndpoint: false
        ))
        let richDetail = ScraperJSONRule(
            format: .json,
            fields: ["albumArtist": .init(path: "albumArtist"), "genres": .init(path: "genres")]
        )
        #expect(ScraperStageRoutingPolicy.canProduceAnyMetadataField(
            [.albumArtist],
            searchRule: searchOnlyIdentity,
            detailRule: richDetail,
            hasLiveDetailEndpoint: true
        ))
    }

    @Test("Response preview truncates multibyte Chinese and emoji cleanly without '?' or replacement characters")
    func responsePreviewTruncatesOnCharacterBoundary() {
        let chinese = String(repeating: "夜曲周杰伦专辑十一月的萧邦", count: 30)
        let raw = Data(chinese.utf8)

        // Slicing raw bytes at 200 cuts mid-UTF-8 scalar (200 % 3 == 2), where String(data:encoding:.utf8) fails.
        #expect(String(data: raw.prefix(200), encoding: .utf8) == nil)

        let preview = ScraperStageRoutingPolicy.responsePreview(raw, maxCharacters: 65)
        #expect(!preview.isEmpty)
        #expect(preview != "?")
        #expect(!preview.contains("\u{FFFD}"))
        #expect(preview.hasSuffix("…"))
        #expect(preview.count == 66)

        // Even when upstream bytes end mid-scalar, trailing partial UTF-8 bytes are trimmed cleanly.
        let cutMidCharacter = Data(raw.prefix(200))
        let trimmedPreview = ScraperStageRoutingPolicy.responsePreview(cutMidCharacter, maxCharacters: 200)
        #expect(trimmedPreview != "?")
        #expect(!trimmedPreview.contains("\u{FFFD}"))
        #expect(trimmedPreview.hasPrefix("夜曲周杰伦"))
    }
}
