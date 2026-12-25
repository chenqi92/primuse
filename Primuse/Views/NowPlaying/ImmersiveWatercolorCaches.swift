import Foundation
#if os(iOS) || os(tvOS)
import UIKit
#endif

/// Central lifecycle eviction for Watercolor Theater & Storybook static bitmap caches
/// (~60–74 MB of decoded CGImages across puppets, painted backdrops, and watercolor wash masks).
@MainActor
enum ImmersiveWatercolorCaches {
    private static var observers: [NSObjectProtocol] = []

    static func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        var names: [Notification.Name] = [.primuseMemoryPressure]
        #if os(iOS) || os(tvOS)
        names.append(UIApplication.didEnterBackgroundNotification)
        names.append(UIApplication.didReceiveMemoryWarningNotification)
        #endif
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { purgeAll() }
            }
        }
    }

    static func purgeAll() {
        ImmersiveTheaterPuppetLibrary.purge()
        ImmersiveTheaterBackdropCache.purge()
        ImmersiveWatercolorWashCache.purge()
    }
}

extension ImmersiveWatercolorWashCache {
    static var cachedCount: Int { entries.count }

    static func purge() {
        generation &+= 1
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        entries.removeAll()
    }
}
