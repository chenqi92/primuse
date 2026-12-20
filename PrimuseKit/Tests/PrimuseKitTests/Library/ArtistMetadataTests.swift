import Foundation
import Testing
@testable import PrimuseKit

struct ArtistMetadataTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    @Test func matchingArtistIDsPrefersPrimaryNamesAndFallsBackToAliases() {
        let primaryData = json(#"""
        {"artists":[
          {"id":"11111111-1111-1111-1111-111111111111","name":"Testora","aliases":[{"name":"Testora US"}]},
          {"id":"22222222-2222-2222-2222-222222222222","name":"Testora","disambiguation":"UK band"},
          {"id":"33333333-3333-3333-3333-333333333333","name":"Other","aliases":[{"name":"Testora"}]}
        ]}
        """#)
        let candidates = ArtistMetadataPolicy.artistCandidates(fromSearch: primaryData)
        #expect(ArtistMetadataPolicy.matchingArtistIDs(name: "Testora", in: candidates) == [
            "11111111-1111-1111-1111-111111111111",
            "22222222-2222-2222-2222-222222222222",
        ])

        let aliasOnlyData = json(#"""
        {"artists":[
          {"id":"44444444-4444-4444-4444-444444444444","name":"陳試聲","aliases":[{"name":"Sean Tester"},{"name":"陈试声"}]}
        ]}
        """#)
        let aliasCandidates = ArtistMetadataPolicy.artistCandidates(fromSearch: aliasOnlyData)
        #expect(ArtistMetadataPolicy.matchingArtistIDs(name: "Sean Tester", in: aliasCandidates) == [
            "44444444-4444-4444-4444-444444444444",
        ])
    }

    @Test func albumCrossCheckDisambiguatesTwinArtistsAndRejectsTies() {
        let us = "11111111-1111-1111-1111-111111111111"
        let uk = "22222222-2222-2222-2222-222222222222"
        let releaseGroupData = json(#"""
        {"release-groups":[
          {"id":"g1","title":"Sample Days","artist-credit":[{"name":"Testora","artist":{"id":"11111111-1111-1111-1111-111111111111","name":"Testora"}}]},
          {"id":"g2","title":"Sample Days (Live)","artist-credit":[{"name":"Testora","artist":{"id":"11111111-1111-1111-1111-111111111111","name":"Testora"}}]},
          {"id":"g3","title":"Different Album","artist-credit":[{"name":"Testora","artist":{"id":"22222222-2222-2222-2222-222222222222","name":"Testora"}}]}
        ]}
        """#)
        let confirmed = ArtistMetadataPolicy.releaseGroupArtistIDs(
            fromSearch: releaseGroupData,
            matchingAlbumTitle: "Sample Days",
            artistName: "Testora"
        )
        #expect(confirmed == [us])
        #expect(ArtistMetadataPolicy.disambiguatedArtistID(
            candidateIDs: [us, uk],
            confirmedIDsByAlbum: [confirmed]
        ) == us)

        #expect(ArtistMetadataPolicy.disambiguatedArtistID(
            candidateIDs: [us, uk],
            confirmedIDsByAlbum: [[us], [uk]]
        ) == nil)
        #expect(ArtistMetadataPolicy.disambiguatedArtistID(
            candidateIDs: [us, uk],
            confirmedIDsByAlbum: [[]]
        ) == nil)
    }

    @Test func representativeAlbumTitlesDeduplicatesAndPrefersDistinctiveNames() {
        let albums: [LibraryInsightSubject.AlbumReference] = [
            .init(title: " ", year: nil),
            .init(title: "Unknown Album", year: nil),
            .init(title: "OK", year: 1995),
            .init(title: "In Sample", year: 1993),
            .init(title: "in sample (Deluxe Edition)", year: 2013),
            .init(title: "Unplugged in Paper Harbor", year: 1994),
            .init(title: "Sample Days", year: 1991),
        ]
        let picked = ArtistMetadataPolicy.representativeAlbumTitles(from: albums, limit: 3)
        #expect(picked == ["Unplugged in Paper Harbor", "Sample Days", "In Sample"])
    }

    @Test func parsesStructuredArtistProfileMembersAndExcludesBandcampStoreLink() throws {
        let detailData = json(#"""
        {
          "id": "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
          "name": "Testora",
          "type": "Group",
          "country": "US",
          "begin-area": {"name": "Aberdeen"},
          "area": {"name": "United States"},
          "disambiguation": "90s US grunge band",
          "life-span": {"begin": "1987-01", "end": "1994-04-05", "ended": true},
          "aliases": [
            {"name": "Testora", "primary": true},
            {"name": "テストラ", "primary": true},
            {"name": "Old Name", "ended": true}
          ],
          "relations": [
            {
              "type": "member of band",
              "direction": "backward",
              "begin": "1987",
              "end": "1994",
              "ended": true,
              "attributes": ["guitar", "lead vocals", "original"],
              "artist": {"id": "aaaa1111-1111-1111-1111-111111111111", "name": "Kieran Vale"}
            },
            {
              "type": "member of band",
              "direction": "backward",
              "begin": "1990",
              "end": "1994",
              "ended": true,
              "attributes": ["drums"],
              "artist": {"id": "bbbb2222-2222-2222-2222-222222222222", "name": "Mira Sol"}
            },
            {
              "type": "member of band",
              "direction": "forward",
              "ended": false,
              "attributes": [],
              "artist": {"id": "cccc3333-3333-3333-3333-333333333333", "name": "Supergroup"}
            },
            {"type": "wikidata", "url": {"resource": "https://www.wikidata.org/wiki/Q4115189"}},
            {"type": "official homepage", "url": {"resource": "https://www.testora.example"}},
            {"type": "bandcamp", "url": {"resource": "https://testora.bandcamp.com"}},
            {"type": "discogs", "url": {"resource": "https://www.discogs.com/artist/100001"}}
          ]
        }
        """#)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let profile = try #require(ArtistMetadataPolicy.parseArtistProfile(
            fromDetail: detailData,
            recordID: "artist:testora",
            fallbackName: "Testora",
            updatedAt: now
        ))

        #expect(profile.musicBrainzID == "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d")
        #expect(profile.wikidataID == "Q4115189")
        #expect(profile.entityType == .group)
        #expect(profile.countryCode == "US")
        #expect(profile.origin == "Aberdeen, United States")
        #expect(profile.lifeSpan?.beginYear == "1987")
        #expect(profile.lifeSpan?.endYear == "1994")
        #expect(profile.lifeSpan?.ended == true)
        #expect(profile.aliases == ["テストラ"])
        #expect(profile.members.map(\.name) == ["Kieran Vale", "Mira Sol"])
        #expect(profile.members.first?.attributes == ["guitar", "lead vocals"])
        #expect(profile.memberOf.map(\.name) == ["Supergroup"])

        let linkKinds = Set(profile.links.map(\.kind))
        #expect(linkKinds == [.officialHomepage, .discogs, .wikidata, .musicBrainz])
        #expect(!profile.links.contains { $0.url.absoluteString.contains("bandcamp.com") })
    }

    @Test func artistDetailURLValidatesUUIDFormatAndOmitsNonCC0TagsAndGenres() throws {
        let url = try #require(ArtistMetadataPolicy.artistDetailURL(mbid: "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"))
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let inc = try #require(query.first(where: { $0.name == "inc" })?.value)
        let incParts = Set(inc.split(separator: "+").map(String.init))
        #expect(incParts == ["artist-rels", "url-rels", "aliases"])
        #expect(!incParts.contains("tags"))
        #expect(!incParts.contains("genres"))
        #expect(ArtistMetadataPolicy.artistDetailURL(mbid: "not-a-uuid") == nil)
    }

    @Test func wikipediaArticleURLBuildsSafeHTTPSLink() throws {
        let article = WikipediaInsightPolicy.Article(site: "en", title: "XY/ZW (band)", variant: nil)
        let url = try #require(ArtistMetadataPolicy.wikipediaArticleURL(for: article))
        #expect(url.absoluteString == "https://en.wikipedia.org/wiki/XY%2FZW_(band)")
        #expect(ArtistMetadataPolicy.wikipediaArticleURL(for: .init(site: "evil.com/x", title: "Test", variant: nil)) == nil)
    }

    @Test func recordsCachedBeforePortraitsDecodeAndPortraitRoundTrips() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = json(#"""
        {"id":"artist:testora","artistName":"Testora","musicBrainzID":"0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
         "aliases":[],"relations":[],"links":[{"kind":"musicBrainz","url":"https://musicbrainz.org/artist/0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d"}],
         "updatedAt":"2026-01-01T00:00:00Z"}
        """#)
        var record = try decoder.decode(ArtistMetadataRecord.self, from: legacy)
        #expect(record.portrait == nil)
        #expect(record.links.map(\.kind) == [.musicBrainz])

        record.portrait = ArtistCommonsPortrait(
            fileTitle: "File:Sample portrait.jpg",
            imageURL: try #require(URL(string: "https://upload.wikimedia.org/wikipedia/commons/a/ab/Sample_portrait.jpg")),
            descriptionURL: try #require(URL(string: "https://commons.wikimedia.org/wiki/File:Sample_portrait.jpg")),
            author: "Sample Photographer",
            licenseName: "CC BY-SA 4.0",
            licenseURL: URL(string: "https://creativecommons.org/licenses/by-sa/4.0")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        #expect(try decoder.decode(ArtistMetadataRecord.self, from: encoder.encode(record)) == record)
    }

    @Test func fetchGateBlocksDisabledOfflineAndUnavailable() {
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: false, isOfflineMode: false, isNetworkUnavailable: false
        ) == .blocked(.disabled))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true, isOfflineMode: true, isNetworkUnavailable: false
        ) == .blocked(.offlineMode))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true, isOfflineMode: false, isNetworkUnavailable: true
        ) == .blocked(.networkUnavailable))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true, isOfflineMode: false, isNetworkUnavailable: false
        ) == .allowed)
    }
}
