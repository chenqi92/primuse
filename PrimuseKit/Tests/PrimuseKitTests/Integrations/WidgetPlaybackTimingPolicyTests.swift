import Foundation
import Testing
@testable import PrimuseKit

@Suite("Widget playback timing policy & PlaybackState playbackRate (WG-05)")
struct WidgetPlaybackTimingPolicyTests {
    @Test("Legacy PlaybackState JSON without playbackRate decodes cleanly and defaults to 1.0×")
    func legacyDecodingDefaultsToUnityRate() throws {
        let json = """
        {
          "currentSongID": "legacy-1",
          "songTitle": "Old Snapshot",
          "isPlaying": true,
          "currentTime": 30,
          "duration": 180,
          "queueSongIDs": []
        }
        """
        let decoded = try JSONDecoder().decode(PlaybackState.self, from: Data(json.utf8))
        #expect(decoded.playbackRate == nil)
        #expect(decoded.effectivePlaybackRate == 1.0)
        #expect(!WidgetPlaybackTimingPolicy.isRateAdjusted(decoded.playbackRate))
    }

    @Test("PlaybackState round-trips playbackRate and projects effectiveElapsed at speed")
    func roundTripsAndProjectsElapsed() throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let state = PlaybackState(
            currentSongID: "pod-1",
            songTitle: "Episode 1",
            isPlaying: true,
            currentTime: 120,
            duration: 600,
            updatedAt: anchor,
            playbackRate: 2.0
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(PlaybackState.self, from: data)
        #expect(decoded.playbackRate == 2.0)
        #expect(decoded.effectivePlaybackRate == 2.0)
        #expect(WidgetPlaybackTimingPolicy.isRateAdjusted(decoded.playbackRate))

        // After 60 wall-clock seconds at 2.0×, content position advances by 120s (120 -> 240).
        let later = anchor.addingTimeInterval(60)
        #expect(decoded.effectiveElapsed(at: later) == 240)

        // Clamps cleanly at duration (600s) rather than overshooting.
        let pastEnd = anchor.addingTimeInterval(400)
        #expect(decoded.effectiveElapsed(at: pastEnd) == 600)

        // Paused playback does not advance with wall-clock time.
        var paused = decoded
        paused.isPlaying = false
        #expect(paused.effectiveElapsed(at: later) == 120)
    }

    @Test("The speed label keeps at most two decimals and drops trailing zeros")
    func rateLabelIsShort() {
        let locale = Locale(identifier: "en_US")
        #expect(WidgetPlaybackTimingPolicy.rateLabel(1.5, locale: locale) == "1.5×")
        #expect(WidgetPlaybackTimingPolicy.rateLabel(1.25, locale: locale) == "1.25×")
        #expect(WidgetPlaybackTimingPolicy.rateLabel(2, locale: locale) == "2×")
        #expect(WidgetPlaybackTimingPolicy.rateLabel(nil, locale: locale) == "1×")
        #expect(WidgetPlaybackTimingPolicy.rateLabel(1.5, locale: Locale(identifier: "de_DE")) == "1,5×")
    }

    @Test("Invalid or non-positive playbackRate falls back safely to 1.0×")
    func invalidRateFallsBackToUnity() {
        for invalid: Double? in [nil, 0, -1.5, .nan, .infinity] {
            let state = PlaybackState(isPlaying: true, currentTime: 10, duration: 100, playbackRate: invalid)
            #expect(state.effectivePlaybackRate == 1.0)
        }
    }

