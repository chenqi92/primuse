import Foundation
import PrimuseKit
import Testing

@Suite("SpokenWordListeningStatsPolicy and Single-File Chapter Policy")
struct SpokenWordListeningStatsPolicyTests {
    @Test("Time text and layout maths survive finite values beyond the integer range")
    func valuesBeyondTheIntegerRangeDoNotTrap() {
        #expect(SpokenWordListeningStatsPolicy.formattedDuration(1e30) == SpokenWordListeningStatsPolicy.formattedDuration(0))
        #expect(ChapterTimeFormatter.string(from: 1e30) == "0:00")
        #expect(ChapterTimeFormatter.string(from: 3_725) == "1:02:05")
        #expect(PlayerVisualizerGeometry.barCount(forWidth: 1e30) == 64)
        // 超出范围的位置停在最边上那张。
        #expect(AlbumFlowBrowsePolicy.detent(at: 1e30, before: 3, after: 3) == 3)
    }

    @Test("Stats summary hides below threshold and sanitizes invalid inputs")
    func summaryVisibilityAndSanitization() {
        let empty = SpokenWordListeningStatsSummary(
            weekSeconds: -10,
            allTimeSeconds: .nan,
            silenceSkipSavedSeconds: 10
        )
        #expect(empty.weekSeconds == 0)
        #expect(empty.allTimeSeconds == 0)
        #expect(!empty.hasAnyActivity)

        let activeByListen = SpokenWordListeningStatsSummary(
            weekSeconds: 90,
            allTimeSeconds: 90,
            silenceSkipSavedSeconds: 0
        )
        #expect(activeByListen.hasAnyActivity)

        let activeBySavings = SpokenWordListeningStatsSummary(
            weekSeconds: 0,
            allTimeSeconds: 0,
            silenceSkipSavedSeconds: 45
        )
        #expect(activeBySavings.hasAnyActivity)

        #expect(!SpokenWordListeningStatsPolicy.formattedDuration(0).isEmpty)
        #expect(!SpokenWordListeningStatsPolicy.formattedDuration(3_720).isEmpty)

        let zeroTotals = SpokenWordListeningTotals(weekSeconds: -5, allTimeSeconds: .nan)
        #expect(zeroTotals == .zero)
        #expect(!zeroTotals.hasListeningActivity)
        #expect(!SpokenWordListeningTotals(weekSeconds: 59, allTimeSeconds: 59).hasListeningActivity)
        #expect(SpokenWordListeningTotals(weekSeconds: 0, allTimeSeconds: 60).hasListeningActivity)
    }

    @Test("Single-file chapter rows compute durations, active chapter, and completion state")
    func singleFileChapterRowComputation() {
        let chapters = [
            MediaChapter(startTime: 0, title: "Prologue"),
            MediaChapter(startTime: 600, title: "Chapter 1"),
            MediaChapter(startTime: 1_800, title: "Chapter 2", endTime: 2_700),
        ]

        let inProgress = SpokenWordSingleFileChapterPolicy.rows(
            from: chapters,
            totalDuration: 3_000,
            playbackPosition: 1_200,
            isFinished: false
        )
        #expect(inProgress.count == 3)
        #expect(inProgress[0].duration == 600)
        #expect(inProgress[0].isCompleted)
        #expect(!inProgress[0].isCurrent)
        #expect(inProgress[0].progress == 1)

        #expect(inProgress[1].duration == 1_200)
        #expect(!inProgress[1].isCompleted)
        #expect(inProgress[1].isCurrent)
        #expect(abs(inProgress[1].progress - 0.5) < 0.001)

        #expect(inProgress[2].duration == 900)
        #expect(!inProgress[2].isCompleted)
        #expect(!inProgress[2].isCurrent)
        #expect(inProgress[2].progress == 0)

        let finished = SpokenWordSingleFileChapterPolicy.rows(
            from: chapters,
            totalDuration: 3_000,
            playbackPosition: 200,
            isFinished: true
        )
        #expect(finished.allSatisfy { $0.isCompleted })
        #expect(finished.allSatisfy { !$0.isCurrent })

        let byActiveIndex = SpokenWordSingleFileChapterPolicy.rows(
            from: chapters,
            totalDuration: 3_000,
            activeChapterIndex: 1,
            isFinished: false
        )
        #expect(byActiveIndex[0].isCompleted)
        #expect(byActiveIndex[1].isCurrent)
        #expect(byActiveIndex[1].progress == 0)
        #expect(!byActiveIndex[2].isCompleted && !byActiveIndex[2].isCurrent)

        #expect(abs(SpokenWordSingleFileChapterPolicy.chapterProgress(
            position: 1_200,
            chapterStart: 600,
            chapterDuration: 1_200
        ) - 0.5) < 0.001)
        #expect(SpokenWordSingleFileChapterPolicy.chapterProgress(
            position: 300,
            chapterStart: 600,
            chapterDuration: 1_200
        ) == 0)
        #expect(SpokenWordSingleFileChapterPolicy.chapterProgress(
            position: nil,
            chapterStart: 600,
            chapterDuration: 1_200
        ) == 0)
    }
}
