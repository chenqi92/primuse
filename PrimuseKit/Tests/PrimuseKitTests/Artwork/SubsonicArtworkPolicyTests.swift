import XCTest
@testable import PrimuseKit

final class SubsonicArtworkPolicyTests: XCTestCase {
    func testCacheSeparatesSourceCoverRevisionAndResolution() {
        func key(_ source: String = "server", _ reference: String = "subsonic-cover/mf-song_v1", _ pixels: Int = 192) -> String? {
            SubsonicArtworkPolicy.cacheID(sourceID: source, reference: reference, maximumPixels: pixels)
        }
        XCTAssertNotNil(key())
        XCTAssertEqual(key(), key("server", "subsonic-cover/mf-song_v1", 384))
        XCTAssertNotEqual(key(), key("other"))
        XCTAssertNotEqual(key(), key("server", "subsonic-cover/mf-song_v2"))
        XCTAssertNotEqual(key(), key("server", "subsonic-cover/mf-song_v1", 768))
        XCTAssertEqual(key("server", "subsonic-cover/mf-song_v1", 768), key("server", "subsonic-cover/mf-song_v1", 1536))
    }

    func testLegacyURLUsesOnlyCoverIDWithoutPersistingCredentialsOrHost() throws {
        let reference = "https://private.invalid/base/rest/getCoverArt.view?id=mf-song_v1&u=private-user&t=private-token&s=private-salt&size=480"
        let key = try XCTUnwrap(SubsonicArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 1536))
        XCTAssertEqual(key, SubsonicArtworkPolicy.cacheID(sourceID: "server", reference: "subsonic-cover/mf-song_v1", maximumPixels: 1536))
        XCTAssertFalse(key.contains("private"))
    }

    func testExplicitLocalAndScrapedReferencesKeepTheirOwnCachePath() {
        for reference in [nil, "", "subsonic-cover/", "cover.jpg", "/album/cover.jpg", "https://cdn.invalid/cover.jpg", "subsonic-artist/artist"] as [String?] {
            XCTAssertNil(SubsonicArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 1536))
        }
        XCTAssertNil(SubsonicArtworkPolicy.cacheID(sourceID: nil, reference: "subsonic-cover/id", maximumPixels: 1536))
    }
    func testProvenanceSeparatesAutomaticAssetsFromSelectionsAndLegacyFiles() {
        let hash = String(repeating: "a", count: 64)
        for origin in StoredArtworkOrigin.allCases {
            let reference = origin.rawValue + "-" + hash + ".jpg"
            XCTAssertEqual(StoredArtworkOrigin.resolve(reference), origin)
            XCTAssertEqual(StoredArtworkOrigin.preservesLocalChoice(reference), origin == .selected)
            XCTAssertEqual(SourceArtworkPolicy.shouldAdoptServerReference(existing: reference, incoming: "subsonic-cover/new"), origin != .selected)
        }
        XCTAssertTrue(StoredArtworkOrigin.preservesLocalChoice("legacy.jpg"))
        XCTAssertFalse(SourceArtworkPolicy.shouldAdoptServerReference(existing: "legacy.jpg", incoming: "subsonic-cover/new"))
    }

    func testTextEditAndContentReplacementDoNotFreezeServerArtwork() {
        var existing = Song(id: "song", title: "My title", fileFormat: .flac, filePath: "/song.flac", sourceID: "server", coverArtFileName: "subsonic-cover/old")
        existing.userMetadataEditedAt = Date()
        var incoming = existing
        incoming.title = "Server title"
        incoming.coverArtFileName = "subsonic-cover/new"
        incoming.revision = "new-file"
        existing.revision = "old-file"
        let merged = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
        XCTAssertEqual(merged.title, "My title")
        XCTAssertEqual(merged.coverArtFileName, "subsonic-cover/new")
        existing.userMetadataEditedAt = nil
        existing.coverArtFileName = "selected-" + String(repeating: "a", count: 64) + ".jpg"
        XCTAssertEqual(ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming).coverArtFileName, existing.coverArtFileName)
        existing.coverArtFileName = "embedded-" + String(repeating: "a", count: 64) + ".jpg"
        XCTAssertEqual(ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming).coverArtFileName, incoming.coverArtFileName)
    }

    func testOtherServersSeparateImageVersionsAndDiscardCredentials() throws {
        let reference = "https://nas.invalid/Items/album/Images/Primary?tag=v1&api_key=secret"
        let first = try XCTUnwrap(SourceArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 480))
        XCTAssertFalse(first.contains("secret"))
        XCTAssertNotEqual(first, SourceArtworkPolicy.cacheID(sourceID: "server", reference: reference.replacingOccurrences(of: "v1", with: "v2"), maximumPixels: 480))
        XCTAssertNotEqual(first, SourceArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 1536))
        XCTAssertNotEqual(
            SourceArtworkPolicy.cacheID(sourceID: "server", reference: "https://cdn.invalid/cover?t=1", maximumPixels: 480),
            SourceArtworkPolicy.cacheID(sourceID: "server", reference: "https://cdn.invalid/cover?t=2", maximumPixels: 480)
        )
        let url = SourceArtworkPolicy.resizedMediaServerURL(try XCTUnwrap(URL(string: reference + "&maxWidth=480")), maximumPixels: 1536)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first(where: { $0.name == "maxWidth" })?.value, "1536")
        XCTAssertEqual(query?.first(where: { $0.name == "tag" })?.value, "v1")
    }

    func testAudiobookReferencesHavePersistentSourceScopedCacheKeys() throws {
        let references = [
            TingReaderAPIProtocol.coverReference(bookID: "book", libraryID: "library", coverPath: "/covers/book.jpg"),
            AudiobookshelfAPIProtocol.coverReference(itemID: "book", updatedAt: nil),
            SongloftAPIProtocol.coverReference(id: 42, revision: "a|b"),
            SongloftAPIProtocol.coverReference(id: 7, playlist: true),
            SynologyAudioStationCoverReference.song(id: "music_42", revision: "1").rawValue,
            SynologyAudioStationCoverReference.album(name: "专辑", albumArtist: "艺人").rawValue,
        ]
        for reference in references {
            XCTAssertTrue(SourceArtworkPolicy.isOpaqueCoverReference(reference), reference)
            let key = try XCTUnwrap(SourceArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 480))
            XCTAssertEqual(key, SourceArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 192))
            XCTAssertNotEqual(key, SourceArtworkPolicy.cacheID(sourceID: "other", reference: reference, maximumPixels: 480))
            XCTAssertNotEqual(key, SourceArtworkPolicy.cacheID(sourceID: "server", reference: reference, maximumPixels: 1536))
            XCTAssertNil(SourceArtworkPolicy.cacheID(sourceID: nil, reference: reference, maximumPixels: 480))
            XCTAssertFalse(StoredArtworkOrigin.preservesLocalChoice(reference))
        }
    }

    func testAudiobookCoverChangesReplaceServerCacheButPreserveUserSelection() throws {
        let pairs = [
            (TingReaderAPIProtocol.coverReference(bookID: "book", libraryID: "library", coverPath: "/old.jpg"),
             TingReaderAPIProtocol.coverReference(bookID: "book", libraryID: "library", coverPath: "/new.jpg")),
            (AudiobookshelfAPIProtocol.coverReference(itemID: "book", updatedAt: nil),
             AudiobookshelfAPIProtocol.coverReference(itemID: "book", updatedAt: Date(timeIntervalSince1970: 100))),
            (SongloftAPIProtocol.coverReference(id: 42, revision: "old"),
             SongloftAPIProtocol.coverReference(id: 42, revision: "new")),
            (SynologyAudioStationCoverReference.song(id: "music_42", revision: "1").rawValue,
             SynologyAudioStationCoverReference.song(id: "music_42", revision: "2").rawValue),
        ]
        for (old, new) in pairs {
            let oldKey = try XCTUnwrap(SourceArtworkPolicy.cacheID(sourceID: "server", reference: old, maximumPixels: 480))
            XCTAssertNotEqual(oldKey, SourceArtworkPolicy.cacheID(sourceID: "server", reference: new, maximumPixels: 480))
            var existing = Song(id: "chapter", title: "Book", fileFormat: .mp3, filePath: "/chapter.mp3",
                                sourceID: "server", coverArtFileName: old)
            var incoming = existing
            incoming.coverArtFileName = new
            XCTAssertEqual(ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming).coverArtFileName, new)
            existing.coverArtFileName = "selected-" + String(repeating: "a", count: 64) + ".jpg"
            XCTAssertEqual(ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming).coverArtFileName, existing.coverArtFileName)
            XCTAssertTrue(SourceArtworkPolicy.shouldAdoptServerReference(existing: old, incoming: new))
            XCTAssertFalse(SourceArtworkPolicy.shouldAdoptServerReference(existing: existing.coverArtFileName, incoming: new))
        }
    }

    func testRouteOrTokenChangeKeepsTheStoredMediaServerCover() {
        let lan = "http://192.168.1.20:8096/Items/album1/Images/Primary?maxWidth=480&format=png&tag=abc&api_key=old"
        let wan = "https://music.example.com/emby/Items/album1/Images/Primary?format=png&maxWidth=480&tag=abc"
        let relay = "http://127.0.0.1:53111/emby/Items/album1/Images/Primary?maxWidth=480&format=png&tag=abc&X-Emby-Token=new"
        XCTAssertTrue(SourceArtworkPolicy.refersToSameServerAsset(lan, wan))
        XCTAssertTrue(SourceArtworkPolicy.refersToSameServerAsset(lan, relay))
        XCTAssertFalse(SourceArtworkPolicy.shouldAdoptServerReference(existing: lan, incoming: wan))

        var existing = Song(id: "song", title: "Song", fileFormat: .flac, filePath: "item1.flac",
                            sourceID: "emby", coverArtFileName: lan)
        var incoming = existing
        incoming.coverArtFileName = relay
        XCTAssertEqual(ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming).coverArtFileName, lan)

        // 服务端真换了封面(图片标签变了)或换成另一张图: 照收新引用。
        let newTag = "https://music.example.com/emby/Items/album1/Images/Primary?maxWidth=480&format=png&tag=def"
        let otherItem = "https://music.example.com/emby/Items/album2/Images/Primary?maxWidth=480&format=png&tag=abc"
        XCTAssertFalse(SourceArtworkPolicy.refersToSameServerAsset(lan, newTag))
        XCTAssertFalse(SourceArtworkPolicy.refersToSameServerAsset(lan, otherItem))
        incoming.coverArtFileName = newTag
        XCTAssertEqual(ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming).coverArtFileName, newTag)

        // Plex 的令牌在查询参数里, 路径从 /library/ 起比。
        let plexLAN = "http://10.0.0.5:32400/library/metadata/7/thumb/1700000000?X-Plex-Token=a"
        let plexRelay = "https://10-0-0-5.abc.plex.direct:32400/library/metadata/7/thumb/1700000000?X-Plex-Token=b"
        XCTAssertTrue(SourceArtworkPolicy.refersToSameServerAsset(plexLAN, plexRelay))
        existing.coverArtFileName = "selected-" + String(repeating: "a", count: 64) + ".jpg"
        XCTAssertFalse(SourceArtworkPolicy.refersToSameServerAsset(existing.coverArtFileName, plexRelay))
    }

    func testHasReferenceMatchesCacheIDPresenceWithoutHashing() {
        let cases: [(sourceID: String?, reference: String?)] = [
            (nil, nil),
            ("server", ""),
            ("server", "embedded-" + String(repeating: "a", count: 64) + ".jpg"),
            ("server", "/music/album/cover.jpg"),
            (nil, "/music/album/cover.jpg"),
            ("server", "subsonic-cover/al-123"),
            (nil, "subsonic-cover/al-123"),
            (nil, "https://cdn.example.com/cover.jpg"),
            (nil, "ftp://cdn.example.com/cover.jpg"),
            ("server", SynologyAudioStationCoverReference.song(id: "music_42", revision: "1").rawValue),
            (nil, SynologyAudioStationCoverReference.song(id: "music_42", revision: "1").rawValue),
        ]
        for item in cases {
            XCTAssertEqual(
                SourceArtworkPolicy.hasReference(sourceID: item.sourceID, reference: item.reference),
                SourceArtworkPolicy.cacheID(sourceID: item.sourceID, reference: item.reference, maximumPixels: 480) != nil,
                "sourceID=\(String(describing: item.sourceID)) ref=\(String(describing: item.reference))"
            )
        }
    }
}
