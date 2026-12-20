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
