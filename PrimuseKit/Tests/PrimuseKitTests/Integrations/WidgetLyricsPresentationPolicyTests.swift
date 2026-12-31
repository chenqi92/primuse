import Foundation
import Testing
@testable import PrimuseKit

struct WidgetLyricsPresentationPolicyTests {
    private let lines = [
        WidgetLyricLine(time: 0, text: "zero"),
        WidgetLyricLine(time: 1, text: "one"),
        WidgetLyricLine(time: 2, text: "two"),
        WidgetLyricLine(time: 3, text: "three"),
    ]

    @Test func threeRowWindowClampsAnchorsAndMarksTheActualCurrentLine() {
        let beginning = WidgetLyricsPresentationPolicy.rows(
            in: lines,
            anchorIndex: -10,
            maximumRowCount: 3
        )
        #expect(beginning.map(\.index) == [0, 1, 2])
        #expect(beginning.map(\.role) == [.current, .next, .next])

        let end = WidgetLyricsPresentationPolicy.rows(
            in: lines,
            anchorIndex: 99,
            maximumRowCount: 3
        )
        #expect(end.map(\.index) == [1, 2, 3])
        #expect(end.map(\.role) == [.previous, .previous, .current])
    }

    @Test func reducedBudgetsAlwaysKeepTheCurrentLine() {
        let twoRows = WidgetLyricsPresentationPolicy.rows(
            in: lines,
            anchorIndex: 1,
            maximumRowCount: 2
        )
        #expect(twoRows.map(\.index) == [1, 2])
        #expect(twoRows.map(\.role) == [.current, .next])

        let oneRow = WidgetLyricsPresentationPolicy.rows(
            in: lines,
            anchorIndex: 2,
            maximumRowCount: 1
        )
        #expect(oneRow.map(\.index) == [2])
        #expect(oneRow.map(\.role) == [.current])
    }

    @Test func endOfSongUsesPreviousLineBeforeDroppingCurrentLine() {
        let rows = WidgetLyricsPresentationPolicy.rows(
            in: lines,
            anchorIndex: 3,
            maximumRowCount: 2
        )
        #expect(rows.map(\.index) == [2, 3])
        #expect(rows.map(\.role) == [.previous, .current])
    }

    @Test func largeWidgetWindowShowsSevenToEightRowsWithBalancedContext() {
        let verseLines = (0..<12).map { WidgetLyricLine(time: Double($0) * 3, text: "line-\($0)") }

        let introEight = WidgetLyricsPresentationPolicy.rows(
            in: verseLines,
            anchorIndex: -1,
            maximumRowCount: 8
        )
        #expect(introEight.map(\.index) == Array(0..<8))
        #expect(introEight.map(\.role) == [.current] + Array(repeating: .next, count: 7))

        let midEight = WidgetLyricsPresentationPolicy.rows(
            in: verseLines,
            anchorIndex: 5,
            maximumRowCount: 8
        )
        #expect(midEight.map(\.index) == Array(2...9))
        #expect(midEight.map(\.role) == [.previous, .previous, .previous, .current, .next, .next, .next, .next])

        let midSeven = WidgetLyricsPresentationPolicy.rows(
            in: verseLines,
            anchorIndex: 5,
            maximumRowCount: 7
        )
        #expect(midSeven.map(\.index) == Array(2...8))
        #expect(midSeven.map(\.role) == [.previous, .previous, .previous, .current, .next, .next, .next])

        let outroEight = WidgetLyricsPresentationPolicy.rows(
            in: verseLines,
            anchorIndex: 11,
            maximumRowCount: 8
        )
        #expect(outroEight.map(\.index) == Array(4...11))
        #expect(outroEight.map(\.role) == Array(repeating: .previous, count: 7) + [.current])

        let clampedAboveMax = WidgetLyricsPresentationPolicy.rows(
            in: verseLines,
            anchorIndex: 5,
            maximumRowCount: 20
        )
        #expect(clampedAboveMax.count == WidgetLyricsPresentationPolicy.largeMaximumRowCount)
        #expect(clampedAboveMax.map(\.index) == Array(2...9))

        let compactUnchanged = WidgetLyricsPresentationPolicy.rows(
            in: verseLines,
            anchorIndex: 5,
            maximumRowCount: WidgetLyricsPresentationPolicy.compactMaximumRowCount
        )
        #expect(compactUnchanged.map(\.index) == [4, 5, 6])
        #expect(compactUnchanged.map(\.role) == [.previous, .current, .next])
    }

