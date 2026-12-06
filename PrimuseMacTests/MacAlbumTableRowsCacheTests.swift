import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacAlbumTableRowsCacheTests: XCTestCase {
    func testAlbumRowsRebuildOnlyWhenAlbumTracksCompletionOrDensityChange() {
        let songs: [Song] = (0..<120).map { idx in
            Song(
                id: "box-\(idx)", title: "Box Track \(idx + 1)",
                albumTitle: "Complete Archive Box", artistName: "Kieran Vale",
                trackNumber: idx % 30 + 1, discNumber: idx / 30 + 1, duration: 180,
                fileFormat: .flac, filePath: "/demo/box-\(idx).flac", sourceID: "demo-src"
            )
        }
        let discs: [(number: Int, title: String, songs: [Song])] = (1...4).map { disc in
            (disc, "Disc \(disc)", songs.filter { $0.discNumber == disc })
        }
        let cache = MacAlbumTableRowsCache()
        var builds = 0
        func rows(
            albumID: String = "album-1", songCount: Int = 120,
            completion: AppleMusicAlbumCompletion? = nil, rowHeight: CGFloat = MacSongsRowDensity.standard.rowHeight
        ) -> MacAlbumTableRows {
            cache.rows(albumID: albumID, songs: nil, songCount: songCount, completion: completion, rowHeight: rowHeight) {
                builds += 1
                return discs
            }
        }

        XCTAssertEqual(rows().rows.count, 124, "Four disc headers plus 120 tracks")
        for _ in 0..<16 { _ = rows() }
        XCTAssertEqual(builds, 1, "Body passes while scrolling must reuse the grouped rows")

        _ = rows(rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 2, "Changing row density rebuilds the rows")
        _ = rows(albumID: "album-2", rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 3, "Another album rebuilds the rows")
        _ = rows(albumID: "album-2", songCount: 119, rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 4, "A changed track list rebuilds the rows")

        let completion = AppleMusicAlbumCompletion(songs: Array(songs.prefix(3)), catalogOnlySongIDs: ["box-2"])
        _ = rows(albumID: "album-2", songCount: 119, completion: completion, rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        _ = rows(albumID: "album-2", songCount: 119, completion: completion, rowHeight: MacSongsRowDensity.relaxed.rowHeight)
        XCTAssertEqual(builds, 5, "Apple Music completion rebuilds once, then reuses the rows")
    }
}
