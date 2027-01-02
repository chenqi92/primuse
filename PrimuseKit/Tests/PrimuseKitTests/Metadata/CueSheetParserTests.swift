import Foundation
import Testing
@testable import PrimuseKit

@Test func cueSheetParsesAlbumMetadataAndTrackBoundaries() {
    let cue = #"""
    REM GENRE "Rock"
    REM DATE 1998
    PERFORMER "Album Artist"
    TITLE "Album Title"
    FILE "disc image.dts" WAVE
      TRACK 01 AUDIO
        TITLE "First"
        PERFORMER "Singer A"
        INDEX 00 00:00:00
        INDEX 01 00:02:00
      TRACK 02 AUDIO
        TITLE "Second"
        INDEX 01 04:15:37
    """#

    let parsed = CueSheetParser.parse(text: cue)
    #expect(parsed?.title == "Album Title")
    #expect(parsed?.performer == "Album Artist")
    #expect(parsed?.genre == "Rock")
    #expect(parsed?.year == 1998)
    #expect(parsed?.files.first?.name == "disc image.dts")
    #expect(parsed?.files.first?.tracks.count == 2)
    #expect(parsed?.files.first?.tracks[0].startTime == 2)
    #expect(parsed?.files.first?.tracks[0].endTime == 255.0 + 37.0 / 75.0)
    #expect(parsed?.files.first?.tracks[1].performer == nil)
}

@Test func cueSheetSupportsMultipleFilesAndRejectsMissingIndex01() {
    let cue = #"""
    FILE one.flac WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    FILE two.flac WAVE
      TRACK 02 AUDIO
        INDEX 00 00:00:00
    """#

    let parsed = CueSheetParser.parse(text: cue)
    #expect(parsed?.files.count == 2)
    #expect(parsed?.files[0].tracks[0].endTime == nil)
    #expect(parsed?.files[1].tracks[0].startTime == nil)
}

@Test func cueTimeUsesSeventyFiveFramesPerSecond() {
    #expect(CueSheetParser.parseTime("01:02:74") == 62.0 + 74.0 / 75.0)
    #expect(CueSheetParser.parseTime("01:60:00") == nil)
    #expect(CueSheetParser.parseTime("01:02:75") == nil)
}

/// 8 轨整轨表，最后一轨的 INDEX 写法由调用方给。名字都是虚构的。
private func eightTrackSheet(lastIndex: String) -> String {
    let starts = ["00:00:00", "03:20:00", "06:41:10", "10:02:20", "13:23:30", "16:44:40", "20:05:50"]
    var lines = ["PERFORMER \"Sample Band\"", "TITLE \"Sample Album\"", "FILE \"Sample Album.wav\" WAVE"]
    for (offset, start) in starts.enumerated() {
        lines += [
            String(format: "  TRACK %02d AUDIO", offset + 1),
            "    TITLE \"Sample Track \(offset + 1)\"",
            "    INDEX 01 \(start)",
        ]
    }
    lines += ["  TRACK 08 AUDIO", "    TITLE \"Sample Track 8\"", "    \(lastIndex)"]
    return lines.joined(separator: "\r\n")
}

@Test func cueLastTrackSurvivesTrailingControlCharactersAndLooseIndexes() throws {
    let lastStart = 23.0 * 60 + 10 + 45.0 / 75.0
    let variants: [(String, TimeInterval)] = [
        ("INDEX 01 23:10:45\u{0}", lastStart),
        ("INDEX 01 23:10:45\u{0}\u{0}\u{0}", lastStart),
        ("INDEX 01 23:10:45\u{1A}", lastStart),
        ("INDEX 01 23:10:45\u{FEFF}", lastStart),
        ("INDEX 1 23:10:45", lastStart),
        ("INDEX 01 23:10:75", 23.0 * 60 + 11),
        ("INDEX 01 23:60:00", 24.0 * 60),
        ("INDEX 01 23:10", 23.0 * 60 + 10),
    ]
    for (lastIndex, expected) in variants {
        let sheet = try #require(CueSheetParser.parse(data: Data(eightTrackSheet(lastIndex: lastIndex).utf8)))
        let tracks = try #require(sheet.files.first?.tracks)
        #expect(tracks.count == 8)
        #expect(tracks[7].startTime == expected, "last INDEX \(lastIndex.debugDescription)")
        #expect(tracks[6].endTime == expected)
        #expect(tracks[7].title == "Sample Track 8")
    }

    var utf16 = Data([0xFF, 0xFE])
    utf16.append(try #require((eightTrackSheet(lastIndex: "INDEX 01 23:10:45") + "\u{0}").data(using: .utf16LittleEndian)))
    let wide = try #require(CueSheetParser.parse(data: utf16))
    #expect(wide.files.first?.tracks.count == 8)
    #expect(wide.files.first?.tracks[7].startTime == lastStart)
}

@Test func cueIndexStillRejectsNonNumericOrNonFirstIndexes() throws {
    for lastIndex in ["INDEX 00 23:10:45", "INDEX 02 23:10:45", "INDEX 01 23:1O:45", "INDEX 01 23", "INDEX 01 -1:10:45"] {
        let sheet = try #require(CueSheetParser.parse(data: Data(eightTrackSheet(lastIndex: lastIndex).utf8)))
        #expect(sheet.files.first?.tracks[7].startTime == nil, "last INDEX \(lastIndex)")
        #expect(sheet.files.first?.tracks[6].endTime == nil)
    }
    #expect(CueSheetParser.indexTime("01:02:74") == CueSheetParser.parseTime("01:02:74"))
}

@Test func cueBoundarySkipsMalformedTrackWithoutIndex01() {
    let cue = #"""
    FILE album.flac WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 00 01:00:00
      TRACK 03 AUDIO
        INDEX 01 02:00:00
    """#

    let parsed = CueSheetParser.parse(text: cue)
    #expect(parsed?.files[0].tracks[0].endTime == 120)
    #expect(parsed?.files[0].tracks[1].startTime == nil)
    #expect(parsed?.files[0].tracks[2].endTime == nil)
}

@Test func cueSheetFindsTrackByAudioFileAndStartTime() {
    let cue = #"""
    TITLE "Live"
    FILE "C:\Rips\Disc.WAV" WAVE
      TRACK 01 AUDIO
        TITLE "Intro"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Song"
        INDEX 01 03:00:00
    FILE "bonus.wav" WAVE
      TRACK 03 AUDIO
        INDEX 01 00:00:00
    """#
    let sheet = CueSheetParser.parse(text: cue)
    // 轨号被刮削改过也按起点认回来。
    #expect(sheet?.track(audioFileName: "disc.wav", startTime: 180, number: 7)?.title == "Song")
    #expect(sheet?.track(audioFileName: "disc.wav", startTime: nil, number: 1)?.title == "Intro")
    #expect(sheet?.track(audioFileName: "bonus.wav", startTime: 0, number: nil)?.number == 3)
    #expect(sheet?.track(audioFileName: "other.wav", startTime: 0, number: 1) == nil)

    // 只有一个 FILE 时不比名字(网盘上曲库里存的是文件 ID)。
    let single = CueSheetParser.parse(text: #"""
    FILE "CD.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 01 02:00:00
    """#)
    #expect(single?.track(audioFileName: "fileid-8f3a", startTime: 120, number: nil)?.number == 2)
}

@Test func cueTrackIdentityMatchesScannerDerivation() {
    let withAlbumArtist = CueSheetParser.parse(text: #"""
    PERFORMER "Band"
    TITLE "Album"
    REM GENRE "Jazz"
    REM DATE 2001
    FILE "a.wav" WAVE
      TRACK 01 AUDIO
        TITLE "One"
        PERFORMER "Guest"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 01 01:00:00
    """#)!
    let tracks = withAlbumArtist.files[0].tracks
    let first = CueTrackIdentity(sheet: withAlbumArtist, track: tracks[0])
    #expect(first.title == "One")
    #expect(first.artist == "Guest")
    #expect(first.albumArtist == "Band")
    #expect(first.albumTitle == "Album")
    #expect(first.genre == "Jazz")
    #expect(first.year == 2001)
    let second = CueTrackIdentity(sheet: withAlbumArtist, track: tracks[1])
    #expect(second.title == nil)
    #expect(second.artist == "Band")
    #expect(second.trackNumber == 2)

    // 整张没有 PERFORMER:专辑艺术家跟这一轨,一个都没写就都空着。
    let bare = CueSheetParser.parse(text: #"""
    TITLE "Album"
    FILE "a.wav" WAVE
      TRACK 01 AUDIO
        PERFORMER "Solo"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 01 01:00:00
    """#)!
    #expect(CueTrackIdentity(sheet: bare, track: bare.files[0].tracks[0]).albumArtist == "Solo")
    let empty = CueTrackIdentity(sheet: bare, track: bare.files[0].tracks[1])
    #expect(empty.artist == nil)
    #expect(empty.albumArtist == nil)
}

@Test func cueSheetReadsReplayGainRemarksPerTrackAndForTheAlbum() throws {
    let cue = #"""
    REM REPLAYGAIN_ALBUM_GAIN -7.21 dB
    REM REPLAYGAIN_ALBUM_PEAK 0.988812
    FILE "album.wav" WAVE
      TRACK 01 AUDIO
        TITLE "One"
        REM REPLAYGAIN_TRACK_GAIN -6.50 dB
        REM REPLAYGAIN_TRACK_PEAK 0.950000
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Two"
        REM REPLAYGAIN_TRACK_GAIN +1,25 dB
        REM REPLAYGAIN_TRACK_PEAK garbage
        INDEX 01 03:00:00
    """#
    let sheet = try #require(CueSheetParser.parse(text: cue))
    let first = sheet.files[0].tracks[0]
    let second = sheet.files[0].tracks[1]
    #expect(first.replayGainTrackGain == -6.5)
    #expect(first.replayGainTrackPeak == 0.95)
    #expect(second.replayGainTrackGain == 1.25)
    #expect(second.replayGainTrackPeak == nil)
    #expect(first.replayGainAlbumGain == -7.21 && second.replayGainAlbumGain == -7.21)
    #expect(second.replayGainAlbumPeak == 0.988812)

    var song = Song(id: "s", title: "Two", fileFormat: .wav, filePath: "/album.wav", sourceID: "src")
    song.replayGainTrackPeak = 0.5
    song.applyReplayGain(from: second)
    #expect(song.replayGainTrackGain == 1.25)
    #expect(song.replayGainTrackPeak == 0.5)
    #expect(song.replayGainAlbumGain == -7.21)
}

@Test func cueSheetWithoutReplayGainRemarksLeavesGainEmpty() throws {
    let cue = #"""
    FILE "album.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    """#
    let track = try #require(CueSheetParser.parse(text: cue)).files[0].tracks[0]
    #expect(track.replayGainTrackGain == nil && track.replayGainAlbumGain == nil)
}

