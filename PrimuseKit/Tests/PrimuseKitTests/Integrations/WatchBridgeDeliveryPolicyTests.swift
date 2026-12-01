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
}
