import Foundation
import PrimuseKit

/// Fixed-capacity in-memory dictionary with O(1) amortized oldest-write eviction.
///
/// Keeps recent entries intact without abrupt whole-cache wipes while enforcing
/// strict memory bounds on large libraries.
struct BoundedMetadataCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    let limit: Int
    private var storage: [Key: Value] = [:]
    private var generations: [Key: UInt64] = [:]
    private var order: [(Key, UInt64)] = []
    private var head = 0
    private var nextGeneration: UInt64 = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    var count: Int { storage.count }
    var queuedOrderCount: Int { order.count - head }

    subscript(key: Key) -> Value? {
        get { storage[key] }
        set {
            guard let newValue else {
                storage.removeValue(forKey: key)
                generations.removeValue(forKey: key)
                compactOrderIfNeeded()
                return
            }
            nextGeneration &+= 1
            let generation = nextGeneration
            storage[key] = newValue
            generations[key] = generation
            order.append((key, generation))
            evictIfNeeded()
            compactOrderIfNeeded()
        }
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        generations.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        head = 0
        nextGeneration = 0
    }

    private mutating func evictIfNeeded() {
        while storage.count > limit, head < order.count {
            let (candidate, generation) = order[head]
            head += 1
            if generations[candidate] == generation {
                storage.removeValue(forKey: candidate)
                generations.removeValue(forKey: candidate)
            }
        }
    }

    private mutating func compactOrderIfNeeded() {
        let compactionThreshold = max(64, limit * 4)
        if order.count > compactionThreshold {
            order = order[head...].filter { generations[$0.0] == $0.1 }
            head = 0
        } else if head > 64, head * 2 >= order.count {
            order.removeFirst(head)
            head = 0
        }
    }
}

extension MetadataAssetStore {
    static let maxArtworkSelectionEntries = 2_000
    static let maxLoadedLyricsPreferences = 256

    var artworkSelectionCount: Int { artworkSelections.count }
    var loadedLyricsPreferencesCount: Int { loadedLyricsPreferences.count }

    func beginArtworkLoad(songID: String?, sourceID: String?, reference: String) -> ArtworkLoadTicket {
        let epoch = artworkFreshnessToken(sourceID: sourceID)
        let identity = "\(sourceID ?? "")|\(reference)|\(epoch)"
        if let songID { artworkSelections[songID] = identity }
        return ArtworkLoadTicket(
            songID: songID,
            sourceID: sourceID,
            reference: reference,
            identity: identity,
            epoch: epoch
        )
    }

    func isCurrentArtworkLoad(_ ticket: ArtworkLoadTicket) -> Bool {
        ticket.epoch == artworkFreshnessToken(sourceID: ticket.sourceID)
            && ticket.songID.map { artworkSelections[$0] == ticket.identity } != false
    }
}
