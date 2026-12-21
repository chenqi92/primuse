import Foundation
import Testing
@testable import PrimuseKit

struct MetadataTitleResolutionPolicyTests {
    @Test("An untagged filename recovers a title lost after the track number", arguments: [
        "02.纸船夜航", "02. 纸船夜航", "02 - 纸船夜航", "02_纸船夜航", "02-纸船夜航", "02、纸船夜航"
    ])
    func numberedFilename(fileStem: String) {
        for title in ["", "02", fileStem, "纸船夜航"] {
            let song = Song(id: "file", title: title, fileFormat: .dts, filePath: "/music/\(fileStem).dts", sourceID: "local")
            #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: fileStem, song: song) == "纸船夜航")
        }
    }

    @Test("A bare padded index is not a query but a numeric title can be one")
    func numericScrapeTitles() {
        for stem in ["02", "002", "02 - ", "02_"] {
            #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: stem, song: nil) == nil)
        }
        for title in ["7", "22", "520", "1994", "7th Street"] {
            #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: title, song: nil) == title)
        }
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: "02.1994", song: nil) == "1994")
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: "02 - 02", song: nil) == "02")
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: "03-01 - 小舟 (Live)", song: nil) == "小舟 (Live)")
    }

    @Test("A saved title, a credited numeric title and a cue segment survive an untagged container")
    func authoritativeScrapeTitles() {
        let stem = "02.整轨"
        var song = Song(id: "source", title: "1994", fileFormat: .flac, filePath: "/\(stem).flac", sourceID: "local")
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: stem, song: song) == "1994")
        song.title = "02"
        song.artistName = "纸鸢"
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: "02", song: song) == "02")
        song.artistName = nil
        song.userMetadataEditedAt = Date()
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: stem, song: song) == "02")
        song.userMetadataEditedAt = nil
        song.cueSheetPath = "/disc.cue"
        song.cueStartTime = 90
        #expect(MetadataTitleResolutionPolicy.untaggedScrapeTitle(fileStem: stem, song: song) == "02")
    }

    @Test("Artist duplicated into title is recovered from either filename order", arguments: [
        "站在旧码头 (Live) - 刘测涵",
        "刘测涵 - 站在旧码头 (Live)",
        "站在旧码头 (Live) — 刘测涵",
        "刘测涵 _ 站在旧码头 (Live)",
    ])
    func duplicatedArtistTitle(fileStem: String) {
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "刘测涵", artist: "刘测涵", fileStem: fileStem
        ) == "站在旧码头 (Live)")
    }

    @Test("Filename evidence must independently match the artist", arguments: [
        "刘测涵", "刘测涵 - 刘测涵", "01 - 刘测涵", "12345678",
        "站在旧码头 (Live) - 其他歌手", "损坏�标题 - 刘测涵", " - 刘测涵",
    ])
    func rejectsAmbiguousFilename(fileStem: String) {
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "刘测涵", artist: "刘测涵", fileStem: fileStem
        ) == nil)
    }

    @Test("Valid embedded titles and missing artists remain authoritative")
    func preservesValidTitles() {
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "正确标签", artist: "刘测涵", fileStem: "文件名 - 刘测涵"
        ) == nil)
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "刘测涵", artist: nil, fileStem: "文件名 - 刘测涵"
        ) == nil)
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "  MIRA-SOL ", artist: "Mira-Sol", fileStem: "2002 (Live) - Mira-Sol"
        ) == "2002 (Live)")
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "刘测涵", artist: "刘测涵", fileStem: "站在旧码头 - Live - 刘测涵"
        ) == "站在旧码头 - Live")
    }

    @Test("A copy counter duplicated into both tags is recovered", arguments: [
        ("纸船夜航 - 王样例", "王样例 (1)"),
        ("王样例 - 纸船夜航", "王样例 (2)"),
        ("纸船夜航 - 王样例", "王样例（1）"),
        ("纸船夜航 - 王样例 (1)", "王样例 (1)"),
    ])
    func copyCounterDuplicatedIntoTags(fileStem: String, tag: String) {
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: tag, artist: tag, fileStem: fileStem
        ) == "纸船夜航")
    }

    @Test("Only a filename-confirmed bare artist drops the copy counter")
    func copyCounterArtistCorrection() {
        #expect(MetadataTitleResolutionPolicy.artistCorrectingDuplicatedArtist(
            title: "王样例 (1)", artist: "王样例 (1)", fileStem: "纸船夜航 - 王样例"
        ) == "王样例")
        // The filename carries the counter itself: nothing proves it is noise.
        #expect(MetadataTitleResolutionPolicy.artistCorrectingDuplicatedArtist(
            title: "王样例 (1)", artist: "王样例 (1)", fileStem: "纸船夜航 - 王样例 (1)"
        ) == nil)
        #expect(MetadataTitleResolutionPolicy.artistCorrectingDuplicatedArtist(
            title: "刘测涵", artist: "刘测涵", fileStem: "站在旧码头 - 刘测涵"
        ) == nil)
        // Years are not copy counters.
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "Band (1994)", artist: "Band (1994)", fileStem: "Song - Band"
        ) == nil)
        // Distinct title tag stays authoritative.
        #expect(MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
            title: "纸船夜航", artist: "王样例 (1)", fileStem: "纸船夜航 - 王样例"
        ) == nil)
    }

    @Test("Common title remains authoritative")
    func commonTitleWins() {
        let title = MetadataTitleResolutionPolicy.preferredEmbeddedTitle(from: [
            .init(value: "QuickTime Title", source: .quickTimeMetadataTitle),
            .init(value: "Common Title", source: .common),
            .init(value: "iTunes Title", source: .iTunesSongName),
        ])

        #expect(title == "Common Title")
    }

    @Test("A trustworthy format title beats damaged common text")
    func trustworthyFormatTitleBeatsDamagedCommonText() {
        let title = MetadataTitleResolutionPolicy.preferredEmbeddedTitle(from: [
            .init(value: "损坏�标题", source: .common),
            .init(value: "真实标题", source: .iTunesSongName),
        ])

        #expect(title == "真实标题")
    }

    @Test("Blank candidates are ignored")
    func blankCandidatesAreIgnored() {
        let title = MetadataTitleResolutionPolicy.preferredEmbeddedTitle(from: [
            .init(value: "  ", source: .common),
            .init(value: "  Track Name  ", source: .quickTimeUserDataTrackName),
        ])

        #expect(title == "Track Name")
    }

    @Test("Only untouched non-CUE filename fallbacks are reopened")
    func fileNameFallbackEligibility() {
        #expect(MetadataTitleResolutionPolicy.shouldReinspectFileNameFallback(
            currentTitle: "01 - File Name",
            filePath: "/Music/01 - File Name.m4a",
            userEdited: false,
            isCueTrack: false
        ))
        #expect(!MetadataTitleResolutionPolicy.shouldReinspectFileNameFallback(
            currentTitle: "Custom Name",
            filePath: "/Music/01 - File Name.m4a",
            userEdited: true,
            isCueTrack: false
        ))
        #expect(!MetadataTitleResolutionPolicy.shouldReinspectFileNameFallback(
            currentTitle: "01 - File Name",
            filePath: "/Music/01 - File Name.m4a",
            userEdited: false,
            isCueTrack: true
        ))
    }

    @Test("Brand-new local folders finish legacy title migration without a second parse")
    func localTitleRepairPlanSkipsBrandNewDirectories() {
        #expect(MetadataTitleResolutionPolicy.localTitleRepairPlan(
            regularFileCount: 0,
            existingRegularCount: 0,
            alreadyCompleted: false
        ) == .init(runsRepair: false, marksCompletedImmediately: false, marksCompletedAfterScan: false))

        #expect(MetadataTitleResolutionPolicy.localTitleRepairPlan(
            regularFileCount: 678,
            existingRegularCount: 0,
            alreadyCompleted: false
        ) == .init(runsRepair: false, marksCompletedImmediately: true, marksCompletedAfterScan: false))

        #expect(MetadataTitleResolutionPolicy.localTitleRepairPlan(
            regularFileCount: 678,
            existingRegularCount: 200,
            alreadyCompleted: false
        ) == .init(runsRepair: false, marksCompletedImmediately: false, marksCompletedAfterScan: false))

        #expect(MetadataTitleResolutionPolicy.localTitleRepairPlan(
            regularFileCount: 678,
            existingRegularCount: 678,
            alreadyCompleted: false
        ) == .init(runsRepair: true, marksCompletedImmediately: false, marksCompletedAfterScan: true))

        #expect(MetadataTitleResolutionPolicy.localTitleRepairPlan(
            regularFileCount: 678,
            existingRegularCount: 678,
            alreadyCompleted: true
        ) == .init(runsRepair: false, marksCompletedImmediately: false, marksCompletedAfterScan: false))
    }

    @Test("Legacy title repair skips un-backfilled bare audio rows")
    func legacyTitleRepairSkipsBareAudioRows() {
        #expect(!MetadataTitleResolutionPolicy.shouldRepairLegacyLocalFileTitle(
            currentTitle: "风吹黄昏",
            filePath: "风吹黄昏.m4a",
            duration: 0,
            isStandaloneVideo: false,
            userEdited: false,
            isCueTrack: false
        ))
        #expect(MetadataTitleResolutionPolicy.shouldRepairLegacyLocalFileTitle(
            currentTitle: "风吹黄昏",
            filePath: "风吹黄昏.m4a",
            duration: 285.3,
            isStandaloneVideo: false,
            userEdited: false,
            isCueTrack: false
        ))
        #expect(!MetadataTitleResolutionPolicy.shouldRepairLegacyLocalFileTitle(
            currentTitle: "阿样 (Live)",
            filePath: "阿样.m4a",
            duration: 321.3,
            isStandaloneVideo: false,
            userEdited: false,
            isCueTrack: false
        ))
        #expect(MetadataTitleResolutionPolicy.shouldRepairLegacyLocalFileTitle(
            currentTitle: "Concert",
            filePath: "Concert.mp4",
            duration: 0,
            isStandaloneVideo: true,
            userEdited: false,
            isCueTrack: false
        ))
    }
}
