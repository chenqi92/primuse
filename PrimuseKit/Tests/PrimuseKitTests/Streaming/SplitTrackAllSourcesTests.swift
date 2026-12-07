import Foundation
import Testing
@testable import PrimuseKit

@Suite("Split-Track Timeline Across Server Sources")
struct SplitTrackAllSourcesTests {
    private func fnCueRow(
        guid: String,
        trackNo: Int,
        durationMs: Int,
        imagePath: String? = "/music/Album/CDImage.flac",
        imageDurationMs: Int? = 600_000,
        albumGUID: String? = "album-1",
        startTime: Double? = nil,
        endTime: Double? = nil,
        cueSheet: String? = nil,
        fileName: String? = nil,
        discNo: Int? = nil,
        fileSize: Int64? = nil
    ) throws -> FnMusicCatalogTrack {
        var audio: [String: Any] = ["format": "flac"]
        if let imagePath { audio["path"] = imagePath }
        if let imageDurationMs { audio["duration"] = imageDurationMs }
        if let fileSize { audio["size"] = fileSize }
        var json: [String: Any] = [
            "guid": guid,
            "title": "Track \(trackNo)",
            "isCue": true,
            "trackNo": trackNo,
            "duration": durationMs,
            "audioSpec": audio,
        ]
        if let albumGUID { json["albumGUID"] = albumGUID }
        if let startTime { json["startTime"] = startTime }
        if let endTime { json["endTime"] = endTime }
        if let cueSheet { json["cueSheet"] = cueSheet }
        if let fileName { json["filename"] = fileName }
        if let discNo { json["discNo"] = discNo }
        return try #require(FnMusicCatalogTrack(json: json))
    }

    /// 整轨 15 分钟、曲目合计 5 分钟的一张碟；`numbered` 为假时模拟不带曲号的精简曲目行。
    private static func shortImageRow(_ number: Int, numbered: Bool = true) -> [String: Any] {
        var row: [String: Any] = [
            "guid": "s-\(number)", "title": "Short \(number)", "isCue": true, "duration": 100_000,
            "albumGUID": "album-short",
            "audioSpec": ["format": "flac", "path": "/music/Short.flac", "duration": 900_000],
        ]
        if numbered { row["trackNo"] = number }
        return row
    }

