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

    func testScanResolvesCueTimelineWhenDiscNumberingDoesNotStartAtOne() async throws {
        let source = makeSource()
        let host = await source.sourceID
        func movement(_ number: Int, _ duration: Int) -> [String: Any] {
            [
                "guid": "cd2-\(number)",
                "title": "CD2 \(number)",
                "duration": duration,
                "isCue": true,
                "discNo": 2,
                "trackNo": number,
                "album": ["guid": "album-cd2", "name": "精典合集 CD2"],
                "audioSpec": [
                    "format": "ape",
                    "codec": "ape",
                    "duration": duration,
                    "path": "/vol1/1000/Music/精典合集/CD2.ape",
                    "size": 412_000_000,
                ],
            ]
        }
        let detailRows = [movement(16, 245_000), movement(17, 218_500), movement(18, 263_250)]
        let catalogRows = [detailRows[2], detailRows[0], detailRows[1]]
        FnMusicSourceURLProtocol.setCatalog(count: catalogRows.count, maximumPageSize: 2_000, host: host)
        for (index, row) in catalogRows.enumerated() {
            FnMusicSourceURLProtocol.setCatalogRow(row, at: index, host: host)
        }
        FnMusicSourceURLProtocol.setAlbumTracks(detailRows, host: host)

        var songs: [Song] = []
        for try await item in try await source.scanSongs(from: "/") where item.song.isCueTrack {
            songs.append(item.song)
        }
        XCTAssertEqual(songs.map(\.title), ["CD2 16", "CD2 17", "CD2 18"])
        XCTAssertEqual(songs.map(\.cueStartTime), [0, 245.0, 463.5])
        XCTAssertEqual(songs.map(\.cueEndTime), [245.0, 463.5, 726.75])
        await source.disconnect()
    }

    func testResolveServerCueWindowsBackfillsEntireDiscOnDemand() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OnDemandCueMetadataURLProtocol.self]
        let source = FnMusicSource(
            sourceID: "fn-cue-backfill",
            host: "cue-backfill.invalid",
            port: 5667,
            useSSL: true,
            basePath: nil,
            connectionMode: .address,
            accessCode: nil,
            username: "tester",
            password: "secret",
            session: URLSession(configuration: config)
        )

        let windows = try await source.resolveServerCueWindows(
            for: FnMusicAPIProtocol.trackPath(guid: "cd2-17", fileExtension: "ape")
        )
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.songID, $0) })
        let id16 = FnMusicCatalogTrack.songID(sourceID: "fn-cue-backfill", guid: "cd2-16")
        let id17 = FnMusicCatalogTrack.songID(sourceID: "fn-cue-backfill", guid: "cd2-17")
        let id18 = FnMusicCatalogTrack.songID(sourceID: "fn-cue-backfill", guid: "cd2-18")
        XCTAssertEqual(byID[id16]?.cueStartTime, 0)
        XCTAssertEqual(byID[id16]?.cueEndTime, 245.0)
        XCTAssertEqual(byID[id17]?.cueStartTime, 245.0)
        XCTAssertEqual(byID[id17]?.cueEndTime, 463.5)
        XCTAssertEqual(byID[id18]?.cueStartTime, 463.5)
        XCTAssertEqual(byID[id18]?.cueEndTime, 726.75)
        await source.disconnect()
    }
}

private final class OnDemandCueMetadataURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let payload: [String: Any]
        if path.hasSuffix("/password-login") {
            payload = ["code": 200, "data": ["userToken": "tok-1"]]
        } else if path.hasSuffix("/track/metadata") {
            payload = [
                "code": 0,
                "data": [
                    "track": [
                        "guid": "cd2-17", "title": "CD2 17", "isCue": true,
                        "discNo": 2, "trackNo": 17, "duration": 218_500,
                        "album": ["guid": "album-cd2", "name": "精典合集 CD2"],
                    ],
                    "audioSpec": [
                        "format": "ape", "codec": "ape", "duration": 218_500,
                        "path": "/vol1/1000/Music/精典合集/CD2.ape", "size": 412_000_000,
                    ],
                ],
            ]
        } else if path.hasSuffix("/track/album-detail/list") {
            let list: [[String: Any]] = [(16, 245_000), (17, 218_500), (18, 263_250)].map { no, ms in
                [
                    "guid": "cd2-\(no)", "title": "CD2 \(no)", "isCue": true,
                    "discNo": 2, "trackNo": no, "duration": ms,
                    "album": ["guid": "album-cd2", "name": "精典合集 CD2"],
                    "audioSpec": [
                        "format": "ape", "codec": "ape", "duration": ms,
                        "path": "/vol1/1000/Music/精典合集/CD2.ape", "size": 412_000_000,
                    ],
                ]
            }
            payload = ["code": 0, "data": ["list": list, "total": list.count]]
        } else {
            payload = ["code": 0, "data": ["list": [[String: Any]](), "total": 0]]
        }
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
