import Foundation
import Testing
@testable import PrimuseKit

@Suite("CustomArtistScrapePolicy")
struct CustomArtistScrapePolicyTests {
    private let sampleMBID = "a74b1b7f-71a5-4011-9441-d0b5e4122711"

    @Test("Field fallback paths pick first non-empty localized biography and portrait")
    func fieldFallbackPathsPickFirstNonEmptyValue() throws {
        let json = Data(#"""
        {
          "artists": [
            {
              "strArtist": "Radiohead",
              "strMusicBrainzID": "a74b1b7f-71a5-4011-9441-d0b5e4122711",
              "strBiographyCN": "   ",
              "strBiographyEN": "English rock band from Oxfordshire.",
              "strArtistThumb": "",
              "strArtistWideThumb": "https://r2.theaudiodb.com/images/media/artist/thumb/rh.jpg",
              "strArtistLogo": "https://r2.theaudiodb.com/images/media/artist/logo/rh.png",
              "strCountry": "Abingdon, Oxfordshire, England",
              "intFormedYear": "1985",
              "strWebsite": "radiohead.com"
            }
          ]
        }
        """#.utf8)

        let rule = ScraperJSONRule(
            path: "artists",
            fields: [
                "name": .init(path: "strArtist"),
                "mbid": .init(path: "strMusicBrainzID"),
                "biography": .init(paths: ["strBiographyCN", "strBiographyEN"]),
                "portraitUrl": .init(paths: ["strArtistThumb", "strArtistWideThumb"]),
                "logoUrl": .init(path: "strArtistLogo"),
                "origin": .init(path: "strCountry"),
                "beginYear": .init(path: "intFormedYear"),
                "websiteUrl": .init(path: "strWebsite"),
            ],
            array: true
        )
        let parsed = try rule.parse(json)
        let result = try #require(CustomArtistScrapePolicy.parse(
            parsedJSON: parsed,
            sourceID: "theaudiodb",
            sourceName: "TheAudioDB",
            expectedName: "Radiohead",
            expectedMBID: sampleMBID,
            endpointURL: URL(string: "https://www.theaudiodb.com/api/v1/json/key/search.php")!,
            allowedAssetHosts: ["*.theaudiodb.com"]
        ))

        #expect(result.biography == "English rock band from Oxfordshire.")
        #expect(result.portraitURL?.absoluteString == "https://r2.theaudiodb.com/images/media/artist/thumb/rh.jpg")
        #expect(result.logoURL?.absoluteString == "https://r2.theaudiodb.com/images/media/artist/logo/rh.png")
        #expect(result.origin == "Abingdon, Oxfordshire, England")
        #expect(result.lifeSpan?.beginYear == "1985")
        #expect(result.links.first?.kind == .officialHomepage)
        #expect(result.links.first?.url.absoluteString == "https://radiohead.com")
    }

    @Test("fanartArtist native JSON rule parses and ranks HD logo and portrait")
    func fanartArtistRuleParsesArtwork() throws {
        let data = Data(#"""
        {
          "mbid_id": "a74b1b7f-71a5-4011-9441-d0b5e4122711",
          "artistthumb": [
            {"url": "http://assets.fanart.tv/fanart/music/rh/thumb-low.jpg", "likes": "2"},
            {"url": "http://assets.fanart.tv/fanart/music/rh/thumb-high.jpg", "likes": "15"}
          ],
          "hdmusiclogo": [
            {"url": "https://assets.fanart.tv/fanart/music/rh/logo.png", "likes": "9", "lang": "en"}
          ]
        }
        """#.utf8)

        let rule = ScraperJSONRule(format: .fanartArtist)
        let parsed = try rule.parse(data, externalID: sampleMBID)
        let result = try #require(CustomArtistScrapePolicy.parse(
            parsedJSON: parsed,
            sourceID: "custom-fanart",
            sourceName: "Fanart Custom",
            expectedName: "Radiohead",
            expectedMBID: sampleMBID,
            queriedByMBID: true,
            endpointURL: URL(string: "https://webservice.fanart.tv/v3/music/\(sampleMBID)")!,
            allowedAssetHosts: ["assets.fanart.tv"]
        ))

        #expect(result.portraitURL?.absoluteString == "https://assets.fanart.tv/fanart/music/rh/thumb-high.jpg")
        #expect(result.logoURL?.absoluteString == "https://assets.fanart.tv/fanart/music/rh/logo.png")
    }

    @Test("Rejects unauthorized asset hosts and mismatched artist search results")
    func enforcesAssetHostAllowlistAndArtistIdentity() throws {
        let endpoint = URL(string: "https://api.artist-source.example/v1/artist")!

        // Unauthorized host rejected; endpoint host and wildcard asset host accepted.
        #expect(CustomArtistScrapePolicy.authorizedAssetURL(
            "https://evil.attacker.example/portrait.jpg",
            endpointURL: endpoint,
            allowedAssetHosts: ["*.cdn.artist-source.example"],
            trustDomains: []
        ) == nil)
        #expect(CustomArtistScrapePolicy.authorizedAssetURL(
            "https://img.cdn.artist-source.example/portrait.jpg",
            endpointURL: endpoint,
            allowedAssetHosts: ["*.cdn.artist-source.example"],
            trustDomains: []
        ) != nil)
        #expect(CustomArtistScrapePolicy.authorizedAssetURL(
            "https://evil.example/portrait.jpg",
            endpointURL: endpoint,
            allowedAssetHosts: ["*"],
            trustDomains: []
        ) == nil)

        // Search array with wrong artist name must not match.
        let wrongArray: [[String: Any]] = [
            ["name": "Radiohead Tribute Band", "portraitUrl": "https://api.artist-source.example/wrong.jpg"]
        ]
        #expect(CustomArtistScrapePolicy.parse(
            parsedJSON: wrongArray,
            sourceID: "s1",
            sourceName: "Source 1",
            expectedName: "Radiohead",
            endpointURL: endpoint
        ) == nil)

        // Matching candidate in array is selected accurately.
        let mixedArray: [[String: Any]] = [
            ["name": "Radiohead Tribute Band", "portraitUrl": "https://api.artist-source.example/wrong.jpg"],
            ["name": "Radiohead", "portraitUrl": "https://api.artist-source.example/right.jpg"],
        ]
        let matched = try #require(CustomArtistScrapePolicy.parse(
            parsedJSON: mixedArray,
            sourceID: "s1",
            sourceName: "Source 1",
            expectedName: "Radiohead",
            endpointURL: endpoint
        ))
        #expect(matched.portraitURL?.absoluteString == "https://api.artist-source.example/right.jpg")
    }

    @Test("Merging fills missing profile facts without overwriting existing MusicBrainz fields")
    func mergingPreservesExistingAndFillsMissing() {
        let existing = ArtistMetadataRecord(
            id: "artist|radiohead",
            artistName: "Radiohead",
            musicBrainzID: sampleMBID,
            origin: "Abingdon",
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let custom = CustomArtistScrapeResult(
            sourceID: "theaudiodb",
            sourceName: "TheAudioDB",
            biography: "Alternative rock band.",
            entityType: .group,
            origin: "United Kingdom",
            lifeSpan: ArtistLifeSpan(begin: "1985"),
            members: [ArtistRelation(mbid: "", name: "Thom Yorke", kind: .member)]
        )
        let merged = CustomArtistScrapePolicy.merging(
            base: existing,
            custom: custom,
            recordID: "artist|radiohead",
            artistName: "Radiohead",
            now: Date(timeIntervalSince1970: 200)
        )

        #expect(merged.origin == "Abingdon")
        #expect(merged.entityType == .group)
        #expect(merged.lifeSpan?.beginYear == "1985")
        #expect(merged.members.map(\.name) == ["Thom Yorke"])
        #expect(merged.customBiography == "Alternative rock band.")
        #expect(merged.customBiographySourceName == "TheAudioDB")
        #expect(merged.hasVisibleProfile)
    }

    @Test("Custom scraper cache IDs are distinct from Fanart.tv, Wikimedia, and Apple Music")
    func cacheIDsAreDistinct() {
        let ids: Set<String> = [
            ArtistArtworkResolutionPolicy.appleMusicCacheID(artistID: "a1"),
            ArtistArtworkResolutionPolicy.wikimediaCacheID(artistID: "a1"),
            ArtistArtworkResolutionPolicy.fanartCacheID(artistID: "a1"),
            ArtistArtworkResolutionPolicy.fanartLogoCacheID(artistID: "a1"),
            ArtistArtworkResolutionPolicy.customScraperCacheID(artistID: "a1"),
            ArtistArtworkResolutionPolicy.customScraperLogoCacheID(artistID: "a1"),
        ]
        #expect(ids.count == 6)
    }
}
