import Foundation

/// Bounded LRU + TTL cache for short-lived cloud drive download URLs minted by
/// `CloudDriveStreamResolver` (preventing redundant link mints on replay, CUE
/// track switches sharing one disc image, and WAV prefix probes on Apple TV).
public struct CloudDriveStreamURLCache: Sendable {
    public static let defaultCapacity = 128

    public struct Key: Hashable, Sendable {
        public let sourceID: String
        public let type: MusicSourceType
        public let fileID: String

        public init(sourceID: String, type: MusicSourceType, fileID: String) {
            self.sourceID = sourceID
            self.type = type
            self.fileID = fileID
        }
    }

    private struct Entry: Sendable {
        let url: URL
        let expiresAt: Date
        var lastAccess: UInt64
    }

    public let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var accessCounter: UInt64 = 0

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    /// Conservative provider lifetimes aligned with the iOS/macOS connectors.
    public static func defaultTTL(for type: MusicSourceType) -> TimeInterval? {
        switch type {
        case .oneDrive, .dropbox:
            return 50 * 60
        case .aliyunDrive, .pcloud:
            return 30 * 60
        case .pan123, .pan115, .guangya, .drime:
            return 20 * 60
        default:
            return nil
        }
    }

    /// Status codes indicating a cached short-lived cloud download URL expired
    /// or was rejected (IP change / revoked signature) and must be re-minted.
    public static func isStaleDownloadURLStatusCode(_ statusCode: Int) -> Bool {
        statusCode == 401 || statusCode == 403 || statusCode == 410
    }

    public static func shouldInvalidateCachedURL(for error: Error) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            return isStaleDownloadURLStatusCode(failure.statusCode)
        }
        if case StreamResolveError.badServerResponse(let statusCode) = error {
            return isStaleDownloadURLStatusCode(statusCode)
        }
        if case StreamResolveError.authFailed = error {
            return true
        }
        return false
    }

    public mutating func url(
        for key: Key,
        now: Date = Date()
    ) -> URL? {
        guard var entry = entries[key] else { return nil }
        guard entry.expiresAt > now else {
            entries.removeValue(forKey: key)
            return nil
        }
        accessCounter &+= 1
        entry.lastAccess = accessCounter
        entries[key] = entry
        return entry.url
    }

    public mutating func store(
        _ url: URL,
        for key: Key,
        ttl: TimeInterval,
        now: Date = Date()
    ) {
        guard ttl.isFinite, ttl > 0 else { return }
        if entries[key] == nil, entries.count >= capacity {
            pruneExpired(now: now)
        }
        if entries[key] == nil, entries.count >= capacity {
            if let lruKey = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
                entries.removeValue(forKey: lruKey)
            }
        }
        accessCounter &+= 1
        entries[key] = Entry(
            url: url,
            expiresAt: now.addingTimeInterval(ttl),
            lastAccess: accessCounter
        )
    }

    public mutating func invalidate(sourceID: String) {
        entries = entries.filter { $0.key.sourceID != sourceID }
    }

    public mutating func invalidate(sourceID: String, fileID: String) {
        entries = entries.filter { !($0.key.sourceID == sourceID && $0.key.fileID == fileID) }
    }

    public mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
    }

    private mutating func pruneExpired(now: Date) {
        entries = entries.filter { $0.value.expiresAt > now }
    }
}

extension CloudDriveStreamResolver {
    public func invalidateCachedURL(sourceID: String, fileID: String) {
        downloadURLCache.invalidate(sourceID: sourceID, fileID: fileID)
    }

    public func invalidateCachedURLs(sourceID: String) {
        downloadURLCache.invalidate(sourceID: sourceID)
    }

    func cachedOrMintDownloadURL(
        source: MusicSource,
        fileID: String,
        minting: () async throws -> URL
    ) async throws -> URL {
        let key = CloudDriveStreamURLCache.Key(sourceID: source.id, type: source.type, fileID: fileID)
        if let cached = downloadURLCache.url(for: key, now: clockNow()) {
            return cached
        }
        let minted = try await minting()
        if let ttl = CloudDriveStreamURLCache.defaultTTL(for: source.type) {
            downloadURLCache.store(minted, for: key, ttl: ttl, now: clockNow())
        }
        return minted
    }
}