@Test func cueSheetReplayGainRemarksAcceptCommonSpellingsAndRejectBadValues() throws {
    let cue = #"""
    rem replaygain_album_gain -7.89 db
    REM REPLAYGAIN_ALBUM_PEAK "0.988312"
    FILE "album.wav" WAVE
      TRACK 01 AUDIO
        REM REPLAYGAIN_TRACK_GAIN -6.5
        REM REPLAYGAIN_TRACK_PEAK 0.95
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        rem Replaygain_Track_Gain "+1.50 DB"
        INDEX 01 03:00:00
      TRACK 03 AUDIO
        REM REPLAYGAIN_TRACK_GAIN -3.2dB
        INDEX 01 06:00:00
      TRACK 04 AUDIO
        REM REPLAYGAIN_TRACK_GAIN -99 dB
        REM REPLAYGAIN_TRACK_PEAK abc
        INDEX 01 09:00:00
      TRACK 05 AUDIO
        REM REPLAYGAIN_TRACK_GAIN nan dB
        REM REPLAYGAIN_TRACK_GAIN
        INDEX 01 12:00:00
    """#
    let tracks = try #require(CueSheetParser.parse(text: cue)).files[0].tracks
    #expect(tracks.count == 5)
    #expect(tracks[0].replayGainTrackGain == -6.5)
    #expect(tracks[0].replayGainTrackPeak == 0.95)
    #expect(tracks[1].replayGainTrackGain == 1.5)
    #expect(tracks[2].replayGainTrackGain == -3.2)
    #expect(tracks[3].replayGainTrackGain == nil)
    #expect(tracks[3].replayGainTrackPeak == nil)
    #expect(tracks[4].replayGainTrackGain == nil)
    for track in tracks {
        #expect(track.replayGainAlbumGain == -7.89)
        #expect(track.replayGainAlbumPeak == 0.988312)
    }

    // 写在 FILE 之后、第一条 TRACK 之前的也是整张的。
    let afterFile = try #require(CueSheetParser.parse(text: #"""
    FILE "album.wav" WAVE
    REM REPLAYGAIN_ALBUM_GAIN -5.00 dB
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    """#)).files[0].tracks[0]
    #expect(afterFile.replayGainAlbumGain == -5)
    #expect(afterFile.replayGainTrackGain == nil)
}

@Test func cueSheetFillsReplayGainOfALibraryRowScannedWithoutIt() throws {
    let sheet = try #require(CueSheetParser.parse(text: #"""
    REM REPLAYGAIN_ALBUM_GAIN -7.89 dB
    REM REPLAYGAIN_ALBUM_PEAK 0.98
    FILE "Album.wav" WAVE
      TRACK 01 AUDIO
        REM REPLAYGAIN_TRACK_GAIN -6.00 dB
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        REM REPLAYGAIN_TRACK_GAIN -8.25 dB
        REM REPLAYGAIN_TRACK_PEAK 0.9
        INDEX 01 03:00:00
    """#))
    // 曲库里的轨号被刮削改过,按起点认出是第二轨;整轨文件名不分大小写。
    let row = Song(id: "row", title: "Two", trackNumber: 9, fileFormat: .wav, filePath: "/Music/album.WAV",
                   sourceID: "src", cueSheetPath: "/Music/Album.cue", cueStartTime: 180, cueEndTime: 360)
    #expect(sheet.track(for: row)?.number == 2)

    let filled = try #require(row.applyingCueSheetReplayGain(from: sheet))
    #expect(filled.replayGainTrackGain == -8.25)
    #expect(filled.replayGainTrackPeak == 0.9)
    #expect(filled.replayGainAlbumGain == -7.89)
    #expect(filled.replayGainAlbumPeak == 0.98)
    #expect(filled.applyingCueSheetReplayGain(from: sheet) == nil)

    let track = try #require(ReplayGainPolicy.cueSheetSnapshot(for: row, sheet: sheet, mode: .track))
    #expect(track.mode == .track)
    #expect(track.values == ReplayGainAdjustment(gain: -8.25, peak: 0.9))
    #expect(track.origin == .tags)
    let album = try #require(ReplayGainPolicy.cueSheetSnapshot(for: row, sheet: sheet, mode: .album))
    #expect(album.mode == .album)
    #expect(album.values == ReplayGainAdjustment(gain: -7.89, peak: 0.98))

    // 不是 CUE 分轨、光盘镜像分轨、表里没写增益的,都不补。
    let plain = Song(id: "plain", title: "Two", fileFormat: .wav, filePath: "/Music/album.WAV", sourceID: "src")
    #expect(sheet.track(for: plain) == nil)
    #expect(plain.applyingCueSheetReplayGain(from: sheet) == nil)
    var disc = row
    disc.fileFormat = .sacdISO
    disc.sacdTrackNumber = 2
    #expect(disc.applyingCueSheetReplayGain(from: sheet) == nil)
    let bare = try #require(CueSheetParser.parse(text: #"""
    FILE "Album.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 01 03:00:00
    """#))
    #expect(ReplayGainPolicy.cueSheetSnapshot(for: row, sheet: bare, mode: .track) == nil)
}

@Test func rescannedCueTrackKeepsItsRowButTakesTheSheetsReplayGain() {
    var existing = Song(id: "row", title: "Two", fileFormat: .wav, filePath: "/Music/album.wav",
                        sourceID: "src", cueSheetPath: "/Music/album.cue", cueStartTime: 180)
    existing.replayGainTrackPeak = 0.5
    var rebuilt = existing
    rebuilt.replayGainTrackPeak = nil
    rebuilt.replayGainTrackGain = -8.25
    rebuilt.replayGainAlbumGain = -7.89

    existing.adoptCueSheetReplayGain(from: rebuilt)
    #expect(existing.replayGainTrackGain == -8.25)
    #expect(existing.replayGainTrackPeak == 0.5)
    #expect(existing.replayGainAlbumGain == -7.89)
    #expect(existing.replayGainAlbumPeak == nil)

    var plain = Song(id: "plain", title: "One", fileFormat: .flac, filePath: "/Music/one.flac", sourceID: "src")
    let source = plain
    var other = plain
    other.replayGainTrackGain = -3
    plain.adoptCueSheetReplayGain(from: other)
    #expect(plain == source)
}

@Test func localCueSheetIsReadFromDiskWithinTheScanLimit() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("CueSheetParserTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let sheetURL = directory.appendingPathComponent("album.cue")
    try Data(#"""
    REM REPLAYGAIN_ALBUM_GAIN -7.89 dB
    FILE "album.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    """#.utf8).write(to: sheetURL)
    #expect(CueSheetParser.parse(contentsOf: sheetURL)?.files.first?.tracks.first?.replayGainAlbumGain == -7.89)

    let empty = directory.appendingPathComponent("empty.cue")
    try Data().write(to: empty)
    #expect(CueSheetParser.parse(contentsOf: empty) == nil)
    #expect(CueSheetParser.parse(contentsOf: directory.appendingPathComponent("missing.cue")) == nil)
}

