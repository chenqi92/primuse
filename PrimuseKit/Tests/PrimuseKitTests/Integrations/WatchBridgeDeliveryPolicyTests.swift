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
        let stale = delivery.take(first, isLoading: false, reachable: false, enabled: true, remaining: 20, uptime: 0.3)
        #expect(stale == nil)
        #expect(delivery.update(last, isLoading: false, realtime: false,
                                enabled: true, remaining: 20, uptime: 0.5) == .schedule(.seconds(1)))
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: true, remaining: 20, uptime: 1) == .keep)
        let sent = delivery.take(last, isLoading: false, reachable: false, enabled: true, remaining: 20, uptime: 1.5)
        #expect(sent == .priority)
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: true, remaining: 19, uptime: 2) == .cancel)
        #expect(delivery.update(first, isLoading: false, realtime: false,
                                enabled: true, remaining: 19, uptime: 2.5) == .schedule(.seconds(3)))
        let changedBeforeFlush = delivery.take(last, isLoading: false, reachable: false, enabled: true, remaining: 19, uptime: 5.5)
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
        let sentPause = delivery.take(paused, isLoading: false, reachable: false, enabled: true, remaining: 5, uptime: 2.25)
        #expect(sentPause == .priority)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 4, uptime: 3.25) == .schedule(.seconds(14)))
        #expect(delivery.update(.init(songID: "b", isPlaying: true), isLoading: false, realtime: false,
                                enabled: true, remaining: 4, uptime: 4.25) == .schedule(.seconds(13)))
        let obsoleteResume = delivery.take(playing, isLoading: false, reachable: false, enabled: true, remaining: 4, uptime: 17.25)
        #expect(obsoleteResume == nil)
    }

    @Test("Realtime failure can fall back once. Availability and remaining budget are rechecked at dispatch")
    func complicationFallback() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        #expect(delivery.update(playing, isLoading: false, realtime: true,
                                enabled: false, remaining: 0, uptime: 0) == .cancel)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 1, uptime: 1, retry: true) == .schedule(.seconds(1)))
        let budgetSpent = delivery.take(playing, isLoading: false, reachable: false, enabled: true, remaining: 0, uptime: 2)
        #expect(budgetSpent == nil)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: true, remaining: 0, uptime: 3) == .cancel)
        #expect(delivery.update(playing, isLoading: false, realtime: false,
                                enabled: false, remaining: 1, uptime: 4) == .cancel)
        for (reachable, enabled) in [(true, true), (false, false)] {
            #expect(delivery.update(playing, isLoading: false, realtime: false,
                                    enabled: true, remaining: 1, uptime: 5) == .schedule(.seconds(1)))
            let noLongerNeeded = delivery.take(playing, isLoading: false, reachable: reachable, enabled: enabled, remaining: 1, uptime: 6)
            #expect(noLongerNeeded == nil)
        }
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
        let sent = delivery.take(last, isLoading: false, reachable: false, enabled: false,
                                 remaining: 0, hasWidget: true, uptime: deadline)
        #expect(sent == .smartStack)
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: deadline + 1) == .cancel)
        let paused = WatchComplicationDelivery.State(songID: last.songID, isPlaying: false)
        #expect(delivery.update(paused, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: deadline + 2) == .schedule(.milliseconds(250)))
        let pause = delivery.take(paused, isLoading: false, reachable: false, enabled: false,
                                  remaining: 0, hasWidget: true, uptime: deadline + 2.25)
        #expect(pause == .smartStack)
        #expect(delivery.update(last, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: deadline + 3.25) == .schedule(.seconds(14)))
    }

    @Test("A reported widget never bypasses the active face budget. Removal or reconnection cancels delivery")
    func smartStackRechecksAvailability() {
        var delivery = WatchComplicationDelivery()
        let playing = WatchComplicationDelivery.State(songID: "a", isPlaying: true)
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: true,
                                remaining: 0, hasWidget: true, uptime: 0) == .cancel)
        for (reachable, enabled, hasWidget) in [(false, false, false), (true, false, true), (false, true, true)] {
            #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                    remaining: 0, hasWidget: true, uptime: 1) == .schedule(.seconds(4)))
            let canceled = delivery.take(playing, isLoading: false, reachable: reachable, enabled: enabled,
                                         remaining: 0, hasWidget: hasWidget, uptime: 5)
            #expect(canceled == nil)
        }
        #expect(delivery.update(playing, isLoading: false, realtime: false, enabled: false,
                                remaining: 0, hasWidget: true, uptime: 6) == .schedule(.seconds(4)))
        let upgraded = delivery.take(playing, isLoading: false, reachable: false, enabled: true,
                                     remaining: 10, hasWidget: true, uptime: 10)
        #expect(upgraded == .priority)
        let duplicate = delivery.take(playing, isLoading: false, reachable: false, enabled: false,
                                      remaining: 0, hasWidget: true, uptime: 10.5)
        #expect(duplicate == nil)
    }
}
