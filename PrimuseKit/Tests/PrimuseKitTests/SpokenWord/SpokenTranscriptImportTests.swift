import Foundation
import Testing
@testable import PrimuseKit

@Suite("Spoken-word transcript batch import")
struct SpokenTranscriptImportTests {
    @Test("Imported transcripts count as the listener's own")
    func importedDocumentIsUserProvided() {
        let plain = [LyricLine(timestamp: 1, text: "Hello", isSynchronized: true)]
        let imported = SpokenTranscriptImportPolicy.importedDocument(plain, fileName: "chapter01.vtt")
        #expect(SpokenTranscriptOrigin(lines: imported) == .userProvided)
        #expect(LyricsDocumentSource.of(imported) == .file("chapter01.vtt"))
        #expect(SpokenTranscriptPrecedencePolicy.automaticServerDecision(current: imported) == .keep)
    }

    @Test("A batch of files is matched to chapters by file name, title and number")
    func matchesBatchImport() {
        typealias Matcher = SpokenTranscriptImportMatcher
        let tracks = [
            Matcher.Track(id: "a", fileName: "chapter01.mp3", title: "Intro", trackNumber: 1),
            Matcher.Track(id: "b", fileName: "chapter02.mp3", title: "Lesson Two", trackNumber: 2),
            Matcher.Track(id: "c", fileName: "03 Review.mp3", title: "Review", trackNumber: 3),
            Matcher.Track(id: "d", fileName: nil, title: "Bonus", trackNumber: 9),
        ]
        let files = [
            Matcher.File(name: "Chapter01.vtt", level: .word),
            Matcher.File(name: "chapter01.srt", level: .line),
            Matcher.File(name: "chapter02.en.vtt", level: .line),
            Matcher.File(name: "Review.lrc", level: .line),
            Matcher.File(name: "lesson-9.vtt", level: .line),
            Matcher.File(name: "broken.vtt", level: nil),
            Matcher.File(name: "appendix.vtt", level: .line),
        ]
        let result = Matcher.match(files: files, tracks: tracks)
        #expect(result.matches.map(\.trackID) == ["a", "b", "c", "d"])
        #expect(result.matches.map(\.fileIndex) == [0, 2, 3, 4])
        #expect(result.matches.map(\.rule) == [.fileName, .languageTagged, .title, .number])
        #expect(result.skipped.map(\.fileIndex) == [1, 5, 6])
        #expect(result.skipped.map(\.reason) == [.duplicate, .unreadable, .noTrack])
    }

    @Test("A file that fits more than one chapter is left alone")
    func leavesAmbiguousImportsAlone() {
        typealias Matcher = SpokenTranscriptImportMatcher
        let tracks = [
            Matcher.Track(id: "disc1", fileName: "01.mp3", title: "One"),
            Matcher.Track(id: "disc2", fileName: "01.mp3", title: "One again"),
        ]
        let result = Matcher.match(files: [Matcher.File(name: "01.vtt", level: .line)], tracks: tracks)
        #expect(result.matches.isEmpty)
        #expect(result.skipped.map(\.reason) == [.noTrack])
        #expect(Matcher.normalizedKey("Ｃhapter_01  Part") == "chapter 01 part")
        #expect(Matcher.lastNumber(in: "lesson 12 part 2") == "2")
        #expect(Matcher.lastNumber(in: "第03章") == "3")
    }

    @Test("A single episode or chapter matches a single readable transcript even when their names differ")
    func singleTrackMatchesSingleTranscript() {
        typealias Matcher = SpokenTranscriptImportMatcher
        let tracks = [Matcher.Track(id: "rss:ep-42", fileName: "audio_stream_98765.mp3", title: "Vol. 42 Deep Dive")]
        let readable = Matcher.match(
            files: [Matcher.File(name: "exported_subtitle.srt", level: .line)],
            tracks: tracks
        )
        #expect(readable.matches == [Matcher.Match(fileIndex: 0, trackID: "rss:ep-42", rule: .singleTrack)])
        #expect(readable.skipped.isEmpty)

        let unreadable = Matcher.match(
            files: [Matcher.File(name: "broken.srt", level: nil)],
            tracks: tracks
        )
        #expect(unreadable.matches.isEmpty)
        #expect(unreadable.skipped == [Matcher.Skip(fileIndex: 0, reason: .unreadable)])
    }

