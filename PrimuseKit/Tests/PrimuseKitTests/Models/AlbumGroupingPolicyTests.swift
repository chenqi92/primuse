import Foundation
import Testing
@testable import PrimuseKit

@Suite("Album grouping policy")
struct AlbumGroupingPolicyTests {
    @Test("共同专辑按专辑艺术家合并不同曲目艺术家")
    func compilationUsesAlbumArtist() throws {
        let first = try #require(AlbumGroupingPolicy.identity(
            albumTitle: "Together",
            albumVersion: nil,
            albumArtistName: "Various Artists",
            trackArtistName: "Artist A",
            unknownArtistName: "Unknown Artist"
        ))
        let second = try #require(AlbumGroupingPolicy.identity(
            albumTitle: "Together",
            albumVersion: nil,
            albumArtistName: "Various Artists",
            trackArtistName: "Artist B",
            unknownArtistName: "Unknown Artist"
        ))

        #expect(first == second)
    }

    @Test("无专辑艺术家时保留原有曲目艺术家分组")
    func trackArtistRemainsFallback() throws {
        let first = try #require(AlbumGroupingPolicy.identity(
            albumTitle: "Shared Name",
            albumVersion: nil,
            albumArtistName: nil,
            trackArtistName: "Artist A",
            unknownArtistName: "Unknown Artist"
        ))
        let second = try #require(AlbumGroupingPolicy.identity(
            albumTitle: "Shared Name",
            albumVersion: nil,
            albumArtistName: nil,
            trackArtistName: "Artist B",
            unknownArtistName: "Unknown Artist"
        ))

        #expect(first != second)
    }

    @Test("完整读取后记录曲目艺术家作为专辑艺术家兜底")
    func resolvedAlbumArtistFallback() {
        #expect(AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: "Various Artists",
            trackArtistName: "Artist A"
        ) == "Various Artists")
        #expect(AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: nil,
            trackArtistName: "Artist A"
        ) == "Artist A")
    }

    @Test("曲目艺术家兜底随艺术家更新且显式专辑艺术家保持不变")
    func trackArtistFallbackFollowsEdits() {
        #expect(AlbumGroupingPolicy.updatedAlbumArtistName(
            existingAlbumArtistName: "Artist A",
            previousTrackArtistName: "artist a",
            updatedTrackArtistName: "Artist B"
        ) == "Artist B")
        #expect(AlbumGroupingPolicy.updatedAlbumArtistName(
            existingAlbumArtistName: "Various Artists",
            previousTrackArtistName: "Artist A",
            updatedTrackArtistName: "Artist B"
        ) == "Various Artists")
    }

    @Test("旧歌曲仅在存在专辑且尚未读取专辑艺术家时刷新")
    func legacyRowsRequireOneRefresh() {
        #expect(AlbumGroupingPolicy.requiresMetadataRefresh(
            albumTitle: "Together",
            albumArtistName: nil,
            metadataInspectionComplete: false
        ))
        #expect(!AlbumGroupingPolicy.requiresMetadataRefresh(
            albumTitle: "Together",
            albumArtistName: "Artist A",
            metadataInspectionComplete: false
        ))
        #expect(!AlbumGroupingPolicy.requiresMetadataRefresh(
            albumTitle: nil,
            albumArtistName: nil,
            metadataInspectionComplete: false
        ))
        #expect(!AlbumGroupingPolicy.requiresMetadataRefresh(
            albumTitle: "Together",
            albumArtistName: nil,
            metadataInspectionComplete: true
        ))
    }

    @Test("旧版歌曲 JSON 缺少专辑艺术家时仍可解码")
    func legacySongJSONRemainsDecodable() throws {
        let json = #"{"id":"song","title":"Track","albumTitle":"Together","artistName":"Artist A","duration":1,"fileFormat":"mp3","filePath":"track.mp3","sourceID":"source","fileSize":1,"dateAdded":0}"#.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        let song = try decoder.decode(Song.self, from: json)

        #expect(song.albumArtistName == nil)
    }

    /// 源从没给过专辑艺术家时 `resolvedAlbumArtistName` 会落回曲目艺术家。
    /// 那个值不代表任何标签, 认得出它, 后面的通道才敢把它换掉。
    @Test("回退成曲目艺术家的专辑艺术家认得出来")
    func fallbackAlbumArtistIsRecognized() {
        #expect(AlbumGroupingPolicy.isTrackArtistFallback(
            albumArtistName: "abc", trackArtistName: "ABC"
        ))
        #expect(!AlbumGroupingPolicy.isTrackArtistFallback(
            albumArtistName: "Key Sounds Label", trackArtistName: "試野伸治"
        ))
        #expect(!AlbumGroupingPolicy.isTrackArtistFallback(
            albumArtistName: nil, trackArtistName: "ABC"
        ))
        #expect(!AlbumGroupingPolicy.isTrackArtistFallback(
            albumArtistName: "ABC", trackArtistName: nil
        ))
    }

    /// #333：Navidrome 按专辑名并起来的原声带，三首都没有专辑艺术家标签。
    @Test("服务端并成一张的专辑，曲目艺术家退回值跟服务端专辑走")
    func serverAlbumArtistReplacesTrackFallback() {
        let tracks = [
            ("Nora Sample", "Nora Sample"),
            ("Kieran Vale", "Kieran Vale"),
            ("Mira Sol", "Mira Sol"),
        ]
        let resolved = tracks.map { own, track in
            AlbumGroupingPolicy.serverCatalogAlbumArtistName(
                trackAlbumArtistName: own,
                serverAlbumArtistName: "Kieran Vale",
                trackArtistName: track
            )
        }
        #expect(resolved == ["Kieran Vale", "Kieran Vale", "Kieran Vale"])
        let identities = Set(resolved.compactMap {
            AlbumGroupingPolicy.identity(
                albumTitle: "Sample(试听原声)",
                albumVersion: nil,
                albumArtistName: $0,
                trackArtistName: nil,
                unknownArtistName: "Unknown"
            )
        })
        #expect(identities.count == 1)
    }

    @Test("真有专辑艺术家标签、服务端没给或只差大小写时不动")
    func serverAlbumArtistKeepsExplicitAndEquivalentValues() {
        #expect(AlbumGroupingPolicy.serverCatalogAlbumArtistName(
            trackAlbumArtistName: "Harbor Band",
            serverAlbumArtistName: "Glass Trio",
            trackArtistName: "Ellis Muster"
        ) == "Harbor Band")
        #expect(AlbumGroupingPolicy.serverCatalogAlbumArtistName(
            trackAlbumArtistName: "Testora",
            serverAlbumArtistName: "testora ",
            trackArtistName: "Testora"
        ) == "Testora")
        #expect(AlbumGroupingPolicy.serverCatalogAlbumArtistName(
            trackAlbumArtistName: "Testora",
            serverAlbumArtistName: nil,
            trackArtistName: "Testora"
        ) == "Testora")
        #expect(AlbumGroupingPolicy.serverCatalogAlbumArtistName(
            trackAlbumArtistName: nil,
            serverAlbumArtistName: "Various Artists",
            trackArtistName: "Nora Sample"
        ) == "Various Artists")
        #expect(AlbumGroupingPolicy.serverCatalogAlbumArtistName(
            trackAlbumArtistName: nil,
            serverAlbumArtistName: "  ",
            trackArtistName: "Nora Sample"
        ) == nil)
    }
}