@Test func cueAudioFileResolutionMatchesRenamedAndTranscodedImagesSafely() throws {
    let wowCue = try #require(CueSheetParser.parse(text: #"""
    PERFORMER "Jason Hayes"
    TITLE "World Of Warcraft Soundtrack"
    FILE "WOW.ape" WAVE
      TRACK 01 AUDIO
        TITLE "Main Title: Legends Of Azeroth"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Stormwind"
        INDEX 01 02:41:07
    """#))

    // 1. 精确命中优先且不记回退。
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "World Of Warcraft.ape.cue",
            siblingFileNames: ["WOW.ape", "World Of Warcraft.ape", "World Of Warcraft.ape.cue"]
        ) == CueAudioFileMatch(fileName: "WOW.ape", usedFallback: false)
    )

    // 2. `<音频名>.cue`（实机样本：World Of Warcraft.ape + World Of Warcraft.ape.cue 内写 FILE "WOW.ape"），
    // 即使目录内还有别的音频也能无歧义命中。
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "World Of Warcraft.ape.cue",
            siblingFileNames: ["World Of Warcraft.ape", "Bonus.mp3", "World Of Warcraft.ape.cue", "rip.log"]
        ) == CueAudioFileMatch(fileName: "World Of Warcraft.ape", usedFallback: true)
    )

    // 3. `<主名>.cue` 与同主名音频配对。
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "World Of Warcraft.cue",
            siblingFileNames: ["World Of Warcraft.ape", "Bonus.mp3", "World Of Warcraft.cue"]
        ) == CueAudioFileMatch(fileName: "World Of Warcraft.ape", usedFallback: true)
    )

    // 4. 双扩展名转码 `<主名>.wav.cue` 配 `<主名>.flac`。
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "World Of Warcraft.wav.cue",
            siblingFileNames: ["World Of Warcraft.flac", "Bonus.mp3", "World Of Warcraft.wav.cue"]
        ) == CueAudioFileMatch(fileName: "World Of Warcraft.flac", usedFallback: true)
    )

    // 5. 多 FILE 表按 FILE 主名匹配无损转码（wav -> flac），且 track(audioFileName:) 一致命中。
    let multiFileCue = try #require(CueSheetParser.parse(text: #"""
    FILE "01.wav" WAVE
      TRACK 01 AUDIO
        TITLE "First"
        INDEX 01 00:00:00
    FILE "02.wav" WAVE
      TRACK 02 AUDIO
        TITLE "Second"
        INDEX 01 00:00:00
    """#))
    #expect(
        multiFileCue.resolveAudioFileName(
            for: multiFileCue.files[1],
            sheetFileName: "Album.cue",
            siblingFileNames: ["01.flac", "02.flac", "Album.cue"]
        ) == CueAudioFileMatch(fileName: "02.flac", usedFallback: true)
    )
    #expect(multiFileCue.track(audioFileName: "02.flac", startTime: 0, number: 2)?.title == "Second")

    // 6. 单目录唯一音频 + 唯一 CUE，且扩展名兼容（同扩展名或 wav/bin 占位）。
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "CDImage.cue",
            siblingFileNames: ["World Of Warcraft.ape", "CDImage.cue", "cover.jpg"]
        ) == CueAudioFileMatch(fileName: "World Of Warcraft.ape", usedFallback: true)
    )
    let wavCue = try #require(CueSheetParser.parse(text: #"""
    FILE "CDImage.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        INDEX 01 03:12:40
    """#))
    #expect(
        wavCue.resolveAudioFileName(
            for: wavCue.files[0],
            sheetFileName: "CDImage.cue",
            siblingFileNames: ["Renamed.flac", "CDImage.cue"]
        ) == CueAudioFileMatch(fileName: "Renamed.flac", usedFallback: true)
    )

    // 6b. 同一条规则不用于只有一轨的表：目录里剩下的那首歌与表毫无关联时，它仍是原来那首歌。
    // 有文件名关联的规则（同主名、`<音频名>.cue`）对单轨表照常生效。
    let singleTrackCue = try #require(CueSheetParser.parse(text: #"""
    FILE "Unrelated.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    """#))
    #expect(
        singleTrackCue.resolveAudioFileName(
            for: singleTrackCue.files[0],
            sheetFileName: "Other.cue",
            siblingFileNames: ["Track.aiff", "Other.cue", "Track.lrc", "Track.jpg"]
        ) == nil
    )
    #expect(
        singleTrackCue.resolveAudioFileName(
            for: singleTrackCue.files[0],
            sheetFileName: "Other.cue",
            siblingFileNames: ["Unrelated.wav", "Other.cue"]
        ) == CueAudioFileMatch(fileName: "Unrelated.wav", usedFallback: false)
    )
    #expect(
        singleTrackCue.resolveAudioFileName(
            for: singleTrackCue.files[0],
            sheetFileName: "Track.cue",
            siblingFileNames: ["Track.aiff", "Track.cue"]
        ) == CueAudioFileMatch(fileName: "Track.aiff", usedFallback: true)
    )
    #expect(
        singleTrackCue.resolveAudioFileName(
            for: singleTrackCue.files[0],
            sheetFileName: "Other.cue",
            siblingFileNames: ["Unrelated.flac", "Other.cue"]
        ) == CueAudioFileMatch(fileName: "Unrelated.flac", usedFallback: true)
    )

    // 7. 歧义与不安全情形绝不误匹配：多音频、多 CUE、无关扩展名、外置 CUE 绝不回退到 .iso。
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "CDImage.cue",
            siblingFileNames: ["Disc1.ape", "Disc2.ape", "CDImage.cue"]
        ) == nil
    )
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "A.cue",
            siblingFileNames: ["World Of Warcraft.ape", "A.cue", "B.cue"]
        ) == nil
    )
    #expect(
        wowCue.resolveAudioFileName(
            for: wowCue.files[0],
            sheetFileName: "OldAlbum.cue",
            siblingFileNames: ["Single.mp3", "OldAlbum.cue"]
        ) == nil
    )
    #expect(
        wavCue.resolveAudioFileName(
            for: wavCue.files[0],
            sheetFileName: "Album.cue",
            siblingFileNames: ["Album.iso", "Album.cue"]
        ) == nil
    )
    let isoSheet = CueSheet(files: [CueFile(name: "Album.iso", type: "SACD", tracks: [CueTrack(number: 1, type: "AUDIO", startTime: 0)])])
    #expect(
        isoSheet.resolveAudioFileName(
            for: isoSheet.files[0],
            sheetFileName: "Album.iso",
            siblingFileNames: ["Other.iso"]
        ) == nil
    )
}

