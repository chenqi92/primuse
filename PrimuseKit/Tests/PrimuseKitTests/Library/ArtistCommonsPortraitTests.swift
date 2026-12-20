import Foundation
import Testing
@testable import PrimuseKit

struct ArtistCommonsPortraitTests {
    private static let fileName = "Sample portrait.jpg"
    private static let thumbURL =
        "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Sample_portrait.jpg/500px-Sample_portrait.jpg"
    private static let pageURL = "https://commons.wikimedia.org/wiki/File:Sample_portrait.jpg"
    private static let freeMetadata: [String: String] = [
        "License": "cc-by-sa-4.0",
        "LicenseShortName": "CC BY-SA 4.0",
        "LicenseUrl": "https://creativecommons.org/licenses/by-sa/4.0",
        "Artist": #"<a href="//commons.wikimedia.org/wiki/User:Sample" title="User:Sample">Sample &amp; Lens&#39;s Studio</a>"#,
    ]

    private func json(_ text: String) -> Data { Data(text.utf8) }

    private func imageInfo(
        title: String = "File:Sample portrait.jpg",
        thumbURL: String = ArtistCommonsPortraitTests.thumbURL,
        pageURL: String = ArtistCommonsPortraitTests.pageURL,
        metadata: [String: String] = ArtistCommonsPortraitTests.freeMetadata
    ) throws -> Data {
        let info: [String: Any] = [
            "thumburl": thumbURL,
            "descriptionurl": pageURL,
            "extmetadata": metadata.mapValues { ["value": $0, "source": "commons-desc-page"] },
        ]
        let root: [String: Any] = ["query": ["pages": [["title": title, "imageinfo": [info]]]]]
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func queryValue(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == name })?.value
    }

    @Test func entityURLRequestsClaimsAlongsideSitelinks() throws {
        let url = try #require(ArtistCommonsPortraitPolicy.entityURL(wikidataID: "Q4242"))
        #expect(url.host == "www.wikidata.org")
        #expect(queryValue(url, "action") == "wbgetentities")
        #expect(queryValue(url, "ids") == "Q4242")
        #expect(queryValue(url, "props") == "sitelinks|claims")
        #expect(ArtistCommonsPortraitPolicy.entityURL(wikidataID: "Q1&props=info") == nil)
    }

    @Test func imageFileNamePrefersBestRankedUsableValue() throws {
        let entity = json(#"""
        {"entities":{"Q4242":{"sitelinks":{},"claims":{"P18":[
          {"rank":"deprecated","mainsnak":{"snaktype":"value","datavalue":{"value":"Deprecated shot.jpg","type":"string"}}},
          {"rank":"normal","mainsnak":{"snaktype":"value","datavalue":{"value":"Second shot.jpg","type":"string"}}},
          {"rank":"preferred","mainsnak":{"snaktype":"novalue"}},
          {"rank":"preferred","mainsnak":{"snaktype":"value","datavalue":{"value":"Bad|name.jpg","type":"string"}}},
          {"rank":"preferred","mainsnak":{"snaktype":"value","datavalue":{"value":"Main_stage_shot.jpg","type":"string"}}}
        ]}}}}
        """#)
        #expect(try ArtistCommonsPortraitPolicy.imageFileName(fromEntity: entity, wikidataID: "Q4242") == "Main stage shot.jpg")

        let unusable = json(#"""
        {"entities":{"Q4242":{"claims":{"P18":[
          {"rank":"deprecated","mainsnak":{"snaktype":"value","datavalue":{"value":"Old.jpg","type":"string"}}},
          {"rank":"normal","mainsnak":{"snaktype":"value","datavalue":{"value":"Logo.svg","type":"string"}}},
          {"rank":"normal","mainsnak":{"snaktype":"value","datavalue":{"value":"Clip.webm","type":"string"}}}
        ]}}}}
        """#)
        #expect(try ArtistCommonsPortraitPolicy.imageFileName(fromEntity: unusable, wikidataID: "Q4242") == nil)
        let sitelinksOnly = json(#"{"entities":{"Q4242":{"sitelinks":{"enwiki":{"title":"Sample"}}}}}"#)
        #expect(try ArtistCommonsPortraitPolicy.imageFileName(fromEntity: sitelinksOnly, wikidataID: "Q4242") == nil)

        #expect(throws: ArtistCommonsPortraitPolicy.UnreadableResponse.self) {
            try ArtistCommonsPortraitPolicy.imageFileName(fromEntity: json("<html>busy</html>"), wikidataID: "Q4242")
        }
        #expect(throws: ArtistCommonsPortraitPolicy.UnreadableResponse.self) {
            try ArtistCommonsPortraitPolicy.imageFileName(fromEntity: sitelinksOnly, wikidataID: "Q9")
        }
    }

    @Test func imageInfoURLRequestsBoundedThumbnailAndExtmetadataWithEscapedTitle() throws {
        let url = try #require(ArtistCommonsPortraitPolicy.imageInfoURL(fileName: "Duo + Friends & Co.jpg"))
        #expect(url.host == "commons.wikimedia.org")
        #expect(queryValue(url, "prop") == "imageinfo")
        #expect(queryValue(url, "iiprop") == "url|extmetadata")
        #expect(queryValue(url, "iiurlwidth") == String(ArtistCommonsPortraitPolicy.thumbnailWidth))
        #expect(queryValue(url, "titles") == "File:Duo + Friends & Co.jpg")
        #expect(url.absoluteString.contains("%2B"))
        #expect(ArtistCommonsPortraitPolicy.imageInfoURL(fileName: "Clip.webm") == nil)
        #expect(ArtistCommonsPortraitPolicy.imageInfoURL(fileName: "../secret/Shot.jpg") == nil)
        #expect(ArtistCommonsPortraitPolicy.imageInfoURL(fileName: "Category:Shot.jpg") == nil)
    }

    @Test func parsesFreelyLicensedPortraitWithPlainTextAttribution() throws {
        let portrait = try #require(try ArtistCommonsPortraitPolicy.portrait(fromImageInfo: imageInfo(), fileName: Self.fileName))
        #expect(portrait.fileTitle == "File:Sample portrait.jpg")
        #expect(portrait.imageURL.absoluteString == Self.thumbURL)
        #expect(portrait.descriptionURL.absoluteString == Self.pageURL)
        #expect(portrait.author == "Sample & Lens's Studio")
        #expect(portrait.licenseName == "CC BY-SA 4.0")
        #expect(portrait.licenseURL?.absoluteString == "https://creativecommons.org/licenses/by-sa/4.0")

        let cc0 = try #require(try ArtistCommonsPortraitPolicy.portrait(fromImageInfo: imageInfo(metadata: [
            "License": "cc0",
            "LicenseShortName": "CC0",
            "Attribution": "Sample Archive",
            "Artist": "Someone Else",
        ]), fileName: Self.fileName))
        #expect(cc0.author == "Sample Archive")
        #expect(cc0.licenseURL == nil)

        let ported = try #require(try ArtistCommonsPortraitPolicy.portrait(fromImageInfo: imageInfo(metadata: [
            "License": "cc-by-2.0-de",
            "LicenseShortName": "CC BY 2.0 de",
            "LicenseUrl": "http://creativecommons.org/licenses/by/2.0/de/",
            "Artist": "Sample<br/>Photographer",
        ]), fileName: Self.fileName))
        #expect(ported.author == "Sample Photographer")
        #expect(ported.licenseURL?.scheme == "https")
    }

    @Test func rejectsRestrictedAmbiguousNonFreeOrUnattributedFiles() throws {
        var cases: [[String: String]] = []
        func variant(_ changes: [String: String?]) {
            var metadata = Self.freeMetadata
            for (key, value) in changes { metadata[key] = value }
            cases.append(metadata)
        }
        variant(["License": "cc-by-nc-sa-4.0", "LicenseShortName": "CC BY-NC-SA 4.0",
                 "LicenseUrl": "https://creativecommons.org/licenses/by-nc-sa/4.0"])
        variant(["License": "cc-by-nd-4.0", "LicenseShortName": "CC BY-ND 4.0",
                 "LicenseUrl": "https://creativecommons.org/licenses/by-nd/4.0"])
        variant(["LicenseShortName": "CC BY-NC-SA 4.0"])
        variant(["License": "cc-by-4.0"])
        variant(["LicenseUrl": "https://creativecommons.org/licenses/by/4.0"])
        variant(["LicenseUrl": "https://licenses.example/by-sa/4.0"])
        variant(["LicenseUrl": nil])
        variant(["License": nil])
        variant(["License": "gfdl", "LicenseShortName": "GFDL", "LicenseUrl": "https://www.gnu.org/copyleft/fdl.html"])
        variant(["License": "pd", "LicenseShortName": "Public domain", "LicenseUrl": nil])
        variant(["NonFree": "true"])
        variant(["Artist": nil])
        variant(["Artist": "<span>Unknown author</span>"])
        variant(["Artist": String(repeating: "Long name ", count: 30)])

        for metadata in cases {
            #expect(try ArtistCommonsPortraitPolicy.portrait(
                fromImageInfo: imageInfo(metadata: metadata),
                fileName: Self.fileName
            ) == nil, "Accepted \(metadata)")
        }
    }

    @Test func rejectsUnverifiedTitlesAndImageHostsAndThrowsOnUnreadableResponses() throws {
        let rejected: [Data] = [
            try imageInfo(title: "File:Other portrait.jpg"),
            try imageInfo(thumbURL: "https://images.example/wikipedia/commons/thumb/a/ab/Sample_portrait.jpg/500px-Sample_portrait.jpg"),
            try imageInfo(thumbURL: "http://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/Sample_portrait.jpg/500px-Sample_portrait.jpg"),
            try imageInfo(thumbURL: "https://upload.wikimedia.org@images.example/wikipedia/commons/a/ab/Sample_portrait.jpg"),
            try imageInfo(thumbURL: "https://upload.wikimedia.org/wikipedia/en/a/ab/Sample_portrait.jpg"),
            try imageInfo(pageURL: "https://commons.wikimedia.org/wiki/File:Other_portrait.jpg"),
            try imageInfo(pageURL: "https://pages.example/wiki/File:Sample_portrait.jpg"),
            json(#"{"query":{"pages":[{"title":"File:Sample portrait.jpg","missing":true}]}}"#),
        ]
        for data in rejected {
            #expect(try ArtistCommonsPortraitPolicy.portrait(fromImageInfo: data, fileName: Self.fileName) == nil)
        }

        #expect(throws: ArtistCommonsPortraitPolicy.UnreadableResponse.self) {
            try ArtistCommonsPortraitPolicy.portrait(
                fromImageInfo: json(#"{"error":{"code":"maxlag"}}"#),
                fileName: Self.fileName
            )
        }
        let oversized = Data(count: ArtistCommonsPortraitPolicy.maxImageInfoResponseBytes + 1)
        #expect(throws: ArtistCommonsPortraitPolicy.UnreadableResponse.self) {
            try ArtistCommonsPortraitPolicy.portrait(fromImageInfo: oversized, fileName: Self.fileName)
        }
        #expect(ArtistCommonsPortraitPolicy.isUploadImageURL(try #require(URL(string: Self.thumbURL))))
    }
}
