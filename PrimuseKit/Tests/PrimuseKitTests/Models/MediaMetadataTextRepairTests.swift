import Foundation
import Testing
@testable import PrimuseKit

@Suite struct FileBackedMetadataRepairTests {
    @Test func repairsCrossScriptTagsOnlyWhenFileNameConfirmsExactBytes() {
        var song = Song(id: "legacy", title: "某首歌", albumTitle: "精选",
                        artistName: "쟀꿎베", albumArtistName: "쟀꿎베",
                        fileFormat: .mp3, filePath: "/音乐/李测海 - 某首歌.mp3", sourceID: "nas")
        song.sourceArtistNames = ["쟀꿎베"]
        song.artistPinyin = "obsolete"
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        #expect(song.artistName == "李测海")
        #expect(song.albumArtistName == "李测海")
        #expect(song.sourceArtistNames == ["李测海"])
        #expect(song.artistPinyin == nil)
        #expect(song.id == "legacy")
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        song.artistName = "주꿎쌤"
        song.sourceArtistNames = ["주꿎쌤"]
        song.filePath = "/林测杰、林小测 - 某一首歌.mp3"
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        #expect(song.artistName == "林测杰")
        #expect(song.sourceArtistNames == ["林测杰"])
    }

    @Test func keepsRealKoreanAndAccentedNamesAndManualEdits() {
        for artist in ["정예시", "샘플소녀", "Görna", "TØ", "Mylène Sample"] {
            var song = Song(id: "valid", title: "Title", artistName: artist,
                            fileFormat: .mp3, filePath: "/音乐/郑例诗 - Title.mp3", sourceID: "nas")
            let original = song
            #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
            #expect(song == original)
        }
        var edited = Song(id: "edited", title: "Title", artistName: "주꿎쌤",
                          fileFormat: .mp3, filePath: "/音乐/林测杰 - Title.mp3", sourceID: "nas")
        edited.userMetadataEditedAt = Date()
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &edited))
        #expect(edited.artistName == "주꿎쌤")
        #expect(TextEncodingRepair.repaired("주꿎쌤", corroboratedBy: "陈试声") == nil)
        var opaque = Song(id: "opaque", title: "天\u{FFFD}", fileFormat: .mp3,
                          filePath: "OsmccGFgphtHV1y3cceQH2", sourceID: "server")
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &opaque))
        #expect(opaque.title == "天\u{FFFD}")
        opaque.filePath = "/songs/OsmccGFgphtHV1y3cceQH2.mp3"
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &opaque))
        #expect(opaque.title == "天\u{FFFD}")
    }

    /// GBK 「晨光练习」 decodes as EUC-KR 「냄밟족構」 and outscores the
    /// Chinese reading; only the file name tells them apart.
    @Test func fileNameSettlesChineseTagBytesDecodedAsKorean() throws {
        let gbkTitle = Data([0xB3, 0xBF, 0xB9, 0xE2, 0xC1, 0xB7, 0xCF, 0xB0])
        let decoded = try #require(TextEncodingRepair.decodeID3Text(gbkTitle, encodingByte: 0))
        let confirmed = MediaMetadataTextRepair.fileNameCorroboratedTitle(decoded, fileStem: "林小测 - 晨光练习")
        #expect((confirmed ?? decoded) == "晨光练习")
        for stem in ["晨光练习 - 林小测", "03. 晨光练习", "晨光练习"] {
            #expect(MediaMetadataTextRepair.fileNameCorroboratedTitle("냄밟족構", fileStem: stem) == "晨光练习", "\(stem)")
        }
        #expect(MediaMetadataTextRepair.fileNameCorroboratedArtist("쟀꿎베", fileStem: "李测海 - 某首歌") == "李测海")
        #expect(MediaMetadataTextRepair.fileNameCorroboratedArtist("쟀꿎베", fileStem: "某首歌") == nil)

        #expect(MediaMetadataTextRepair.fileNameCorroboratedTitle("냄밟족構", fileStem: "林小测 - 某一首歌") == nil)
        #expect(MediaMetadataTextRepair.fileNameCorroboratedTitle("晨光练习", fileStem: "林小测 - 晨光练习") == nil)
        #expect(MediaMetadataTextRepair.fileNameCorroboratedTitle("샘플스타일", fileStem: "TES - 样本Style") == nil)
        #expect(MediaMetadataTextRepair.fileNameCorroboratedArtist("정예시", fileStem: "郑例诗 - Title") == nil)
    }

    @Test func recoversLostBytesFromFileNameWithoutMakingUpAlbum() {
        for damaged in ["??", "\u{FFFD}", "æM\u{2}¤ÑË\u{1}"] {
            var song = Song(id: "binary", title: damaged, albumTitle: damaged,
                            artistName: damaged, albumArtistName: damaged,
                            fileFormat: .mp3, filePath: "/分类歌曲/测试乐团 - 某首歌.mp3", sourceID: "nas")
            #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
            #expect(song.title == "某首歌")
            #expect(song.artistName == "测试乐团")
            #expect(song.albumArtistName == "测试乐团")
            #expect(song.albumTitle == nil)
        }
        var unknown = Song(id: "unknown", title: "Song", artistName: "??",
                           fileFormat: .mp3, filePath: "/Song.mp3", sourceID: "nas")
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &unknown))
        #expect(unknown.artistName == nil)
    }

    @Test func keepsReadableArtistPrefixWhenOnlyTheTailWasLost() {
        var unnamed = Song(id: "lost-tail", title: "某首歌", artistName: "陈试\u{FFFD}",
                           albumArtistName: "陈试\u{FFFD}", fileFormat: .mp3,
                           filePath: "/音乐/陈试声/某首歌.mp3", sourceID: "nas")
        unnamed.sourceArtistNames = ["陈试\u{FFFD}", "\u{FFFD}\u{FFFD}"]
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &unnamed))
        #expect(unnamed.artistName == "陈试\u{FFFD}")
        #expect(unnamed.albumArtistName == "陈试\u{FFFD}")
        #expect(unnamed.sourceArtistNames == ["陈试\u{FFFD}"])
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &unnamed))

        var credited = Song(id: "lost-tail-credited", title: "某首歌", artistName: "陈试\u{FFFD}",
                            fileFormat: .mp3, filePath: "/音乐/陈试声 - 某首歌.mp3", sourceID: "nas")
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &credited))
        #expect(credited.artistName == "陈试声")
    }

    @Test func replacesPromotionalArtistTagsWithIndependentFileCredit() {
        for tag in ["¡¾www.51sample.com¡¿", "[纸船收藏]", "※新手※收藏", "试境收藏Qq:100200300"] {
            var song = Song(id: "promotion", title: "某一首歌", artistName: tag,
                            albumArtistName: tag, fileFormat: .mp3,
                            filePath: "/音乐/17 邢测美 - 某一首歌.mp3", sourceID: "nas")
            #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
            #expect(song.artistName == "邢测美")
            #expect(song.albumArtistName == "邢测美")
        }
        var song = Song(id: "valid", title: "Title", artistName: "Nora and the Collectors",
                        fileFormat: .mp3, filePath: "/Title.mp3", sourceID: "nas")
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
    }

    @Test func removesCorroboratedTrackNumbersWithoutChangingNumericArtistNames() {
        var song = Song(id: "numbered", title: "사랑해요纸船夜航", artistName: "249.林测杰",
                        albumArtistName: "249.林测杰", fileFormat: .mp3,
                        filePath: "/249.林测杰 - 사랑해요纸船夜航.mp3", sourceID: "nas")
        song.sourceArtistNames = ["249.林测杰"]
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        #expect(song.artistName == "林测杰")
        #expect(song.albumArtistName == "林测杰")
        #expect(song.sourceArtistNames == ["林测杰"])
        #expect(song.title == "사랑해요纸船夜航")
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        for artist in ["2Test", "10tt", "30 Samples to Venus", "249.林测杰"] {
            song.artistName = artist
            song.albumArtistName = artist
            song.sourceArtistNames = [artist]
            song.filePath = "/陈试声 - 某首歌.mp3"
            #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
            #expect(song.artistName == artist)
        }
    }

    @Test func repairsTruncatedChineseAndCorroboratedTitle() {
        var song = Song(id: "title", title: "멍긋됐", artistName: "베갤있뚠",
                        fileFormat: .mp3, filePath: "/海岸乐队 - 港边灯.mp3", sourceID: "nas")
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        #expect(song.title == "港边灯")
        #expect(song.artistName == "海岸乐队")
        song.artistName = "鏋楁祴銆佹"
        song.title = "纸船夜航"
        song.filePath = "/纸船夜航 - 林测.mp3"
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        #expect(song.artistName == "林测")
        song.title = "某一首歌"
        song.artistName = "??"
        song.filePath = "/643.庄测 - 某一首歌.mp3"
        #expect(MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        #expect(song.artistName == "庄测")
        song.albumTitle = "?"
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
        song.cueSheetPath = "/album.cue"
        song.cueStartTime = 10
        song.artistName = "??"
        #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song))
    }
}