    @Test("Feiniu CUE reconstructs timeline with CD pregap and integer-second duration rounding")
    func fnMusicPregapAndRoundingDrift() throws {
        // 1. 含 2.0s 首轨前隙（INDEX 00 00:00:00 -> INDEX 01 00:02:00）：
        // 三轨时长之和 598.0s，整轨 600.0s，首轨起点应为 2.0s 而非置 nil 退回 0:00。
        var pregapGroup = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "p-1", trackNo: 1, durationMs: 198_000, imageDurationMs: 600_000),
            fnCueRow(guid: "p-2", trackNo: 2, durationMs: 200_000, imageDurationMs: 600_000),
            fnCueRow(guid: "p-3", trackNo: 3, durationMs: 200_000, imageDurationMs: 600_000),
        ] {
            let buffered = pregapGroup.buffer(track)
            #expect(buffered)
        }
        let pregapSongs = try pregapGroup.resolvedTracks().map { try #require($0.makeSong(sourceID: "fn")) }
        #expect(pregapSongs.map(\.cueStartTime) == [2.0, 200.0, 400.0])
        #expect(pregapSongs.map(\.cueEndTime) == [200.0, 400.0, 600.0])

        // 2. audioSpec.duration 按整秒截断导致的百毫秒级误差（如 599_000ms vs 分轨合计 599_760ms）。
        var roundedGroup = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "r-1", trackNo: 1, durationMs: 199_920, imageDurationMs: 599_000),
            fnCueRow(guid: "r-2", trackNo: 2, durationMs: 199_920, imageDurationMs: 599_000),
            fnCueRow(guid: "r-3", trackNo: 3, durationMs: 199_920, imageDurationMs: 599_000),
        ] {
            let buffered = roundedGroup.buffer(track)
            #expect(buffered)
        }
        let roundedSongs = try roundedGroup.resolvedTracks().map { try #require($0.makeSong(sourceID: "fn")) }
        #expect(roundedSongs.map(\.cueStartTime) == [0.0, 199.92, 399.84])
        #expect(roundedSongs.map(\.cueEndTime) == [199.92, 399.84, 599.0])

        // 3. 首轨为 DATA 轨被服务端跳过（音频轨从 2..4 连续）或缺少 audioSpec.duration 时仍能重建不同起点。
        var dataTrackOne = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "d-2", trackNo: 2, durationMs: 120_000, imageDurationMs: 360_000),
            fnCueRow(guid: "d-3", trackNo: 3, durationMs: 120_000, imageDurationMs: 360_000),
            fnCueRow(guid: "d-4", trackNo: 4, durationMs: 120_000, imageDurationMs: 360_000),
        ] {
            let buffered = dataTrackOne.buffer(track)
            #expect(buffered)
        }
        #expect(dataTrackOne.resolvedTracks().map(\.cueStartTime) == [0.0, 120.0, 240.0])

        var missingImageDuration = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "m-1", trackNo: 1, durationMs: 100_000, imageDurationMs: nil),
            fnCueRow(guid: "m-2", trackNo: 2, durationMs: 150_000, imageDurationMs: nil),
        ] {
            let buffered = missingImageDuration.buffer(track)
            #expect(buffered)
        }
        #expect(missingImageDuration.resolvedTracks().map(\.cueStartTime) == [0.0, 100.0])
    }

    @Test("Feiniu CUE estimates a sequential timeline only when the strict check fails and numbering starts at 1")
    func fnMusicSequentialEstimateForUnmatchedImages() throws {
        // 列表只给了前三首（合计 300s，整轨 600s，差得比首轨前隙上限多）：严格校验不定位，
        // 估算按曲号把时长首尾相接，从整轨 0:00 排起。
        var tailMissing = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "t-3", trackNo: 3, durationMs: 100_000),
            fnCueRow(guid: "t-1", trackNo: 1, durationMs: 100_000),
            fnCueRow(guid: "t-2", trackNo: 2, durationMs: 100_000),
        ] {
            let buffered = tailMissing.buffer(track)
            #expect(buffered)
        }
        #expect(tailMissing.resolvedTracks().allSatisfy { $0.cueStartTime == nil })
        let estimated = try tailMissing.resolvedTracks(estimatingUnmatched: true)
            .map { try #require($0.makeSong(sourceID: "fn")) }
        #expect(estimated.map(\.title) == ["Track 1", "Track 2", "Track 3"])
        #expect(estimated.map(\.cueStartTime) == [0, 100, 200])
        #expect(estimated.map(\.cueEndTime) == [100, 200, 300])

        // 严格校验能对上的照旧用严格结果（首轨前隙 2s），估算不改写它。
        var pregap = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "g-1", trackNo: 1, durationMs: 299_000, imageDurationMs: 600_000),
            fnCueRow(guid: "g-2", trackNo: 2, durationMs: 299_000, imageDurationMs: 600_000),
        ] {
            _ = pregap.buffer(track)
        }
        #expect(pregap.resolvedTracks(estimatingUnmatched: true).map(\.cueStartTime) == [2, 301])

        // 整轨时长互相冲突（同一路径报不同整轨总长，或文件大小各异的多文件 CUE）、
        // 合计超出整轨、缺了前面的曲号：都不估，播放仍从各自文件开头放。
        var differingImages = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "x-1", trackNo: 1, durationMs: 100_000, imageDurationMs: 200_000),
            fnCueRow(guid: "x-2", trackNo: 2, durationMs: 100_000, imageDurationMs: 250_000),
        ] {
            _ = differingImages.buffer(track)
        }
        #expect(differingImages.resolvedTracks(estimatingUnmatched: true).allSatisfy { $0.cueStartTime == nil })

        var differingFileSizes = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "sz-1", trackNo: 1, durationMs: 200_000, imagePath: nil, imageDurationMs: 200_000, fileSize: 24_618_471),
            fnCueRow(guid: "sz-2", trackNo: 2, durationMs: 250_000, imagePath: nil, imageDurationMs: 250_000, fileSize: 63_875_209),
        ] {
            _ = differingFileSizes.buffer(track)
        }
        #expect(differingFileSizes.resolvedTracks(estimatingUnmatched: true).allSatisfy { $0.cueStartTime == nil })

        var overshoot = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "o-1", trackNo: 1, durationMs: 100_000, imageDurationMs: 250_000),
            fnCueRow(guid: "o-2", trackNo: 2, durationMs: 100_000, imageDurationMs: 250_000),
            fnCueRow(guid: "o-3", trackNo: 3, durationMs: 100_000, imageDurationMs: 250_000),
        ] {
            _ = overshoot.buffer(track)
        }
        #expect(overshoot.resolvedTracks(estimatingUnmatched: true).allSatisfy { $0.cueStartTime == nil })

        var loneSecond = FnMusicCueTrackGroups()
        let second = try fnCueRow(guid: "l-2", trackNo: 2, durationMs: 100_000)
        _ = loneSecond.buffer(second)
        #expect(loneSecond.resolvedTracks(estimatingUnmatched: true).first?.cueStartTime == nil)

        var loneFirst = FnMusicCueTrackGroups()
        let opening = try fnCueRow(guid: "l-1", trackNo: 1, durationMs: 100_000)
        _ = loneFirst.buffer(opening)
        let first = try #require(loneFirst.resolvedTracks(estimatingUnmatched: true).first)
        #expect(first.cueStartTime == 0)
        #expect(first.cueEndTime == 100)
    }

    @Test("Feiniu CUE rows without a file path group per album disc")
    func fnMusicPathlessRowsGroupPerDisc() throws {
        var groups = FnMusicCueTrackGroups()
        for track in try [
            fnCueRow(guid: "a-1", trackNo: 1, durationMs: 100_000, imagePath: nil, imageDurationMs: nil, discNo: 1),
            fnCueRow(guid: "b-1", trackNo: 1, durationMs: 120_000, imagePath: nil, imageDurationMs: nil, discNo: 2),
            fnCueRow(guid: "a-2", trackNo: 2, durationMs: 100_000, imagePath: nil, imageDurationMs: nil, discNo: 1),
            fnCueRow(guid: "b-2", trackNo: 2, durationMs: 120_000, imagePath: nil, imageDurationMs: nil, discNo: 2),
        ] {
            let buffered = groups.buffer(track)
            #expect(buffered)
        }
        let byID = Dictionary(uniqueKeysWithValues: groups.resolvedTracks().map { ($0.guid, $0) })
        #expect(byID["a-1"]?.cueStartTime == 0)
        #expect(byID["a-2"]?.cueStartTime == 100)
        #expect(byID["b-1"]?.cueStartTime == 0)
        #expect(byID["b-2"]?.cueStartTime == 120)
    }

    @Test("Feiniu catalog resolution estimates after album detail and when album detail fails")
    func fnMusicResolvedCatalogEstimatesAfterAlbumDetail() async throws {
        // 曲目行不带曲号：专辑详情补上曲号后，整轨仍对不上，按曲号估算。
        let detailLibrary = FnMusicLibraryClient { request in
            let rows: [[String: Any]] = request.path == "/track/album-detail/list"
                ? (1...3).map { Self.shortImageRow($0) } : []
            let payload: [String: Any] = ["list": rows, "total": rows.count]
            return try JSONSerialization.data(withJSONObject: payload)
        }
        var slimRows = FnMusicCueTrackGroups()
        for number in 1...3 {
            let track = try #require(FnMusicCatalogTrack(json: Self.shortImageRow(number, numbered: false)))
            _ = slimRows.buffer(track)
        }
        let resolved = try await slimRows.resolvedCatalog(using: detailLibrary)
        #expect(resolved.complete)
        let starts = Dictionary(uniqueKeysWithValues: resolved.tracks.map { ($0.guid, $0.cueStartTime) })
        #expect(starts == ["s-1": 0, "s-2": 100, "s-3": 200])

        // 专辑详情读失败：记成不完整，但手上的曲目照样估算。
        let failingLibrary = FnMusicLibraryClient { _ in throw URLError(.notConnectedToInternet) }
        var listed = FnMusicCueTrackGroups()
        for number in 1...2 {
            let track = try #require(FnMusicCatalogTrack(json: Self.shortImageRow(number)))
            _ = listed.buffer(track)
        }
        let partial = try await listed.resolvedCatalog(using: failingLibrary)
        #expect(!partial.complete)
        #expect(partial.tracks.map(\.cueStartTime) == [0, 100])
        #expect(partial.tracks.map(\.cueEndTime) == [100, 200])
    }

    @Test("Feiniu unlocated CUE summary counts tracks and the step each image stopped at")
    func fnMusicUnlocatedSummary() throws {
        let located = try fnCueRow(guid: "ok-1", trackNo: 1, durationMs: 100_000, startTime: 0, endTime: 100)
        #expect(located.cueStartTime == 0)
        #expect(FnMusicCueTrackGroups.unlocatedSummary([located]) == nil)
        let tracks = try [
            located,
            fnCueRow(guid: "d-1", trackNo: 1, durationMs: 200_000, imagePath: "/music/Multi.cue", imageDurationMs: 200_000),
            fnCueRow(guid: "d-2", trackNo: 2, durationMs: 250_000, imagePath: "/music/Multi.cue", imageDurationMs: 250_000),
            fnCueRow(guid: "n-3", trackNo: 3, durationMs: 100_000, imagePath: "/music/Lone.flac"),
        ]
        #expect(FnMusicCueTrackGroups.unlocatedSummary(tracks)
            == "tracks=3 images=2 withoutImage=0 imageDurationsDiffer=1 numberingNotFromOne=1")
    }

    @Test("Feiniu 1.1.19 CUE rows echoing per-track duration in audioSpec resolve whole-image timeline")
    func fnMusicEchoedSegmentDurationInAudioSpec() async throws {
        func apeRow(_ number: Int, _ durationMs: Int) throws -> FnMusicCatalogTrack {
            let json: [String: Any] = [
                "guid": "ape-\(number)",
                "title": "Track \(number)",
                "isCue": true,
                "trackNo": number,
                "duration": durationMs,
                "album": ["guid": "album-ape", "name": "藕断丝连"],
                "audioSpec": [
                    "format": "ape",
                    "codec": "ape",
                    "duration": durationMs,
                    "path": "/vol1/1000/Music/陈瑞《藕断丝连》/陈瑞. - 藕断丝连.专辑.ape",
                    "size": 486_801_322,
                ],
            ]
            return try #require(FnMusicCatalogTrack(json: json))
        }

        let allRows = try [
            apeRow(1, 276_306),
            apeRow(2, 266_960),
            apeRow(3, 290_960),
        ]
        var fullWalk = FnMusicCueTrackGroups()
        for row in [allRows[2], allRows[0], allRows[1]] {
            let buffered = fullWalk.buffer(row)
            #expect(buffered)
        }
        // 全库翻页已经齐了时不应再去拉专辑详情：一旦请求就会报错并把 complete 置 false。
        let uncalledLibrary = FnMusicLibraryClient { _ in
            throw URLError(.badServerResponse)
        }
        let catalog = try await fullWalk.resolvedCatalog(using: uncalledLibrary)
        #expect(catalog.complete)
        #expect(catalog.tracks.map(\.cueStartTime) == [0, 276.306, 543.266])
        #expect(catalog.tracks.map(\.cueEndTime) == [276.306, 543.266, 834.226])

        // 搜索或收藏只拿到第 3 首时，经专辑详情补齐后同样能算出准确起止时间。
        let subsetLibrary = FnMusicLibraryClient { request in
            #expect(request.path == "/track/album-detail/list")
            let list: [[String: Any]] = [
                (1, 276_306), (2, 266_960), (3, 290_960),
            ].map { number, ms in
                [
                    "guid": "ape-\(number)", "title": "Track \(number)", "isCue": true,
                    "trackNo": number, "duration": ms,
                    "album": ["guid": "album-ape", "name": "藕断丝连"],
                    "audioSpec": [
                        "format": "ape", "codec": "ape", "duration": ms,
                        "path": "/vol1/1000/Music/陈瑞《藕断丝连》/陈瑞. - 藕断丝连.专辑.ape",
                        "size": 486_801_322,
                    ],
                ]
            }
            return try JSONSerialization.data(withJSONObject: ["list": list, "total": list.count])
        }
        let locatedSubset = try await FnMusicCueTrackGroups.resolveSubset([allRows[2]], using: subsetLibrary)
        #expect(locatedSubset.first?.cueStartTime == 543.266)
        #expect(locatedSubset.first?.cueEndTime == 834.226)
    }

    @Test("Feiniu 1.1.19 single-image CUE resolves continuous CD2 numbering, DATA track skip, scraped gaps, duplicate sheets, and single-track lookup")
    func fnMusicNonOneBasedAndMultiDiscCueTimelines() async throws {
        func cue119Row(
            guid: String, trackNo: Int, durationMs: Int,
            path: String = "/vol1/1000/Music/精典合集/CD2.ape",
            fileName: String? = nil, size: Int64 = 412_000_000,
            albumGUID: String = "album-cd2", discNo: Int? = 2
        ) throws -> FnMusicCatalogTrack {
            var audioSpec: [String: Any] = ["format": "ape", "codec": "ape", "duration": durationMs, "size": size]
            if !path.isEmpty { audioSpec["path"] = path }
            var json: [String: Any] = [
                "guid": guid, "title": "Track \(trackNo)", "isCue": true,
                "trackNo": trackNo, "duration": durationMs,
                "album": ["guid": albumGUID, "name": "精典合集"],
                "audioSpec": audioSpec,
            ]
            if let discNo { json["discNo"] = discNo }
            if let fileName { json["filename"] = fileName }
            return try #require(FnMusicCatalogTrack(json: json))
        }

        // 1) 多碟连号 CD2（曲号 16..18）+ 飞牛 1.1.19 回显分轨时长：按专辑详情完整集合推算起点。
        let cd2Rows = try [
            cue119Row(guid: "cd2-16", trackNo: 16, durationMs: 245_000),
            cue119Row(guid: "cd2-17", trackNo: 17, durationMs: 218_500),
            cue119Row(guid: "cd2-18", trackNo: 18, durationMs: 263_250),
        ]
        let cd2Library = FnMusicLibraryClient { request in
            switch request.path {
            case "/track/metadata":
                let guid = request.queryItems.first(where: { $0.name == "guid" })?.value ?? ""
                #expect(guid == "cd2-17")
                let payload: [String: Any] = [
                    "track": [
                        "guid": "cd2-17", "title": "Track 17", "isCue": true,
                        "trackNo": 17, "discNo": 2, "duration": 218_500,
                        "album": ["guid": "album-cd2", "name": "精典合集"],
                    ],
                    "audioSpec": [
                        "format": "ape", "codec": "ape", "duration": 218_500,
                        "path": "/vol1/1000/Music/精典合集/CD2.ape", "size": 412_000_000,
                    ],
                ]
                return try JSONSerialization.data(withJSONObject: payload)
            case "/track/album-detail/list":
                let list: [[String: Any]] = [(16, 245_000), (17, 218_500), (18, 263_250)].map { no, ms in
                    [
                        "guid": "cd2-\(no)", "title": "Track \(no)", "isCue": true,
                        "trackNo": no, "discNo": 2, "duration": ms,
                        "album": ["guid": "album-cd2", "name": "精典合集"],
                        "audioSpec": [
                            "format": "ape", "codec": "ape", "duration": ms,
                            "path": "/vol1/1000/Music/精典合集/CD2.ape", "size": 412_000_000,
                        ],
                    ]
                }
                return try JSONSerialization.data(withJSONObject: ["list": list, "total": list.count])
            default:
                throw URLError(.badURL)
            }
        }
        var cd2Groups = FnMusicCueTrackGroups()
        for row in [cd2Rows[2], cd2Rows[0], cd2Rows[1]] { _ = cd2Groups.buffer(row) }
        let cd2Resolved = try await cd2Groups.resolvedCatalog(using: cd2Library)
        #expect(cd2Resolved.complete)
        #expect(cd2Resolved.tracks.map(\.guid) == ["cd2-16", "cd2-17", "cd2-18"])
        #expect(cd2Resolved.tracks.map(\.cueStartTime) == [0, 245.0, 463.5])
        #expect(cd2Resolved.tracks.map(\.cueEndTime) == [245.0, 463.5, 726.75])
        #expect(FnMusicCueTrackGroups.unlocatedSummary(cd2Resolved.tracks) == nil)

        // 起播前按单曲 GUID 即时反查整张碟所有分轨起止时间。
        let onDemand = try await cd2Library.resolvedCueTracks(forTrackGUID: "cd2-17")
        let onDemandByID = Dictionary(uniqueKeysWithValues: onDemand.map { ($0.guid, $0) })
        #expect(onDemandByID["cd2-16"]?.cueStartTime == 0)
        #expect(onDemandByID["cd2-17"]?.cueStartTime == 245.0)
        #expect(onDemandByID["cd2-17"]?.cueEndTime == 463.5)
        #expect(onDemandByID["cd2-18"]?.cueStartTime == 463.5)

        // 2) 首轨 DATA 被跳过（2..4）与刮削跳号（1, 2, 4）在专辑详情可用时照常定位，
        // 但专辑详情离线失败且仅握有非 1 起始子集（[3, 6]）时拒绝从 0:00 误估。
        var skippedData = FnMusicCueTrackGroups()
        for row in try [
            cue119Row(guid: "data-2", trackNo: 2, durationMs: 180_000, path: "/music/Enhanced.flac", discNo: 1),
            cue119Row(guid: "data-3", trackNo: 3, durationMs: 210_000, path: "/music/Enhanced.flac", discNo: 1),
            cue119Row(guid: "data-4", trackNo: 4, durationMs: 195_000, path: "/music/Enhanced.flac", discNo: 1),
        ] { _ = skippedData.buffer(row) }
        #expect(skippedData.resolvedTracks(estimatingUnmatched: true).map(\.cueStartTime) == [0, 180.0, 390.0])

        var gapped = FnMusicCueTrackGroups()
        for row in try [
            cue119Row(guid: "gap-1", trackNo: 1, durationMs: 120_000, path: "/music/Scraped.flac", discNo: 1),
            cue119Row(guid: "gap-2", trackNo: 2, durationMs: 150_000, path: "/music/Scraped.flac", discNo: 1),
            cue119Row(guid: "gap-4", trackNo: 4, durationMs: 170_000, path: "/music/Scraped.flac", discNo: 1),
        ] { _ = gapped.buffer(row) }
        #expect(gapped.resolvedTracks(estimatingUnmatched: true).map(\.cueStartTime) == [0, 120.0, 270.0])

        let offlineLibrary = FnMusicLibraryClient { _ in throw URLError(.notConnectedToInternet) }
        var offlineSubset = FnMusicCueTrackGroups()
        for row in try [
            cue119Row(guid: "sub-3", trackNo: 3, durationMs: 200_000, path: "/music/Offline.ape", albumGUID: "offline-album"),
            cue119Row(guid: "sub-6", trackNo: 6, durationMs: 210_000, path: "/music/Offline.ape", albumGUID: "offline-album"),
        ] { _ = offlineSubset.buffer(row) }
        let offlineResult = try await offlineSubset.resolvedCatalog(using: offlineLibrary)
        #expect(!offlineResult.complete)
        #expect(offlineResult.tracks.allSatisfy { $0.cueStartTime == nil })

        // 3) 同目录双编码 CUE 重复索引同一整轨（如 Album.cue + Album.utf8.cue）：两份曲号各自从 0:00 对齐。
        var duplicateSheets = FnMusicCueTrackGroups()
        for row in try [
            cue119Row(guid: "gbk-1", trackNo: 1, durationMs: 200_000, path: "/music/Dup.ape", discNo: 1),
            cue119Row(guid: "gbk-2", trackNo: 2, durationMs: 220_000, path: "/music/Dup.ape", discNo: 1),
            cue119Row(guid: "utf8-1", trackNo: 1, durationMs: 200_000, path: "/music/Dup.ape", discNo: 1),
            cue119Row(guid: "utf8-2", trackNo: 2, durationMs: 220_000, path: "/music/Dup.ape", discNo: 1),
        ] { _ = duplicateSheets.buffer(row) }
        let dupByID = Dictionary(
            uniqueKeysWithValues: duplicateSheets.resolvedTracks(estimatingUnmatched: true).map { ($0.guid, $0) }
        )
        #expect(dupByID["gbk-1"]?.cueStartTime == 0)
        #expect(dupByID["gbk-2"]?.cueStartTime == 200.0)
        #expect(dupByID["utf8-1"]?.cueStartTime == 0)
        #expect(dupByID["utf8-2"]?.cueStartTime == 200.0)

        // 4) 仅带裸文件名的多碟整轨（如 CDImage.ape）按碟号隔离，不混成同一镜像。
        var bareFilenameMultiDisc = FnMusicCueTrackGroups()
        for row in try [
            cue119Row(guid: "d1-1", trackNo: 1, durationMs: 180_000, path: "", fileName: "CDImage.ape", size: 350_000_000, discNo: 1),
            cue119Row(guid: "d1-2", trackNo: 2, durationMs: 200_000, path: "", fileName: "CDImage.ape", size: 350_000_000, discNo: 1),
            cue119Row(guid: "d2-1", trackNo: 1, durationMs: 210_000, path: "", fileName: "CDImage.ape", size: 360_000_000, discNo: 2),
            cue119Row(guid: "d2-2", trackNo: 2, durationMs: 190_000, path: "", fileName: "CDImage.ape", size: 360_000_000, discNo: 2),
        ] { _ = bareFilenameMultiDisc.buffer(row) }
        let bareByID = Dictionary(
            uniqueKeysWithValues: bareFilenameMultiDisc.resolvedTracks().map { ($0.guid, $0) }
        )
        #expect(bareByID["d1-2"]?.cueStartTime == 180.0)
        #expect(bareByID["d2-1"]?.cueStartTime == 0)
        #expect(bareByID["d2-2"]?.cueStartTime == 210.0)
    }

    @Test("Feiniu inline cueSheet text and millisecond offsets resolve per-track windows")
    func fnMusicInlineSheetAndMillisecondOffsets() throws {
        let sheet = """
        FILE "Disc.wav" WAVE
          TRACK 01 AUDIO
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            INDEX 01 02:30:00
          TRACK 03 AUDIO
            INDEX 01 05:15:30
        """
        let fromSheet = try fnCueRow(
            guid: "inline-2", trackNo: 2, durationMs: 165_400,
            imagePath: nil, imageDurationMs: 600_000, cueSheet: sheet, fileName: "Disc.wav"
        )
        #expect(fromSheet.cueStartTime == 150.0)
        #expect(fromSheet.cueEndTime == 315.4)

        let fromMilliseconds = try fnCueRow(
            guid: "ms-3", trackNo: 3, durationMs: 180_000,
            imageDurationMs: 600_000, startTime: 300_000, endTime: 480_000
        )
        #expect(fromMilliseconds.cueStartTime == 300.0)
        #expect(fromMilliseconds.cueEndTime == 480.0)
    }

    @Test("Feiniu playlists and favorites backfill single CUE track timeline via album detail")
    func fnMusicPlaylistsAndFavoritesBackfillSingleCueTrack() async throws {
        let client = FnMusicLibraryClient { request in
            let payload: [String: Any]
            switch request.path {
            case "/playlist/list":
                payload = ["list": [["guid": "pl-1", "name": "Selected CUE", "trackCount": 1]], "total": 1]
            case "/track/playlist-detail/list", "/favorite-track/list":
                payload = [
                    "list": [[
                        "guid": "cue-track-3",
                        "title": "Third Movement",
                        "isCue": true,
                        "trackNo": 3,
                        "duration": 200_000,
                        "albumGUID": "cue-album-9",
                        "audioSpec": ["format": "flac", "path": "/music/Symphony.flac", "duration": 540_000],
                    ]],
                    "total": 1,
                ]
            case "/track/album-detail/list":
                payload = [
                    "list": [
                        [
                            "guid": "cue-track-1", "title": "First Movement", "isCue": true,
                            "trackNo": 1, "duration": 160_000, "albumGUID": "cue-album-9",
                            "audioSpec": ["format": "flac", "path": "/music/Symphony.flac", "duration": 540_000],
                        ],
                        [
                            "guid": "cue-track-2", "title": "Second Movement", "isCue": true,
                            "trackNo": 2, "duration": 180_000, "albumGUID": "cue-album-9",
                            "audioSpec": ["format": "flac", "path": "/music/Symphony.flac", "duration": 540_000],
                        ],
                        [
                            "guid": "cue-track-3", "title": "Third Movement", "isCue": true,
                            "trackNo": 3, "duration": 200_000, "albumGUID": "cue-album-9",
                            "audioSpec": ["format": "flac", "path": "/music/Symphony.flac", "duration": 540_000],
                        ],
                    ],
                    "total": 3,
                ]
            default:
                payload = [:]
            }
            return try JSONSerialization.data(withJSONObject: payload)
        }

        let playlists = try await client.playlists()
        let playlistSong = try #require(playlists.playlists.first?.playableSongs(sourceID: "fn")["cue-track-3"])
        #expect(playlistSong.cueStartTime == 340.0)
        #expect(playlistSong.cueEndTime == 540.0)

        let favorites = try await client.favoriteSnapshot()
        let favoriteSong = try #require(favorites.playableSongs(sourceID: "fn")["cue-track-3"])
        #expect(favoriteSong.cueStartTime == 340.0)
        #expect(favoriteSong.cueEndTime == 540.0)
    }

    @Test("Synology Audio Station shared and personal virtual CUE tracks route to transcode")
    func synologyAudioStationVirtualTracks() throws {
        for virtualID in ["music_v_1111", "music_p_v_42", "music_pv_42"] {
            #expect(SynologyAudioStationAPI.isCatalogSongID(virtualID))
            #expect(SynologyAudioStationAPI.isVirtualTrackID(virtualID))
            let call = SynologyAudioStationAPI.streamCall(id: virtualID, transcode: nil)
            #expect(call.method == "transcode")
            #expect(call.pathSuffix == "/0.mp3")
        }
        for physicalID in ["music_6906", "music_p_42"] {
            #expect(SynologyAudioStationAPI.isCatalogSongID(physicalID))
            #expect(!SynologyAudioStationAPI.isVirtualTrackID(physicalID))
            let call = SynologyAudioStationAPI.streamCall(id: physicalID, transcode: nil)
            #expect(call.method == "stream")
        }
    }

    @Test("Songloft CUE tracks keep distinct track identity and zero catalog byte size")
    func songloftCueTracksUseServerMaterializedStream() throws {
        let raw = Data(#"""
        {
          "songs": [
            {"id": 101, "type": "local", "title": "Cue A", "duration": 185, "format": "ape", "fileSize": 450000000, "cueSourcePath": "/nas/Album.cue", "cueTrackIndex": 1},
            {"id": 102, "type": "local", "title": "Cue B", "duration": 210, "format": "ape", "fileSize": 450000000, "cueSourcePath": "/nas/Album.cue", "cueTrackIndex": 2}
          ],
          "total": 2, "limit": 200, "offset": 0
        }
        """#.utf8)
        let page = try JSONDecoder().decode(SongloftTrackPage.self, from: raw)
        let songs = page.tracks.compactMap { $0.makeSong(sourceID: "sl") }
        #expect(songs.count == 2)
        #expect(songs[0].id != songs[1].id)
        #expect(songs[0].filePath != songs[1].filePath)
        #expect(songs.map(\.trackNumber) == [1, 2])
        #expect(songs.map(\.fileFormat) == [.flac, .flac])
        #expect(songs.map(\.fileSize) == [0, 0])
    }
}
