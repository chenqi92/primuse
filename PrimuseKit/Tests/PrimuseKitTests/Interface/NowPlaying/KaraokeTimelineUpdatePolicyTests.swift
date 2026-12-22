import Testing

@testable import PrimuseKit

@Suite("Lyric syllable sweep")
struct LyricSyllableSweepPolicyTests {
    @Test("A held TTML syllable keeps advancing through the final quarter", arguments: [
        #"end="14s""#, #"dur="4000ms""#
    ])
    func explicitHold(timing: String) throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
          <p begin="10s" end="16s"><span begin="10s" \(timing)>晶</span><span begin="15s" end="16s">芽</span></p>
        </div></body></tt>
        """
        let line = try #require(LyricsContentParser.parse(ttml).first)
        let syllables = LyricSyllableLayoutPolicy.layoutSyllables(try #require(line.syllables))
        try #require(syllables.count == 2)
        let held = syllables[0]
        #expect(held.endTiming == .explicit && held.end == 14)
        for (time, expected) in [(9.95, 0.0), (10, 0), (11, 0.25), (12, 0.5), (13, 0.75),
                                 (13.6, 0.9), (14, 1), (14.5, 1), (12, 0.5)] {
            let fill = LyricSyllableSweepPolicy.progress(for: held, nextSyllableStart: syllables[1].start, at: time)
            #expect(abs(fill - expected) < 1e-9)
        }
    }

    @Test("Quick cues keep their head start and an inferred pause is not stretched into a hold")
    func shortAndInferredCues() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
          <p begin="1s" end="8s"><span begin="1s" end="1.5s">雾</span><span begin="2s">岛</span><span begin="7s">弦</span></p>
        </div></body></tt>
        """
        let syllables = try #require(LyricsContentParser.parse(ttml).first?.syllables)
        try #require(syllables.count == 3)
        let onset = LyricSyllableSweepPolicy.progress(for: syllables[0], at: 1)
        #expect(onset > 0 && onset < 1)
        #expect(LyricSyllableSweepPolicy.progress(for: syllables[0], at: 1.5) == 1)
        #expect(syllables[1].endTiming == .inferred)
        #expect(LyricSyllableSweepPolicy.progress(for: syllables[1], nextSyllableStart: 7, at: 2.5) == 1)
    }

    @Test("A row that hands over early finishes at the handover without accelerating the tail")
    func handover() {
        let held = LyricSyllable(text: "澜", start: 10, end: 14)
        #expect(LyricSyllableSweepPolicy.progress(for: held, at: 11.5, completingBy: 13) == 0.5)
        #expect(LyricSyllableSweepPolicy.progress(for: held, at: 13, completingBy: 13) == 1)
        #expect(LyricSyllableSweepPolicy.progress(for: held, at: 13) == 0.75)
        #expect(LyricSyllableSweepPolicy.progress(for: held, at: .nan) == 0)
    }
}

