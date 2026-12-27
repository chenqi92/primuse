import Foundation
import PrimuseKit

/// Short-TTL bounded sibling-directory cache for read-only cloud-drive lyrics
/// sidecar lookups (`LyricsLoader`).
///
/// Resolving lyrics for every track in a 15-track album on an ID-addressed cloud
/// drive otherwise triggers 15 item-detail calls + 15 directory listings (= 30
/// API calls). Once Track 1 lists the album folder, all sibling audio and lyric
/// items are cached for `ttl` (60s) so Tracks 2..15 resolve locally with zero
/// extra network calls. Write paths bypass this cache and invalidate the affected
/// folder immediately upon completion; a listing that was already on its way at that
/// moment still shows the folder before the write, so it is used once but not kept.
actor LyricsSidecarDirectoryCache {
    static let shared = LyricsSidecarDirectoryCache()
    static let defaultTTL: TimeInterval = 60
    /// 只为连着放同一张专辑的那几首。每一份都是整个文件夹的名单,不多留。
    static let defaultDirectoryCapacity = 16
    static let defaultItemIndexCapacity = 1_024

    private struct DirectoryKey: Hashable, Sendable {
        let sourceID: String
        let containerPath: String
    }

    private struct ItemKey: Hashable, Sendable {
        let sourceID: String
        let itemPath: String
    }

    private struct ItemHint: Sendable {
        let containerPath: String
        let itemName: String
    }

    struct CachedItemListing: Sendable {
        let containerPath: String
        let itemName: String
        let items: [RemoteFileItem]
    }

    private let ttl: TimeInterval
    private var directories: BoundedExpiringCache<DirectoryKey, [RemoteFileItem]>
    private var itemHints: BoundedExpiringCache<ItemKey, ItemHint>
    private let listCoalescer = InFlightTaskCoalescer<DirectoryKey, [RemoteFileItem]>()
    /// 作废过几次。列之前记下,列完变了说明中途有人写过歌词:这一份是写之前的样子,不存。
    private(set) var invalidationCount = 0

    init(
        ttl: TimeInterval = defaultTTL,
        directoryCapacity: Int = defaultDirectoryCapacity,
        itemIndexCapacity: Int = defaultItemIndexCapacity
    ) {
        self.ttl = ttl
        self.directories = BoundedExpiringCache(capacity: directoryCapacity)
        self.itemHints = BoundedExpiringCache(capacity: itemIndexCapacity)
    }

    /// Returns whether a connector should participate in short-TTL sibling caching.
    /// Local filesystems and LAN servers remain uncached so local edits appear immediately.
    nonisolated static func cachesListings(for connector: any MusicSourceConnector) -> Bool {
        connector is any OAuthCloudSource || connector is OpenListSource
    }

    func items(
        forSourceID sourceID: String,
        containerPath: String,
        now: Date = Date()
    ) -> [RemoteFileItem]? {
        directories.value(forKey: DirectoryKey(sourceID: sourceID, containerPath: containerPath), now: now)
    }

    /// Fetches or coalesces a directory listing and indexes every non-directory child.
    func cachedOrListFiles(
        sourceID: String,
        containerPath: String,
        now: Date = Date(),
        list: @escaping @Sendable () async throws -> [RemoteFileItem]
    ) async throws -> [RemoteFileItem] {
        let key = DirectoryKey(sourceID: sourceID, containerPath: containerPath)
        if let cached = directories.value(forKey: key, now: now) {
            return cached
        }
        let startedAt = invalidationCount
        let items = try await listCoalescer.run(forKey: key) {
            try await list()
        }
        record(sourceID: sourceID, containerPath: containerPath, items: items, listedSince: startedAt)
        return items
    }

    /// Looks up a previously indexed sibling item (for ID-addressed cloud drives)
    /// and returns its container path, file name, and full directory listing.
    func lookupItem(
        sourceID: String,
        itemPath: String,
        now: Date = Date()
    ) -> CachedItemListing? {
        let itemKey = ItemKey(sourceID: sourceID, itemPath: itemPath)
        guard let hint = itemHints.value(forKey: itemKey, now: now) else { return nil }
        let dirKey = DirectoryKey(sourceID: sourceID, containerPath: hint.containerPath)
        guard let items = directories.value(forKey: dirKey, now: now) else {
            itemHints.removeValue(forKey: itemKey)
            return nil
        }
        return CachedItemListing(containerPath: hint.containerPath, itemName: hint.itemName, items: items)
    }

    /// - Parameter startedAt: 开始列之前的 `invalidationCount`。
    func record(
        sourceID: String,
        containerPath: String,
        items: [RemoteFileItem],
        listedSince startedAt: Int,
        now: Date = Date()
    ) {
        directories.pruneExpired(now: now)
        guard startedAt == invalidationCount, items.count < LibraryScale.maxMaterializedRows else { return }
        let key = DirectoryKey(sourceID: sourceID, containerPath: containerPath)
        directories.insert(items, forKey: key, ttl: ttl, now: now)
        for item in items where !item.isDirectory && !item.path.isEmpty {
            let itemKey = ItemKey(sourceID: sourceID, itemPath: item.path)
            itemHints.insert(
                ItemHint(containerPath: containerPath, itemName: item.name),
                forKey: itemKey,
                ttl: ttl,
                now: now
            )
        }
    }

    func invalidate(sourceID: String, containerPath: String) async {
        invalidationCount += 1
        let key = DirectoryKey(sourceID: sourceID, containerPath: containerPath)
        if let removed = directories.removeValue(forKey: key) {
            for item in removed where !item.isDirectory {
                itemHints.removeValue(forKey: ItemKey(sourceID: sourceID, itemPath: item.path))
            }
        }
        await listCoalescer.invalidate(forKey: key)
    }

    func invalidateAll() async {
        invalidationCount += 1
        directories.removeAll()
        itemHints.removeAll()
        await listCoalescer.invalidateAll()
    }
}