@Suite struct AlbumMetadataTextRepairTests {
    @Test func partiallyRestoresTruncatedAlbumWithoutGuessingItsLastCharacter() throws {
        let payload = Data("纸船的情".utf8) + Data([0xE6, 0xAD]) + Data("?ARTIST=向测".utf8)
        let decoded = try #require(TextEncodingRepair.decodeID3Text(payload, encodingByte: 3))
        #expect(decoded == "绾歌埞鐨勬儏姝?ARTIST=鍚戞祴")
        let album = MediaMetadataTextRepair.repairedAlbumTitle(decoded, artist: "向测")
        #expect(album == "纸船的情\u{FFFD}")
        #expect(TextEncodingRepair.hasUnrecoverableReplacement(in: try #require(album)))
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(album, artist: "向测") == album)
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(decoded, artist: "另一位歌手") == decoded)
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(decoded, artist: nil) == decoded)
    }

    @Test func fileBackedRepairKeepsTheReadablePrefixOfATruncatedAlbum() {
        for album in ["纸船的情\u{FFFD}", "纸船的情\u{FFFD}\u{FFFD}", "纸船的情??"] {
            var song = Song(id: "truncated", title: "纸船的情歌", albumTitle: album,
                            artistName: "向测", fileFormat: .mp3,
                            filePath: "/音乐/向测/向测 - 纸船的情歌.mp3", sourceID: "nas")
            #expect(!MediaMetadataTextRepair.repairFileBackedMetadata(in: &song), "\(album)")
            #expect(song.albumTitle == album)
        }
    }

    @Test func partiallyRestoresAlbumAfterAParserHasAlreadySplitItsFields() {
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "绾歌埞鐨勬儏姝", artist: "向测"
        ) == "纸船的情\u{FFFD}")
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "绾歌埞鐨勬儏姝\0ARTIST=鍚戞祴", artist: "向测"
        ) == "纸船的情\u{FFFD}")
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "纸船的情\u{FFFD}\u{FFFD}?ARTIST=向测", artist: "向测"
        ) == "纸船的情\u{FFFD}\u{FFFD}")
    }

    @Test func partialRereadImprovesDamagedAlbumsAndPreservesCompleteAlbums() {
        for current in ["纸船的情歌", "龘歌", "Görna", "纸船的情歌?ARTIST=向测"] {
            #expect(MediaMetadataTextRepair.preferredAlbumTitle(
                current: current, incoming: "纸船的情\u{FFFD}", artist: "向测"
            ) == (current == "纸船的情歌?ARTIST=向测" ? "纸船的情歌" : current))
        }
        for current in [nil, "", "绾歌埞鐨勬儏姝?ARTIST=鍚戞祴", "纸船的情\u{FFFD}"] {
            #expect(MediaMetadataTextRepair.preferredAlbumTitle(
                current: current, incoming: "纸船的情\u{FFFD}", artist: "向测"
            ) == "纸船的情\u{FFFD}")
        }
        #expect(MediaMetadataTextRepair.preferredAlbumTitle(
            current: "纸船的情\u{FFFD}", incoming: "纸船的情歌", artist: "向测"
        ) == "纸船的情歌")
        #expect(MediaMetadataTextRepair.preferredAlbumTitle(
            current: "已知专辑", incoming: nil, artist: "向测"
        ) == "已知专辑")
    }

    @Test(arguments: ["?", "\0", "\u{FFFD}", "\n"])
    func separatesAlbumFromAnIndependentlyVerifiedArtist(separator: String) {
        let album = "绾歌埞澶滆埅\(separator)ARTIST=鍚戞祴"
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(album, artist: "向测") == "纸船夜航")
    }

    @Test func repairsNullDelimitedValueBeforeRemovingPadding() {
        #expect(MediaMetadataTextRepair.repairedTagValue("绾歌埞澶滆埅\0ARTIST=鍚戞") == "纸船夜航")
        #expect(MediaMetadataTextRepair.repairedTagValue("\0Görna\0") == "Görna")
    }

    @Test func usesAlbumArtistOnlyForAnAlbumArtistField() {
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "合集?ALBUMARTIST=群星", artist: "向测", albumArtist: "群星"
        ) == "合集")
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "合集?ARTIST=群星", artist: "向测", albumArtist: "群星"
        ) == "合集?ARTIST=群星")
    }

    @Test func preservesLiteralOrUnverifiableArtistText() {
        for album in ["Who?", "ARTIST=向测", "Who? ARTIST=向测",
                      "Album ARTIST=向测", "Album?ARTIST=另一位歌手",
                      "?ARTIST=向测", "Album?ARTIST=", "纸船夜航?ARTIST=鍚戞"] {
            #expect(MediaMetadataTextRepair.repairedAlbumTitle(album, artist: "向测") == album)
        }
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "纸船夜航?ARTIST=向测", artist: nil
        ) == "纸船夜航?ARTIST=向测")
        #expect(MediaMetadataTextRepair.repairedAlbumTitle(
            "纸\u{FFFD}?ARTIST=向测", artist: "向测"
        ) == "纸\u{FFFD}")
    }

    @Test func prefersIndependentRawAlbumOverTruncatedOrAppendedText() {
        for current in ["绾歌埞澶滆埅?ARTIST=鍚戞",
                        "纸船夜航?ARTIST=鍚戞", "纸船夜航?ARTIST=向测"] {
            #expect(MediaMetadataTextRepair.preferredTagValue(
                current: current, raw: "纸船夜航"
            ) == "纸船夜航")
        }
    }

    @Test func preservesCleanTagAndDamagedEvidenceWithoutACleanAlternative() {
        for current in ["Görna", "紙船夜航", "龘歌", "Who?ARTIST=Someone"] {
            #expect(MediaMetadataTextRepair.preferredTagValue(
                current: current, raw: "另一张专辑"
            ) == current)
        }
        let damaged = "绾歌埞澶滆埅?ARTIST=鍚戞"
        for raw in [nil, "", " \0", "纸\u{FFFD}", "纸船夜航?ARTIST=向测"] {
            #expect(MediaMetadataTextRepair.preferredTagValue(current: damaged, raw: raw) == damaged)
        }
        #expect(MediaMetadataTextRepair.preferredTagValue(
            current: nil, raw: "纸船夜航?ARTIST=向测"
        ) == "纸船夜航?ARTIST=向测")
    }
}