@Suite("Cover lyric preview sweep")
struct LyricPreviewSweepTests {
    @Test("Short words, sustained notes and seeks use the lyric page's exact fill curve")
    func followsLyricPage() throws {
        let words = [
            LyricSyllable(text: "云", start: 1, end: 1.25),
            LyricSyllable(text: "帆", start: 2, end: 6),
            LyricSyllable(text: "灯", start: 7, end: 11, endTiming: .inferred)
        ]
        let preview = try #require(NowPlayingLyricPreviewWordTiming(
            line: LyricLine(timestamp: 1, text: "云帆灯", syllables: words)
        ))
        try #require(preview.words.count == words.count)
        for time in [0.85, 1.05, 1.2, 1.4, 1.95, 2, 3, 4, 5.8, 6, 7.1, 8, 12, 3.5, 0] {
            for index in words.indices {
                let next = words.indices.contains(index + 1) ? words[index + 1].start : nil
                let expected = LyricSyllableSweepPolicy.progress(for: words[index], nextSyllableStart: next, at: time)
                #expect(abs(preview.words[index].progress(at: time) - expected) < 1e-10)
            }
        }
        #expect(preview.words[1].progress(at: 3) == 0.25)
        #expect(preview.words[1].progress(at: 4) == 0.5)
        #expect(preview.words[1].progress(at: 5) == 0.75)
        #expect(!preview.isSweeping(at: 1.6))
        #expect(!preview.isSweeping(at: 8))
        #expect(preview.words[2].progress(at: 8) == 1)
    }

    @Test("A shorter overlapping cue cannot freeze the tail, and gaps do not run the display clock")
    func overlappingCuesAndSilence() throws {
        let line = LyricLine(timestamp: 4, text: "  Soft   echoes return", syllables: [
            .init(text: "Soft", start: 4, end: 7),
            .init(text: "echoes", start: 5, end: 5.5),
            .init(text: "return", start: 10, end: 10.4)
        ])
        let preview = try #require(NowPlayingLyricPreviewWordTiming(line: line))
        #expect(preview.words.map(\.text) == ["  Soft   ", "echoes ", "return"])
        #expect(!preview.isSweeping(at: 3))
        #expect(preview.isSweeping(at: 6))
        #expect(abs(preview.wait(at: 6.95, maximum: 0.25) - 0.05) < 1e-9)
        #expect(!preview.isSweeping(at: 7))
        #expect(preview.wait(at: 8, maximum: 0.25) == 0.25)
        #expect(preview.isSweeping(at: 10))
        #expect(!preview.isSweeping(at: 11))
        #expect(!preview.isSweeping(at: .nan))
        #expect(preview.isSweeping(at: 4.5))
    }

    @Test("Partial, mismatched or nonfinite words fall back to plain text")
    func invalidTiming() {
        for word in [
            LyricSyllable(text: "cloud", start: 0, end: 1),
            LyricSyllable(text: "clocks", start: 0, end: 1),
            LyricSyllable(text: "clouds", start: 0, end: .infinity),
            LyricSyllable(text: "clouds", start: .nan, end: 1)
        ] {
            #expect(NowPlayingLyricPreviewWordTiming(line: LyricLine(timestamp: 0, text: "clouds", syllables: [word])) == nil)
        }
    }
}

@Suite("Karaoke timeline update policy")
struct KaraokeTimelineUpdatePolicyTests {
    @Test("Live lyrics update only the progress mask")
    func liveLyricsUseMaskOnlyTimeline() {
        let plan = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: true,
            isPlaybackActive: true,
            hasFixedPlaybackTime: false,
            reduceMotion: false
        )

        #expect(plan.rendersSyllableProgress)
        #expect(plan.runsTimeline)
        #expect(plan.invalidationScope == .progressMask)
        #expect(plan.minimumInterval == nil)
    }

    @Test("Neighboring rows never acquire a playback clock")
    func inactiveRowsStayStatic() {
        let plan = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: false,
            isPlaybackActive: true,
            hasFixedPlaybackTime: false,
            reduceMotion: false
        )

        #expect(!plan.rendersSyllableProgress)
        #expect(!plan.runsTimeline)
        #expect(plan.invalidationScope == .none)
        #expect(plan.minimumInterval == nil)
    }

    @Test("Paused and fixed-time lyrics render one static progress snapshot")
    func frozenLyricsDoNotRunTimeline() {
        let paused = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: true,
            isPlaybackActive: false,
            hasFixedPlaybackTime: false,
            reduceMotion: false
        )
        let fixed = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: true,
            isPlaybackActive: true,
            hasFixedPlaybackTime: true,
            reduceMotion: false
        )

        for plan in [paused, fixed] {
            #expect(plan.rendersSyllableProgress)
            #expect(!plan.runsTimeline)
            #expect(plan.invalidationScope == .none)
            #expect(plan.minimumInterval == nil)
        }
    }

    @Test("Reduce Motion preserves lyric progress at a lower cadence")
    func reduceMotionKeepsProgressWithoutDisplayRateUpdates() {
        let plan = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: true,
            isPlaybackActive: true,
            hasFixedPlaybackTime: false,
            reduceMotion: true
        )

        #expect(plan.rendersSyllableProgress)
        #expect(plan.runsTimeline)
        #expect(plan.invalidationScope == .progressMask)
        #expect(plan.minimumInterval == 0.10)
    }
}
