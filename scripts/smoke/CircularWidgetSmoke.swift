import SwiftUI
import WidgetKit

struct PlaybackState {
    let duration: TimeInterval
    let isPlaying = true
    let isLiveStream = false
    let isSpokenWord = false
    let listeningSpace = ListeningSpace()
    struct ListeningSpace { let systemImage = "book" }
}

@main
struct CircularWidgetSmoke {
    @MainActor static func main() {
        // Outside the lock screen SwiftUI lays the default timer label below the ring.
        let ring = NSHostingView(rootView: ProgressView(value: 0.5).progressViewStyle(.circular)).fittingSize
        for elapsed in [65.0, 650.0, 3_900.0] {
            let state = PlaybackState(duration: elapsed * 2)
            let progress = PlaybackProgress(state: state, elapsed: elapsed, referenceDate: .now)
            let view = AccessoryCircularNowPlaying(state: state, progress: progress)
            let size = NSHostingView(rootView: view).fittingSize
            guard size == ring else {
                print("At \(elapsed)s the widget needs \(size), expected the ring alone (\(ring))")
                exit(1)
            }
        }
    }
}
