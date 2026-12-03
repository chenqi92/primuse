import Foundation
import Testing
@testable import PrimuseKit

struct ArtistMetadataTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    @Test func matchingArtistIDsPrefersPrimaryNamesAndFallsBackToAliases() {
        let primaryData = json(#"""
        {"artists":[
          {"id":"11111111-1111-1111-1111-111111111111","name":"Nirvana","aliases":[{"name":"Nirvana US"}]},
          {"id":"22222222-2222-2222-2222-222222222222","name":"Nirvana","disambiguation":"UK band"},
          {"id":"33333333-3333-3333-3333-333333333333","name":"Other","aliases":[{"name":"Nirvana"}]}
        ]}
        """#)
        let candidates = ArtistMetadataPolicy.artistCandidates(fromSearch: primaryData)
        #expect(ArtistMetadataPolicy.matchingArtistIDs(name: "Nirvana", in: candidates) == [
            "11111111-1111-1111-1111-111111111111",
            "22222222-2222-2222-2222-222222222222",
        ])

        let aliasOnlyData = json(#"""
        {"artists":[
          {"id":"44444444-4444-4444-4444-444444444444","name":"周杰倫","aliases":[{"name":"Jay Chou"},{"name":"周杰伦"}]}
        ]}
        """#)
        let aliasCandidates = ArtistMetadataPolicy.artistCandidates(fromSearch: aliasOnlyData)
        #expect(ArtistMetadataPolicy.matchingArtistIDs(name: "Jay Chou", in: aliasCandidates) == [
            "44444444-4444-4444-4444-444444444444",
        ])
    }

    @Test func albumCrossCheckDisambiguatesTwinArtistsAndRejectsTies() {
        let us = "11111111-1111-1111-1111-111111111111"
        let uk = "22222222-2222-2222-2222-222222222222"
        let releaseGroupData = json(#"""
        {"release-groups":[
          {"id":"g1","title":"Nevermind","artist-credit":[{"name":"Nirvana","artist":{"id":"11111111-1111-1111-1111-111111111111","name":"Nirvana"}}]},
          {"id":"g2","title":"Nevermind (Live)","artist-credit":[{"name":"Nirvana","artist":{"id":"11111111-1111-1111-1111-111111111111","name":"Nirvana"}}]},
          {"id":"g3","title":"Different Album","artist-credit":[{"name":"Nirvana","artist":{"id":"22222222-2222-2222-2222-222222222222","name":"Nirvana"}}]}
        ]}
        """#)
        let confirmed = ArtistMetadataPolicy.releaseGroupArtistIDs(
            fromSearch: releaseGroupData,
            matchingAlbumTitle: "Nevermind",
            artistName: "Nirvana"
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
            .init(title: "In Utero", year: 1993),
            .init(title: "in utero (Deluxe Edition)", year: 2013),
            .init(title: "MTV Unplugged in New York", year: 1994),
            .init(title: "Nevermind", year: 1991),
        ]
        let picked = ArtistMetadataPolicy.representativeAlbumTitles(from: albums, limit: 3)
        #expect(picked == ["MTV Unplugged in New York", "Nevermind", "In Utero"])
    }

    @Test func parsesStructuredArtistProfileMembersAndExcludesBandcampStoreLink() throws {
        let detailData = json(#"""
        {
          "id": "5b11f4ce-a62d-471e-81fc-a69a8278c7da",
          "name": "Nirvana",
          "type": "Group",
          "country": "US",
          "begin-area": {"name": "Aberdeen"},
          "area": {"name": "United States"},
          "disambiguation": "90s US grunge band",
          "life-span": {"begin": "1987-01", "end": "1994-04-05", "ended": true},
          "aliases": [
            {"name": "Nirvana", "primary": true},
            {"name": "ニルヴァーナ", "primary": true},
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
              "artist": {"id": "aaaa1111-1111-1111-1111-111111111111", "name": "Kurt Cobain"}
            },
            {
              "type": "member of band",
              "direction": "backward",
              "begin": "1990",
              "end": "1994",
              "ended": true,
              "attributes": ["drums"],
              "artist": {"id": "bbbb2222-2222-2222-2222-222222222222", "name": "Dave Grohl"}
            },
            {
              "type": "member of band",
              "direction": "forward",
              "ended": false,
              "attributes": [],
              "artist": {"id": "cccc3333-3333-3333-3333-333333333333", "name": "Supergroup"}
            },
            {"type": "wikidata", "url": {"resource": "https://www.wikidata.org/wiki/Q11649"}},
            {"type": "official homepage", "url": {"resource": "https://www.nirvana.com"}},
            {"type": "bandcamp", "url": {"resource": "https://nirvana.bandcamp.com"}},
            {"type": "discogs", "url": {"resource": "https://www.discogs.com/artist/125246"}}
          ]
        }
        """#)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let profile = try #require(ArtistMetadataPolicy.parseArtistProfile(
            fromDetail: detailData,
            recordID: "artist:nirvana",
            fallbackName: "Nirvana",
            updatedAt: now
        ))

        #expect(profile.musicBrainzID == "5b11f4ce-a62d-471e-81fc-a69a8278c7da")
        #expect(profile.wikidataID == "Q11649")
        #expect(profile.entityType == .group)
        #expect(profile.countryCode == "US")
        #expect(profile.origin == "Aberdeen, United States")
        #expect(profile.lifeSpan?.beginYear == "1987")
        #expect(profile.lifeSpan?.endYear == "1994")
        #expect(profile.lifeSpan?.ended == true)
        #expect(profile.aliases == ["ニルヴァーナ"])
        #expect(profile.members.map(\.name) == ["Kurt Cobain", "Dave Grohl"])
        #expect(profile.members.first?.attributes == ["guitar", "lead vocals"])
        #expect(profile.memberOf.map(\.name) == ["Supergroup"])

        let linkKinds = Set(profile.links.map(\.kind))
        #expect(linkKinds == [.officialHomepage, .discogs, .wikidata, .musicBrainz])
        #expect(!profile.links.contains { $0.url.absoluteString.contains("bandcamp.com") })
    }

    @Test func artistDetailURLValidatesUUIDFormatAndOmitsNonCC0TagsAndGenres() throws {
        let url = try #require(ArtistMetadataPolicy.artistDetailURL(mbid: "5b11f4ce-a62d-471e-81fc-a69a8278c7da"))
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let inc = try #require(query.first(where: { $0.name == "inc" })?.value)
        let incParts = Set(inc.split(separator: "+").map(String.init))
        #expect(incParts == ["artist-rels", "url-rels", "aliases"])
        #expect(!incParts.contains("tags"))
        #expect(!incParts.contains("genres"))
        #expect(ArtistMetadataPolicy.artistDetailURL(mbid: "not-a-uuid") == nil)
    }

    @Test func wikipediaArticleURLBuildsSafeHTTPSLink() throws {
        let article = WikipediaInsightPolicy.Article(site: "en", title: "AC/DC (band)", variant: nil)
        let url = try #require(ArtistMetadataPolicy.wikipediaArticleURL(for: article))
        #expect(url.absoluteString == "https://en.wikipedia.org/wiki/AC%2FDC_(band)")
        #expect(ArtistMetadataPolicy.wikipediaArticleURL(for: .init(site: "evil.com/x", title: "Test", variant: nil)) == nil)
    }

    @Test func fetchGateAllowsLowDataModeWhileBlockingDisabledOfflineAndUnavailable() {
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: false,
            isOfflineMode: false,
            isNetworkUnavailable: false,
            isConstrainedNetwork: false
        ) == .blocked(.disabled))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: false,
            isOfflineMode: false,
            isNetworkUnavailable: false,
            isConstrainedNetwork: true
        ) == .blocked(.disabled))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true,
            isOfflineMode: true,
            isNetworkUnavailable: false,
            isConstrainedNetwork: true
        ) == .blocked(.offlineMode))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true,
            isOfflineMode: false,
            isNetworkUnavailable: true,
            isConstrainedNetwork: true
        ) == .blocked(.networkUnavailable))
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true,
            isOfflineMode: false,
            isNetworkUnavailable: false,
            isConstrainedNetwork: true
        ) == .allowed)
        #expect(ArtistMetadataPolicy.fetchGate(
            isFeatureEnabled: true,
            isOfflineMode: false,
            isNetworkUnavailable: false,
            isConstrainedNetwork: false
        ) == .allowed)
    }
}
