import Foundation
import Testing
@testable import PrimuseKit

@Suite("SongStreamingLinks")
struct SongStreamingLinksTests {
    @Test("Search query omits empty or placeholder artists and normalizes separators")
    func searchQueryNormalization() {
        #expect(SongStreamingLinkPolicy.searchQuery(title: "   ", artist: "Someone") == nil)
        #expect(SongStreamingLinkPolicy.searchQuery(title: "  晴天  ", artist: nil) == "晴天")
        #expect(SongStreamingLinkPolicy.searchQuery(title: "晴天", artist: "未知艺术家") == "晴天")
        #expect(SongStreamingLinkPolicy.searchQuery(title: "晴天", artist: "Unknown Artist") == "晴天")
        #expect(
            SongStreamingLinkPolicy.searchQuery(title: "  千里之外 ", artist: " 周杰伦   费玉清 ")
                == "千里之外 周杰伦 费玉清"
        )
        #expect(
            SongStreamingLinkPolicy.searchQuery(title: "Thunderstruck", artist: "AC/DC")
                == "Thunderstruck AC/DC"
        )
    }

    @Test("All supported providers produce RFC 3986 safe search URLs")
    func providerSearchURLsEncodeReservedCharacters() {
        let title = "1+1 & #2 / ?"
        let artist = "AC/DC"

        for provider in SongStreamingProvider.allCases {
            let url = SongStreamingLinkPolicy.searchURL(for: provider, title: title, artist: artist)
            #expect(url != nil, "Expected URL for \(provider.rawValue)")
            let text = url?.absoluteString ?? ""
            #expect(text.hasPrefix("https://"))
            #expect(!text.contains(" "))
            #expect(!text.contains("+"))
            #expect(text.contains("1%2B1%20%26%20%232%20%2F%20%3F%20AC%2FDC"))
        }

        #expect(
            SongStreamingLinkPolicy.searchURL(for: .youtubeMusic, title: "Blue Bird", artist: "Ikimonogakari")?.absoluteString
                == "https://music.youtube.com/search?q=Blue%20Bird%20Ikimonogakari"
        )
        #expect(
            SongStreamingLinkPolicy.searchURL(for: .deezer, title: "Get Lucky", artist: "Daft Punk")?.absoluteString
                == "https://www.deezer.com/search/Get%20Lucky%20Daft%20Punk"
        )
        #expect(
            SongStreamingLinkPolicy.searchURL(for: .spotify, title: "Get Lucky", artist: "Daft Punk")?.absoluteString
                == "https://open.spotify.com/search/Get%20Lucky%20Daft%20Punk"
        )
        #expect(
            SongStreamingLinkPolicy.searchURL(for: .netease, title: "七里香", artist: "周杰伦")?.host
                == "music.163.com"
        )
        #expect(
            SongStreamingLinkPolicy.searchURL(for: .qqMusic, title: "七里香", artist: "周杰伦")?.host
                == "y.qq.com"
        )
    }

    @Test("Spotify app searches keep accented and reserved characters in a single search term")
    func spotifyAppSearch() {
        let url = SongStreamingLinkPolicy.searchURL(
            for: .spotify, title: "Charo / #1", artist: "Quique González", useSpotifyAppSearch: true
        )
        #expect(url?.absoluteString == "https://open.spotify.com/search/results/Charo%20%2F%20%231%20Quique%20Gonz%C3%A1lez")
    }

    @Test("Apple catalog search URL stays compatible with RequestQuota.appleCatalog")
    func appleCatalogSearchURLMatchesQuota() {
        let url = SongStreamingLinkPolicy.appleCatalogSearchURL(
            title: "夜曲",
            artist: "周杰伦",
            preferredRegion: "US"
        )
        #expect(url != nil)
        #expect(RequestQuota.appleCatalog(for: url!) != nil)
        #expect(url?.absoluteString.contains("country=TW") == true)

        let jpURL = SongStreamingLinkPolicy.appleCatalogSearchURL(
            title: "群青",
            artist: "YOASOBI 群青のうた",
            preferredRegion: "US"
        )
        #expect(jpURL?.absoluteString.contains("country=JP") == true)

        let cnURL = SongStreamingLinkPolicy.appleCatalogSearchURL(
            title: "夜曲",
            artist: "周杰伦",
            preferredRegion: "CN"
        )
        #expect(cnURL?.absoluteString.contains("country=CN") == true)
    }

    @Test("Apple Music direct URL sanitizer strips tracking parameters and rejects unsafe hosts")
    func sanitizeAppleMusicDirectURLs() {
        let cleaned = SongStreamingLinkPolicy.sanitizedAppleMusicDirectURL(
            "https://itunes.apple.com/us/album/let-it-be/1441164495?i=1441164738&uo=4&at=10l3Sh#frag"
        )
        #expect(cleaned?.absoluteString == "https://music.apple.com/us/album/let-it-be/1441164495?i=1441164738")

        #expect(SongStreamingLinkPolicy.sanitizedAppleMusicDirectURL("http://music.apple.com/us/album/a/1?i=2") == nil)
        #expect(SongStreamingLinkPolicy.sanitizedAppleMusicDirectURL("https://evil.example.com/us/album/a/1?i=2") == nil)
        #expect(SongStreamingLinkPolicy.sanitizedAppleMusicDirectURL("https://user:pass@music.apple.com/us/album/a/1") == nil)
        #expect(SongStreamingLinkPolicy.sanitizedAppleMusicDirectURL("https://music.apple.com/search?term=test") == nil)
        #expect(
            SongStreamingLinkPolicy.sanitizedAppleMusicDirectURL(
                "https://music.apple.com/us/album/a/1?i=123abc&uo=4"
            )?.absoluteString == "https://music.apple.com/us/album/a/1"
        )
    }

    @Test("Apple Music response matching rejects covers, live versions, and mismatched artists")
    func appleMusicResponseMatching() throws {
        let json = """
        {
          "resultCount": 4,
          "results": [
            {
              "trackName": "Starlight (Live)",
              "artistName": "Muse",
              "collectionName": "HAARP",
              "trackTimeMillis": 245000,
              "trackViewUrl": "https://music.apple.com/us/album/starlight-live/100?i=101&uo=4"
            },
            {
              "trackName": "Starlight",
              "artistName": "Tribute Band",
              "collectionName": "Covers",
              "trackTimeMillis": 240000,
              "trackViewUrl": "https://music.apple.com/us/album/starlight/200?i=201&uo=4"
            },
            {
              "trackName": "Starlight",
              "artistName": "Muse",
              "collectionName": "Greatest Hits",
              "trackTimeMillis": 240500,
              "trackViewUrl": "https://music.apple.com/us/album/starlight/300?i=301&uo=4"
            },
            {
              "trackName": "Starlight",
              "artistName": "Muse",
              "collectionName": "Black Holes and Revelations",
              "trackTimeMillis": 240200,
              "trackViewUrl": "https://itunes.apple.com/us/album/starlight/400?i=401&uo=4"
            }
          ]
        }
        """
        let match = SongStreamingLinkPolicy.bestAppleMusicMatch(
            from: Data(json.utf8),
            title: "Starlight",
            artist: "Muse",
            album: "Black Holes and Revelations",
            duration: 240
        )
        #expect(match?.url.absoluteString == "https://music.apple.com/us/album/starlight/400?i=401")
        #expect(match?.artistName == "Muse")

        let noMatch = SongStreamingLinkPolicy.bestAppleMusicMatch(
            from: Data(json.utf8),
            title: "Starlight",
            artist: "Another Artist",
            duration: 240
        )
        #expect(noMatch == nil)
    }

    @Test("Bounded cache evicts least-recently-used entries at capacity")
    func boundedCacheEvictsLRU() {
        var cache = BoundedAppleMusicLinkCache(capacity: 2)
        let matchA = AppleMusicTrackMatch(
            url: URL(string: "https://music.apple.com/us/album/a/1?i=2")!,
            trackName: "A",
            artistName: "Artist"
        )
        cache.store(.matched(matchA), for: "a")
        cache.store(.notFound, for: "b")
        #expect(cache.count == 2)

        _ = cache.lookup("a")
        cache.store(.notFound, for: "c")

        #expect(cache.count == 2)
        #expect(cache.lookup("b") == nil)
        #expect(cache.lookup("a") == .matched(matchA))
        #expect(cache.lookup("c") == .notFound)
    }
}
