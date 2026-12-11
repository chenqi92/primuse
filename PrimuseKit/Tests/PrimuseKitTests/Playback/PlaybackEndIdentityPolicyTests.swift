import Testing
@testable import PrimuseKit

@Suite("Playback end identity policy")
struct PlaybackEndIdentityPolicyTests {
    @Test("Only the active player item may advance the queue")
    func acceptsCurrentItem() {
        #expect(PlaybackEndIdentityPolicy.shouldAdvance(
            endedItemID: 2,
            activeItemID: 2,
            currentItemID: 2
        ))
    }

    @Test("A detached item's late notification is ignored")
    func rejectsDetachedItem() {
        #expect(!PlaybackEndIdentityPolicy.shouldAdvance(
            endedItemID: 1,
            activeItemID: 2,
            currentItemID: 2
        ))
    }

    @Test("Cancellation invalidates an already queued notification")
    func rejectsCancelledItem() {
        #expect(!PlaybackEndIdentityPolicy.shouldAdvance(
            endedItemID: 1,
            activeItemID: Optional<Int>.none,
            currentItemID: Optional<Int>.none
        ))
    }

    @Test("A player replacement must match the active generation")
    func rejectsMismatchedCurrentItem() {
        #expect(!PlaybackEndIdentityPolicy.shouldAdvance(
            endedItemID: 1,
            activeItemID: 1,
            currentItemID: 2
        ))
    }

    @Test("On a reused whole-file item, the previous track's late end does not skip the track that just started")
    func reusedItemIgnoresThePreviousTracksEnd() {
        // 上一首在 245 秒处结束，这一首从 245 秒接着放、到 480 秒结束：通知送到时播放头还在开头。
        #expect(!PlaybackEndIdentityPolicy.reusedItemReachedEnd(playhead: 245.03, segmentEnd: 480, itemDuration: 2395))
        #expect(PlaybackEndIdentityPolicy.reusedItemReachedEnd(playhead: 479.98, segmentEnd: 480, itemDuration: 2395))
    }

    @Test("The last track of a whole file ends at the end of the file")
    func reusedItemWithoutSegmentEndUsesTheFileEnd() {
        #expect(!PlaybackEndIdentityPolicy.reusedItemReachedEnd(playhead: 2140, segmentEnd: nil, itemDuration: 2395))
        #expect(PlaybackEndIdentityPolicy.reusedItemReachedEnd(playhead: 2394.6, segmentEnd: nil, itemDuration: 2395))
    }

    @Test("An unreadable playhead or end still lets the queue advance", arguments: [
        (Double.nan, 480.0), (245.0, Double.nan), (245.0, 0.0)
    ])
    func unreadableTimesAdvance(playhead: Double, end: Double) {
        #expect(PlaybackEndIdentityPolicy.reusedItemReachedEnd(playhead: playhead, segmentEnd: nil, itemDuration: end))
    }
}
