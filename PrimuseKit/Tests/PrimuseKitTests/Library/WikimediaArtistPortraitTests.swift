import Foundation
import Testing
@testable import PrimuseKit

struct WikimediaArtistPortraitTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    @Test func wikidataP18PrefersPreferredRankAndSkipsDeprecatedOrSVG() {
        let data = json(#"""
        {"entities":{"Q11649":{"claims":{"P18":[
          {"rank":"deprecated","mainsnak":{"snaktype":"value","datavalue":{"value":"Bad.jpg"}}},
          {"rank":"normal","mainsnak":{"snaktype":"value","datavalue":{"value":"Normal.jpg"}}},
          {"rank":"preferred","mainsnak":{"snaktype":"value","datavalue":{"value":"Logo.svg"}}},
          {"rank":"preferred","mainsnak":{"snaktype":"value","datavalue":{"value":"Preferred_1992.jpg"}}}
        ]}}}}
        """#)
        #expect(WikimediaArtistPortraitPolicy.imageFileName(fromWikidataEntity: data, wikidataID: "Q11649") == "Preferred_1992.jpg")
    }

    @Test func parsesOpenLicensePortraitAndCleansHTMLAuthor() throws {
        let info = json(#"""
        {"query":{"pages":{"123":{
          "imageinfo":[{
            "url":"https://upload.wikimedia.org/wikipedia/commons/a/ab/Photo.jpg",
            "thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Photo.jpg/1024px-Photo.jpg",
            "descriptionurl":"https://commons.wikimedia.org/wiki/File:Photo.jpg",
            "mime":"image/jpeg",
            "size":123456,
            "extmetadata":{
              "LicenseShortName":{"value":"CC BY-SA 4.0"},
              "LicenseUrl":{"value":"https://creativecommons.org/licenses/by-sa/4.0"},
              "Artist":{"value":"<a href=\"https://commons.wikimedia.org/wiki/User:Alice\">Alice Photographer</a>"},
              "Copyrighted":{"value":"True"}
            }
          }]
        }}}}
        """#)
        let attribution = try #require(WikimediaArtistPortraitPolicy.portraitAttribution(
            fromImageInfo: info,
            wikidataID: "Q11649",
            fileName: "Photo.jpg"
        ))
        #expect(attribution.imageURL.absoluteString == "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Photo.jpg/1024px-Photo.jpg")
        #expect(attribution.sourcePageURL.absoluteString == "https://commons.wikimedia.org/wiki/File:Photo.jpg")
        #expect(attribution.author == "Alice Photographer")
        #expect(attribution.licenseName == "CC BY-SA 4.0")
    }

    @Test func rejectsNonFreeNonCommercialAndForeignHostImages() {
        let nonFree = json(#"""
        {"query":{"pages":{"1":{"imageinfo":[{
          "thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/X.jpg/1024px-X.jpg",
          "descriptionurl":"https://commons.wikimedia.org/wiki/File:X.jpg",
          "extmetadata":{"LicenseShortName":{"value":"Fair use"},"NonFree":{"value":"true"}}
        }]}}}}
        """#)
        #expect(WikimediaArtistPortraitPolicy.portraitAttribution(fromImageInfo: nonFree, wikidataID: "Q1", fileName: "X.jpg") == nil)

        let nc = json(#"""
        {"query":{"pages":{"1":{"imageinfo":[{
          "thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/X.jpg/1024px-X.jpg",
          "descriptionurl":"https://commons.wikimedia.org/wiki/File:X.jpg",
          "extmetadata":{"LicenseShortName":{"value":"CC BY-NC 4.0"}}
        }]}}}}
        """#)
        #expect(WikimediaArtistPortraitPolicy.portraitAttribution(fromImageInfo: nc, wikidataID: "Q1", fileName: "X.jpg") == nil)

        let foreign = json(#"""
        {"query":{"pages":{"1":{"imageinfo":[{
          "thumburl":"https://evil.example/X.jpg",
          "descriptionurl":"https://commons.wikimedia.org/wiki/File:X.jpg",
          "extmetadata":{"LicenseShortName":{"value":"CC0"}}
        }]}}}}
        """#)
        #expect(WikimediaArtistPortraitPolicy.portraitAttribution(fromImageInfo: foreign, wikidataID: "Q1", fileName: "X.jpg") == nil)
    }

    @Test func wikimediaCacheIDIsDistinctFromAppleMusicCacheID() {
        let am = ArtistArtworkResolutionPolicy.appleMusicCacheID(artistID: "artist-1")
        let wm = ArtistArtworkResolutionPolicy.wikimediaCacheID(artistID: "artist-1")
        #expect(am != wm)
        #expect(wm.contains("artist-1"))
    }
}