    @Test func timelinePositionUsesExactPlaybackAnchorAndLegacyFallback() {
        let exact = LyricsSnapshot(
            songID: "song",
            title: "title",
            artist: "artist",
            coverImageName: nil,
            lines: lines,
            anchorIndex: 1,
            playbackPosition: 1.75,
            isPlaying: true
        )
        #expect(WidgetLyricsPresentationPolicy.playbackPosition(in: exact) == 1.75)
        #expect(WidgetLyricsPresentationPolicy.anchorIndex(for: 2.4, in: lines) == 2)

        var legacy = exact
        legacy.playbackPosition = nil
        legacy.anchorIndex = 99
        #expect(WidgetLyricsPresentationPolicy.playbackPosition(in: legacy) == 3)
    }

    @Test func precomputedSongIncludesTheIntroAndFinalLineAtPlaybackSpeed() throws {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let verses = (1...40).map { WidgetLyricLine(time: Double($0) * 4, text: "河灯照过第\($0)扇窗") }
        var snapshot = LyricsSnapshot(songID: "river", title: "灯影", artist: "桥边",
                                      coverImageName: nil, lines: verses, anchorIndex: 0,
                                      playbackPosition: 0, playbackRate: 2, isPlaying: true, updatedAt: start)
        let timeline = WidgetLyricsPresentationPolicy.timeline(for: snapshot, from: start)
        let lead = WidgetLyricsPresentationPolicy.timelineDeliveryLead
        #expect(timeline.entries.map(\.index) == [-1] + Array(verses.indices))
        #expect(timeline.entries.map(\.date) == [start] + (1...40).map {
            start.addingTimeInterval(Double($0) * 2 - lead)
        })
        #expect(timeline.nextReloadDate == nil)

        let seekTime = start.addingTimeInterval(12)
        snapshot.playbackPosition = 89
        snapshot.updatedAt = seekTime
        snapshot.isPlaying = false
        let paused = WidgetLyricsPresentationPolicy.timeline(for: snapshot, from: seekTime.addingTimeInterval(20), maximumFutureEntries: 96)
        #expect(paused.entries.map(\.index) == [21])
        #expect(paused.nextReloadDate == nil)
        snapshot.isPlaying = true
        snapshot.playbackRate = 0.5
        let resumed = WidgetLyricsPresentationPolicy.timeline(for: snapshot, from: seekTime, maximumFutureEntries: 96)
        #expect(resumed.entries.prefix(2).map(\.index) == [21, 22])
        #expect(try #require(resumed.entries.dropFirst().first).date == seekTime.addingTimeInterval(6 - lead))
    }

    @Test func longLyricsHaveAnOverlappingContinuationAndNoDuplicateTimestamps() throws {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        var verses = (0...150).map { WidgetLyricLine(time: Double($0), text: "风穿过第\($0)片叶") }
        verses.insert(WidgetLyricLine(time: 13, text: "还有一声回响"), at: 14)
        let legacy = LyricsSnapshot(songID: "forest", title: "回响", artist: "秋林",
                                    coverImageName: nil, lines: verses, anchorIndex: 0, isPlaying: true, updatedAt: start)
        let batch = WidgetLyricsPresentationPolicy.timeline(for: legacy, from: start, maximumFutureEntries: 96)
        #expect(batch.entries.count == 97)
        #expect(batch.entries[13].index == 13)
        let duringPair = WidgetLyricsPresentationPolicy.timeline(for: legacy, from: start.addingTimeInterval(13.5))
        #expect(duringPair.entries.prefix(2).map(\.index) == [13, 15])
        #expect(Set(batch.entries.map(\.date)).count == batch.entries.count)
        let refill = try #require(batch.nextReloadDate)
        let lastPrepared = try #require(batch.entries.last)
        #expect(refill > start && refill < lastPrepared.date)
        let continuation = WidgetLyricsPresentationPolicy.timeline(for: legacy, from: refill, maximumFutureEntries: 96)
        #expect(continuation.entries.contains { $0.date == lastPrepared.date && $0.index == lastPrepared.index })
        #expect(continuation.entries.last?.index == verses.indices.last)
        #expect(continuation.nextReloadDate == nil)
    }

    @Test func wordLevelHandoffKeepsTheOriginalClockAfterDelayedRenderAndSeek() throws {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let source = [
            LyricLine(timestamp: 2, text: "云在河湾"),
            LyricLine(timestamp: 10, text: "纸船点灯", syllables: [
                LyricSyllable(text: "纸船", start: 10, end: 11, endTiming: .explicit),
                LyricSyllable(text: "点灯", start: 11, end: 12, endTiming: .explicit)
            ]),
            LyricLine(timestamp: 10.001, text: "河岸的回声"),
            LyricLine(timestamp: 16, text: "小桥入梦")
        ]
        let cues = WidgetLyricsPresentationPolicy.displayLines(source)
        let snapshot = LyricsSnapshot(songID: "boats", title: "灯船", artist: "桥畔",
                                      coverImageName: nil, lines: cues, anchorIndex: 0,
                                      playbackPosition: 4, playbackRate: 2, isPlaying: true, updatedAt: start)
        let batch = WidgetLyricsPresentationPolicy.timeline(for: snapshot, from: start.addingTimeInterval(1))
        let expectedTransition = 2.95 - WidgetLyricsPresentationPolicy.timelineDeliveryLead
        #expect(batch.entries.map(\.index) == [0, 1, 3])
        #expect(abs(batch.entries[1].date.timeIntervalSince(start) - expectedTransition) < 0.001)
        let late = WidgetLyricsPresentationPolicy.timeline(for: snapshot, from: start.addingTimeInterval(3))
        #expect(late.entries.map(\.index) == [1, 3])

        let pausedBeforeCue = PlaybackState(currentSongID: "boats", isPlaying: false, currentTime: 9.8,
                                            duration: 20, updatedAt: start.addingTimeInterval(11))
        let pausedAligned = try #require(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(snapshot, playback: pausedBeforeCue))
        #expect(WidgetLyricsPresentationPolicy.timeline(for: pausedAligned, from: start.addingTimeInterval(30)).entries.map(\.index) == [0])

        let paused = PlaybackState(currentSongID: "boats", isPlaying: false, currentTime: 9.95,
                                   duration: 20, updatedAt: start.addingTimeInterval(12))
        let aligned = try #require(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(snapshot, playback: paused))
        #expect(aligned.playbackPosition == 9.95)
        #expect(aligned.anchorIndex == LyricPlaybackPositionPolicy.activeLineIndex(in: source, at: 9.95, lookahead: 0.1))
        let still = WidgetLyricsPresentationPolicy.timeline(for: aligned, from: start.addingTimeInterval(60))
        #expect(still.entries.map(\.index) == [1])
        let lineOnly = WidgetLyricsPresentationPolicy.displayLines([source[0], source[3]])
        #expect(WidgetLyricsPresentationPolicy.anchorIndex(for: 15.8, in: lineOnly) == 1)
    }

    @Test func clockDetectsStalePausedSnapshotsAndSeeksWithoutReloadingNormalTicks() {
        let start = Date(timeIntervalSinceReferenceDate: 120)
        var snapshot = LyricsSnapshot(songID: "boats", title: "灯船", artist: "桥畔",
                                      coverImageName: nil, lines: lines, anchorIndex: 2,
                                      playbackPosition: 2, playbackRate: 1.5, isPlaying: false, updatedAt: start)
        let paused = WidgetLyricsPresentationPolicy.Clock(snapshot)
        #expect(!paused.needsRealignment(at: start.addingTimeInterval(20), actualPosition: 2))
        #expect(paused.needsRealignment(at: start.addingTimeInterval(20), actualPosition: 2.5))
        snapshot.isPlaying = true
        let playing = WidgetLyricsPresentationPolicy.Clock(snapshot)
        let tick = start.addingTimeInterval(8)
        #expect(!playing.needsRealignment(at: tick, actualPosition: 13.5))
        #expect(playing.needsRealignment(at: tick, actualPosition: 1))
        #expect(playing.needsRealignment(at: tick, actualPosition: 30))

        var normalSpeed = snapshot
        normalSpeed.playbackPosition = 0
        normalSpeed.playbackRate = 1
        let startupClock = WidgetLyricsPresentationPolicy.Clock(normalSpeed)
        #expect(!startupClock.needsRealignment(at: start.addingTimeInterval(1), actualPosition: 0.8))
        #expect(startupClock.needsRealignment(at: start.addingTimeInterval(1), actualPosition: 0.45))

        let sigAtStart = WidgetLyricsPresentationPolicy.clockSignature(position: 0, sampledAt: start, rate: 1, isPlaying: true)
        let sigSteadyAdvance = WidgetLyricsPresentationPolicy.clockSignature(
            position: 12,
            sampledAt: start.addingTimeInterval(12),
            rate: 1,
            isPlaying: true
        )
        let sigSeekBackToZero = WidgetLyricsPresentationPolicy.clockSignature(
            position: 0,
            sampledAt: start.addingTimeInterval(12),
            rate: 1,
            isPlaying: true
        )
        let sigStartupBufferStall = WidgetLyricsPresentationPolicy.clockSignature(
            position: 0.05,
            sampledAt: start.addingTimeInterval(0.65),
            rate: 1,
            isPlaying: true
        )
        #expect(sigAtStart == sigSteadyAdvance)
        #expect(sigAtStart != sigSeekBackToZero)
        #expect(sigAtStart != sigStartupBufferStall)
    }

    @Test func publicationCoversOrdinarySongsAndRefillsLongTextBeforeExhaustion() {
        let song = WidgetLyricsPresentationPolicy.publicationWindow(lineCount: 64, currentIndex: nil)
        #expect(song.text == 0..<64)
        #expect(song.coverage == -1..<64)
        let longSong = WidgetLyricsPresentationPolicy.publicationWindow(lineCount: 140, currentIndex: nil)
        #expect(longSong.text == 0..<140)
        #expect(longSong.coverage.contains(40))
        #expect(longSong.coverage.upperBound < WidgetLyricsPresentationPolicy.timelineCapacity)
        let book = WidgetLyricsPresentationPolicy.publicationWindow(lineCount: 10_000, currentIndex: 700)
        #expect(book.text == 660..<900)
        #expect(!book.coverage.contains(3))
        #expect(!book.coverage.contains(-1))
        let refill = book.coverage.upperBound
        #expect(refill > 700 && refill < 700 + WidgetLyricsPresentationPolicy.timelineCapacity)
        let next = WidgetLyricsPresentationPolicy.publicationWindow(lineCount: 10_000, currentIndex: refill)
        #expect(next.text.contains(refill) && next.text.overlaps(book.text))
        #expect(next.coverage.contains(refill))
        let tail = WidgetLyricsPresentationPolicy.publicationWindow(lineCount: 10_000, currentIndex: 9_940)
        #expect(tail.text.upperBound == 10_000 && tail.coverage.contains(9_999))
    }

    @Test func stalePublicationAnchorsClampAfterReplacingLyrics() {
        typealias Policy = WidgetLyricsPresentationPolicy
        let shrunk = Policy.publicationWindow(lineCount: 780, currentIndex: .max)
        #expect(shrunk.text == 739..<780 && shrunk.coverage == 778..<780)
        let empty = Policy.publicationWindow(lineCount: .min, currentIndex: .min)
        #expect(empty.text.isEmpty && empty.coverage == -1..<0)
        let nearEnd = Policy.publicationWindow(lineCount: .max, currentIndex: .max)
        #expect(nearEnd.text.count == 41 && nearEnd.text.upperBound == Int.max)
        let intro = Policy.publicationWindow(lineCount: .max, currentIndex: .min)
        #expect(intro.text == 0..<240 && intro.coverage.contains(-1))
    }

    @Test func timelineOnlyUsesRepresentableFutureDates() {
        typealias Policy = WidgetLyricsPresentationPolicy
        let origin = Date(timeIntervalSinceReferenceDate: 1.0e16)
        let cues = [0.1, 1.1, 1.3, 4, Double.greatestFiniteMagnitude].enumerated().map {
            WidgetLyricLine(time: $0.element, text: "湖上第\($0.offset)盏灯")
        }
        var snapshot = LyricsSnapshot(songID: "lake", title: "暮色", artist: "松林",
                                      coverImageName: nil, lines: cues, anchorIndex: 0,
                                      playbackPosition: 0, playbackRate: 0.5, isPlaying: true, updatedAt: origin)
        let timeline = Policy.timeline(for: snapshot, from: origin, maximumFutureEntries: 2, deliveryLead: 0)
        #expect(timeline.entries.map(\.index) == [-1, 1, 3])
        #expect(timeline.nextReloadDate == nil)
        snapshot.playbackPosition = nil
        snapshot.lines = [WidgetLyricLine(time: .nan, text: "白帆")]
        #expect(Policy.playbackPosition(in: snapshot) == 0)
        snapshot.lines = [WidgetLyricLine(time: -0.2, text: "轻舟")]
        #expect(Policy.playbackPosition(in: snapshot) == -0.2)
    }

    @Test func newerPlaybackSampleRealignsLyricsAndDifferentSongInvalidatesThem() throws {
        let lyricDate = Date(timeIntervalSinceReferenceDate: 100)
        let playbackDate = Date(timeIntervalSinceReferenceDate: 110)
        let snapshot = LyricsSnapshot(
            songID: "song",
            title: "title",
            artist: "artist",
            coverImageName: nil,
            lines: lines,
            anchorIndex: 1,
            playbackPosition: 1,
            isPlaying: true,
            updatedAt: lyricDate
        )
        let playback = PlaybackState(
            currentSongID: "song",
            isPlaying: false,
            currentTime: 2.75,
            duration: 10,
            updatedAt: playbackDate
        )

        let aligned = try #require(
            WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(
                snapshot,
                playback: playback
            )
        )
        #expect(aligned.playbackPosition == 2.75)
        #expect(aligned.anchorIndex == 2)
        #expect(aligned.isPlaying == false)
        #expect(aligned.updatedAt == playbackDate)

        var olderPlayback = playback
        olderPlayback.updatedAt = lyricDate.addingTimeInterval(-1)
        let unchanged = try #require(
            WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(
                snapshot,
                playback: olderPlayback
            )
        )
        #expect(unchanged.playbackPosition == snapshot.playbackPosition)
        #expect(unchanged.updatedAt == snapshot.updatedAt)

        var nextSong = playback
        nextSong.currentSongID = "next-song"
        #expect(
            WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(
                snapshot,
                playback: nextSong
            ) == nil
        )

        var newerLyrics = snapshot
        newerLyrics.playbackPosition = 3.5
        newerLyrics.isPlaying = false
        newerLyrics.updatedAt = playbackDate.addingTimeInterval(1)
        let stateAlignedFromLyrics = try #require(
            WidgetLyricsPresentationPolicy.playbackStateAlignedWithLyrics(
                playback,
                lyrics: newerLyrics
            )
        )
        #expect(stateAlignedFromLyrics.currentTime == 3.5)
        #expect(stateAlignedFromLyrics.isPlaying == false)
        #expect(stateAlignedFromLyrics.updatedAt == newerLyrics.updatedAt)
    }

    @Test func lyricsSnapshotTakesTheCoverFromTheSameSongsPlaybackState() throws {
        // 歌词读完时封面还没写好（Mac 上播放状态在后台写；Apple Music 封面更晚到）。
        let lyricDate = Date(timeIntervalSinceReferenceDate: 100)
        let snapshot = LyricsSnapshot(
            songID: "song", title: "title", artist: "artist", coverImageName: nil,
            lines: lines, anchorIndex: 0, playbackPosition: 0, isPlaying: true, updatedAt: lyricDate
        )
        var playback = PlaybackState(
            currentSongID: "song", coverImageName: "widget_cover.png", isPlaying: true,
            currentTime: 0.5, duration: 10, updatedAt: lyricDate.addingTimeInterval(-5)
        )
        // 播放状态比歌词旧时位置不动，封面照样跟播放状态。
        let older = try #require(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(snapshot, playback: playback))
        #expect(older.coverImageName == "widget_cover.png")
        #expect(older.playbackPosition == 0)

        playback.updatedAt = lyricDate.addingTimeInterval(5)
        let newer = try #require(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(snapshot, playback: playback))
        #expect(newer.coverImageName == "widget_cover.png")

        // 这首没有封面（写不出或用户关了封面共享）：歌词小组件也不再挂旧封面。
        var stale = snapshot
        stale.coverImageName = "widget_cover.png"
        playback.coverImageName = nil
        let cleared = try #require(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(stale, playback: playback))
        #expect(cleared.coverImageName == nil)

        // 没有播放状态时保留歌词快照自己的那一份。
        #expect(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(stale, playback: nil)?.coverImageName == "widget_cover.png")
    }

    @Test func artworkRetryBacksOffAndGivesUp() {
        #expect(WidgetCoverPublishPolicy.retryDelay(afterFailures: 0) == 0)
        #expect(WidgetCoverPublishPolicy.retryDelay(afterFailures: 1) == 5)
        #expect(WidgetCoverPublishPolicy.retryDelay(afterFailures: 2) == 30)
        #expect(WidgetCoverPublishPolicy.retryDelay(afterFailures: 3) == 120)
        #expect(WidgetCoverPublishPolicy.retryDelay(afterFailures: 4) == nil)
    }

    @Test func staleWidgetRequestsAreDropped() {
        #expect(WidgetCoverPublishPolicy.accepts(sequence: 1, after: nil))
        #expect(WidgetCoverPublishPolicy.accepts(sequence: 5, after: 5))
        #expect(WidgetCoverPublishPolicy.accepts(sequence: 6, after: 5))
        #expect(!WidgetCoverPublishPolicy.accepts(sequence: 4, after: 5))
    }

    @Test func renderReceiptsKeepTheLatestPerWidgetKind() {
        func receipt(_ kind: String, _ song: String, at seconds: TimeInterval) -> WidgetRenderReceipt {
            WidgetRenderReceipt(kind: kind, songID: song, coverImageName: "widget_cover.png",
                                coverModifiedAt: nil, coverByteCount: nil,
                                renderedAt: Date(timeIntervalSinceReferenceDate: seconds))
        }
        var receipts = WidgetRenderReceipt.merging(receipt("Lyrics.systemMedium", "a", at: 1), into: [])
        receipts = WidgetRenderReceipt.merging(receipt("NowPlaying.systemSmall", "a", at: 2), into: receipts)
        receipts = WidgetRenderReceipt.merging(receipt("Lyrics.systemMedium", "b", at: 3), into: receipts)
        #expect(receipts.map(\.kind) == ["Lyrics.systemMedium", "NowPlaying.systemSmall"])
        #expect(receipts.first?.songID == "b")
        #expect(receipts.first?.logDescription.contains("song=b cover=widget_cover.png") == true)
    }

    @Test func singleRowFallbackPreservesTheCompletePersianLyric() throws {
        let text = "انتظار و انتظار تا وقتی بازی شروع نشده و تمام واژه‌ها باید دیده شوند"
        let rows = WidgetLyricsPresentationPolicy.rows(
            in: [WidgetLyricLine(time: 0, text: text)],
            anchorIndex: 0,
            maximumRowCount: 1
        )

        #expect(try #require(rows.first).text == text)
    }

    @Test func explicitDocumentDirectionWinsForTaggedMixedLyrics() {
        let mixed = [
            WidgetLyricLine(time: 0, text: "Tonight سلام دنیا"),
            WidgetLyricLine(time: 1, text: "Primuse 2026"),
        ]
        #expect(
            WidgetLyricsPresentationPolicy.writingDirection(
                for: mixed,
                preferredDirection: .rightToLeft
            ) == .rightToLeft
        )
        #expect(
            WidgetLyricsPresentationPolicy.writingDirection(
                for: mixed,
                preferredDirection: .leftToRight
            ) == .leftToRight
        )
    }

    @Test func legacySnapshotsInferPersianButLeaveBalancedMixedTextNatural() {
        let persian = [
            WidgetLyricLine(time: 0, text: "تو مرا جان و جهانی\nچه کنم جان و جهان را"),
            WidgetLyricLine(time: 1, text: "تو مرا گنج روانی چه کنم سود و زیان را"),
        ]
        #expect(
            WidgetLyricsPresentationPolicy.writingDirection(
                for: persian,
                preferredDirection: nil
            ) == .rightToLeft
        )

        let arabic = [WidgetLyricLine(time: 0, text: "ألا ليت الشباب يعود يوماً")]
        #expect(
            WidgetLyricsPresentationPolicy.writingDirection(
                for: arabic,
                preferredDirection: nil
            ) == .rightToLeft
        )

        let mixed = [WidgetLyricLine(time: 0, text: "Hello سلام")]
        #expect(
            WidgetLyricsPresentationPolicy.writingDirection(
                for: mixed,
                preferredDirection: nil
            ) == .natural
        )
    }

    @Test func legacySnapshotPayloadStillDecodesWithoutDirection() throws {
        let legacy = LegacyLyricsSnapshot(
            songID: "song",
            title: "title",
            artist: "artist",
            coverImageName: nil,
            lines: lines,
            anchorIndex: 1,
            isPlaying: true,
            updatedAt: Date(timeIntervalSinceReferenceDate: 42)
        )
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(LyricsSnapshot.self, from: data)

        #expect(decoded.songID == legacy.songID)
        #expect(decoded.anchorIndex == legacy.anchorIndex)
        #expect(decoded.playbackPosition == nil)
        #expect(decoded.writingDirection == nil)
    }

    @Test func widgetAsksForLyricsOnlyWhenThePlayingSongHasNoSnapshot() {
        let playing = PlaybackState(currentSongID: "song-b", isPlaying: true)
        let previousSong = LyricsSnapshot(songID: "song-a", title: "A", artist: "", coverImageName: nil,
                                          lines: lines, anchorIndex: 0, isPlaying: true)
        let thisSong = LyricsSnapshot(songID: "song-b", title: "B", artist: "", coverImageName: nil,
                                      lines: lines, anchorIndex: 0, isPlaying: true)
        let emptySnapshot = LyricsSnapshot(songID: "song-b", title: "B", artist: "", coverImageName: nil,
                                           lines: [], anchorIndex: 0, isPlaying: true)
        #expect(WidgetLyricsDemandSignal.shouldRequest(playback: playing, snapshot: nil))
        #expect(WidgetLyricsDemandSignal.shouldRequest(playback: playing, snapshot: previousSong))
        #expect(WidgetLyricsDemandSignal.shouldRequest(playback: playing, snapshot: emptySnapshot))
        #expect(!WidgetLyricsDemandSignal.shouldRequest(playback: playing, snapshot: thisSong))
        // Nothing playing, or a live radio station: there are no lyrics to ask for.
        #expect(!WidgetLyricsDemandSignal.shouldRequest(playback: nil, snapshot: nil))
        #expect(!WidgetLyricsDemandSignal.shouldRequest(playback: PlaybackState(), snapshot: nil))
        #expect(!WidgetLyricsDemandSignal.shouldRequest(
            playback: PlaybackState(currentSongID: "radio", playbackKind: .liveRadio), snapshot: nil
        ))
        #expect(WidgetLyricsDemandSignal.name.hasPrefix(PrimuseConstants.appGroupIdentifier))
    }
}

private struct LegacyLyricsSnapshot: Codable {
    let songID: String
    let title: String
    let artist: String
    let coverImageName: String?
    let lines: [WidgetLyricLine]
    let anchorIndex: Int
    let isPlaying: Bool
    let updatedAt: Date
}
