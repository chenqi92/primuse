import Foundation
import Testing
@testable import PrimuseKit

@Suite("WatchSessionBridge delivery and debounce policy")
struct WatchBridgeDeliveryPolicyTests {
    @Test("Negative cover cache blocks repeated lookups for same song and cover reference")
    func negativeCoverCachePreventsRepeatedFetch() {
        let key = WatchBridgeDeliveryPolicy.coverLookupKey(songID: "song-1", coverArtFileName: nil)
        #expect(key == "song-1|")

        // First encounter fetches cover.
        #expect(WatchBridgeDeliveryPolicy.shouldFetchCover(
            currentKey: key,
            lastDeliveredCoverKey: nil,
            missingCoverKey: nil,
            inFlightCoverSongID: nil,
            currentSongID: "song-1"
        ))

        // Once recorded as missing, lyric ticks for the same song do not re-fetch cover.
        #expect(!WatchBridgeDeliveryPolicy.shouldFetchCover(
            currentKey: key,
            lastDeliveredCoverKey: nil,
            missingCoverKey: key,
            inFlightCoverSongID: nil,
            currentSongID: "song-1"
        ))

        // Scraping a new cover reference changes the lookup key and allows fetching again.
        let updatedKey = WatchBridgeDeliveryPolicy.coverLookupKey(songID: "song-1", coverArtFileName: "scraped.jpg")
        #expect(WatchBridgeDeliveryPolicy.shouldFetchCover(
            currentKey: updatedKey,
            lastDeliveredCoverKey: nil,
            missingCoverKey: key,
            inFlightCoverSongID: nil,
            currentSongID: "song-1"
        ))
    }

    @Test("Suppresses lyric-only applicationContext updates when Watch is unreachable")
    func suppressesUnreachableLyricTickUpdates() {
        #expect(!WatchBridgeDeliveryPolicy.shouldDeliverStateUpdate(
            force: false,
            isReachable: false,
            coreStateChanged: false,
            lyricOrTransientChanged: true
        ))
        #expect(WatchBridgeDeliveryPolicy.shouldDeliverStateUpdate(
            force: false,
            isReachable: true,
            coreStateChanged: false,
            lyricOrTransientChanged: true
        ))
        #expect(WatchBridgeDeliveryPolicy.shouldDeliverStateUpdate(
            force: false,
            isReachable: false,
            coreStateChanged: true,
            lyricOrTransientChanged: false
        ))
        #expect(WatchBridgeDeliveryPolicy.shouldDeliverStateUpdate(
            force: true,
            isReachable: false,
            coreStateChanged: false,
            lyricOrTransientChanged: false
        ))
    }

    @Test("Queue digest coalescing uses a wider window when unreachable")
    func queueDigestWindow() {
        #expect(WatchBridgeDeliveryPolicy.queueDigestCoalesceDelay(isReachable: false) > WatchBridgeDeliveryPolicy.queueDigestCoalesceDelay(isReachable: true))
    }

    @Test("Rapid skips replace pending songs. Cover and lyric updates neither starve nor repeat a transfer")
    func complicationBurst() {
        var delivery = WatchComplicationDelivery()
        let first = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        let last = WatchComplicationDelivery.State(songID: "b", isPlaying: true)
        #expect(delivery.update(first, isLoading: false, realtime: false,
                                enabled: true, remaining: 20, uptime: 0) == .schedule(.seconds(1)))
        #expect(delivery.update(last, isLoading: true, realtime: false,
                                enabled: true, remaining: 20, uptime: 0.2) == .cancel)
        let stale = delivery.take(first, isLoading: false, enabled: true, remaining: 20, uptime: 0.3)
        #expect(stale == nil)
        #expect(delivery.update(last, isLoading: false, realtime: false,
                                enabled: true, remaining: 20, uptime: 0.5) == .schedule(.seconds(1)))
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: true, remaining: 20, uptime: 1) == .keep)
        let sent = delivery.take(last, isLoading: false, enabled: true, remaining: 20, uptime: 1.5)
        #expect(sent == .priority)
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: true, remaining: 19, uptime: 2) == .cancel)
        #expect(delivery.update(first, isLoading: false, realtime: false,
                                enabled: true, remaining: 19, uptime: 2.5) == .schedule(.seconds(3)))
        let changedBeforeFlush = delivery.take(last, isLoading: false, enabled: true, remaining: 19, uptime: 5.5)
        #expect(changedBeforeFlush == nil)
    }

    @Test("Pause takes priority, while a quick resume and further skips share the low-budget cooldown")
    func complicationPauseAndResume() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        let paused = WatchComplicationDelivery.State(songID: "a", isPlaying: false)
        #expect(delivery.update(playing, isLoading: false, realtime: true,
                                enabled: true, remaining: 5, uptime: 0) == .cancel)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 5, uptime: 1) == .cancel)
        #expect(delivery.update(paused, isLoading: false, realtime: false,
                                enabled: true, remaining: 5, uptime: 2) == .schedule(.milliseconds(250)))
        let sentPause = delivery.take(paused, isLoading: false, enabled: true, remaining: 5, uptime: 2.25)
        #expect(sentPause == .priority)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 4, uptime: 3.25) == .schedule(.seconds(14)))
        #expect(delivery.update(.init(songID: "b", isPlaying: true), isLoading: false, realtime: false,
                                enabled: true, remaining: 4, uptime: 4.25) == .schedule(.seconds(13)))
        let obsoleteResume = delivery.take(playing, isLoading: false, enabled: true, remaining: 4, uptime: 17.25)
        #expect(obsoleteResume == nil)
    }

    @Test("Realtime failure falls back to the budgeted channel. Availability and remaining budget are rechecked at dispatch")
    func complicationFallback() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        #expect(delivery.update(playing, isLoading: false, realtime: true,
                                enabled: false, remaining: 0, uptime: 0) == .cancel)
        let retryFirst = delivery.messageFailed(anchor: 0)
        #expect(retryFirst)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 1, uptime: 1) == .schedule(.seconds(1)))
        let budgetSpent = delivery.take(playing, isLoading: false, enabled: true, remaining: 0, uptime: 2)
        #expect(budgetSpent == nil)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 0, uptime: 3) == .cancel)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: false, remaining: 1, uptime: 4) == .cancel)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 1, uptime: 5) == .schedule(.seconds(1)))
        let removed = delivery.take(playing, isLoading: false, enabled: false, remaining: 1, uptime: 6)
        #expect(removed == nil)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 1, uptime: 7) == .schedule(.seconds(1)))
        let sent = delivery.take(playing, isLoading: false, enabled: true, remaining: 1, uptime: 8)
        #expect(sent == .priority)
        // A late failure for a state that has since been replaced leaves the newer assumption alone.
        let retryOld = delivery.messageFailed(anchor: 0)
        #expect(!retryOld)
    }

    @Test("Only a confirmed Smart Stack widget gets the last stable skip and no restored paused track")
    func smartStackBurst() {
        var delivery = WatchComplicationDelivery()
        let restored = WatchComplicationDelivery.State(songID: "restored", isPlaying: false)
        #expect(delivery.update(restored, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 0) == .cancel)
        let tracks = (0..<6).map { WatchComplicationDelivery.State(songID: "song-\($0)", isPlaying: true) }
        #expect(delivery.update(tracks[0], isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: false, uptime: 0) == .cancel)
        var deadline: TimeInterval = 0
        for (index, track) in tracks.enumerated() {
            let now = TimeInterval(index * 3)
            if index > 0 { #expect(now < deadline) }
            #expect(delivery.update(track, isLoading: true, realtime: false, enabled: false,
                                    remaining: 0, hasWidget: true, uptime: now) == .cancel)
            let action = delivery.update(track, isLoading: false, realtime: false, enabled: false,
                                         remaining: 0, hasWidget: true, uptime: now + 0.5)
            guard case let .schedule(delay) = action else {
                Issue.record("A stable track should replace the previous pending skip")
                return
            }
            deadline = now + 0.5 + TimeInterval(delay.components.seconds)
            #expect(delivery.update(track, isLoading: false, realtime: false, enabled: false,
                                    remaining: 0, hasWidget: true, uptime: now + 1) == .keep)
        }
        let last = tracks[5]
        let sent = delivery.take(last, isLoading: false, enabled: false,
                                 remaining: 0, hasWidget: true, uptime: deadline)
        #expect(sent == .smartStack)
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: deadline + 1) == .cancel)
        let paused = WatchComplicationDelivery.State(songID: last.songID, isPlaying: false)
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: deadline + 2) == .schedule(.milliseconds(250)))
        let pause = delivery.take(paused, isLoading: false, enabled: false,
                                  remaining: 0, hasWidget: true, uptime: deadline + 2.25)
        #expect(pause == .smartStack)
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: deadline + 3.25) == .schedule(.seconds(14)))
    }

    @Test("A reported widget never bypasses the active face budget. Removing the widget cancels delivery")
    func smartStackRechecksAvailability() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: true,
                                remaining: 0, hasWidget: true, uptime: 0) == .cancel)
        for (enabled, hasWidget) in [(false, false), (true, true)] {
            #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                    remaining: 0, hasWidget: true, uptime: 1) == .schedule(.seconds(4)))
            let canceled = delivery.take(playing, isLoading: false, enabled: enabled,
                                         remaining: 0, hasWidget: hasWidget, uptime: 5)
            #expect(canceled == nil)
        }
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 6) == .schedule(.seconds(4)))
        let upgraded = delivery.take(playing, isLoading: false, enabled: true,
                                     remaining: 10, hasWidget: true, uptime: 10)
        #expect(upgraded == .priority)
        let duplicate = delivery.take(playing, isLoading: false, enabled: false,
                                      remaining: 0, hasWidget: true, uptime: 10.5)
        #expect(duplicate == nil)
    }

    @Test("A pause deferred while the watch slept is still sent if the skip transfer wakes the watch first")
    func deferredPauseSurvivesWake() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        let paused = WatchComplicationDelivery.State(songID: "a", isPlaying: false)
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 0) == .schedule(.seconds(4)))
        let skip = delivery.take(playing, isLoading: false, enabled: false, remaining: 0, hasWidget: true, uptime: 4)
        #expect(skip == .smartStack)
        // The previous transfer can wake the watch before its reachability callback runs on the phone.
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 6) == .schedule(.milliseconds(250)))
        #expect(delivery.needsPauseOnContact)
        let pause = delivery.take(paused, isLoading: false, enabled: false, remaining: 0, hasWidget: true, uptime: 6.25)
        #expect(pause == .smartStack)
        #expect(delivery.needsPauseOnContact)
        // A brief connection sends the queued pause once. Its failure cannot enqueue the pause again.
        #expect(delivery.update(paused, isLoading: false, realtime: true, enabled: false,
                                remaining: 0, uptime: 6.5, messageAnchor: 900) == .cancel)
        #expect(!delivery.needsPauseOnContact)
        let retryAfterContact = delivery.messageFailed(anchor: 900)
        #expect(retryAfterContact)
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 6.75) == .cancel)
        #expect(!delivery.needsPauseOnContact)
        // While reachable, the resume goes out as a message and is not transferred a second time.
        #expect(delivery.update(playing, isLoading: false, realtime: true, enabled: false,
                                remaining: 0, uptime: 7) == .cancel)
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 8) == .cancel)
    }

    @Test("A failed message is undone even after a later payload with the same state was deduplicated against it")
    func lateMessageFailure() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        let paused = WatchComplicationDelivery.State(songID: "a", isPlaying: false)
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 0) == .schedule(.seconds(4)))
        let skip = delivery.take(playing, isLoading: false, enabled: false, remaining: 0, hasWidget: true, uptime: 4)
        #expect(skip == .smartStack)
        // Paused while the watch was briefly reachable. The message counts as delivered at once.
        #expect(delivery.update(paused, isLoading: false, realtime: true, enabled: false,
                                remaining: 0, uptime: 20) == .cancel)
        // The watch went back to sleep before a cover refresh, which is deduplicated against the message.
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 20.5) == .cancel)
        // The message then fails. It is no longer the newest payload, yet the pause must still go out.
        let retryPause = delivery.messageFailed(anchor: 20)
        #expect(retryPause)
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 21) == .schedule(.milliseconds(250)))
        let pause = delivery.take(paused, isLoading: false, enabled: false, remaining: 0, hasWidget: true, uptime: 21.25)
        #expect(pause == .smartStack)
        // Lyric messages repeat the same state. Their failures fall back to that state and send nothing new.
        #expect(delivery.update(paused, isLoading: false, realtime: true, enabled: false,
                                remaining: 0, uptime: 30) == .cancel)
        let retryLyric = delivery.messageFailed(anchor: 30)
        #expect(retryLyric)
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 31) == .cancel)
    }

    @Test("An older failed pause does not disturb a later pause of the same song")
    func pauseResumePause() {
        var delivery = WatchComplicationDelivery()
        for index in 0..<4 {
            let current = WatchComplicationDelivery.State(songID: "a", isPlaying: index.isMultiple(of: 2))
            #expect(delivery.update(current, isLoading: false, realtime: true, enabled: false, remaining: 0,
                                    uptime: Double(index), messageAnchor: 100 + Double(index)) == .cancel)
        }
        let retryFirstPause = delivery.messageFailed(anchor: 101)
        #expect(!retryFirstPause)
        let retrySecondPause = delivery.messageFailed(anchor: 103)
        #expect(retrySecondPause)
        let repeatFailure = delivery.messageFailed(anchor: 103)
        #expect(!repeatFailure)
        #expect(delivery.update(.init(songID: "a", isPlaying: false), isLoading: false, realtime: false,
                                enabled: false, remaining: 0, hasWidget: true, uptime: 5) == .schedule(.milliseconds(250)))
    }
}
