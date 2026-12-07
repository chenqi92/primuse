import Foundation
import Testing
@testable import PrimuseKit

/// 专辑版本(#35)的分组身份、显示与存储形状。
@Suite("Album version")
struct AlbumVersionTests {
    static func identity(_ title: String, _ artist: String, version: String?) -> AlbumGroupingIdentity? {
        AlbumGroupingPolicy.identity(
            albumTitle: title, albumVersion: version, albumArtistName: artist,
            trackArtistName: nil, unknownArtistName: "Unknown Artist"
        )
    }

    @Test("Without a version the album id is byte for byte the one computed before versions existed")
    func emptyVersionKeepsTheLegacyAlbumID() throws {
        for version in [nil, "", "   ", "\n"] as [String?] {
            let identity = try #require(Self.identity(" 藕断丝连 ", "王力宏", version: version))
            #expect(identity.albumVersion == nil)
            // 固定值(「专辑艺人:标题」的 SHA-256 前 16 字节):哈希写法一变,已有曲库的专辑 id 就全变了。
            #expect(identity.albumID == "6053d89dec570da5fc6eeac808913027")
        }
        let hits = try #require(Self.identity("Hits", "Artist", version: nil))
        #expect(hits.albumID == "6f73d24f21a7197da758b9d8114bd430")

        var song = Song(id: "s", title: "t", albumTitle: "Hits", artistName: "Artist", fileFormat: .flac,
                        filePath: "/a.flac", sourceID: "src")
        LibraryGroupingReference.fillDerivedIDs(&song, unknownArtist: "Unknown Artist")
        #expect(song.albumID == "6f73d24f21a7197da758b9d8114bd430")
    }

    @Test("Same title and album artist with different versions are different albums")
    func differentVersionsSplit() throws {
        let standard = try #require(Self.identity("Hits", "Artist", version: nil))
        let deluxe = try #require(Self.identity("Hits", "Artist", version: "Deluxe"))
        let vinyl = try #require(Self.identity("Hits", "Artist", version: "Vinyl"))
        #expect(Set([standard, deluxe, vinyl]).count == 3)
        #expect(Set([standard.albumID, deluxe.albumID, vinyl.albumID]).count == 3)
    }

    @Test("A version that differs only in case or surrounding whitespace is the same album")
    func caseAndWhitespaceFold() throws {
        let first = try #require(Self.identity("Hits", "Artist", version: "Deluxe Edition"))
        let second = try #require(Self.identity("Hits", "Artist", version: "  deluxe EDITION \t"))
        #expect(first == second)
        #expect(first.hashValue == second.hashValue)
        #expect(first.albumID == second.albumID)
        #expect(second.albumVersion == "deluxe EDITION")
        #expect(AlbumVersionPolicy.groupingKey("  Deluxe\0 ") == "deluxe")
    }

    @Test("Display: Chinese uses full-width brackets, other languages half-width with a space; no repeat")
    func displayTitle() throws {
        #expect(AlbumVersionPolicy.displayTitle("藕断丝连", version: nil) == "藕断丝连")
        #expect(AlbumVersionPolicy.displayTitle("藕断丝连", version: "  ") == "藕断丝连")
        let shown = AlbumVersionPolicy.displayTitle("藕断丝连", version: " 豪华版 ")
        #expect(shown.hasPrefix("藕断丝连") && shown.contains("豪华版") && shown != "藕断丝连")
        // 标题末尾已经写着版本:不再重复;只是开头相同的词不算。
        #expect(AlbumVersionPolicy.displayTitle("Hits (Deluxe Edition)", version: "deluxe edition") == "Hits (Deluxe Edition)")
        #expect(AlbumVersionPolicy.displayTitle("Deluxe Life", version: "Deluxe") != "Deluxe Life")

        let expected = ["zh-Hans": "藕断丝连（豪华版）", "zh-Hant": "藕断丝连（豪华版）", "en": "藕断丝连 (豪华版)", "ja": "藕断丝连 (豪华版)"]
        for (language, text) in expected {
            let path = try #require(Bundle.primuseKit.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            let format = bundle.localizedString(forKey: "album_title_with_version", value: nil, table: nil)
            #expect(String(format: format, "藕断丝连", "豪华版") == text, "\(language)")
        }

        var song = Song(id: "s", title: "t", albumTitle: "Hits", fileFormat: .flac, filePath: "/a.flac", sourceID: "src")
        #expect(song.albumDisplayTitle == "Hits")
        song.albumVersion = "Vinyl"
        #expect(song.albumDisplayTitle == AlbumVersionPolicy.displayTitle("Hits", version: "Vinyl"))
        #expect(Album(id: "a", title: "Hits", version: "Vinyl").displayTitle == song.albumDisplayTitle)
    }

