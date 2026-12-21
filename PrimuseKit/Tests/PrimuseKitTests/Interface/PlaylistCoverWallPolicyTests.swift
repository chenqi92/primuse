import XCTest
@testable import PrimuseKit

final class PlaylistCoverWallPolicyTests: XCTestCase {
    private func song(_ id: String, album: String?) -> Song {
        Song(id: id, title: id, albumID: album, albumTitle: album.map { "专辑\($0)" }, artistName: "远湾乐团",
             fileFormat: .flac, filePath: "/Music/\(id).flac", sourceID: "wall")
    }

    func testCoversKeepOneTilePerAlbumInPlaylistOrder() {
        let songs = [song("a1", album: "A"), song("a2", album: "A"), song("b1", album: "B"),
                     song("loose", album: nil), song("c1", album: "C"), song("b2", album: "B")]
        let covers = PlaylistCoverWallPolicy.covers(from: songs)
        XCTAssertEqual(covers.map(\.id), ["A", "B", "song:loose", "C"])
        XCTAssertEqual(covers.first?.songID, "a1", "同一张专辑用最先出现的那首的封面")
        XCTAssertEqual(PlaylistCoverWallPolicy.covers(from: songs, limit: 2).map(\.id), ["A", "B"])
    }

    func testTheResumeAlbumMovesToTheFrontWithoutGrowingPastTheLimit() {
        let covers = ["A", "B", "C"].map { PlaylistWallCover(song: song($0.lowercased(), album: $0)) }
        let resume = PlaylistWallCover(song: song("c9", album: "C"))
        XCTAssertEqual(PlaylistCoverWallPolicy.promoting(resume, in: covers).map(\.id), ["C", "A", "B"])
        let fresh = PlaylistWallCover(song: song("z", album: "Z"))
        XCTAssertEqual(PlaylistCoverWallPolicy.promoting(fresh, in: covers, limit: 3).map(\.id), ["Z", "A", "B"])
        XCTAssertEqual(PlaylistCoverWallPolicy.promoting(nil, in: covers).map(\.id), ["A", "B", "C"])
    }

    func testFewCoversMakeASinglePosterOrFewerBiggerColumns() {
        XCTAssertEqual(PlaylistCoverWallPolicy.layout(coverCount: 0, columns: 9), .single)
        XCTAssertEqual(PlaylistCoverWallPolicy.layout(coverCount: 3, columns: 9), .single)
        XCTAssertEqual(PlaylistCoverWallPolicy.layout(coverCount: 4, columns: 9), .wall(columns: 7))
        XCTAssertEqual(PlaylistCoverWallPolicy.layout(coverCount: 11, columns: 9), .wall(columns: 7))
        XCTAssertEqual(PlaylistCoverWallPolicy.layout(coverCount: 12, columns: 9), .wall(columns: 9))
        XCTAssertEqual(PlaylistCoverWallPolicy.layout(coverCount: 40, columns: 4), .wall(columns: 4))
    }

    func testTilesUseEachCoverAtMostTwiceAndNeverBesideItself() {
        let columns = 7
        let tiles = PlaylistCoverWallPolicy.tiles(count: 42, columns: columns, covers: 12, highlight: 16)
        XCTAssertEqual(tiles.count, 42)
        XCTAssertEqual(tiles[16], 0, "亮着的那一格放上次听到那首的专辑")
        XCTAssertEqual(tiles.filter { $0 == 0 }.count, 1, "它在别处不再出现")
        var uses: [Int: Int] = [:]
        for case let cover? in tiles { uses[cover, default: 0] += 1 }
        XCTAssertLessThanOrEqual(uses.values.max() ?? 0, PlaylistCoverWallPolicy.maximumRepeats)
        let filled = tiles.compactMap { $0 }.count
        XCTAssertLessThanOrEqual(filled, 23, "12 张各至多两次，0 号只占亮着的一格，其余是取色块")
        XCTAssertGreaterThanOrEqual(filled, 16)
        for index in tiles.indices {
            guard let cover = tiles[index] else { continue }
            if index % columns > 0 { XCTAssertNotEqual(tiles[index - 1], cover, "第 \(index) 格和左边相同") }
            if index >= columns { XCTAssertNotEqual(tiles[index - columns], cover, "第 \(index) 格和上边相同") }
        }
    }

    func testTilesWithPlentyOfCoversFillEveryCell() {
        let tiles = PlaylistCoverWallPolicy.tiles(count: 54, columns: 9, covers: 40)
        XCTAssertFalse(tiles.contains(nil))
        XCTAssertEqual(PlaylistCoverWallPolicy.tiles(count: 3, columns: 3, covers: 0), [nil, nil, nil])
        XCTAssertTrue(PlaylistCoverWallPolicy.tiles(count: 0, columns: 3, covers: 5).isEmpty)
    }
}
