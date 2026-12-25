#if os(tvOS)
import SwiftUI

struct TVImmersivePresentationActivity: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case appeared
        case queuePresented
        case queueDismissed
        case sceneBecameInactive
        case sceneBecameActive
        case dismissalRequested
        case disappeared
    }

    private(set) var isMounted = false
    private(set) var isCovered = false
    private(set) var isSceneActive = true

    var isRenderingActive: Bool {
        isMounted && !isCovered && isSceneActive
    }

    mutating func handle(_ event: Event) {
        switch event {
        case .appeared:
            isMounted = true
            isCovered = false
        case .queuePresented:
            isCovered = true
        case .queueDismissed:
            isCovered = false
        case .sceneBecameInactive:
            isSceneActive = false
        case .sceneBecameActive:
            isSceneActive = true
        case .dismissalRequested, .disappeared:
            isMounted = false
            isCovered = false
        }
    }
}

extension TVImmersivePlayerView {
    /// Suspends 25 Hz spectrum FFT, 10 Hz lyric polling, idle timers, and Metal rendering
    /// whenever the tvOS app leaves the active foreground scene, and resumes cleanly on return.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .active {
            resumePresentation(after: .sceneBecameActive)
        } else {
            suspendPresentation(for: .sceneBecameInactive)
        }
    }
}
#endif