@Test func rejectsPlexQuestionMarkReplacementInChineseTitle() {
    #expect(MediaMetadataTextRepair.repaired("对面??") == nil)
    #expect(MediaMetadataTextRepair.isSuspicious("对面??"))
    #expect(
        MediaMetadataTextRepair.fileNameTitle(
            from: "/mnt/docker/TestMedia/PrimuseMusic/对面的纸船漂过来.mp3"
        ) == "对面的纸船漂过来"
    )
}

@Test func preservesIntentionalWesternQuestionMarks() {
    #expect(MediaMetadataTextRepair.repaired("What??") == "What??")
    #expect(MediaMetadataTextRepair.isSuspicious("What??") == false)
}

@Test func rejectsHanToHanCatalogMojibakeWithoutGuessingAReplacement() {
    for title in ["涓€璺", "憭抵"] {
        #expect(TextEncodingRepair.requiresRawByteVerification(title))
        #expect(TextEncodingRepair.repaired(title) == nil)
        #expect(!ServerCatalogMetadataInspectionPolicy.hasUsableTitle(title))
    }
}

@Test func extractsPlexFilenameArtistFallback() {
    let path = "/mnt/docker/TestMedia/PrimuseMusic/林小测 - 某首歌.mp3"
    #expect(MediaMetadataTextRepair.fileNameArtist(from: path) == "林小测")
    #expect(MediaMetadataTextRepair.fileNameTitle(from: path) == "某首歌")
}

