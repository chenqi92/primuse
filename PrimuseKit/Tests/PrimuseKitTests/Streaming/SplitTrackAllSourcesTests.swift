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
        fileName: String? = nil
    ) throws -> FnMusicCatalogTrack {
        var audio: [String: Any] = ["format": "flac"]
        if let imagePath { audio["path"] = imagePath }
        if let imageDurationMs { audio["duration"] = imageDurationMs }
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
        return try #require(FnMusicCatalogTrack(json: json))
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
