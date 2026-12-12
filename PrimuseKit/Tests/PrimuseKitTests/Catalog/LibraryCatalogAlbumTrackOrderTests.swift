import Foundation
import Testing
@testable import PrimuseKit

/// 首页推荐专辑的曲目顺序：没写专辑名的歌多了会归到同一张「专辑」，超过物化上限时不整张取出来。
@Suite("Album track order for picks", .serialized)
struct LibraryCatalogAlbumTrackOrderTests {
    private final class Violations: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []
        func append(_ message: String) { lock.withLock { messages.append(message) } }
        var values: [String] { lock.withLock { messages } }
    }

    private static func song(_ id: String, album: String, artist: String, track: Int) -> Song {
        Song(id: id, title: "Track \(track)", albumTitle: album, artistName: artist, albumArtistName: artist,
             trackNumber: track, duration: 180, fileFormat: .mp3, filePath: "/Music/\(id).mp3", sourceID: "local")
    }

    @Test func oversizedAlbumIsLeftOutInsteadOfMaterializedWhole() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: "Unknown Artist"))
        let loose = (0...LibraryScale.maxMaterializedRows).map {
            Self.song("loose-\($0)", album: "Loose Ends", artist: "Various", track: $0 + 1)
        }
        let small = [3, 1, 2].map { Self.song("small-\($0)", album: "Small", artist: "Artist", track: $0) }
        try catalog.apply(upserts: loose + small)
        let albums = try catalog.albums(keys: catalog.albumKeys(visibleOnly: false).keys, visibleCounts: false)
        let looseID = try #require(albums.first { $0.title == "Loose Ends" }?.id)
        let smallID = try #require(albums.first { $0.title == "Small" }?.id)
        // 写进目录的歌带着分组给它的专辑 id（App 里写进去的就是这个）。
        try catalog.apply(upserts: loose.map { song in
            var song = song
            song.albumID = looseID
            return song
        } + small.map { song in
            var song = song
            song.albumID = smallID
            return song
        })
        #expect(try catalog.albumSongRowList(albumID: looseID).count > LibraryScale.maxMaterializedRows)

        let violations = Violations()
        LibraryScaleGuard.setViolationHandlerForTesting { violations.append($0) }
        defer { LibraryScaleGuard.setViolationHandlerForTesting(nil) }
        let order = try catalog.playableAlbumTrackOrder(albumIDs: [looseID, smallID])

        #expect(violations.values.filter { $0.contains("AlbumTrackOrder") }.isEmpty)
        #expect(order[looseID] == nil)
        #expect(order[smallID] == ["small-1", "small-2", "small-3"])
    }
}