@Test func extractsSpacedUnderscoreNASFilenameFields() {
    let path = "/music/谭样例 _ 纸船漂过来的夜晚 _ 20140101 _ 【贝壳音乐 环绕5.1声道】 _ PeY.dts"
    #expect(MediaMetadataTextRepair.fileNameArtist(from: path) == "谭样例")
    #expect(MediaMetadataTextRepair.fileNameTitle(from: path) == "纸船漂过来的夜晚")
}

@Test func extractsScrapeIdentityFromInconsistentlySpacedNASFilename() {
    let baseName = "陈测 _想和纸船去远方_ 20170721 _【贝壳音乐现场】"
    let identity = MediaMetadataTextRepair.fileNameIdentity(fromBaseName: baseName)

    #expect(identity?.artist == "陈测")
    #expect(identity?.title == "想和纸船去远方")
}

@Test func preservesBareUnderscoresInScrapeIdentity() {
    #expect(MediaMetadataTextRepair.fileNameIdentity(fromBaseName: "XY_ZW_Live") == nil)
}

@Test func preservesBareUnderscoresInsideFilename() {
    let path = "/music/XY_ZW_Live.flac"
    #expect(MediaMetadataTextRepair.fileNameArtist(from: path) == nil)
    #expect(MediaMetadataTextRepair.fileNameTitle(from: path) == "XY_ZW_Live")
}