extension LyricsLoader {
    /// Resolves a song's lyrics sidecar target using `cache` when `connector` is
    /// a cloud drive and `bypassCache` is `false`.
    static func resolveCachedLyricsSidecarTarget(
        for song: Song,
        connector: any MusicSourceConnector,
        request: LyricsDocumentRequest,
        bypassCache: Bool = false,
        cache: LyricsSidecarDirectoryCache = .shared
    ) async throws -> LyricsSidecarTarget {
        let shouldCache = !bypassCache && LyricsSidecarDirectoryCache.cachesListings(for: connector)

        if let resolver = connector as? any LyricsSidecarTargetResolving {
            if shouldCache,
               let cached = await cache.lookupItem(sourceID: song.sourceID, itemPath: song.filePath) {
                let songBase = (cached.itemName as NSString).deletingPathExtension
                let isU115 = connector is U115Source
                let itemName = cached.itemName
                return try await LyricsSidecarTargetPolicy.resolveListing(
                    for: song,
                    songBase: songBase,
                    containerPath: cached.containerPath,
                    items: cached.items,
                    using: connector,
                    request: request,
                    address: { name in
                        isU115
                            ? song.filePath + "/" + itemName + "/" + name
                            : song.filePath + "." + (name as NSString).pathExtension.lowercased()
                    }
                )
            }
            guard shouldCache else {
                return try await resolver.lyricsSidecarTarget(for: song, request: request)
            }
            let captured = LockedListingCapture()
            let startedAt = await cache.invalidationCount
            let target = try await LyricsSidecarTargetPolicy.$listingObserver.withValue({ sourceID, containerPath, items in
                captured.record(sourceID: sourceID, containerPath: containerPath, items: items)
            }) {
                try await resolver.lyricsSidecarTarget(for: song, request: request)
            }
            for entry in captured.takeAll() {
                await cache.record(
                    sourceID: entry.sourceID, containerPath: entry.containerPath, items: entry.items, listedSince: startedAt
                )
            }
            return target
        }

        if shouldCache {
            let preferredTargetPath = Self.preferredPathBasedLyricsTargetPath(for: song)
            let directory = (preferredTargetPath as NSString).deletingLastPathComponent
            let containerPath = directory.isEmpty ? "/" : directory
            let songBase = (((song.filePath as NSString).lastPathComponent) as NSString)
                .deletingPathExtension
            let items = try await cache.cachedOrListFiles(
                sourceID: song.sourceID,
                containerPath: containerPath
            ) {
                try await connector.listFiles(at: containerPath)
            }
            return try await LyricsSidecarTargetPolicy.resolveListing(
                for: song,
                songBase: songBase,
                containerPath: containerPath,
                items: items,
                using: connector,
                request: request,
                defaultPath: preferredTargetPath
            )
        }

        return try await LyricsSidecarTargetPolicy.resolve(
            for: song,
            using: connector,
            request: request
        )
    }

    private static func preferredPathBasedLyricsTargetPath(for song: Song) -> String {
        let songDirectory = (song.filePath as NSString).deletingLastPathComponent
        let songBase = ((song.filePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension
        if let reference = song.lyricsFileName, !reference.isEmpty {
            let resolvedReference = reference.contains("/")
                ? reference
                : (songDirectory as NSString).appendingPathComponent(reference)
            let referenceDirectory = (resolvedReference as NSString).deletingLastPathComponent
            let referenceName = (resolvedReference as NSString).lastPathComponent
            let referenceBase = (referenceName as NSString).deletingPathExtension
            let referenceExtension = (referenceName as NSString).pathExtension.lowercased()
            if referenceDirectory == songDirectory,
               referenceBase.caseInsensitiveCompare(songBase) == .orderedSame,
               PrimuseConstants.supportedLyricsExtensions.contains(referenceExtension) {
                return resolvedReference
            }
        }
        return (songDirectory as NSString).appendingPathComponent("\(songBase).lrc")
    }
}

private final class LockedListingCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [(sourceID: String, containerPath: String, items: [RemoteFileItem])] = []

    func record(sourceID: String, containerPath: String, items: [RemoteFileItem]) {
        lock.lock()
        captured.append((sourceID, containerPath, items))
        lock.unlock()
    }

    func takeAll() -> [(sourceID: String, containerPath: String, items: [RemoteFileItem])] {
        lock.lock()
        let out = captured
        captured.removeAll()
        lock.unlock()
        return out
    }
}
