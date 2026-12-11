import Foundation
import Testing
@testable import PrimuseKit

@Suite("Subsonic album catalogue digest")
struct SubsonicAlbumCatalogDigestTests {
    private static let albums: [[String?]] = [
        ["al-1", "First", "Artist", "12", "2900", "2024-01-01T00:00:00Z", "2024", "al-1_abc"],
        ["al-2", "Second", "Artist", "9", "2400", "2024-02-01T00:00:00Z", nil, "al-2_def"],
        ["al-3", "Third", "Other", "1", "200", "2024-03-01T00:00:00Z", "2001", nil],
    ]

    private static func digest(_ albums: [[String?]], scope: String = "") -> SubsonicAlbumCatalogDigest {
        var builder = SubsonicAlbumCatalogDigestBuilder()
        for fields in albums { builder.add(scope: scope, fields: fields) }
        return builder.digest
    }

    @Test("The same albums in another page order give the same digest")
    func orderDoesNotMatter() {
        #expect(Self.digest(Self.albums) == Self.digest(Self.albums.reversed()))
        #expect(Self.digest(Self.albums).albumCount == 3)
    }

    @Test("A new track, a removed album or a changed cover changes the digest")
    func catalogueChangesShow() {
        let base = Self.digest(Self.albums)
        var moreTracks = Self.albums
        moreTracks[0][3] = "13"
        moreTracks[0][4] = "3120"
        #expect(Self.digest(moreTracks) != base)
        #expect(Self.digest(Array(Self.albums.dropLast())) != base)
        var newCover = Self.albums
        newCover[1][7] = "al-2_fed"
        #expect(Self.digest(newCover) != base)
        // 同一张专辑换到另一个库里也算变了。
        #expect(Self.digest(Self.albums, scope: "2") != base)
        // 缺字段和空字符串不是一回事。
        var emptyYear = Self.albums
        emptyYear[1][6] = ""
        #expect(Self.digest(emptyYear) != base)
    }

    @Test("An unchanged catalogue skips the walk until the periodic full walk is due")
    func refreshPolicy() {
        let digest = Self.digest(Self.albums)
        let recordedAt = Date(timeIntervalSince1970: 1_000_000)
        #expect(SubsonicAlbumDigestRefreshPolicy.skipsWalk(
            recorded: digest, recordedAt: recordedAt, current: digest, now: recordedAt.addingTimeInterval(3600)
        ))
        #expect(!SubsonicAlbumDigestRefreshPolicy.skipsWalk(
            recorded: digest, recordedAt: recordedAt, current: digest,
            now: recordedAt.addingTimeInterval(SubsonicAlbumDigestRefreshPolicy.fullWalkInterval)
        ))
        // 时钟往回拨、没记过、这次没取到、指纹不同: 都照常走查。
        #expect(!SubsonicAlbumDigestRefreshPolicy.skipsWalk(
            recorded: digest, recordedAt: recordedAt, current: digest, now: recordedAt.addingTimeInterval(-60)
        ))
        #expect(!SubsonicAlbumDigestRefreshPolicy.skipsWalk(recorded: nil, recordedAt: nil, current: digest, now: recordedAt))
        #expect(!SubsonicAlbumDigestRefreshPolicy.skipsWalk(recorded: digest, recordedAt: recordedAt, current: nil, now: recordedAt))
        #expect(!SubsonicAlbumDigestRefreshPolicy.skipsWalk(
            recorded: digest, recordedAt: recordedAt, current: Self.digest(Array(Self.albums.prefix(2))),
            now: recordedAt.addingTimeInterval(60)
        ))
    }
}
