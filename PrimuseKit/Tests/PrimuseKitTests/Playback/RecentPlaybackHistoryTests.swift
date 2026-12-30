import XCTest
@testable import PrimuseKit

final class RecentPlaybackHistoryTests: XCTestCase {
    func testMixedKindsDeduplicateByEntityAndKeepNewestFirst() {
        let date = Date(timeIntervalSince1970: 100)
        let items: [RecentPlaybackItem] = [
            .init(kind: .album, entityID: "same", playedAt: date),
            .init(kind: .playlist, entityID: "same", playedAt: date.addingTimeInterval(2)),
            .init(kind: .song, entityID: "song", playedAt: date.addingTimeInterval(1)),
            .init(kind: .album, entityID: "same", playedAt: date.addingTimeInterval(3)),
            .init(kind: .artist, entityID: "artist", playedAt: date.addingTimeInterval(4))
        ]
        let result = RecentPlaybackHistory.merging(items)
        XCTAssertEqual(result.map(\.kind), [.artist, .album, .playlist, .song])
        XCTAssertEqual(result[1].playedAt, date.addingTimeInterval(3))
    }

    func testBoundedHistorySurvivesEncodingWithoutQueuePayloads() throws {
        let items = (0..<100).map {
            RecentPlaybackItem(kind: .playlist, entityID: "p\($0)", playedAt: Date(timeIntervalSince1970: Double($0)))
        }
        let history = RecentPlaybackHistory.merging(items)
        XCTAssertEqual(history.count, 40)
        XCTAssertEqual(history.first?.entityID, "p99")
        let data = try JSONEncoder().encode(history)
        XCTAssertLessThan(data.count, 10_000)
        XCTAssertEqual(try JSONDecoder().decode([RecentPlaybackItem].self, from: data), history)
    }

    func testHeardSongsBringTheirAlbumsAndKeepOnlyTheNewestOfEachEntity() {
        let base = Date(timeIntervalSince1970: 1_000)
        let recorded: [RecentPlaybackItem] = [
            .init(kind: .playlist, entityID: "p1", playedAt: base.addingTimeInterval(50)),
            .init(kind: .album, entityID: "a1", playedAt: base.addingTimeInterval(10))
        ]
        let heard: [RecentPlaybackHistory.HeardSong] = [
            .init(songID: "s2", albumID: "a1", playedAt: base.addingTimeInterval(40)),
            .init(songID: "s1", albumID: nil, playedAt: base.addingTimeInterval(30)),
            .init(songID: "s2", albumID: "a1", playedAt: base.addingTimeInterval(20))
        ]
        let merged = RecentPlaybackHistory.merging(recorded: recorded, heard: heard, songsOnly: false, limit: 10)
        XCTAssertEqual(merged.map(\.id), ["playlist:p1", "album:a1", "song:s2", "song:s1"])
        XCTAssertEqual(merged[1].playedAt, base.addingTimeInterval(40))
        XCTAssertEqual(merged[2].playedAt, base.addingTimeInterval(40))
    }

    func testSongsOnlyDropsOtherKindsBeforeTheLimit() {
        let base = Date(timeIntervalSince1970: 1_000)
        let recorded = (0..<5).map {
            RecentPlaybackItem(kind: .album, entityID: "r\($0)", playedAt: base.addingTimeInterval(Double(100 + $0)))
        } + [RecentPlaybackItem(kind: .song, entityID: "picked", playedAt: base.addingTimeInterval(2.5))]
        let heard = (0..<5).map {
            RecentPlaybackHistory.HeardSong(songID: "s\($0)", albumID: "a\($0)", playedAt: base.addingTimeInterval(Double($0)))
        }
        let songs = RecentPlaybackHistory.merging(recorded: recorded, heard: heard, songsOnly: true, limit: 4)
        XCTAssertEqual(songs.map(\.id), ["song:s4", "song:s3", "song:picked", "song:s2"])
        let all = RecentPlaybackHistory.merging(recorded: recorded, heard: heard, songsOnly: false, limit: 4)
        XCTAssertEqual(all.map(\.id), ["album:r4", "album:r3", "album:r2", "album:r1"])
    }

    func testPageWindowStaysWithinItsLimitAndSkipsMissingAlbums() {
        let base = Date(timeIntervalSince1970: 100_000)
        let heard = (0..<RecentPlaybackHistory.pageHistoryWindow).map {
            RecentPlaybackHistory.HeardSong(
                songID: "s\($0)", albumID: $0.isMultiple(of: 2) ? "" : "a\($0)", playedAt: base.addingTimeInterval(-Double($0))
            )
        }
        let merged = RecentPlaybackHistory.merging(
            recorded: [], heard: heard, songsOnly: false, limit: RecentPlaybackHistory.pageLimit
        )
        XCTAssertEqual(merged.count, RecentPlaybackHistory.pageLimit)
        XCTAssertFalse(merged.contains { $0.entityID.isEmpty })
        XCTAssertEqual(Set(merged.map(\.id)).count, merged.count)
        XCTAssertEqual(merged.prefix(3).map(\.id), ["song:s0", "album:a1", "song:s1"])
        XCTAssertLessThan(RecentPlaybackHistory.sectionHistoryWindow, RecentPlaybackHistory.pageHistoryWindow)
    }

    func testInvalidDatesAndEmptySongIDsCannotContributeAlbums() throws {
        let old = Date(timeIntervalSinceReferenceDate: -123)
        let merged = RecentPlaybackHistory.merging(recorded: [
            .init(kind: .artist, entityID: " \t", playedAt: old),
            .init(kind: .playlist, entityID: "q", playedAt: .init(timeIntervalSinceReferenceDate: .nan)),
            .init(kind: .song, entityID: "a", playedAt: old)
        ], heard: [
            .init(songID: " \n", albumID: "ghost", playedAt: old),
            .init(songID: "s", albumID: "other", playedAt: .init(timeIntervalSinceReferenceDate: .infinity)),
            .init(songID: " a ", albumID: "a", playedAt: old)
        ], songsOnly: false, limit: 4)
        XCTAssertEqual(merged.map(\.id), ["album:a", "song: a ", "song:a"])
        XCTAssertNoThrow(try JSONEncoder().encode(merged))
    }

    func testRepeatedPlaysMatchNewestFirstScanForEveryLimit() {
        var seed: UInt64 = 91
        let kinds: [RecentPlaybackItem.Kind] = [.song, .artist, .playlist, .album]
        let input = (0..<512).map { _ -> RecentPlaybackItem in
            seed = seed &* 6364136223846793005 &+ 1
            let kind = kinds[Int(seed >> 48) % 4]
            return .init(kind: kind, entityID: String(seed % 17),
                         playedAt: Date(timeIntervalSinceReferenceDate: Double(seed % 23)))
        }
        var seen = Set<String>()
        let unique = input.sorted {
            $0.playedAt == $1.playedAt ? $0.id < $1.id : $0.playedAt > $1.playedAt
        }.filter { seen.insert($0.id).inserted }
        for limit in [-1, 0, 1, 20, 100] {
            let result = RecentPlaybackHistory.merging(input, limit: limit)
            XCTAssertEqual(result, Array(unique.prefix(max(0, limit))))
            XCTAssertEqual(RecentPlaybackHistory.merging(input.reversed(), limit: limit), result)
            XCTAssertEqual(RecentPlaybackHistory.merging(result, limit: limit), result)
        }
    }
}
