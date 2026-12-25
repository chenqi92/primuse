import Foundation

/// Centralized size and key-count governance for `NSUbiquitousKeyValueStore`
/// (Apple hard limits: 1 MB total storage, 1,024 keys).
public enum CloudKVSBudgetPolicy {
    /// Apple's hard total byte ceiling for `NSUbiquitousKeyValueStore`.
    public static let totalByteLimit = 1_024 * 1024
    /// Target ceiling leaving headroom for plist overhead and metadata keys.
    public static let safeAggregateByteBudget = 896 * 1024
    /// Apple's hard key-count ceiling across the entire store.
    public static let maximumKeyCount = 1_024
    /// Estimated per-liked-episode JSON size for `PodcastLikeSync`.
    public static let estimatedPodcastLikeEntryBytes = 70
    /// Reserved byte headroom for settings, layout keys, and sibling metadata.
    public static let settingsAndMetadataReserveBytes = 120 * 1024

    public struct StoreBudget: Sendable, Equatable {
        public let name: String
        public let bytes: Int

        public init(name: String, bytes: Int) {
            self.name = name
            self.bytes = bytes
        }
    }

    /// Authoritative list of large KVS documents whose combined budget must stay
    /// strictly beneath `safeAggregateByteBudget` so normal usage cannot trigger
    /// `NSUbiquitousKeyValueStoreQuotaViolationChange`.
    public static var largeDocumentBudgets: [StoreBudget] {
        [
            StoreBudget(name: "releaseCategories", bytes: AlbumReleaseCategoryStore.SyncDocument.byteBudget),
            StoreBudget(name: "spokenWord", bytes: SpokenWordSyncPolicy.uploadByteBudget),
            StoreBudget(name: "savedSongTransitions", bytes: SavedSongTransitionPolicy.uploadByteBudget),
            StoreBudget(name: "songPlaybackRanges", bytes: SongPlaybackRangeSyncPolicy.uploadByteBudget),
            StoreBudget(name: "podcastLikedEpisodes", bytes: PodcastLikeSync.maximumLiked * estimatedPodcastLikeEntryBytes),
        ]
    }

    public static var totalAllocatedBytes: Int {
        largeDocumentBudgets.reduce(settingsAndMetadataReserveBytes) { $0 + $1.bytes }
    }

    /// Estimates the serialized byte footprint of a KVS dictionary snapshot.
    public static func estimatedBytes(of dictionary: [String: Any]) -> Int {
        if let data = try? PropertyListSerialization.data(
            fromPropertyList: dictionary,
            format: .binary,
            options: 0
        ) {
            return data.count
        }
        return dictionary.reduce(0) { sum, pair in
            sum + pair.key.utf8.count + estimatedValueBytes(pair.value)
        }
    }

    public static func estimatedValueBytes(_ value: Any?) -> Int {
        switch value {
        case nil:
            return 0
        case let data as Data:
            return data.count
        case let string as String:
            return string.utf8.count
        case let array as [String]:
            return array.reduce(0) { $0 + $1.utf8.count + 8 }
        case is NSNumber, is Bool, is Double, is Int, is Date:
            return 16
        default:
            if let data = try? PropertyListSerialization.data(
                fromPropertyList: [value as Any],
                format: .binary,
                options: 0
            ) {
                return data.count
            }
            return 64
        }
    }

    /// Returns retired/unregistered keys present in `storeKeys` that do not belong
    /// to any active registration (or its `__updatedAt`/`__writerID` siblings).
    public static func retiredKeys(
        in storeKeys: some Sequence<String>,
        registeredKeys: Set<String>
    ) -> [String] {
        storeKeys.filter { rawKey in
            let base = baseKey(for: rawKey)
            return !registeredKeys.contains(base)
        }.sorted()
    }

    /// Selects registered trimmable keys ordered largest-first until estimated bytes
    /// drop at or below `targetBytes`.
    public static func trimOrder(
        for values: [String: Any],
        trimmableKeys: Set<String>,
        targetBytes: Int = safeAggregateByteBudget
    ) -> [String] {
        let total = estimatedBytes(of: values)
        guard total > targetBytes else { return [] }
        let ranked = trimmableKeys.compactMap { key -> (String, Int)? in
            guard let value = values[key] else { return nil }
            let size = estimatedValueBytes(value)
            guard size > 0 else { return nil }
            return (key, size)
        }.sorted { lhs, rhs in
            lhs.1 != rhs.1 ? lhs.1 > rhs.1 : lhs.0 < rhs.0
        }
        return ranked.map(\.0)
    }

    public static func baseKey(for key: String) -> String {
        if key.hasSuffix("__updatedAt") {
            return String(key.dropLast("__updatedAt".count))
        }
        if key.hasSuffix("__writerID") {
            return String(key.dropLast("__writerID".count))
        }
        return key
    }
}
