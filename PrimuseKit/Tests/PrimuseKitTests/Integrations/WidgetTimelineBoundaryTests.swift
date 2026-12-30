import Foundation
import Testing
@testable import PrimuseKit

struct WidgetTimelineBoundaryTests {
    private let anchor = Date(timeIntervalSinceReferenceDate: 200)

    @Test func invalidBoundsCannotBecomeWidgetIntervals() {
        func range(_ rate: Double, _ date: Date) -> ClosedRange<Date>? {
            WidgetPlaybackTimingPolicy.timerRange(
                isPlaying: true, isLiveStream: false, elapsed: 1, duration: 20,
                playbackRate: rate, referenceDate: date
            )
        }
        #expect(range(.leastNonzeroMagnitude, anchor) == nil)
        #expect(range(.greatestFiniteMagnitude, anchor) == nil)
        #expect(range(1, Date(timeIntervalSinceReferenceDate: .infinity)) == nil)
        #expect(range(.nan, anchor)?.upperBound == anchor.addingTimeInterval(19))
        #expect(WidgetPlaybackTimingPolicy.scaledRemaining(2, playbackRate: .leastNonzeroMagnitude) == nil)
    }

    @Test func remainingTimeAvoidsCancellationNearEnd() {
        let length = Double(1 << 54)
        let range = WidgetPlaybackTimingPolicy.timerRange(
            isPlaying: true, isLiveStream: false, elapsed: length.nextDown, duration: length,
            playbackRate: 2, referenceDate: Date(timeIntervalSinceReferenceDate: 0.25)
        )
        #expect(range?.upperBound.timeIntervalSinceReferenceDate == 1.25)
    }

    @Test func reloadStaysAnchoredAcrossClockRollback() {
        let state = PlaybackState(currentSongID: "ch1", isPlaying: true, currentTime: 15,
                                  duration: 75, updatedAt: anchor, playbackRate: 2)
        func reload(_ now: Date) -> Date? {
            WidgetPlaybackTimingPolicy.naturalEndReloadDate(state: state, elapsed: 15, referenceDate: anchor, now: now)
        }
        #expect(reload(anchor.addingTimeInterval(-10)) == anchor.addingTimeInterval(31))
        #expect(reload(anchor.addingTimeInterval(29)) == anchor.addingTimeInterval(31))
        #expect(reload(anchor.addingTimeInterval(30)) == nil)
        #expect(reload(Date(timeIntervalSinceReferenceDate: .nan)) == nil)
    }
}
