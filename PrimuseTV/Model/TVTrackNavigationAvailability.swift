#if os(tvOS)
import Foundation
import PrimuseKit

struct TVTrackNavigationAvailability: Equatable, Sendable {
    let canGoPrevious: Bool
    let canGoNext: Bool

    static let unavailable = TVTrackNavigationAvailability(
        canGoPrevious: false,
        canGoNext: false
    )
}

enum TVTrackNavigationAvailabilityPolicy {
    static func availability(
        hasNowPlaying: Bool,
        isLiveRadio: Bool,
        hasCurrentRadioStation: Bool,
        radioStationCount: Int,
        queueCount: Int,
        currentIndex: Int,
        wrapsNext: Bool,
        isQueueItemAvailable: (Int) -> Bool
    ) -> TVTrackNavigationAvailability {
        guard hasNowPlaying else { return .unavailable }
        if isLiveRadio {
            let canChangeStation = hasCurrentRadioStation && radioStationCount > 1
            return TVTrackNavigationAvailability(
                canGoPrevious: canChangeStation,
                canGoNext: canChangeStation
            )
        }

        guard queueCount > 0, (0..<queueCount).contains(currentIndex) else {
            return .unavailable
        }
        let nextIndex = QueueTraversalPolicy.nextAvailableIndex(
            queueCount: queueCount,
            after: currentIndex,
            wraps: wrapsNext,
            isAvailable: isQueueItemAvailable
        )
        // Previous remains actionable at the first item because it restarts
        // the current track, matching TVStore.previous().
        return TVTrackNavigationAvailability(
            canGoPrevious: true,
            canGoNext: nextIndex != nil
        )
    }
}
#endif
