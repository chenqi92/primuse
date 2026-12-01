import Foundation
import Testing
@testable import PrimuseKit

struct FanartTvPolicyTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    @Test func validatesEndpointMBIDAndAPIKeys() {
        #expect(FanartTvPolicy.artistEndpointURL(mbid: "5b11f4ce-a62d-471e-81fc-a69a8278c7da")?.absoluteString
            == "https://webservice.fanart.tv/v3/music/5b11f4ce-a62d-471e-81fc-a69a8278c7da")
        #expect(FanartTvPolicy.artistEndpointURL(mbid: "bad-id") == nil)

        #expect(FanartTvPolicy.validatedAPIKey("  0123456789abcdef0123456789abcdef \n")
            == "0123456789abcdef0123456789abcdef")
        #expect(FanartTvPolicy.validatedAPIKey("short") == nil)
        #expect(FanartTvPolicy.validatedAPIKey("has spaces inside 1234567890") == nil)
        #expect(FanartTvPolicy.maskedKey("0123456789abcdef") == "0123••••cdef")
    }

    @Test func upgradesLegacyHTTPAndRejectsForeignHosts() {
        let upgraded = FanartTvPolicy.normalizedAssetURL("http://assets.fanart.tv/fanart/music/x/artistthumb/a.jpg")
        #expect(upgraded?.absoluteString == "https://assets.fanart.tv/fanart/music/x/artistthumb/a.jpg")
        #expect(FanartTvPolicy.normalizedAssetURL("https://evil.example/a.jpg") == nil)
        #expect(FanartTvPolicy.normalizedAssetURL("https://assets.fanart.tv:8443/a.jpg") == nil)
    }

    @Test func picksHighestLikedThumbAndPrefersHDLogoOverSDLogo() throws {
        let mbid = "5b11f4ce-a62d-471e-81fc-a69a8278c7da"
        let payload = json(#"""
        {
          "name": "Nirvana",
          "mbid_id": "5b11f4ce-a62d-471e-81fc-a69a8278c7da",
          "artistthumb": [
            {"id":"1","url":"http://assets.fanart.tv/fanart/music/5b11f4ce/artistthumb/low.jpg","likes":"2"},
            {"id":"2","url":"https://evil.example/hijack.jpg","likes":"999"},
            {"id":"3","url":"https://assets.fanart.tv/fanart/music/5b11f4ce/artistthumb/top.jpg","likes":"14"}
          ],
          "artistbackground": [
            {"id":"4","url":"https://assets.fanart.tv/fanart/music/5b11f4ce/artistbackground/bg.jpg","likes":"7"}
          ],
          "hdmusiclogo": [
            {"id":"5","url":"https://assets.fanart.tv/fanart/music/5b11f4ce/hdmusiclogo/hd-en.png","lang":"en","likes":"5"},
            {"id":"6","url":"https://assets.fanart.tv/fanart/music/5b11f4ce/hdmusiclogo/hd-ja.png","lang":"ja","likes":"5"}
          ],
          "musiclogo": [
            {"id":"7","url":"https://assets.fanart.tv/fanart/music/5b11f4ce/musiclogo/sd.png","likes":"99"}
          ]
        }
        """#)
        let parsed = try #require(FanartTvPolicy.parseArtistArtwork(from: payload, expectedMBID: mbid, preferredLanguage: "ja"))
        #expect(parsed.thumbURL?.absoluteString == "https://assets.fanart.tv/fanart/music/5b11f4ce/artistthumb/top.jpg")
        #expect(parsed.backgroundURL?.absoluteString == "https://assets.fanart.tv/fanart/music/5b11f4ce/artistbackground/bg.jpg")
        #expect(parsed.logoURL?.absoluteString == "https://assets.fanart.tv/fanart/music/5b11f4ce/hdmusiclogo/hd-ja.png")
    }

    @Test func fallsBackToBackgroundWhenThumbMissingAndSDLogoWhenHDMissing() throws {
        let mbid = "5b11f4ce-a62d-471e-81fc-a69a8278c7da"
        let payload = json(#"""
        {
          "artistbackground": [{"url":"https://assets.fanart.tv/fanart/music/x/artistbackground/bg.jpg","likes":"3"}],
          "musiclogo": [{"url":"https://assets.fanart.tv/fanart/music/x/musiclogo/sd.png","likes":"1"}]
        }
        """#)
        let parsed = try #require(FanartTvPolicy.parseArtistArtwork(from: payload, expectedMBID: mbid))
        #expect(parsed.thumbURL == parsed.backgroundURL)
        #expect(parsed.logoURL?.absoluteString == "https://assets.fanart.tv/fanart/music/x/musiclogo/sd.png")
    }

    @Test func fanartCacheIDsAreDistinctFromAppleMusicAndWikimedia() {
        let am = ArtistArtworkResolutionPolicy.appleMusicCacheID(artistID: "a1")
        let wm = ArtistArtworkResolutionPolicy.wikimediaCacheID(artistID: "a1")
        let ft = ArtistArtworkResolutionPolicy.fanartCacheID(artistID: "a1")
        let fl = ArtistArtworkResolutionPolicy.fanartLogoCacheID(artistID: "a1")
        #expect(Set([am, wm, ft, fl]).count == 4)
    }
}
