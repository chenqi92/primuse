import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 飞牛 CUE 分轨在整库扫描里补起点的接线：`/track/stream` 给的是整轨文件，没有起点的分轨
/// 每首都从整轨开头放。严格校验对不上整轨时，扫描出来的歌也要按曲号带上估出的起止时间。
extension FnMusicSourceTests {
    func testScanEstimatesCueStartsWhenTheListingDoesNotCoverTheWholeImage() async throws {
        let source = makeSource()
        let host = await source.sourceID
        // 整轨 10 分钟，曲库列表和专辑详情都只有前三首（合计 5 分钟），差得比首轨前隙上限多。
        let image: [String: Any] = ["duration": 600_000, "path": "/disc/partial.flac"]
        func movement(_ number: Int) -> [String: Any] {
            ["guid": "partial-\(number)", "title": "Partial \(number)", "duration": 100_000,
             "isCue": true, "trackNo": number, "album": ["guid": "album-0", "name": "Album"],
             "audioSpec": image]
        }
        FnMusicSourceURLProtocol.setCatalog(count: 3, maximumPageSize: 2_000, host: host)
        for (index, number) in [(0, 3), (1, 1), (2, 2)] {
            FnMusicSourceURLProtocol.setCatalogRow(movement(number), at: index, host: host)
        }
        FnMusicSourceURLProtocol.setAlbumTracks([movement(1), movement(2), movement(3)], host: host)
        var songs: [Song] = []
        for try await item in try await source.scanSongs(from: "/") where item.song.isCueTrack {
            songs.append(item.song)
        }
        XCTAssertEqual(songs.map(\.title), ["Partial 1", "Partial 2", "Partial 3"])
        XCTAssertEqual(songs.map(\.cueStartTime), [0, 100, 200])
        XCTAssertEqual(songs.map(\.cueEndTime), [100, 200, 300])
        XCTAssertEqual(Set(songs.map(\.filePath)).count, 3)
        await source.disconnect()
    }

    func testScanResolvesCueTimelineWhenAudioSpecEchoesTrackDuration() async throws {
        let source = makeSource()
        let host = await source.sourceID
        func movement(_ number: Int, _ duration: Int) -> [String: Any] {
            [
                "guid": "ape-\(number)",
                "title": "APE \(number)",
                "duration": duration,
                "isCue": true,
                "trackNo": number,
                "album": ["guid": "album-ape", "name": "藕断丝连"],
                "audioSpec": [
                    "format": "ape",
                    "codec": "ape",
                    "duration": duration,
                    "path": "/vol1/1000/Music/陈瑞《藕断丝连》/陈瑞. - 藕断丝连.专辑.ape",
                    "size": 486_801_322,
                ],
            ]
        }
        let rows = [movement(3, 290_960), movement(1, 276_306), movement(2, 266_960)]
        FnMusicSourceURLProtocol.setCatalog(count: rows.count, maximumPageSize: 2_000, host: host)
        for (index, row) in rows.enumerated() {
            FnMusicSourceURLProtocol.setCatalogRow(row, at: index, host: host)
        }
        var songs: [Song] = []
        for try await item in try await source.scanSongs(from: "/") where item.song.isCueTrack {
            songs.append(item.song)
        }
        XCTAssertEqual(songs.map(\.title), ["APE 1", "APE 2", "APE 3"])
        XCTAssertEqual(songs.map(\.fileFormat), [.ape, .ape, .ape])
        XCTAssertEqual(songs.map(\.cueStartTime), [0, 276.306, 543.266])
        XCTAssertEqual(songs.map(\.cueEndTime), [276.306, 543.266, 834.226])
        await source.disconnect()
    }
}