@Test func multiFileEACNoncompliantUnquotedAndMalformedFilesNeverCollapseOntoFirstTrack() throws {
    // 1. EAC 默认导出的 Noncompliant 多文件分轨 CUE：TRACK 02..03 与 TITLE/PERFORMER/INDEX 00
    // 写在前一个 FILE 末尾，真正的 INDEX 01 00:00:00 写在下一个 FILE 之后。
    let eacNoncompliant = try #require(CueSheetParser.parse(text: #"""
    PERFORMER "Concert Ensemble"
    TITLE "Three Movements"
    REM REPLAYGAIN_ALBUM_GAIN -6.50 dB
    FILE "01 - Opening.flac" WAVE
      TRACK 01 AUDIO
        TITLE "Opening"
        PERFORMER "Soloist A"
        REM REPLAYGAIN_TRACK_GAIN -5.10 dB
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Intermezzo"
        PERFORMER "Soloist B"
        REM REPLAYGAIN_TRACK_GAIN -7.20 dB
        INDEX 00 03:40:00
    FILE "02 - Intermezzo.flac" WAVE
        INDEX 01 00:00:00
      TRACK 03 AUDIO
        TITLE "Finale"
        PERFORMER "Soloist C"
        INDEX 00 04:15:10
    FILE "03 - Finale.flac" WAVE
        INDEX 01 00:00:00
    """#))
    #expect(eacNoncompliant.files.map(\.name) == [
        "01 - Opening.flac",
        "02 - Intermezzo.flac",
        "03 - Finale.flac",
    ])
    #expect(eacNoncompliant.files[0].tracks.map(\.title) == ["Opening"])
    #expect(eacNoncompliant.files[1].tracks.map(\.title) == ["Intermezzo"])
    #expect(eacNoncompliant.files[2].tracks.map(\.title) == ["Finale"])
    #expect(eacNoncompliant.files[1].tracks[0].number == 2)
    #expect(eacNoncompliant.files[1].tracks[0].performer == "Soloist B")
    #expect(eacNoncompliant.files[1].tracks[0].replayGainTrackGain == -7.2)
    #expect(eacNoncompliant.files[1].tracks[0].startTime == 0)
    #expect(eacNoncompliant.files[2].tracks[0].number == 3)
    #expect(eacNoncompliant.files[2].tracks[0].startTime == 0)

    // 2. 未加引号且省略末尾类型词的多文件分轨 CUE，各自绑定对应音频而非落回首个文件。
    let bareUnquoted = try #require(CueSheetParser.parse(text: #"""
    FILE 01.flac
      TRACK 01 AUDIO
        TITLE "First"
        INDEX 01 00:00:00
    FILE 02.flac
      TRACK 02 AUDIO
        TITLE "Second"
        INDEX 01 00:00:00
    """#))
    #expect(bareUnquoted.files.map(\.name) == ["01.flac", "02.flac"])
    #expect(bareUnquoted.files[0].tracks.map(\.title) == ["First"])
    #expect(bareUnquoted.files[1].tracks.map(\.title) == ["Second"])

    // 3. 损坏的后续 FILE 行必须隔离上下文，绝不把后面的 TRACK 串挂到 files[0] 导致全部播第 1 首。
    let brokenSecondFile = try #require(CueSheetParser.parse(text: #"""
    FILE "01.flac" WAVE
      TRACK 01 AUDIO
        TITLE "First"
        INDEX 01 00:00:00
    FILE "" WAVE
      TRACK 02 AUDIO
        TITLE "Orphaned Second"
        INDEX 01 00:00:00
    """#))
    #expect(brokenSecondFile.files.count == 1)
    #expect(brokenSecondFile.files[0].tracks.map(\.title) == ["First"])

    // 4. 同目录存在同名 MV 视频容器（mp4/mkv/mov/webm）时，绝不阻塞或抢占 CUE 音频整轨匹配。
    let singleImageCue = try #require(CueSheetParser.parse(text: #"""
    FILE "Disc.wav" WAVE
      TRACK 01 AUDIO
        TITLE "One"
        INDEX 01 00:00:00
      TRACK 02 AUDIO
        TITLE "Two"
        INDEX 01 00:02:00
    """#))
    let resolvedWithVideoSidecars = singleImageCue.resolveAudioFileName(
        for: singleImageCue.files[0],
        sheetFileName: "Disc.cue",
        siblingFileNames: ["Disc.flac", "Disc.mp4", "Disc.mkv", "Disc.mov", "Disc.webm", "Disc.cue"]
    )
    #expect(resolvedWithVideoSidecars == CueAudioFileMatch(fileName: "Disc.flac", usedFallback: true))
}

@Test func cueRepeatedTrackNumbersNeverCollapseIntoOneTrack() throws {
    // 最后一轨误写成 07:以前两轨算成同一个身份,进了曲库只剩一轨。
    let typo = eightTrackSheet(lastIndex: "INDEX 01 23:10:45").replacingOccurrences(of: "TRACK 08", with: "TRACK 07")
    let tracks = try #require(CueSheetParser.parse(text: typo)?.files.first?.tracks)
    #expect(tracks.map(\.number) == Array(1...8))
    #expect(Set(tracks.map(\.identityKey)).count == 8)
    #expect(tracks[7].title == "Sample Track 8")
    #expect(tracks[6].endTime == tracks[7].startTime)

    func numbers(_ declared: [Int]) throws -> [Int] {
        let body = declared.enumerated().map { "  TRACK \($1) AUDIO\n    INDEX 01 0\($0):00:00" }.joined(separator: "\n")
        return try #require(CueSheetParser.parse(text: "FILE \"Sample.wav\" WAVE\n" + body)?.files.first?.tracks).map(\.number)
    }
    #expect(try numbers([1, 2, 3, 3, 5]) == [1, 2, 3, 4, 5])
    #expect(try numbers([1, 2, 3, 3, 4]) == [1, 2, 3, 5, 4])
    #expect(try numbers([1, 2, 3, 1, 2, 3]) == [1, 2, 3, 4, 5, 6])
    #expect(try numbers([2, 3, 9]) == [2, 3, 9])
    #expect(try numbers([Int.max, Int.max]) == [Int.max, Int.max])

    // 同一个文件分几条 FILE 写的一起算,别的文件各有各的轨号。
    let split = try #require(CueSheetParser.parse(text: #"""
    FILE "Sample.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    FILE "disc\SAMPLE.WAV" WAVE
      TRACK 01 AUDIO
        INDEX 01 04:00:00
    FILE "Other.wav" WAVE
      TRACK 01 AUDIO
        INDEX 01 00:00:00
    """#))
    #expect(split.files.map { $0.tracks.map(\.number) } == [[1], [2], [1]])
}

@Test func cueDamagedTrackLinesOpenTheirOwnTrackInsteadOfOverwritingThePreviousOne() throws {
    let whole = eightTrackSheet(lastIndex: "INDEX 01 23:10:45")
    for line in ["TRACK 08", "TRACK 08AUDIO", "TRACK 08. AUDIO", "TRACK O8 AUDIO"] {
        let text = whole.replacingOccurrences(of: "TRACK 08 AUDIO", with: line)
        let tracks = try #require(CueSheetParser.parse(text: text)?.files.first?.tracks)
        #expect(tracks.map(\.number) == Array(1...8), "\(line)")
        #expect(tracks[6].title == "Sample Track 7", "\(line)")
        #expect(tracks[6].startTime == 20.0 * 60 + 5 + 50.0 / 75.0, "\(line)")
        #expect(tracks[7].title == "Sample Track 8", "\(line)")
        #expect(tracks[7].type == "AUDIO", "\(line)")
    }
    let data = try #require(CueSheetParser.parse(
        text: whole.replacingOccurrences(of: "TRACK 08 AUDIO", with: "TRACK 08 MODE1/2352")
    )?.files.first?.tracks)
    #expect(data[7].type == "MODE1/2352")
    // 以 Track 开头的说明文字不是一轨,也不打断它所在的那一轨。
    let noted = try #require(CueSheetParser.parse(
        text: whole.replacingOccurrences(of: "  TRACK 08 AUDIO", with: "Track titles typed by hand\r\n  TRACK 08 AUDIO")
    )?.files.first?.tracks)
    #expect(noted.count == 8)
}

@Test func cueLastTrackSurvivesLeftoverBytesAfterAStringTerminator() throws {
    for lastIndex in ["INDEX 01 23:10:45\u{0}7", "INDEX 01 23:10:45\u{0}\u{0}:50:12", "INDEX 01 23:10:45\u{1A}AUDIO"] {
        let sheet = try #require(CueSheetParser.parse(data: Data(eightTrackSheet(lastIndex: lastIndex).utf8)))
        #expect(sheet.files.first?.tracks[7].startTime == 23.0 * 60 + 10 + 45.0 / 75.0, "\(lastIndex.debugDescription)")
    }
}

@Test func cueSheetsInWesternOrDamagedEncodingsKeepEveryTrack() throws {
    let whole = eightTrackSheet(lastIndex: "INDEX 01 23:10:45")
    // 「é」后面是引号,UTF-8、GB18030 都读不出来:以前整张表作废,一轨都不剩。
    let western = try #require(whole.replacingOccurrences(of: "Sample Track 3", with: "Sample Café").data(using: .windowsCP1252))
    let westernTracks = try #require(CueSheetParser.parse(data: western)?.files.first?.tracks)
    #expect(westernTracks.count == 8)
    #expect(westernTracks[2].title == "Sample Café")
    #expect(westernTracks[7].startTime == 23.0 * 60 + 10 + 45.0 / 75.0)
    // 挪文件之前核对 CUE 引用用的那条路不猜编码,认不出来就当没法核对。
    #expect(CueSheetParser.referencedFileNames(data: western) == nil)

    // 中文表里有一个标题在半个字处被截断:只坏那一行。
    let marked = whole.replacingOccurrences(of: "Sample Track", with: "试听曲").replacingOccurrences(of: "试听曲 3", with: "试听@@")
    var chinese = try #require(marked.data(using: TextEncodingRepair.gb18030))
    let cut = try #require(chinese.range(of: Data("@@".utf8)))
    chinese.replaceSubrange(cut, with: Data([0xC9]))
    let chineseTracks = try #require(CueSheetParser.parse(data: chinese)?.files.first?.tracks)
    #expect(chineseTracks.count == 8)
    #expect(chineseTracks[0].title == "试听曲 1")
    #expect(chineseTracks[7].title == "试听曲 8")

    // 没有 BOM 的 UTF-16,以及末尾多出一个字节的。
    for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
        var wide = try #require(whole.data(using: encoding))
        #expect(CueSheetParser.parse(data: wide)?.files.first?.tracks.count == 8)
        wide.append(0)
        #expect(CueSheetParser.parse(data: wide)?.files.first?.tracks.count == 8)
    }
}

@Test func cueScanWarningTellsWhichTracksAreMissingWithoutLeakingNames() throws {
    let whole = try #require(CueSheetParser.parse(text: eightTrackSheet(lastIndex: "INDEX 01 23:10:45")))
    #expect(whole.audioTracksWithoutStart.isEmpty)
    #expect(whole.scanWarning(path: "/Music/Sample.cue", byteCount: 900, listedSize: 900) == nil)
    #expect(whole.scanWarning(path: "/Music/Sample.cue", byteCount: 900, listedSize: -1) == nil)
    #expect(whole.scanWarning(path: "/Music/Sample.cue", byteCount: 500, listedSize: 900)?.contains("bytes=500/900") == true)

    let missing = try #require(CueSheetParser.parse(text: eightTrackSheet(lastIndex: "INDEX 00 23:10:45")))
    #expect(missing.audioTracksWithoutStart == [8])
    let warning = try #require(missing.scanWarning(path: "/Music/Sample.cue", byteCount: 900, listedSize: 900))
    #expect(warning.contains("audioTracks=8 withoutStart=8 bytes=900/900"))
    #expect(!warning.contains("Sample"))
}

@Test func cueImageMatchesTheDeclaredBytesBeforeFoldingCase() throws {
    for (left, right) in [("caf\u{e9}.flac", "cafe\u{301}.flac"), ("Mix.flac", "mix.flac")] {
        for files in [[left, right], [right, left]] {
            let text = "FILE \"\(right)\" WAVE\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00"
            let sheet = try #require(CueSheetParser.parse(text: text))
            let file = try #require(sheet.files.first)
            let matched = try #require(sheet.resolveAudioFileName(for: file, sheetFileName: "disc.cue", siblingFileNames: files))
            #expect(matched.fileName.utf8.elementsEqual(right.utf8))
            let only = try #require(sheet.resolveAudioFileName(for: file, sheetFileName: "disc.cue", siblingFileNames: [left]))
            #expect(only.fileName.utf8.elementsEqual(left.utf8))
        }
    }
}