    @Test("timerRange compresses wall-clock span by playbackRate while keeping exact fraction")
    func timerRangeTracksPlaybackRate() throws {
        let ref = Date(timeIntervalSince1970: 10_000)
        // 10:00 track at 2:00 (20%), playing at 2.0×:
        // wall-clock elapsed = 60s, wall-clock remaining = 240s, total span = 300s.
        let range = try #require(WidgetPlaybackTimingPolicy.timerRange(
            isPlaying: true,
            isLiveStream: false,
            elapsed: 120,
            duration: 600,
            playbackRate: 2.0,
            referenceDate: ref
        ))
        #expect(abs(range.lowerBound.timeIntervalSince(ref) - (-60)) < 0.001)
        #expect(abs(range.upperBound.timeIntervalSince(ref) - 240) < 0.001)
        #expect(abs(range.upperBound.timeIntervalSince(range.lowerBound) - 300) < 0.001)

        // At 0.5× speed, wall-clock span doubles (1200s): 240s elapsed, 960s remaining.
        let slowRange = try #require(WidgetPlaybackTimingPolicy.timerRange(
            isPlaying: true,
            isLiveStream: false,
            elapsed: 120,
            duration: 600,
            playbackRate: 0.5,
            referenceDate: ref
        ))
        #expect(abs(slowRange.lowerBound.timeIntervalSince(ref) - (-240)) < 0.001)
        #expect(abs(slowRange.upperBound.timeIntervalSince(ref) - 960) < 0.001)

        // Live streams and paused items return nil.
        #expect(WidgetPlaybackTimingPolicy.timerRange(
            isPlaying: true, isLiveStream: true, elapsed: 10, duration: 600, playbackRate: 2.0, referenceDate: ref
        ) == nil)
        #expect(WidgetPlaybackTimingPolicy.timerRange(
            isPlaying: false, isLiveStream: false, elapsed: 10, duration: 600, playbackRate: 2.0, referenceDate: ref
        ) == nil)
    }

    @Test("naturalEndReloadDate and scaledRemaining account for playbackRate")
    func naturalEndAndBookRemainingScaleByRate() throws {
        let ref = Date(timeIntervalSince1970: 20_000)
        let now = ref.addingTimeInterval(30) // 30s wall clock at 1.5× => +45s media
        let state = PlaybackState(
            currentSongID: "book-ch1",
            isPlaying: true,
            currentTime: 105,
            duration: 600,
            updatedAt: ref,
            playbackRate: 1.5
        )
        // positionNow = 105 + 45 = 150s; media remaining = 450s; wall remaining = 450 / 1.5 = 300s (+1s margin).
        let reload = try #require(WidgetPlaybackTimingPolicy.naturalEndReloadDate(
            state: state,
            elapsed: 105,
            referenceDate: ref,
            now: now
        ))
        #expect(abs(reload.timeIntervalSince(now) - 301) < 0.001)

        // Scaled whole-book remaining time (3600s media at 2.0× = 1800s listening time).
        #expect(WidgetPlaybackTimingPolicy.scaledRemaining(3600, playbackRate: 2.0) == 1800)
        #expect(WidgetPlaybackTimingPolicy.scaledRemaining(nil, playbackRate: 2.0) == nil)
    }

    @Test("WidgetLyricsPresentationPolicy keeps playbackRate synchronized in both directions")
    func lyricsAndPlaybackAlignmentPropagatesRate() throws {
        let t0 = Date(timeIntervalSince1970: 30_000)
        let t1 = t0.addingTimeInterval(5)
        let lines = [
            WidgetLyricLine(time: 0, text: "Line 1"),
            WidgetLyricLine(time: 10, text: "Line 2"),
            WidgetLyricLine(time: 20, text: "Line 3"),
        ]

        // Newer PlaybackState with 2.0× updates older LyricsSnapshot (1.0×) and shifts timeline schedule.
        let olderLyrics = LyricsSnapshot(
            songID: "s1", title: "T", artist: "A", coverImageName: nil,
            lines: lines, anchorIndex: 0, playbackPosition: 0, playbackRate: 1.0,
            isPlaying: true, updatedAt: t0
        )
        let newerPlayback = PlaybackState(
            currentSongID: "s1", isPlaying: true, currentTime: 0, duration: 100,
            updatedAt: t1, playbackRate: 2.0
        )
        let alignedLyrics = try #require(WidgetLyricsPresentationPolicy.snapshotAlignedWithPlayback(
            olderLyrics, playback: newerPlayback
        ))
        #expect(alignedLyrics.playbackRate == 2.0)
        let timeline = WidgetLyricsPresentationPolicy.timeline(
            for: alignedLyrics, from: t1, maximumFutureEntries: 12
        )
        // Line 2 (t=10s media) occurs at t1 + 5s wall-clock at 2.0×, shifted ahead by timelineDeliveryLead.
        let lead = WidgetLyricsPresentationPolicy.timelineDeliveryLead
        #expect(timeline.entries.count == 3)
        #expect(abs(timeline.entries[1].date.timeIntervalSince(t1) - (5.0 - lead)) < 0.001)
        #expect(abs(timeline.entries[2].date.timeIntervalSince(t1) - (10.0 - lead)) < 0.001)

        // Newer LyricsSnapshot with 1.5× updates older PlaybackState (1.0×).
        let olderPlayback = PlaybackState(
            currentSongID: "s1", isPlaying: true, currentTime: 0, duration: 100,
            updatedAt: t0, playbackRate: 1.0
        )
        let newerLyrics = LyricsSnapshot(
            songID: "s1", title: "T", artist: "A", coverImageName: nil,
            lines: lines, anchorIndex: 1, playbackPosition: 12, playbackRate: 1.5,
            isPlaying: true, updatedAt: t1
        )
        let alignedPlayback = try #require(WidgetLyricsPresentationPolicy.playbackStateAlignedWithLyrics(
            olderPlayback, lyrics: newerLyrics
        ))
        #expect(alignedPlayback.playbackRate == 1.5)
        #expect(alignedPlayback.currentTime == 12)
    }

    @Test("resolvedClockRate honors native podcast AVPlayer speed and pins Apple Music, casting, live radio, and other system audio to 1.0×")
    func resolvedClockRateCoversAllPlaybackBackends() {
        // Local PCM honors requested speed.
        #expect(WidgetPlaybackTimingPolicy.resolvedClockRate(
            requestedPlaybackRate: 1.75,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            systemAudioUsesNativePodcastStream: false
        ) == 1.75)

        // Native podcast AVPlayer stream genuinely plays at requested speed.
        #expect(WidgetPlaybackTimingPolicy.resolvedClockRate(
            requestedPlaybackRate: 2.0,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: true,
            systemAudioUsesNativePodcastStream: true
        ) == 2.0)

        // Non-podcast system audio player (e.g. multichannel AVPlayer) runs at 1.0×.
        #expect(WidgetPlaybackTimingPolicy.resolvedClockRate(
            requestedPlaybackRate: 2.0,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: true,
            systemAudioUsesNativePodcastStream: false
        ) == 1.0)

        // Apple Music runs at 1.0× even when user has a non-1× local speed setting.
        #expect(WidgetPlaybackTimingPolicy.resolvedClockRate(
            requestedPlaybackRate: 1.5,
            isLiveRadio: false,
            isAppleMusicMode: true,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            systemAudioUsesNativePodcastStream: false
        ) == 1.0)

        // Casting runs at 1.0× even when user has a non-1× local speed setting.
        #expect(WidgetPlaybackTimingPolicy.resolvedClockRate(
            requestedPlaybackRate: 1.5,
            isLiveRadio: false,
            isAppleMusicMode: false,
            isCastingMode: true,
            isSystemAudioPlaybackActive: false,
            systemAudioUsesNativePodcastStream: false
        ) == 1.0)

        // Live radio always runs at 1.0×.
        #expect(WidgetPlaybackTimingPolicy.resolvedClockRate(
            requestedPlaybackRate: 1.5,
            isLiveRadio: true,
            isAppleMusicMode: false,
            isCastingMode: false,
            isSystemAudioPlaybackActive: false,
            systemAudioUsesNativePodcastStream: false
        ) == 1.0)
    }
}
