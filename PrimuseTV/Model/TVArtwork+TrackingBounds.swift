#if os(tvOS)
import Foundation

extension TVArtworkLoader {
    static let maximumNegativeEntries = 2_048

    func recordTemporarilyNegative(_ key: String, for interval: TimeInterval) {
        let now = Date()
        pruneNegativeEntriesIfNeeded(now: now)
        negativeUntil[key] = now.addingTimeInterval(interval)
    }

    func pruneNegativeEntriesIfNeeded(now: Date = Date()) {
        guard negativeUntil.count >= Self.maximumNegativeEntries else { return }
        negativeUntil = negativeUntil.filter { $0.value > now }
        guard negativeUntil.count >= Self.maximumNegativeEntries else { return }
        let overflow = negativeUntil.count - Self.maximumNegativeEntries + 1
        for oldest in negativeUntil.sorted(by: { $0.value < $1.value }).prefix(overflow) {
            negativeUntil.removeValue(forKey: oldest.key)
        }
    }

    #if DEBUG
    func negativeEntryCountForTesting() -> Int {
        negativeUntil.count
    }
    #endif
}

extension TVArtworkRefresh {
    static let maximumTrackedEntries = 4_096

    func clear() {
        guard !counts.isEmpty else { return }
        counts.removeAll(keepingCapacity: false)
        revision &+= 1
    }

    func pruneCountsIfNeeded() {
        guard counts.count > Self.maximumTrackedEntries else { return }
        let overflow = counts.count - Self.maximumTrackedEntries
        for key in counts.keys.prefix(overflow) {
            counts.removeValue(forKey: key)
        }
    }

    #if DEBUG
    var trackedCountForTesting: Int { counts.count }
    #endif
}
#endif