    @Test("Spoken-word directory sidecar matching resolves episode numbers and single-episode subtitles")
    func directorySidecarMatching() {
        typealias Matcher = SpokenTranscriptImportMatcher
        #expect(Matcher.directoryNamesSpokenWord(path: "/Podcasts/Show/EP01.mp3", fileNames: ["EP01.mp3"]))
        #expect(Matcher.directoryNamesSpokenWord(path: "/Books/01.m4b", fileNames: ["01.m4b"]))
        #expect(!Matcher.directoryNamesSpokenWord(path: "/Albums/Band/01.flac", fileNames: ["01.flac"]))

        let matches = Matcher.directorySidecarMatches(fileNames: [
            "EP01_2026-11-01_Intro.mp3",
            "EP02_2026-11-08_Guest.mp3",
            "01.srt",
            "EP02.vtt",
        ])
        #expect(matches == [
            "EP01_2026-11-01_Intro.mp3": "01.srt",
            "EP02_2026-11-08_Guest.mp3": "EP02.vtt",
        ])

        let single = Matcher.directorySidecarMatches(fileNames: ["feed_audio.m4a", "notes.srt"])
        #expect(single == ["feed_audio.m4a": "notes.srt"])
    }

    @Test("Transcript text decoding falls back across UTF-8, UTF-16 and GB18030")
    func transcriptTextDecoding() throws {
        let sample = "1\n00:00:01,000 --> 00:00:03,000\n第一期：播客文字稿测试"
        let utf8Data = Data(sample.utf8)
        #expect(SpokenTranscriptImportPolicy.decodeTranscriptText(utf8Data)?.contains("第一期：播客文字稿测试") == true)

        let utf16Data = try #require(sample.data(using: .utf16))
        #expect(SpokenTranscriptImportPolicy.decodeTranscriptText(utf16Data)?.contains("第一期：播客文字稿测试") == true)

        let gbData = try #require(sample.data(using: TextEncodingRepair.gb18030))
        #expect(SpokenTranscriptImportPolicy.decodeTranscriptText(gbData)?.contains("第一期：播客文字稿测试") == true)
    }
}

extension SpokenTranscriptImportTests {
    @Test func claimedTracksStillKeepWeakerKeysAmbiguous() {
        typealias M = SpokenTranscriptImportMatcher
        let tracks = [M.Track(id: "a", fileName: "lake.mp3", title: "Evening"),
                      M.Track(id: "b", fileName: "dune.mp3", title: "Evening")]
        let files = [M.File(name: "Lake.srt", level: .line), M.File(name: "Evening.vtt", level: .line)]
        let result = M.match(files: files, tracks: tracks)
        #expect(result.matches == [.init(fileIndex: 0, trackID: "a", rule: .fileName)])
        #expect(result.skipped == [.init(fileIndex: 1, reason: .noTrack)])
    }

    @Test func reversedBatchKeepsChapterOrderAndOriginalFileIndices() {
        typealias M = SpokenTranscriptImportMatcher
        let tracks = (0..<320).map { M.Track(id: String($0), fileName: "Coast_\($0).mp3", title: "Chapter") }
        let files = (0..<320).reversed().map { M.File(name: "coast \($0).srt", level: .line) }
        let result = M.match(files: files, tracks: tracks)
        #expect(result.matches.map(\.trackID) == tracks.map(\.id))
        #expect(result.matches.map(\.fileIndex) == Array(files.indices.reversed()))
        #expect(result.skipped.isEmpty)
    }
}
