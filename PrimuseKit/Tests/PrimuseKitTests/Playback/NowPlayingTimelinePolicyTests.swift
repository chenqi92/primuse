import Foundation
import Testing
@testable import PrimuseKit

@Suite("Now Playing timeline & remote seek policies")
struct NowPlayingTimelinePolicyTests {
    @Test("Track switch drops outgoing 236s duration and elapsed in favor of incoming song metadata (REQ-193)")
    func trackSwitchDiscardsOutgoingDurationAndResetsElapsed() {
        var state = NowPlayingTrackTimelineState()

        let outgoing = state.resolve(
            songID: "song-a",
            songDuration: 236,
            playerDuration: 236,
            playbackTime: 236
        )
        #expect(outgoing.duration == 236)
        #expect(outgoing.elapsed == 236)

        // Incoming song starts while player still holds outgoing 236s duration and elapsed.
        let initialIncoming = state.resolve(
            songID: "song-b",
            songDuration: 192,
            playerDuration: 236,
            playbackTime: 236
        )
        #expect(initialIncoming.duration == 192)
        #expect(initialIncoming.elapsed == 0)
        #expect(initialIncoming.discardedStaleDuration)
        #expect(initialIncoming.discardedStaleElapsed)

        // Even a second callback before the transport clock resets stays on incoming metadata and 0s.
        let repeatedBeforeReset = state.resolve(
            songID: "song-b",
            songDuration: 192,
            playerDuration: 236,
            playbackTime: 236
        )
        #expect(repeatedBeforeReset.duration == 192)
        #expect(repeatedBeforeReset.elapsed == 0)

        // Decoder resolves exact incoming duration (194.8s) and clock advances from 0s.
        let afterDecoderResolved = state.resolve(
            songID: "song-b",
            songDuration: 194.8,
            playerDuration: 194.8,
            playbackTime: 0.4
        )
        #expect(afterDecoderResolved.duration == 194.8)
        #expect(afterDecoderResolved.elapsed == 0.4)
        #expect(!afterDecoderResolved.discardedStaleDuration)
        #expect(!afterDecoderResolved.discardedStaleElapsed)
    }

    @Test("Unscanned incoming track starts at 0 duration and refreshes when decoder resolves length")
    func unscannedTrackUsesZeroBeforeDecoderResolvesExactDuration() {
        var state = NowPlayingTrackTimelineState()
        _ = state.resolve(songID: "song-a", songDuration: 236, playerDuration: 236, playbackTime: 236)

        let initial = state.resolve(
            songID: "song-b",
            songDuration: 0,
            playerDuration: 236,
            playbackTime: 0
        )
        #expect(initial.duration == 0)
        #expect(initial.elapsed == 0)
        #expect(initial.discardedStaleDuration)

        // Player storage sanitized to 0; even if song-b also turns out to be 236s, decoder update applies.
        state.notePlayerDurationSanitized()
        let resolvedSameLength = state.resolve(
            songID: "song-b",
            songDuration: 0,
            playerDuration: 236,
            playbackTime: 0.25
        )
        #expect(resolvedSameLength.duration == 236)
        #expect(resolvedSameLength.elapsed == 0.25)
    }

    @Test("Cold restore and spoken word transitions preserve intentional mid-track resume positions")
    func preservesInitialPositionWhenRestoringOrSpokenWord() {
        var state = NowPlayingTrackTimelineState()
        _ = state.resolve(songID: "music-a", songDuration: 210, playerDuration: 210, playbackTime: 180)

        let book = state.resolve(
            songID: "book-ch2",
            songDuration: 1800,
            playerDuration: 1800,
            playbackTime: 645,
            preservesInitialPosition: true
        )
        #expect(book.duration == 1800)
        #expect(book.elapsed == 645)
        #expect(!book.discardedStaleDuration)
        #expect(!book.discardedStaleElapsed)
    }

    @Test("Remote seek policy rejects uncached full-download stream and accepts seekable routes (#424)")
    func remoteSeekCommandPolicyDecisions() {
        #expect(
            RemoteSeekCommandPolicy.decision(
                hasCurrentItem: false,
                canSeek: true,
                isRemoteRouteManaged: false,
                hasActiveStreamingDownloadPreparation: false,
                isFullDownloadStreamingDecoder: false,
                hasCompletedFullDownloadFile: false,
                requestedPosition: 30
            ) == .noActionableItem
        )

        #expect(
            RemoteSeekCommandPolicy.decision(
                hasCurrentItem: true,
                canSeek: true,
                isRemoteRouteManaged: false,
                hasActiveStreamingDownloadPreparation: true,
                isFullDownloadStreamingDecoder: false,
                hasCompletedFullDownloadFile: false,
                requestedPosition: 45
            ) == .rejectAndRepublishCurrentProgress
        )

        #expect(
            RemoteSeekCommandPolicy.decision(
                hasCurrentItem: true,
                canSeek: true,
                isRemoteRouteManaged: false,
                hasActiveStreamingDownloadPreparation: false,
                isFullDownloadStreamingDecoder: true,
                hasCompletedFullDownloadFile: false,
                requestedPosition: 90
            ) == .rejectAndRepublishCurrentProgress
        )

        #expect(
            RemoteSeekCommandPolicy.decision(
                hasCurrentItem: true,
                canSeek: true,
                isRemoteRouteManaged: false,
                hasActiveStreamingDownloadPreparation: false,
                isFullDownloadStreamingDecoder: true,
                hasCompletedFullDownloadFile: true,
                requestedPosition: 90
            ) == .acceptSeek(90)
        )
    }
}
