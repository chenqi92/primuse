#if os(tvOS)
import Foundation
import Network
import Observation
import PrimuseKit

extension Notification.Name {
    static let primuseTVRadioNetworkRecovered = Notification.Name("primuse.tv.radioNetworkRecovered")
}

/// Feeds `NetworkPathState` on the TV, so waits on remote audio can tell
/// that the device has no network at all.
enum TVNetworkPathRecorder {
    nonisolated(unsafe) private static var monitor: NWPathMonitor?
    private static let lock = NSLock()
    @MainActor @Observable
    final class State {
        var isReachable: Bool?
        var isConstrained = false
    }

    @MainActor static let state = State()

    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard monitor == nil else { return }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { path in
            NetworkPathState.record(unsatisfied: path.status == .unsatisfied)
            let reachable = path.status == .satisfied
            let constrained = path.isConstrained
            DispatchQueue.main.async {
                let recovered = state.isReachable == false && reachable
                state.isReachable = reachable
                state.isConstrained = constrained
                if recovered {
                    NotificationCenter.default.post(name: .primuseTVRadioNetworkRecovered, object: nil)
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.welape.primuse.tv.network-path"))
        monitor = pathMonitor
    }
}
#endif
