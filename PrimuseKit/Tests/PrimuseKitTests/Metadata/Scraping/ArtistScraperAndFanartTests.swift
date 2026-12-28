import Foundation
import Testing
@testable import PrimuseKit

@Suite("Artist Fanart.tv BYOK and Custom Scraper Policy")
struct ArtistScraperAndFanartTests {
    @Test("Fanart endpoint validates MBID and parser selects top-liked HD wordmark and portrait")
    func parsesFanartAssetsAndEnforcesHostAllowlist() throws {
        #expect(ArtistFanartPolicy.endpointURL(mbid: "not-a-uuid") == nil)
        let validURL = try #require(ArtistFanartPolicy.endpointURL(mbid: "0383dadf-2a4e-4d10-a46a-e9e041da8eb3"))
        #expect(validURL.absoluteString == "https://webservice.fanart.tv/v3/music/0383dadf-2a4e-4d10-a46a-e9e041da8eb3")

        let payload = #"""
        {
            "name": "Queen",
            "mbid_id": "0383dadf-2a4e-4d10-a46a-e9e041da8eb3",
            "artistthumb": [
                {"url": "https://evil.example.com/spoof.jpg", "likes": "999"},
                {"url": "https://assets.fanart.tv/fanart/music/queen/thumb1.jpg", "likes": "5"},
                {"url": "https://assets.fanart.tv/fanart/music/queen/thumb2.jpg", "likes": "20"}
            ],
            "hdmusiclogo": [
                {"url": "https://assets.fanart.tv/fanart/music/queen/logo-de.png", "lang": "de", "likes": "50"},
                {"url": "https://assets.fanart.tv/fanart/music/queen/logo-en.png", "lang": "en", "likes": "12"}
            ],
            "musiclogo": [
                {"url": "https://assets.fanart.tv/fanart/music/queen/logo-sd.png", "lang": "en", "likes": "80"}
            ]
        }
        """#
        let parsed = try #require(ArtistFanartPolicy.parseAssets(from: Data(payload.utf8), preferredLanguage: "en-US"))
        #expect(parsed.artistName == "Queen")
        #expect(parsed.portraitURL?.absoluteString == "https://assets.fanart.tv/fanart/music/queen/thumb2.jpg")
        #expect(parsed.wordmarkURL?.absoluteString == "https://assets.fanart.tv/fanart/music/queen/logo-en.png")
    }

    @Test("PNG signature detection preserves transparent wordmarks without JPEG recompression")
    func validatesPNGSignature() {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        #expect(ArtistFanartPolicy.isPNGData(pngBytes))
        #expect(!ArtistFanartPolicy.isPNGData(jpegBytes))
    }

    @Test("ScraperJSONRule defaults format to .json, resolves fallback paths, and supports fanartArtist")
    func jsonRuleFallbacksAndFanartFormat() throws {
        let ruleJSON = #"""
        {
            "path": "data",
            "fields": {
                "biography": {"paths": ["bio_zh", "bio_en", "summary"]},
                "portraitURL": {"path": "avatar"}
            }
        }
        """#
        let rule = try JSONDecoder().decode(ScraperJSONRule.self, from: Data(ruleJSON.utf8))
        #expect(rule.format == .json)

        let body = #"""
        {
            "data": {
                "bio_zh": "",
                "bio_en": "Indie artist bio",
                "avatar": "https://cdn.example.com/a.jpg"
            }
        }
        """#
        let parsed = try #require(rule.parse(Data(body.utf8)) as? [String: Any])
        #expect(parsed["biography"] as? String == "Indie artist bio")
        #expect(parsed["portraitURL"] as? String == "https://cdn.example.com/a.jpg")

        let fanartRule = ScraperJSONRule(format: .fanartArtist)
        let fanartBody = #"""
        {
            "name": "Aimer",
            "mbid_id": "11111111-2222-3333-4444-555555555555",
            "artistthumb": [{"url": "https://assets.fanart.tv/fanart/music/aimer/t.jpg", "likes": "7"}],
            "musiclogo": [{"url": "https://assets.fanart.tv/fanart/music/aimer/l.png", "lang": "", "likes": "3"}]
        }
        """#
        let fanartParsed = try #require(fanartRule.parse(Data(fanartBody.utf8)) as? [String: Any])
        #expect(fanartParsed["portraitURL"] as? String == "https://assets.fanart.tv/fanart/music/aimer/t.jpg")
        #expect(fanartParsed["wordmarkURL"] as? String == "https://assets.fanart.tv/fanart/music/aimer/l.png")
    }

    @Test("Custom artist results merge complementary fields in priority order and verify identity")
    func mergesPriorityOrderedArtistResults() {
        let first = ArtistCustomScrapeResult(
            sourceID: "primary",
            artistName: "Artist",
            biography: "Primary bio",
            portraitURL: URL(string: "https://a.example.com/p.jpg"),
            aliases: ["Alias One"]
        )
        let second = ArtistCustomScrapeResult(
            sourceID: "secondary",
            artistName: "Artist",
            biography: "Secondary bio",
            origin: "Tokyo",
            wordmarkURL: URL(string: "https://b.example.com/logo.png"),
            aliases: ["alias one", "Alias Two"]
        )
        let merged = ArtistCustomScrapeResult.merge([first, second])
        #expect(merged?.biography == "Primary bio")
        #expect(merged?.origin == "Tokyo")
        #expect(merged?.portraitURL?.absoluteString == "https://a.example.com/p.jpg")
        #expect(merged?.wordmarkURL?.absoluteString == "https://b.example.com/logo.png")
        #expect(merged?.aliases == ["Alias One", "Alias Two"])

        #expect(ArtistCustomScrapeResult.matchesArtist(
            candidateName: "Daft Punk", candidateMBID: nil, expectedName: "daft-punk", expectedMBID: nil
        ))
        #expect(!ArtistCustomScrapeResult.matchesArtist(
            candidateName: "Other Band", candidateMBID: nil, expectedName: "Daft Punk", expectedMBID: nil
        ))
    }

    @Test("Wikimedia CC attribution shows only when Wikimedia Commons is the active portrait source")
    func portraitPrecedenceGatesWikimediaAttribution() {
        #expect(ArtistPortraitSource.showsWikimediaAttribution(available: [.wikimediaCommons, .borrowedSongCover]))
        #expect(!ArtistPortraitSource.showsWikimediaAttribution(available: [.fanartTV, .wikimediaCommons]))
        #expect(!ArtistPortraitSource.showsWikimediaAttribution(available: [.customScraper, .wikimediaCommons]))
        #expect(!ArtistPortraitSource.showsWikimediaAttribution(available: [.userOverride, .wikimediaCommons]))
    }
}