@Test func preservesNumericTrackPrefixBehavior() {
    #expect(MediaMetadataTextRepair.fileNameArtist(from: "/music/01 - Opening.flac") == nil)
    #expect(MediaMetadataTextRepair.fileNameTitle(from: "/music/01 - Opening.flac") == "Opening")
    #expect(MediaMetadataTextRepair.fileNameTitle(from: "/music/02. Finale.flac") == "Finale")
}

@Test func discTrackPrefixIsNotAnArtist() {
    let path = "/share/Music/Nora Sample/The Sample Box/03-01 - Sample Song.flac"
    #expect(MediaMetadataTextRepair.fileNameArtist(from: path) == nil)
    #expect(MediaMetadataTextRepair.fileNameTitle(from: path) == "Sample Song")
    for prefix in ["1-05", "01.03", "2_07", "CD1-01", "Disc 2-03", "cd 1"] {
        #expect(MediaMetadataTextRepair.fileNameArtist(from: "/music/\(prefix) - Song.flac") == nil, "\(prefix)")
    }
    #expect(MediaMetadataTextRepair.fileNameTitle(from: "/music/1-05. Finale.flac") == "Finale")
}

@Test func artistsThatStartWithDigitsOrDiscLettersStillParse() {
    for artist in ["2Test", "50 Sample", "10tt", "Dapper Sample", "CDX", "Discotesta", "X2"] {
        #expect(MediaMetadataTextRepair.fileNameArtist(from: "/music/\(artist) - Song.flac") == artist, "\(artist)")
    }
    #expect(!MediaMetadataTextRepair.isTrackNumberLabel(""))
    #expect(!MediaMetadataTextRepair.isTrackNumberLabel("Vol. 1"))
    #expect(MediaMetadataTextRepair.isTrackNumberLabel("03-01"))
}