    @Test("Song JSON: the key appears only with a value, older JSON decodes to nil, other content survives")
    func songCodable() throws {
        var song = Song(id: "s", title: "t", albumTitle: "Hits", fileFormat: .flac, filePath: "/a.flac", sourceID: "src")
        let plain = try JSONEncoder().encode(song)
        #expect(!String(decoding: plain, as: UTF8.self).contains("albumVersion"))
        #expect(try JSONDecoder().decode(Song.self, from: plain).albumVersion == nil)

        song.comment = "note"
        song.albumVersion = " Deluxe "
        #expect(song.albumVersion == "Deluxe")
        let encoded = try JSONEncoder().encode(song)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let content = try #require(object["contentMetadata"] as? [String: Any])
        #expect(content["albumVersion"] as? String == "Deluxe")
        #expect(object["albumVersion"] == nil)
        let decoded = try JSONDecoder().decode(Song.self, from: encoded)
        #expect(decoded == song)
        #expect(decoded.albumVersion == "Deluxe")
        #expect(decoded.comment == "note")

        // 旧版 App 的 Album 没有这个键;新的有值才写。
        let album = try JSONDecoder().decode(Album.self, from: Data(#"{"id":"a","title":"Hits","songCount":1,"totalDuration":3}"#.utf8))
        #expect(album.version == nil)
        let albumJSON = try JSONEncoder().encode(album)
        #expect(!String(decoding: albumJSON, as: UTF8.self).contains("version"))

        song.albumVersion = nil
        #expect(song.albumVersion == nil)
        #expect(song.comment == "note")
    }

    @Test("Merging re-read tags: a complete read replaces the version, a partial one fills it")
    func contentMerging() {
        var previous = SongContentMetadata()
        previous.albumVersion = "Deluxe"
        let partial = SongContentMetadata(releaseType: "album")
        #expect(SongContentMetadata.merging(previous: previous, incoming: partial)?.albumVersion == "Deluxe")
        let complete = SongContentMetadata(isFileInspectionComplete: true)
        #expect(SongContentMetadata.merging(previous: previous, incoming: complete)?.albumVersion == nil)
        var completeWithVersion = complete
        completeWithVersion.albumVersion = "Vinyl"
        #expect(SongContentMetadata.merging(previous: previous, incoming: completeWithVersion)?.albumVersion == "Vinyl")
    }

    @Test("A user-edited song keeps its version, like the album title it groups with")
    func userEditsKeepVersion() {
        var existing = Song(id: "s", title: "t", albumTitle: "Hits", fileFormat: .flac, filePath: "/a.flac", sourceID: "src",
                            userMetadataEditedAt: Date(timeIntervalSinceReferenceDate: 1))
        existing.albumVersion = "Deluxe"
        var incoming = existing
        incoming.userMetadataEditedAt = nil
        incoming.albumVersion = "Vinyl"
        #expect(SongUserMetadataPolicy.preservingUserEdits(from: existing, in: incoming).albumVersion == "Deluxe")
        #expect(SongUserMetadataPolicy.editableFieldsChanged(from: existing, to: incoming))
    }
}
